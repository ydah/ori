#include <ruby.h>

#include "ori.h"

/* Native.orib_parse(bytes, rule, text) parses with the C runtime and returns [tree, diagnostics],
   where a token is [kind, start, end] and a node is [kind, start, end, children], so tests can
   compare it with the syntax tree of the Ruby session. */
static VALUE node_value(const ori_grammar *g, ori_node n) {
  ori_span span = ori_node_span(n);
  VALUE kind = rb_utf8_str_new_cstr(ori_grammar_kind_name(g, ori_node_kind(n)));
  VALUE result = rb_ary_new_from_args(3, kind, SIZET2NUM(span.start), SIZET2NUM(span.end));
  if (ori_node_is_token(n)) return result;
  VALUE children = rb_ary_new();
  for (size_t i = 0; i < ori_node_child_count(n); i++) rb_ary_push(children, node_value(g, ori_node_child(n, i)));
  rb_ary_push(result, children);
  return result;
}

static VALUE orib_parse(VALUE self, VALUE bytes, VALUE rule, VALUE text) {
  StringValue(bytes);
  StringValue(text);
  ori_error err;
  ori_grammar *g = ori_grammar_load((const uint8_t *)RSTRING_PTR(bytes), RSTRING_LEN(bytes), &err);
  if (!g) rb_raise(rb_eArgError, "%s", err.message);
  int32_t index = ori_grammar_rule(g, StringValueCStr(rule));
  if (index < 0) {
    ori_grammar_free(g);
    rb_raise(rb_eArgError, "no rule named %" PRIsVALUE, rule);
  }
  /* Ruby threads other than the main one have small machine stacks. */
  ori_limits limits = {sizeof(ori_limits), 0, 0, 0, 512 * 1024};
  ori_tree *t = ori_parse(g, (uint32_t)index, RSTRING_PTR(text), RSTRING_LEN(text), &limits);
  VALUE tree = node_value(g, ori_tree_root(t));
  VALUE diagnostics = rb_ary_new();
  for (size_t i = 0; i < ori_tree_diagnostic_count(t); i++) {
    ori_span span;
    const char *message;
    const char *code = ori_tree_diagnostic(t, i, &span, &message);
    rb_ary_push(diagnostics, rb_ary_new_from_args(3, rb_utf8_str_new_cstr(code), SIZET2NUM(span.start),
                                                  rb_utf8_str_new_cstr(message)));
  }
  ori_tree_free(t);
  ori_grammar_free(g);
  return rb_ary_new_from_args(2, tree, diagnostics);
}

void ori_init_runtime(VALUE native) {
  rb_define_module_function(native, "orib_parse", orib_parse, 3);
}
