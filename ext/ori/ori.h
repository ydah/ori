/* The C runtime of Ori: loads a grammar compiled to .orib and parses text into a lossless syntax
   tree without Ruby. Structures are opaque; callers hold handles.

   ABI versioning: ORI_ABI_MAJOR changes on any incompatible change, ORI_ABI_MINOR when functions
   or trailing fields are added. Until 1.0 the major version is 0 and minor versions may break
   compatibility. Structures passed in (ori_limits) start with their size, so fields can be added
   at the end without breaking older callers. */
#ifndef ORI_H
#define ORI_H

#include <stddef.h>
#include <stdint.h>

#define ORI_ABI_MAJOR 0
#define ORI_ABI_MINOR 1

typedef struct ori_grammar ori_grammar;
typedef struct ori_tree ori_tree;
typedef struct { const ori_tree *tree; uint32_t index; } ori_node;
typedef struct { size_t start, end; } ori_span;

/* Zero means the default for a field. */
typedef struct {
  size_t size; /* sizeof(ori_limits) */
  uint64_t steps;
  uint32_t depth;
  uint64_t memo;
  size_t stack; /* bytes of C stack the parse may use; 4 MiB by default */
} ori_limits;

typedef struct {
  int code; /* 0 when there is no error */
  char message[256];
} ori_error;

ori_grammar *ori_grammar_load(const uint8_t *bytes, size_t len, ori_error *err);
void ori_grammar_free(ori_grammar *g);
/* The index of a rule, or -1 */
int32_t ori_grammar_rule(const ori_grammar *g, const char *name);
/* The name of a node kind: a rule name, a literal, or one of regex, char, whitespace, trivia,
   skipped, ERROR, MISSING */
const char *ori_grammar_kind_name(const ori_grammar *g, uint32_t kind);

ori_tree *ori_parse(const ori_grammar *g, uint32_t rule, const char *src, size_t len, const ori_limits *limits);
/* A tree for the text with len bytes at start replaced by new_len bytes of text */
ori_tree *ori_tree_edit(const ori_tree *t, size_t start, size_t old_len, const char *text, size_t new_len);
void ori_tree_free(ori_tree *t);

ori_node ori_tree_root(const ori_tree *t);
uint32_t ori_node_kind(ori_node n);
ori_span ori_node_span(ori_node n);
int ori_node_is_token(ori_node n);
size_t ori_node_child_count(ori_node n);
ori_node ori_node_child(ori_node n, size_t i);

size_t ori_tree_diagnostic_count(const ori_tree *t);
/* The code (such as E0910), span and message of a diagnostic */
const char *ori_tree_diagnostic(const ori_tree *t, size_t i, ori_span *span, const char **message);

#endif
