#include <ruby.h>

#include "regex.h"

static void regex_free(void *re) { ori_regex_free(re); }

static const rb_data_type_t regex_type = {
  "Ori::Native::Regex", {NULL, regex_free, NULL}, NULL, NULL, RUBY_TYPED_FREE_IMMEDIATELY,
};

/* Native.regex_new(source) compiles a grammar's regular expression or raises ArgumentError. */
static VALUE regex_new(VALUE self, VALUE source) {
  StringValue(source);
  char err[256];
  ori_regex *re = ori_regex_compile(RSTRING_PTR(source), RSTRING_LEN(source), err, sizeof(err));
  if (!re) rb_raise(rb_eArgError, "%s", err);
  return TypedData_Wrap_Struct(rb_cObject, &regex_type, re);
}

/* Native.regex_match(regex, text, pos) returns [end or nil, lo, hi]: lo and hi bound the bytes
   the match read, and hi is the text's size + 1 when its end decided the result. */
static VALUE regex_match(VALUE self, VALUE regex, VALUE text, VALUE pos) {
  ori_regex *re = rb_check_typeddata(regex, &regex_type);
  StringValue(text);
  long at = NUM2LONG(pos);
  if (at < 0 || at > RSTRING_LEN(text)) rb_raise(rb_eArgError, "position out of range");
  size_t lo, hi;
  long end = ori_regex_match(re, RSTRING_PTR(text), RSTRING_LEN(text), (size_t)at, &lo, &hi);
  return rb_ary_new_from_args(3, end < 0 ? Qnil : LONG2NUM(end), SIZET2NUM(lo), SIZET2NUM(hi));
}

void ori_init_regex(VALUE native) {
  rb_define_module_function(native, "regex_new", regex_new, 1);
  rb_define_module_function(native, "regex_match", regex_match, 3);
}
