/*
 * ori_ext.c -- Convert C AST nodes to Ori::AST::Node objects in Ruby.
 * Lexing, parsing, and AST construction run independently of Ruby's API and garbage collector.
 */
#include <ruby.h>
#include <string.h>
#include <ruby/encoding.h>
#include "ast.h"
#include "parser.h"

static VALUE cNode;
static ID id_new;
static VALUE kind_syms[ORI_KIND_COUNT];

static VALUE convert(ori_node *n) {
  if (!n) return Qnil;
  VALUE kids = rb_ary_new_capa(n->n);
  for (int i = 0; i < n->n; i++) rb_ary_push(kids, convert(n->kids[i]));

  VALUE value = Qnil;
  switch (n->kind) {
  case ORI_INT:
    value = ULL2NUM(n->ival);
    if (n->negative) value = rb_funcall(value, rb_intern("-@"), 0);
    break;
  case ORI_BOOL:  value = n->ival ? Qtrue : Qfalse; break;
  case ORI_FLOAT: value = DBL2NUM(n->fval); break;
  default:
    if (n->str) value = rb_obj_freeze(rb_utf8_str_new(n->str, n->len));
  }

  VALUE op = Qnil;
  if (n->kind == ORI_RULE_DECL) op = ID2SYM(rb_intern(n->op == KW_TOKEN ? "token" : "rule"));
  else if (ori_op_name(n->op)) op = ID2SYM(rb_intern(ori_op_name(n->op)));

  VALUE loc = rb_range_new(INT2NUM(n->loc.start), INT2NUM(n->loc.end), 1);
  VALUE args[5] = { kind_syms[n->kind], op, value, rb_obj_freeze(kids), loc };
  /* Data.new converts positional arguments to the keyword arguments required by Data#initialize. */
  return rb_funcallv(cNode, id_new, 5, args);
}

/* Ori::Native.parse(source) -> [ast, diagnostics] */
static VALUE native_parse(VALUE self, VALUE src) {
  src = rb_str_export_to_enc(StringValue(src), rb_utf8_encoding());
  ori_parser p;
  ori_parser_init(&p, RSTRING_PTR(src), (int)RSTRING_LEN(src));
  ori_parse_source(&p);

  VALUE ast = convert(p.root);
  VALUE diags = rb_ary_new_capa(p.ndiags);
  for (int i = 0; i < p.ndiags; i++) {
    ori_diag *d = &p.diags[i];
    rb_ary_push(diags, rb_ary_new_from_args(3,
      rb_str_new_cstr(d->code),
      rb_utf8_str_new_cstr(d->msg),
      rb_range_new(INT2NUM(d->loc.start), INT2NUM(d->loc.end), 1)));
  }
  ori_parser_free(&p);
  RB_GC_GUARD(src);
  return rb_ary_new_from_args(2, ast, diags);
}

static VALUE token_spans(VALUE self, VALUE src) {
  src = rb_str_export_to_enc(StringValue(src), rb_utf8_encoding());
  VALUE spans = rb_ary_new();
  ori_parser p;
  ori_parser_init(&p, RSTRING_PTR(src), (int)RSTRING_LEN(src));
  ORI_YYSTYPE value;
  ORI_YYLTYPE loc;
  int token;
  while ((token = ori_yylex(&value, &loc, &p)) != END_OF_INPUT) {
    if (token != NL)
      rb_ary_push(spans, rb_range_new(INT2NUM(loc.start), INT2NUM(loc.end), 1));
  }
  ori_parser_free(&p);
  RB_GC_GUARD(src);
  return spans;
}

/* Ori::Native.tokens(source) -> [[name, start, end, leaf], ...]: every token the parser reads,
   newlines included. name is the token's display name without quotes ("fn", "identifier"), and
   leaf is the syntax tree node of a token that carries a value. */
static VALUE tokens(VALUE self, VALUE src) {
  src = rb_str_export_to_enc(StringValue(src), rb_utf8_encoding());
  VALUE out = rb_ary_new();
  ori_parser p;
  ori_parser_init(&p, RSTRING_PTR(src), (int)RSTRING_LEN(src));
  ORI_YYSTYPE value;
  ORI_YYLTYPE loc;
  int token;
  while ((token = ori_yylex(&value, &loc, &p)) != END_OF_INPUT) {
    const char *name = ori_token_name(token);
    size_t n = strlen(name);
    VALUE text = n >= 2 && name[0] == '"' ? rb_utf8_str_new(name + 1, (long)n - 2) : rb_utf8_str_new_cstr(name);
    int carries = token == LIDENT || token == UIDENT || token == AT_IDENT || token == INT || token == FLOAT ||
                  token == STRING || token == CHAR || token == REGEX || token == STR_HEAD || token == STR_MID ||
                  token == STR_TAIL || token == HASH_LABEL || token == QUOTE || token == QUOTE_HEAD ||
                  token == QUOTE_MID || token == QUOTE_TAIL;
    VALUE leaf = carries ? convert(value.node) : Qnil;
    rb_ary_push(out, rb_ary_new_from_args(4, text, INT2NUM(loc.start), INT2NUM(loc.end), leaf));
  }
  VALUE diags = rb_ary_new_capa(p.ndiags);
  for (int i = 0; i < p.ndiags; i++) {
    ori_diag *d = &p.diags[i];
    rb_ary_push(diags, rb_ary_new_from_args(3, rb_str_new_cstr(d->code), rb_utf8_str_new_cstr(d->msg),
                                            rb_range_new(INT2NUM(d->loc.start), INT2NUM(d->loc.end), 1)));
  }
  ori_parser_free(&p);
  RB_GC_GUARD(src);
  return rb_ary_new_from_args(2, out, diags);
}

void ori_init_peg_vm(VALUE native);
void ori_init_regex(VALUE native);
void ori_init_runtime(VALUE native);
void ori_init_vm(VALUE native);

RUBY_FUNC_EXPORTED void Init_ori_ext(void) {
  VALUE mOri = rb_define_module("Ori");
  VALUE mAST = rb_define_module_under(mOri, "AST");
  VALUE mNative = rb_define_module_under(mOri, "Native");
  ori_init_peg_vm(mNative);
  ori_init_regex(mNative);
  ori_init_runtime(mNative);
  ori_init_vm(mNative);
  cNode = rb_const_get(mAST, rb_intern("Node"));
  rb_gc_register_mark_object(cNode);
  id_new = rb_intern("new");
  for (int k = 0; k < ORI_KIND_COUNT; k++) {
    kind_syms[k] = ID2SYM(rb_intern(ori_kind_name((ori_kind)k)));
  }
  rb_define_module_function(mNative, "parse", native_parse, 1);
  rb_define_module_function(mNative, "token_spans", token_spans, 1);
  rb_define_module_function(mNative, "tokens", tokens, 1);
  rb_define_const(mNative, "LRAMA_GENERATED", Qtrue);
}
