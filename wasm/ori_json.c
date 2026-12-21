/* JSON for the JavaScript binding and the command-line check of the C runtime:
   {"tree": node, "diagnostics": [{"code", "start", "end", "message"}]}, where a node is
   {"kind", "start", "end"} with "children" unless it is a token. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../ext/ori/ori.h"

typedef struct { char *data; size_t len, cap; } buffer;

static void put(buffer *b, const char *s, size_t n) {
  if (b->len + n + 1 > b->cap) {
    while (b->len + n + 1 > b->cap) b->cap = b->cap ? b->cap * 2 : 1024;
    b->data = realloc(b->data, b->cap);
  }
  memcpy(b->data + b->len, s, n);
  b->len += n;
  b->data[b->len] = '\0';
}

static void puts_raw(buffer *b, const char *s) { put(b, s, strlen(s)); }

static void put_string(buffer *b, const char *s) {
  puts_raw(b, "\"");
  for (; *s; s++) {
    unsigned char c = (unsigned char)*s;
    char esc[8];
    if (c == '"' || c == '\\') { esc[0] = '\\'; esc[1] = (char)c; put(b, esc, 2); }
    else if (c < 0x20) { snprintf(esc, sizeof(esc), "\\u%04x", c); puts_raw(b, esc); }
    else put(b, (const char *)&c, 1);
  }
  puts_raw(b, "\"");
}

static void put_node(buffer *b, const ori_grammar *g, ori_node n) {
  char num[64];
  ori_span span = ori_node_span(n);
  puts_raw(b, "{\"kind\":");
  put_string(b, ori_grammar_kind_name(g, ori_node_kind(n)));
  snprintf(num, sizeof(num), ",\"start\":%zu,\"end\":%zu", span.start, span.end);
  puts_raw(b, num);
  if (!ori_node_is_token(n)) {
    puts_raw(b, ",\"children\":[");
    for (size_t i = 0; i < ori_node_child_count(n); i++) {
      if (i) puts_raw(b, ",");
      put_node(b, g, ori_node_child(n, i));
    }
    puts_raw(b, "]");
  }
  puts_raw(b, "}");
}

/* The caller frees the result. */
char *ori_tree_json(const ori_grammar *g, const ori_tree *t) {
  buffer b = {0};
  puts_raw(&b, "{\"tree\":");
  put_node(&b, g, ori_tree_root(t));
  puts_raw(&b, ",\"diagnostics\":[");
  for (size_t i = 0; i < ori_tree_diagnostic_count(t); i++) {
    ori_span span;
    const char *message;
    const char *code = ori_tree_diagnostic(t, i, &span, &message);
    char num[64];
    if (i) puts_raw(&b, ",");
    puts_raw(&b, "{\"code\":");
    put_string(&b, code);
    snprintf(num, sizeof(num), ",\"start\":%zu,\"end\":%zu,\"message\":", span.start, span.end);
    puts_raw(&b, num);
    put_string(&b, message);
    puts_raw(&b, "}");
  }
  puts_raw(&b, "]}");
  return b.data;
}

/* For JavaScript: parses text with the rule and returns JSON, or NULL when there is no such rule. */
char *ori_parse_json(const ori_grammar *g, const char *rule, const char *text, size_t len) {
  int32_t index = ori_grammar_rule(g, rule);
  if (index < 0) return NULL;
  ori_tree *t = ori_parse(g, (uint32_t)index, text, len, NULL);
  char *json = ori_tree_json(g, t);
  ori_tree_free(t);
  return json;
}

/* Error text of the last ori_load, for JavaScript */
static ori_error last_error;

ori_grammar *ori_load(const uint8_t *bytes, size_t len) { return ori_grammar_load(bytes, len, &last_error); }
const char *ori_load_error(void) { return last_error.message; }

#ifdef ORI_JSON_MAIN
/* orib_parse GRAMMAR.orib RULE < INPUT: prints the tree and diagnostics as JSON. */
static char *slurp(FILE *f, size_t *len) {
  buffer b = {0};
  char chunk[4096];
  size_t n;
  puts_raw(&b, "");
  while ((n = fread(chunk, 1, sizeof(chunk), f)) > 0) put(&b, chunk, n);
  *len = b.len;
  return b.data;
}

int main(int argc, char **argv) {
  if (argc != 3) {
    fprintf(stderr, "usage: orib_parse GRAMMAR.orib RULE < INPUT\n");
    return 2;
  }
  FILE *f = fopen(argv[1], "rb");
  if (!f) { perror(argv[1]); return 1; }
  size_t blen, tlen;
  char *bytes = slurp(f, &blen);
  fclose(f);
  ori_grammar *g = ori_load((const uint8_t *)bytes, blen);
  free(bytes);
  if (!g) { fprintf(stderr, "orib_parse: %s\n", ori_load_error()); return 1; }
  char *text = slurp(stdin, &tlen);
  char *json = ori_parse_json(g, argv[2], text, tlen);
  free(text);
  if (!json) { fprintf(stderr, "orib_parse: no rule named %s\n", argv[2]); ori_grammar_free(g); return 1; }
  puts(json);
  free(json);
  ori_grammar_free(g);
  return 0;
}
#endif
