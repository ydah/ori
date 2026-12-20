#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ast.h"
#include "parser.h"

/* ---- Arena for all parser allocations, freed in one pass after parsing ---- */

void *ori_alloc(ori_parser *p, size_t size) {
  size = (size + 15) & ~(size_t)15;
  ori_arena_block *b = p->arena;
  if (!b || b->used + size > b->cap) {
    size_t cap = size > 65536 ? size : 65536;
    ori_arena_block *nb = malloc(sizeof(ori_arena_block) + cap);
    if (!nb) { fputs("ori: out of memory\n", stderr); abort(); }
    nb->next = b; nb->used = 0; nb->cap = cap;
    p->arena = b = nb;
  }
  void *ptr = b->data + b->used;
  b->used += size;
  memset(ptr, 0, size);
  return ptr;
}

char *ori_strndup(ori_parser *p, const char *s, int len) {
  char *d = ori_alloc(p, (size_t)len + 1);
  memcpy(d, s, (size_t)len);
  d[len] = '\0';
  return d;
}

void ori_parser_init(ori_parser *p, const char *src, int len) {
  memset(p, 0, sizeof(*p));
  p->lex.src = src;
  p->lex.len = len;
  p->max_repair = 3;
}

void ori_parser_free(ori_parser *p) {
  ori_arena_block *b = p->arena;
  while (b) { ori_arena_block *next = b->next; free(b); b = next; }
  p->arena = NULL;
  free(p->diags);
  p->diags = NULL;
  free(p->lex.scratch);
  p->lex.scratch = NULL;
}

void ori_diag_add(ori_parser *p, ori_loc loc, const char *code, const char *fmt, ...) {
  if (p->ndiags == p->capdiags) {
    p->capdiags = p->capdiags ? p->capdiags * 2 : 8;
    p->diags = realloc(p->diags, sizeof(ori_diag) * (size_t)p->capdiags);
  }
  char buf[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, sizeof buf, fmt, ap);
  va_end(ap);
  ori_diag *d = &p->diags[p->ndiags++];
  d->loc = loc;
  d->code = code;
  d->msg = ori_strndup(p, buf, (int)strlen(buf));
}

/* ---- Nodes ---- */

static void grow(ori_parser *p, ori_node *n) {
  int cap = n->cap ? n->cap * 2 : 4;
  ori_node **kids = ori_alloc(p, sizeof(ori_node *) * (size_t)cap);
  if (n->n) memcpy(kids, n->kids, sizeof(ori_node *) * (size_t)n->n);
  n->kids = kids;
  n->cap = cap;
}

static ori_node *vnode(ori_parser *p, ori_kind kind, int op, ori_loc loc, int n, va_list ap) {
  ori_node *node = ori_alloc(p, sizeof(ori_node));
  node->kind = kind;
  node->op = op;
  node->loc = loc;
  for (int i = 0; i < n; i++) {
    if (node->n == node->cap) grow(p, node);
    node->kids[node->n++] = va_arg(ap, ori_node *);
  }
  return node;
}

ori_node *ori_node_new(ori_parser *p, ori_kind kind, ori_loc loc, int n, ...) {
  va_list ap; va_start(ap, n);
  ori_node *r = vnode(p, kind, 0, loc, n, ap);
  va_end(ap);
  return r;
}

ori_node *ori_node_op(ori_parser *p, ori_kind kind, int op, ori_loc loc, int n, ...) {
  va_list ap; va_start(ap, n);
  ori_node *r = vnode(p, kind, op, loc, n, ap);
  va_end(ap);
  return r;
}

ori_node *ori_list(ori_parser *p, ori_loc loc) { return ori_node_new(p, ORI_LIST, loc, 0); }

ori_node *ori_list1(ori_parser *p, ori_node *first, ori_loc loc) {
  return ori_node_new(p, ORI_LIST, loc, 1, first);
}

ori_node *ori_push(ori_parser *p, ori_node *list, ori_node *kid, ori_loc loc) {
  if (list->n == list->cap) grow(p, list);
  list->kids[list->n++] = kid;
  list->loc.end = loc.end;
  return list;
}

ori_node *ori_leaf_str(ori_parser *p, ori_kind kind, ori_loc loc, const char *s, int len) {
  ori_node *n = ori_node_new(p, kind, loc, 0);
  n->str = ori_strndup(p, s, len);
  n->len = len;
  return n;
}

static const char *kind_names[] = {
#define ORI_KIND(name, str) str,
#include "node_kinds.def"
#undef ORI_KIND
};

const char *ori_kind_name(ori_kind kind) {
  return (kind >= 0 && kind < ORI_KIND_COUNT) ? kind_names[kind] : "?";
}

const char *ori_op_name(int op) {
  switch (op) {
    case PLUS: return "+";  case MINUS: return "-"; case STAR: return "*";
    case SLASH: return "/"; case PERCENT: return "%"; case LT: return "<";
    case GT: return ">";    case BANG: return "!";  case ASSIGN: return "=";
    case EQ: return "==";   case NE: return "!=";   case LE: return "<=";
    case GE: return ">=";   case ANDAND: return "&&"; case OROR: return "||";
    case PIPEGT: return "|>"; case DOTDOT: return ".."; case DOTDOTEQ: return "..=";
    case PLUSEQ: return "+="; case MINUSEQ: return "-=";
    default: return NULL;
  }
}

/* Dump an S-expression for debugging. */
void ori_dump(ori_node *n, int indent, void *file) {
  FILE *f = file;
  if (!n) { fprintf(f, "%*snil\n", indent, ""); return; }
  fprintf(f, "%*s(%s", indent, "", ori_kind_name(n->kind));
  const char *op = ori_op_name(n->op);
  if (op) fprintf(f, " op=%s", op);
  if (n->str) fprintf(f, " \"%.*s\"", n->len, n->str);
  if (n->kind == ORI_INT || n->kind == ORI_BOOL) fprintf(f, " %s%llu", n->negative ? "-" : "", n->ival);
  if (n->kind == ORI_FLOAT) fprintf(f, " %g", n->fval);
  fprintf(f, " @%d..%d", n->loc.start, n->loc.end);
  if (n->n == 0) { fputs(")\n", f); return; }
  fputc('\n', f);
  for (int i = 0; i < n->n; i++) ori_dump(n->kids[i], indent + 2, f);
  fprintf(f, "%*s)\n", indent, "");
}
