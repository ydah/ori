#include "regex.h"

#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_INSTS 100000
#define MAX_CP 0x10FFFF

enum { I_CHAR, I_CLASS, I_ANY, I_SPLIT, I_JMP, I_MATCH, I_ASSERT };
enum { A_BOL, A_EOL, A_BOS, A_EOS, A_EOS_NL, A_WORD, A_NOT_WORD };
enum { N_EMPTY, N_CHAR, N_CLASS, N_ANY, N_CAT, N_ALT, N_REPEAT, N_ASSERT };

typedef struct { int op, x, y; } inst;
typedef struct { uint32_t lo, hi; } range;
typedef struct { range *ranges; int count; } cclass;

typedef struct node {
  int kind;
  int value, min, max;
  bool greedy;
  struct node *left, *right;
} node;

struct ori_regex {
  inst *code;
  int ncode;
  cclass *classes;
  int nclasses;
};

typedef struct {
  const unsigned char *src;
  size_t len, pos;
  char *err;
  size_t errlen;
  bool failed;
  node **nodes;
  int nnodes, capnodes;
  ori_regex *re;
} parser;

static void fail(parser *p, const char *fmt, ...) {
  if (p->failed) return;
  p->failed = true;
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(p->err, p->errlen, fmt, ap);
  va_end(ap);
}

static node *mk(parser *p, int kind) {
  if (p->nnodes == p->capnodes) {
    p->capnodes = p->capnodes ? p->capnodes * 2 : 64;
    p->nodes = realloc(p->nodes, sizeof(node *) * p->capnodes);
  }
  node *n = calloc(1, sizeof(node));
  n->kind = kind;
  n->greedy = true;
  p->nodes[p->nnodes++] = n;
  return n;
}

/* Decodes one UTF-8 character; an invalid byte stands for itself. */
static uint32_t decode(const unsigned char *s, size_t len, size_t pos, size_t *width) {
  unsigned char c = s[pos];
  int n = c < 0x80 ? 1 : (c >> 5) == 6 ? 2 : (c >> 4) == 14 ? 3 : (c >> 3) == 30 ? 4 : 0;
  if (n == 0 || pos + n > len) { *width = 1; return c; }
  uint32_t cp = n == 1 ? c : n == 2 ? c & 0x1F : n == 3 ? c & 0x0F : c & 0x07;
  for (int i = 1; i < n; i++) {
    if ((s[pos + i] & 0xC0) != 0x80) { *width = 1; return c; }
    cp = (cp << 6) | (s[pos + i] & 0x3F);
  }
  *width = n;
  return cp;
}

static bool more(parser *p) { return !p->failed && p->pos < p->len; }
static int peek(parser *p) { return p->pos < p->len ? p->src[p->pos] : -1; }

static uint32_t next_cp(parser *p) {
  size_t w;
  uint32_t cp = decode(p->src, p->len, p->pos, &w);
  p->pos += w;
  return cp;
}

/* Character classes are lists of ranges, kept sorted and merged. */
static void add_range(cclass *c, uint32_t lo, uint32_t hi) {
  c->ranges = realloc(c->ranges, sizeof(range) * (c->count + 1));
  c->ranges[c->count++] = (range){lo, hi};
}

static int cmp_range(const void *a, const void *b) {
  const range *x = a, *y = b;
  return x->lo < y->lo ? -1 : x->lo > y->lo;
}

static void normalize(cclass *c) {
  if (c->count == 0) return;
  qsort(c->ranges, c->count, sizeof(range), cmp_range);
  int out = 0;
  for (int i = 1; i < c->count; i++) {
    if (c->ranges[i].lo <= c->ranges[out].hi + 1) {
      if (c->ranges[i].hi > c->ranges[out].hi) c->ranges[out].hi = c->ranges[i].hi;
    } else {
      c->ranges[++out] = c->ranges[i];
    }
  }
  c->count = out + 1;
}

static void negate(cclass *c) {
  normalize(c);
  cclass out = {0};
  uint32_t next = 0;
  for (int i = 0; i < c->count; i++) {
    if (c->ranges[i].lo > next) add_range(&out, next, c->ranges[i].lo - 1);
    next = c->ranges[i].hi + 1;
  }
  if (next <= MAX_CP) add_range(&out, next, MAX_CP);
  free(c->ranges);
  *c = out;
}

static void add_named(cclass *c, char name, bool *ok) {
  cclass tmp = {0};
  char lower = name | 0x20;
  *ok = true;
  switch (lower) {
  case 'd': add_range(&tmp, '0', '9'); break;
  case 'w': add_range(&tmp, 'a', 'z'); add_range(&tmp, 'A', 'Z'); add_range(&tmp, '0', '9'); add_range(&tmp, '_', '_'); break;
  case 's': add_range(&tmp, '\t', '\r'); add_range(&tmp, ' ', ' '); break;
  case 'h': add_range(&tmp, '0', '9'); add_range(&tmp, 'a', 'f'); add_range(&tmp, 'A', 'F'); break;
  default: *ok = false; free(tmp.ranges); return;
  }
  if (name != lower) negate(&tmp);
  for (int i = 0; i < tmp.count; i++) add_range(c, tmp.ranges[i].lo, tmp.ranges[i].hi);
  free(tmp.ranges);
}

static int new_class(parser *p, cclass c) {
  normalize(&c);
  ori_regex *re = p->re;
  re->classes = realloc(re->classes, sizeof(cclass) * (re->nclasses + 1));
  re->classes[re->nclasses] = c;
  return re->nclasses++;
}

static int hexval(int c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

/* An escape that stands for one character, after the backslash; -1 if it is not one. */
static long escaped_char(parser *p) {
  int c = peek(p);
  switch (c) {
  case 'n': p->pos++; return '\n';
  case 't': p->pos++; return '\t';
  case 'r': p->pos++; return '\r';
  case 'f': p->pos++; return '\f';
  case 'v': p->pos++; return '\v';
  case 'a': p->pos++; return 7;
  case 'e': p->pos++; return 27;
  case '0': p->pos++; return 0;
  case 'x': {
    p->pos++;
    long v = 0;
    int digits = 0;
    while (digits < 2 && hexval(peek(p)) >= 0) { v = v * 16 + hexval(peek(p)); p->pos++; digits++; }
    if (digits == 0) fail(p, "expected hexadecimal digits after \\x");
    return v;
  }
  case 'u': {
    p->pos++;
    long v = 0;
    if (peek(p) == '{') {
      p->pos++;
      while (hexval(peek(p)) >= 0) { v = v * 16 + hexval(peek(p)); p->pos++; }
      if (peek(p) != '}') fail(p, "expected } after \\u{");
      p->pos++;
    } else {
      for (int i = 0; i < 4; i++) {
        if (hexval(peek(p)) < 0) { fail(p, "expected four hexadecimal digits after \\u"); return 0; }
        v = v * 16 + hexval(peek(p));
        p->pos++;
      }
    }
    if (v > MAX_CP) fail(p, "\\u escape out of range");
    return v;
  }
  }
  if (c >= 0 && ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))) return -1;
  return c < 0 ? -1 : (long)next_cp(p);
}

static const struct { const char *name; const char *spec; } POSIX[] = {
  {"alpha", "azAZ"}, {"digit", "09"}, {"alnum", "azAZ09"}, {"upper", "AZ"}, {"lower", "az"},
  {"space", "\t\r  "}, {"xdigit", "09afAF"}, {"word", "azAZ09__"}, {"punct", "!/:@[`{~"},
  {"blank", "\t\t  "}, {"cntrl", "\x01\x1f\x7f\x7f"}, {"print", " ~"}, {"graph", "!~"},
};

static void parse_class(parser *p, node *n) {
  cclass c = {0};
  bool neg = false;
  if (peek(p) == '^') { neg = true; p->pos++; }
  bool first = true;
  while (more(p) && (peek(p) != ']' || first)) {
    first = false;
    if (peek(p) == '[') {
      if (p->pos + 1 < p->len && p->src[p->pos + 1] == ':') {
        size_t end = p->pos + 2;
        while (end + 1 < p->len && !(p->src[end] == ':' && p->src[end + 1] == ']')) end++;
        size_t nlen = end - (p->pos + 2);
        bool found = false;
        for (size_t i = 0; i < sizeof(POSIX) / sizeof(POSIX[0]); i++) {
          if (strlen(POSIX[i].name) == nlen && memcmp(POSIX[i].name, p->src + p->pos + 2, nlen) == 0) {
            const char *s = POSIX[i].spec;
            for (size_t j = 0; s[j]; j += 2) add_range(&c, (unsigned char)s[j], (unsigned char)s[j + 1]);
            found = true;
          }
        }
        if (!found) { fail(p, "unknown character class [:%.*s:]", (int)nlen, p->src + p->pos + 2); break; }
        p->pos = end + 2;
        continue;
      }
      fail(p, "nested character classes are not supported");
      break;
    }
    if (peek(p) == '&' && p->pos + 1 < p->len && p->src[p->pos + 1] == '&') {
      fail(p, "class intersection (&&) is not supported");
      break;
    }
    uint32_t lo;
    if (peek(p) == '\\') {
      p->pos++;
      int e = peek(p);
      bool ok = false;
      if (e == 'p' || e == 'P') { fail(p, "\\%c{...} character properties are not supported", e); break; }
      if (e >= 0) add_named(&c, (char)e, &ok);
      if (ok) { p->pos++; continue; }
      long v = escaped_char(p);
      if (v < 0) { fail(p, "unsupported escape \\%c", e); break; }
      lo = (uint32_t)v;
    } else {
      lo = next_cp(p);
    }
    uint32_t hi = lo;
    if (peek(p) == '-' && p->pos + 1 < p->len && p->src[p->pos + 1] != ']') {
      p->pos++;
      if (peek(p) == '\\') {
        p->pos++;
        long v = escaped_char(p);
        if (v < 0) { fail(p, "bad range end in character class"); break; }
        hi = (uint32_t)v;
      } else {
        hi = next_cp(p);
      }
      if (hi < lo) { fail(p, "empty range in character class"); break; }
    }
    add_range(&c, lo, hi);
  }
  if (peek(p) != ']') fail(p, "unterminated character class");
  p->pos++;
  if (neg) negate(&c);
  n->value = new_class(p, c);
}

static node *parse_alt(parser *p);

static node *parse_atom(parser *p) {
  int c = peek(p);
  node *n;
  switch (c) {
  case '(':
    p->pos++;
    if (peek(p) == '?') {
      p->pos++;
      int k = peek(p);
      if (k == ':') {
        p->pos++;
      } else if (k == '<' && p->pos + 1 < p->len && p->src[p->pos + 1] != '=' && p->src[p->pos + 1] != '!') {
        while (more(p) && peek(p) != '>') p->pos++;
        p->pos++;
      } else if (k == '=' || k == '!' || k == '<') {
        fail(p, "lookaround is not supported; use &e or !e");
        return NULL;
      } else if (k == '>') {
        fail(p, "atomic groups are not supported");
        return NULL;
      } else {
        fail(p, "inline options and other (? groups are not supported");
        return NULL;
      }
    }
    n = parse_alt(p);
    if (peek(p) != ')') { fail(p, "missing )"); return NULL; }
    p->pos++;
    return n;
  case '[':
    p->pos++;
    n = mk(p, N_CLASS);
    parse_class(p, n);
    return n;
  case '.':
    p->pos++;
    return mk(p, N_ANY);
  case '^':
  case '$':
    p->pos++;
    n = mk(p, N_ASSERT);
    n->value = c == '^' ? A_BOL : A_EOL;
    return n;
  case '\\': {
    p->pos++;
    int e = peek(p);
    if (e < 0) { fail(p, "trailing backslash"); return NULL; }
    int assertion = e == 'A' ? A_BOS : e == 'z' ? A_EOS : e == 'Z' ? A_EOS_NL : e == 'b' ? A_WORD : e == 'B' ? A_NOT_WORD : -1;
    if (assertion >= 0) {
      p->pos++;
      n = mk(p, N_ASSERT);
      n->value = assertion;
      return n;
    }
    if (e >= '1' && e <= '9') { fail(p, "backreferences are not supported"); return NULL; }
    if (e == 'k' || e == 'g' || e == 'G' || e == 'K' || e == 'R' || e == 'X' || e == 'p' || e == 'P') {
      fail(p, "\\%c is not supported", e);
      return NULL;
    }
    cclass cls = {0};
    bool ok;
    add_named(&cls, (char)e, &ok);
    if (ok) {
      p->pos++;
      n = mk(p, N_CLASS);
      n->value = new_class(p, cls);
      return n;
    }
    free(cls.ranges);
    long v = escaped_char(p);
    if (v < 0) { fail(p, "unsupported escape \\%c", e); return NULL; }
    n = mk(p, N_CHAR);
    n->value = (int)v;
    return n;
  }
  default:
    n = mk(p, N_CHAR);
    n->value = (int)next_cp(p);
    return n;
  }
}

static bool parse_count(parser *p, int *out) {
  if (peek(p) < '0' || peek(p) > '9') return false;
  long v = 0;
  while (peek(p) >= '0' && peek(p) <= '9') {
    v = v * 10 + (peek(p) - '0');
    if (v > 1000) { fail(p, "repetition count too large"); return false; }
    p->pos++;
  }
  *out = (int)v;
  return true;
}

static node *parse_repeat(parser *p) {
  node *atom = parse_atom(p);
  while (more(p) && atom) {
    int c = peek(p), min, max;
    if (c == '*') { min = 0; max = -1; p->pos++; }
    else if (c == '+') { min = 1; max = -1; p->pos++; }
    else if (c == '?') { min = 0; max = 1; p->pos++; }
    else if (c == '{') {
      size_t save = p->pos;
      p->pos++;
      bool lower = parse_count(p, &min);
      if (!lower) min = 0;
      max = min;
      if (peek(p) == ',') {
        p->pos++;
        if (!parse_count(p, &max)) max = -1;
      } else if (!lower) {
        p->pos = save;
        break;
      }
      if (peek(p) != '}') { p->pos = save; break; }
      p->pos++;
      if (max >= 0 && max < min) { fail(p, "bad repetition range"); return NULL; }
    } else {
      break;
    }
    node *r = mk(p, N_REPEAT);
    r->left = atom;
    r->min = min;
    r->max = max;
    if (peek(p) == '?') { r->greedy = false; p->pos++; }
    else if (peek(p) == '+') { fail(p, "possessive quantifiers are not supported"); return NULL; }
    atom = r;
  }
  return atom;
}

static node *parse_cat(parser *p) {
  node *result = mk(p, N_EMPTY);
  while (more(p) && peek(p) != '|' && peek(p) != ')') {
    if (peek(p) == '{' ) {
      /* A brace that does not start a count is a literal. */
      node *lit = mk(p, N_CHAR);
      lit->value = '{';
      p->pos++;
      node *cat = mk(p, N_CAT);
      cat->left = result;
      cat->right = lit;
      result = cat;
      continue;
    }
    if (peek(p) == '*' || peek(p) == '+' || peek(p) == '?') { fail(p, "nothing to repeat"); return NULL; }
    node *r = parse_repeat(p);
    if (!r) return NULL;
    node *cat = mk(p, N_CAT);
    cat->left = result;
    cat->right = r;
    result = cat;
  }
  return result;
}

static node *parse_alt(parser *p) {
  node *left = parse_cat(p);
  while (left && more(p) && peek(p) == '|') {
    p->pos++;
    node *right = parse_cat(p);
    if (!right) return NULL;
    node *alt = mk(p, N_ALT);
    alt->left = left;
    alt->right = right;
    left = alt;
  }
  return left;
}

static int emit(parser *p, int op, int x, int y) {
  ori_regex *re = p->re;
  if (re->ncode >= MAX_INSTS) { fail(p, "regular expression too large"); return re->ncode; }
  re->code = realloc(re->code, sizeof(inst) * (re->ncode + 1));
  re->code[re->ncode] = (inst){op, x, y};
  return re->ncode++;
}

static void gen(parser *p, node *n) {
  if (p->failed || !n) return;
  ori_regex *re = p->re;
  switch (n->kind) {
  case N_EMPTY: break;
  case N_CHAR: emit(p, I_CHAR, n->value, 0); break;
  case N_CLASS: emit(p, I_CLASS, n->value, 0); break;
  case N_ANY: emit(p, I_ANY, 0, 0); break;
  case N_ASSERT: emit(p, I_ASSERT, n->value, 0); break;
  case N_CAT: gen(p, n->left); gen(p, n->right); break;
  case N_ALT: {
    int split = emit(p, I_SPLIT, 0, 0);
    re->code[split].x = re->ncode;
    gen(p, n->left);
    int jmp = emit(p, I_JMP, 0, -1);
    re->code[split].y = re->ncode;
    gen(p, n->right);
    re->code[jmp].x = re->ncode;
    break;
  }
  case N_REPEAT: {
    for (int i = 0; i < n->min; i++) gen(p, n->left);
    if (n->max < 0) {
      int split = emit(p, I_SPLIT, 0, 0);
      int body = re->ncode;
      gen(p, n->left);
      int back = emit(p, I_JMP, split, 0);
      int out = re->ncode;
      if (p->failed) return;
      re->code[back].y = out;
      re->code[split].x = n->greedy ? body : out;
      re->code[split].y = n->greedy ? out : body;
    } else {
      int optional = n->max - n->min;
      int *splits = malloc(sizeof(int) * (optional + 1));
      for (int i = 0; i < optional; i++) {
        splits[i] = emit(p, I_SPLIT, 0, 0);
        re->code[splits[i]].x = re->ncode;
        gen(p, n->left);
      }
      int out = re->ncode;
      for (int i = 0; i < optional && !p->failed; i++) {
        int body = re->code[splits[i]].x;
        re->code[splits[i]].x = n->greedy ? body : out;
        re->code[splits[i]].y = n->greedy ? out : body;
      }
      free(splits);
    }
    break;
  }
  }
}

void ori_regex_free(ori_regex *re) {
  if (!re) return;
  for (int i = 0; i < re->nclasses; i++) free(re->classes[i].ranges);
  free(re->classes);
  free(re->code);
  free(re);
}

ori_regex *ori_regex_compile(const char *src, size_t len, char *err, size_t errlen) {
  ori_regex *re = calloc(1, sizeof(ori_regex));
  parser p = {(const unsigned char *)src, len, 0, err, errlen, false, NULL, 0, 0, re};
  if (errlen) err[0] = '\0';
  node *root = parse_alt(&p);
  if (!p.failed && p.pos < p.len) fail(&p, "unmatched )");
  gen(&p, root);
  emit(&p, I_MATCH, 0, 0);
  for (int i = 0; i < p.nnodes; i++) free(p.nodes[i]);
  free(p.nodes);
  if (p.failed) {
    ori_regex_free(re);
    return NULL;
  }
  return re;
}

static bool in_class(const cclass *c, uint32_t cp) {
  int lo = 0, hi = c->count - 1;
  while (lo <= hi) {
    int mid = (lo + hi) / 2;
    if (cp < c->ranges[mid].lo) hi = mid - 1;
    else if (cp > c->ranges[mid].hi) lo = mid + 1;
    else return true;
  }
  return false;
}

static bool word_byte(int c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

typedef struct {
  int *pcs;
  int count;
} threads;

typedef struct {
  const ori_regex *re;
  const unsigned char *text;
  size_t len;
  int *mark;
  int generation;
  size_t lo, hi;
} vm;

static void read_at(vm *m, size_t at, size_t width) {
  if (at < m->lo) m->lo = at;
  size_t end = at >= m->len ? m->len + 1 : at + width;
  if (end > m->hi) m->hi = end;
}

static bool check(vm *m, int kind, size_t pos) {
  switch (kind) {
  case A_BOL:
    if (pos == 0) { read_at(m, 0, 0); return true; }
    /* As in Ruby, a line does not begin at the end of the text. */
    read_at(m, pos - 1, 2);
    return m->text[pos - 1] == '\n' && pos < m->len;
  case A_EOL:
    read_at(m, pos, 1);
    return pos >= m->len || m->text[pos] == '\n';
  case A_BOS:
    read_at(m, pos, 0);
    return pos == 0;
  case A_EOS:
    read_at(m, pos, 1);
    return pos >= m->len;
  case A_EOS_NL:
    read_at(m, pos, 2);
    return pos >= m->len || (pos + 1 == m->len && m->text[pos] == '\n');
  default: {
    bool before = pos > 0 && word_byte(m->text[pos - 1]);
    if (pos > 0) read_at(m, pos - 1, 1);
    read_at(m, pos, 1);
    bool after = pos < m->len && word_byte(m->text[pos]);
    return (before != after) == (kind == A_WORD);
  }
  }
}

/* Follows jumps, splits and assertions in priority order. */
static void add(vm *m, threads *list, int pc, size_t pos) {
  if (m->mark[pc] == m->generation) return;
  m->mark[pc] = m->generation;
  const inst *in = &m->re->code[pc];
  switch (in->op) {
  case I_JMP:
    /* Back at a loop that was already entered here, the iteration matched nothing: as in a
       backtracking engine, the loop ends instead of repeating. */
    if (in->y >= 0 && m->mark[in->x] == m->generation) add(m, list, in->y, pos);
    else add(m, list, in->x, pos);
    break;
  case I_SPLIT: add(m, list, in->x, pos); add(m, list, in->y, pos); break;
  case I_ASSERT: if (check(m, in->x, pos)) add(m, list, pc + 1, pos); break;
  default: list->pcs[list->count++] = pc;
  }
}

long ori_regex_match(const ori_regex *re, const char *text, size_t len, size_t pos, size_t *lo, size_t *hi) {
  int n = re->ncode;
  int *buffer = malloc(sizeof(int) * n * 3);
  threads current = {buffer, 0}, next = {buffer + n, 0};
  vm m = {re, (const unsigned char *)text, len, buffer + 2 * n, 1, pos, pos};
  for (int i = 0; i < n; i++) m.mark[i] = 0;
  long matched = -1;
  add(&m, &current, 0, pos);
  size_t at = pos;
  while (current.count > 0) {
    size_t width = 0;
    uint32_t cp = 0;
    if (at < len) cp = decode(m.text, len, at, &width);
    m.generation++;
    next.count = 0;
    for (int i = 0; i < current.count; i++) {
      const inst *in = &re->code[current.pcs[i]];
      if (in->op == I_MATCH) {
        matched = (long)at;
        break; /* Lower-priority threads lose to this match. */
      }
      read_at(&m, at, width);
      if (at >= len) continue;
      bool ok = in->op == I_ANY ? cp != '\n' : in->op == I_CHAR ? cp == (uint32_t)in->x : in_class(&re->classes[in->x], cp);
      if (ok) add(&m, &next, current.pcs[i] + 1, at + width);
    }
    threads swap = current;
    current = next;
    next = swap;
    if (at >= len) break;
    at += width;
  }
  free(buffer);
  *lo = m.lo;
  *hi = m.hi;
  return matched;
}
