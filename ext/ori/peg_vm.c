#include <ruby.h>
#include <stdbool.h>
#include <string.h>

/* Events for the lossless syntax tree, or nil when the session only computes values */
static void truncate_events(VALUE events, long len) {
  if (!NIL_P(events) && RARRAY_LEN(events) > len) rb_ary_resize(events, len);
}

static VALUE peg_run(VALUE native, VALUE run, VALUE program, VALUE start, VALUE outer);

/* Widens the input the innermost memoized rule has read, for incremental parsing. A literal reads
   one byte past its end, as a conservative bound shared with the Ruby machine. */
static void examine(VALUE run, long hi) {
  static ID id_hi;
  if (!id_hi) id_hi = rb_intern("@hi");
  VALUE current = rb_ivar_get(run, id_hi);
  if (FIXNUM_P(current) && FIX2LONG(current) < hi) rb_ivar_set(run, id_hi, LONG2NUM(hi));
}

/* Each byte indexes its operand at the same offset. A program returns [value, end] or nil.
   steps counts the instructions it dispatched. */
static VALUE peg_exec(VALUE native, VALUE run, VALUE program, VALUE start, VALUE outer, long *steps) {
  if (ruby_stack_check()) rb_raise(rb_eSysStackError, "PEG nesting too deep");
  VALUE code = rb_funcall(program, rb_intern("code"), 0);
  VALUE operands = rb_funcall(program, rb_intern("operands"), 0);
  VALUE text = rb_funcall(run, rb_intern("text"), 0);
  VALUE diagnostics = rb_funcall(run, rb_intern("diagnostics"), 0);
  Check_Type(code, T_STRING);
  Check_Type(operands, T_ARRAY);
  Check_Type(text, T_STRING);
  Check_Type(diagnostics, T_ARRAY);
  long length = RSTRING_LEN(code);
  if (!OBJ_FROZEN(code) || !OBJ_FROZEN(operands) || length != RARRAY_LEN(operands))
    rb_raise(rb_eArgError, "invalid PEG program");

  VALUE events = rb_ivar_get(run, rb_intern("@events"));
  if (!NIL_P(events)) Check_Type(events, T_ARRAY);
  long entry = NIL_P(events) ? 0 : RARRAY_LEN(events), emark = entry;

  VALUE frame = outer, pos = start, value = Qnil;
  bool skip = RTEST(rb_funcall(outer, rb_intern("skip"), 0));
  long next = -1, mark = 0;
  for (long pc = 0; pc < length; pc++) {
    char op = RSTRING_PTR(code)[pc];
    (*steps)++;
    VALUE arg = rb_ary_entry(operands, pc);
    VALUE match = Qnil;
    switch (op) {
    case '|':
      if (!FIXNUM_P(arg) || FIX2LONG(arg) <= pc || FIX2LONG(arg) > length)
        rb_raise(rb_eArgError, "invalid PEG branch");
      next = FIX2LONG(arg);
      if (next < length && RSTRING_PTR(code)[next] != '|')
        rb_raise(rb_eArgError, "invalid PEG branch target");
      frame = rb_funcall(outer, rb_intern("branch"), 0);
      mark = RARRAY_LEN(diagnostics);
      emark = NIL_P(events) ? 0 : RARRAY_LEN(events);
      pos = start;
      value = Qnil;
      continue;
    case 's':
      if (skip) pos = rb_funcall(run, rb_intern("skip_trivia"), 1, pos);
      continue;
    case 'S':
      if (!skip) continue;
      match = rb_funcall(run, rb_intern("skip"), 1, pos);
      if (NIL_P(match)) break;
      pos = match;
      continue;
    case 'L': {
      Check_Type(arg, T_STRING);
      long offset = NUM2LONG(pos), n = RSTRING_LEN(arg);
      examine(run, offset + n + 1);
      if (offset >= 0 && offset <= RSTRING_LEN(text) - n &&
          memcmp(RSTRING_PTR(text) + offset, RSTRING_PTR(arg), n) == 0) {
        if (!NIL_P(events))
          rb_ary_push(events, rb_ary_new_from_args(3, ID2SYM(rb_intern("token")), arg, LONG2NUM(n)));
        value = arg;
        pos = LONG2NUM(offset + n);
        continue;
      }
      rb_funcall(run, rb_intern("expected"), 2, pos, rb_inspect(arg));
      break;
    }
    case 'R':
      match = rb_funcall(run, rb_intern("scan"), 2, arg, pos);
      break;
    case 'K':
      match = rb_funcall(run, rb_intern("keyword"), 2, arg, pos);
      break;
    case '-':
      match = rb_funcall(run, rb_intern("character"), 2, arg, pos);
      break;
    case 'C':
      match = rb_funcall(run, rb_intern("reference"), 3, arg, pos, frame);
      break;
    case '(':
      match = peg_run(native, run, arg, pos, frame);
      break;
    case '=': {
      VALUE labels = rb_funcall(frame, rb_intern("labels"), 0);
      Check_Type(labels, T_HASH);
      rb_hash_aset(labels, arg, value);
      continue;
    }
    case '&': case '!':
      match = rb_funcall(run, rb_intern("lookahead"), 4, arg, pos, frame, op == '&' ? Qtrue : Qfalse);
      break;
    case '?':
      match = peg_run(native, run, arg, pos, frame);
      match = rb_funcall(run, rb_intern("optional"), 2, match, pos);
      break;
    case '*': case '+': {
      VALUE values = rb_ary_new();
      for (;;) {
        long before = NIL_P(events) ? 0 : RARRAY_LEN(events);
        VALUE at = skip ? rb_funcall(run, rb_intern("skip"), 1, pos) : pos;
        if (NIL_P(at)) { match = Qnil; truncate_events(events, before); break; }
        match = peg_run(native, run, arg, at, frame);
        if (NIL_P(match)) { truncate_events(events, before); break; }
        Check_Type(match, T_ARRAY);
        pos = rb_ary_entry(match, 1);
        if (NUM2LONG(pos) <= NUM2LONG(at))
          rb_funcall(run, rb_intern("error"), 2, at, rb_utf8_str_new_cstr("repetition consumed no input"));
        rb_ary_push(values, rb_ary_entry(match, 0));
      }
      if (op == '+' && RARRAY_LEN(values) == 0) break;
      value = values;
      continue;
    }
    case '^':
      rb_funcall(frame, rb_intern("cut="), 1, Qtrue);
      value = Qnil;
      continue;
    case 'U':
      value = Qnil;
      continue;
    case 'V':
      rb_funcall(run, rb_intern("cover"), 1, arg);
      continue;
    case 'E':
      match = rb_funcall(run, rb_intern("recover"), 3, arg, pos, frame);
      break;
    case 'W':
      match = rb_funcall(run, rb_intern("repeat"), 3, arg, pos, frame);
      break;
    case 'H':
      match = rb_funcall(run, rb_intern("auto_recover"), 4, arg, pos, frame, start);
      break;
    case 'A':
      value = rb_funcall(run, rb_intern("action"), 4, arg, frame, start, pos);
      continue;
    case 'T':
      value = rb_funcall(text, rb_intern("byteslice"), 1, rb_range_new(start, pos, 1));
      continue;
    case '.':
      return rb_ary_new_from_args(2, value, pos);
    default:
      rb_raise(rb_eArgError, "invalid PEG opcode at %ld", pc);
    }
    if (!NIL_P(match)) {
      Check_Type(match, T_ARRAY);
      value = rb_ary_entry(match, 0);
      pos = rb_ary_entry(match, 1);
      continue;
    }
    if (next < 0) { truncate_events(events, entry); return Qnil; }
    if (RTEST(rb_funcall(frame, rb_intern("cut"), 0))) rb_throw("abort", Qnil);
    if (RARRAY_LEN(diagnostics) > mark) rb_ary_resize(diagnostics, mark);
    truncate_events(events, emark);
    if (next == length) return Qnil;
    pc = next - 1;
  }
  rb_raise(rb_eArgError, "unterminated PEG program");
}

/* The session charges the instructions to its step limit when each program returns. */
static VALUE peg_run(VALUE native, VALUE run, VALUE program, VALUE start, VALUE outer) {
  long steps = 0;
  VALUE result = peg_exec(native, run, program, start, outer, &steps);
  rb_funcall(run, rb_intern("charge"), 2, LONG2NUM(steps), NIL_P(result) ? start : rb_ary_entry(result, 1));
  return result;
}

void ori_init_peg_vm(VALUE native) {
  rb_define_module_function(native, "peg_run", peg_run, 4);
}
