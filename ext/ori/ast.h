#ifndef ORI_AST_H
#define ORI_AST_H

#include <stddef.h>
#include <stdint.h>

/* Locations are half-open byte ranges [start, end). Ruby computes lines and columns. */
typedef struct ori_loc {
  int start;
  int end;
} ori_loc;

typedef enum ori_kind {
#define ORI_KIND(name, str) ORI_##name,
#include "node_kinds.def"
#undef ORI_KIND
  ORI_KIND_COUNT
} ori_kind;

typedef struct ori_node {
  ori_kind kind;
  int op;                 /* Operator token, assignment kind, or flags */
  ori_loc loc;
  const char *str;        /* Identifier or decoded string literal stored in the arena */
  int len;
  unsigned long long ival;
  int negative;
  double fval;
  int n, cap;
  struct ori_node **kids;
} ori_node;

typedef struct ori_diag {
  ori_loc loc;
  const char *code;       /* Diagnostic code, e.g. "E0100" */
  char *msg;
} ori_diag;

typedef struct ori_arena_block {
  struct ori_arena_block *next;
  size_t used, cap;
  char data[];
} ori_arena_block;

/* The innermost delimiter determines whether a newline ends a statement. */
enum { B_PAREN = 1, B_BRACKET, B_BRACE, B_GRAMMAR, B_INTERP, B_QINTERP };

typedef struct ori_lexer {
  const char *src;
  int len, pos;
  int last, last2;        /* Last two tokens returned, most recent first */
  ori_loc tok_loc;        /* Location of the last token returned, used for error recovery */
  int stack[256];         /* Delimiter stack */
  int depth;
  int has_pending;        /* A token is pending because NL must be returned first. */
  int pend_tok;
  ori_loc pend_loc;
  union { ori_node *node; int op; } pend_val;
  char *scratch;          /* Scratch buffer for string literals */
  int scratch_cap;
} ori_lexer;

typedef struct ori_parser {
  ori_arena_block *arena;
  ori_lexer lex;
  ori_node *root;
  ori_diag *diags;
  int ndiags, capdiags;
  int max_repair;         /* Limit on tokens inserted during error recovery (-e) */
} ori_parser;

void  ori_parser_init(ori_parser *p, const char *src, int len);
void  ori_parser_free(ori_parser *p);
int   ori_parse_source(ori_parser *p);   /* Returns 0 on success. */
void  ori_lexer_close_bracket(ori_parser *p);
const char *ori_token_name(int token);
void *ori_alloc(ori_parser *p, size_t size);
char *ori_strndup(ori_parser *p, const char *s, int len);
void  ori_diag_add(ori_parser *p, ori_loc loc, const char *code, const char *fmt, ...)
#if defined(__GNUC__)
  __attribute__((format(printf, 4, 5)))
#endif
  ;

ori_node *ori_node_new(ori_parser *p, ori_kind kind, ori_loc loc, int n, ...);
ori_node *ori_node_op(ori_parser *p, ori_kind kind, int op, ori_loc loc, int n, ...);
ori_node *ori_list(ori_parser *p, ori_loc loc);
ori_node *ori_list1(ori_parser *p, ori_node *first, ori_loc loc);
ori_node *ori_push(ori_parser *p, ori_node *list, ori_node *kid, ori_loc loc);
ori_node *ori_leaf_str(ori_parser *p, ori_kind kind, ori_loc loc, const char *s, int len);
const char *ori_kind_name(ori_kind kind);
const char *ori_op_name(int op);
void ori_dump(ori_node *n, int indent, void *file);

#endif
