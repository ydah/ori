#include <ruby.h>
#include <stdint.h>

#define OPCODES(X) \
  X(push) X(integer) X(get) X(list_lit) X(tuple) X(map_lit) X(interp) X(index) X(member) X(not) X(negate) \
  X(binary) X(and) X(or) X(call) X(pipe) X(enter) X(leave) X(drop) \
  X(let) X(var) X(assign) X(unless) X(jump) X(match) X(closure) X(iteration) \
  X(again) X(for) X(return) X(try) X(break) X(continue) X(while_guard)

#define ENUM(name) OP_##name,
enum opcode { OPCODES(ENUM) };
#undef ENUM

static VALUE sym_add, sym_subtract, sym_multiply, sym_divide, sym_remainder;
static VALUE sym_equal, sym_not_equal, sym_less, sym_less_equal, sym_greater, sym_greater_equal;

static VALUE integer_binary(VALUE op, long left, long right) {
  // Fixnums fit in half the range of long, so sums and differences fit in long.
  if (op == sym_add) return LONG2NUM(left + right);
  if (op == sym_subtract) return LONG2NUM(left - right);
#if defined(__clang__) || (defined(__GNUC__) && __GNUC__ >= 5)
  if (op == sym_multiply) {
    int64_t product;
    if (!__builtin_mul_overflow(left, right, &product)) return LL2NUM(product);
  }
#endif
  if (op == sym_divide && right != 0) return LONG2NUM(left / right);
  if (op == sym_remainder && right != 0) return LONG2NUM(left % right);
  if (op == sym_equal) return left == right ? Qtrue : Qfalse;
  if (op == sym_not_equal) return left != right ? Qtrue : Qfalse;
  if (op == sym_less) return left < right ? Qtrue : Qfalse;
  if (op == sym_less_equal) return left <= right ? Qtrue : Qfalse;
  if (op == sym_greater) return left > right ? Qtrue : Qfalse;
  if (op == sym_greater_equal) return left >= right ? Qtrue : Qfalse;
  return Qundef;
}

static VALUE pop(VALUE stack) {
  if (!RARRAY_LEN(stack)) rb_raise(rb_eArgError, "empty Ori VM stack");
  return rb_ary_pop(stack);
}

static VALUE take(VALUE stack, VALUE count) {
  long n = NUM2LONG(count);
  if (n < 0 || n > RARRAY_LEN(stack)) rb_raise(rb_eArgError, "invalid Ori VM argument count");
  long start = RARRAY_LEN(stack) - n;
  VALUE values = rb_ary_subseq(stack, start, n);
  rb_ary_resize(stack, start);
  return values;
}

static VALUE execute(VALUE self, VALUE runtime, VALUE code, VALUE env, VALUE site) {
  Check_Type(code, T_ARRAY);
  Check_Type(site, T_ARRAY);
  VALUE ops = rb_ary_entry(code, 0), args = rb_ary_entry(code, 1), sites = rb_ary_entry(code, 2);
  Check_Type(ops, T_STRING);
  Check_Type(args, T_ARRAY);
  Check_Type(sites, T_ARRAY);
  long size = RSTRING_LEN(ops);
  if (!OBJ_FROZEN(ops) || RARRAY_LEN(args) != size || RARRAY_LEN(sites) != size)
    rb_raise(rb_eArgError, "invalid Ori bytecode");

  VALUE stack = rb_ary_new(), scopes = rb_ary_new();
  long pc = 0;
  while (pc < size) {
    int op = (unsigned char)RSTRING_PTR(ops)[pc];
    VALUE arg = rb_ary_entry(args, pc), node = rb_ary_entry(sites, pc);
    rb_ary_store(site, 0, node);
    pc++;
    VALUE result, right, left;
    switch (op) {
    case OP_push: result = arg; break;
    case OP_integer: result = FIXNUM_P(arg) ? arg : rb_funcall(runtime, rb_intern("checked"), 1, arg); break;
    case OP_get: result = rb_funcall(env, rb_intern("get"), 1, arg); break;
    case OP_list_lit: result = take(stack, arg); break;
    case OP_tuple: result = rb_funcall(runtime, rb_intern("tuple"), 1, take(stack, arg)); break;
    case OP_interp: result = rb_funcall(runtime, rb_intern("interpolate"), 1, take(stack, arg)); break;
    case OP_map_lit: {
      VALUE entries = take(stack, arg);
      if (RARRAY_LEN(entries) % 2) rb_raise(rb_eArgError, "missing Ori map value");
      result = rb_hash_new();
      for (long i = 0; i < RARRAY_LEN(entries); i += 2)
        rb_hash_aset(result, rb_ary_entry(entries, i), rb_ary_entry(entries, i + 1));
      break;
    }
    case OP_member: result = rb_funcall(runtime, rb_intern("member"), 2, pop(stack), arg); break;
    case OP_index:
      right = pop(stack);
      result = rb_funcall(runtime, rb_intern("index"), 2, pop(stack), right);
      break;
    case OP_not: result = RTEST(pop(stack)) ? Qfalse : Qtrue; break;
    case OP_negate:
      left = pop(stack);
      result = FIXNUM_P(left) ? LONG2NUM(-FIX2LONG(left)) :
        rb_funcall(runtime, rb_intern("checked"), 1, rb_funcall(left, rb_intern("-@"), 0));
      break;
    case OP_binary:
      right = pop(stack);
      left = pop(stack);
      if (FIXNUM_P(left) && FIXNUM_P(right)) {
        result = integer_binary(arg, FIX2LONG(left), FIX2LONG(right));
        if (result != Qundef) break;
      }
      result = rb_funcall(runtime, rb_intern("binary"), 4, arg, left, right, node);
      break;
    case OP_call:
    case OP_pipe: {
      int named = RB_TYPE_P(arg, T_ARRAY);
      VALUE values = take(stack, named ? LONG2NUM(RARRAY_LEN(arg)) : arg);
      VALUE fn = pop(stack);
      if (op == OP_pipe) rb_ary_unshift(values, pop(stack));
      if (named) values = rb_funcall(runtime, rb_intern("order_arguments"), 3, fn, values, arg);
      result = rb_funcall(runtime, rb_intern("call"), 3, fn, values, node);
      break;
    }
    case OP_enter: rb_ary_push(scopes, env); continue;
    case OP_leave: env = pop(scopes); continue;
    case OP_drop: pop(stack); continue;
    case OP_let:
      env = rb_funcall(env, rb_intern("child"), 1, rb_funcall(runtime, rb_intern("bind"), 2, arg, pop(stack)));
      result = Qnil;
      break;
    case OP_var:
      env = rb_funcall(env, rb_intern("variable"), 2, arg, pop(stack));
      result = Qnil;
      break;
    case OP_assign:
      rb_funcall(env, rb_intern("assign"), 2, arg, pop(stack));
      result = Qnil;
      break;
    case OP_and:
    case OP_or:
      left = pop(stack);
      if (RTEST(left) != (op == OP_or)) continue;
      rb_ary_push(stack, left);
      goto jump;
    case OP_unless:
    case OP_again:
      if (RTEST(pop(stack)) != (op == OP_again)) continue;
      goto jump;
    case OP_jump:
    jump:
      pc = NUM2LONG(arg);
      if (pc < 0 || pc > size) rb_raise(rb_eArgError, "invalid Ori VM jump");
      if (pc < size) rb_thread_check_ints();
      continue;
    case OP_match: result = rb_funcall(runtime, rb_intern("match_arms"), 3, arg, env, pop(stack)); break;
    case OP_closure: result = rb_funcall(runtime, rb_intern("closure"), 2, arg, env); break;
    case OP_iteration: result = rb_funcall(runtime, rb_intern("iteration"), 2, arg, env); break;
    case OP_for: result = rb_funcall(runtime, rb_intern("for_loop"), 3, arg, env, pop(stack)); break;
    case OP_return: result = rb_funcall(runtime, rb_intern("return_from"), 2, pop(stack), node); break;
    case OP_try: result = rb_funcall(runtime, rb_intern("propagate"), 2, pop(stack), node); break;
    case OP_break: rb_throw("break", Qfalse);
    case OP_continue: rb_throw("continue", Qtrue);
    case OP_while_guard:
      if (!RTEST(pop(stack))) rb_throw("break", Qfalse);
      continue;
    default: rb_raise(rb_eArgError, "invalid Ori opcode");
    }
    rb_ary_push(stack, result);
  }
  return pop(stack);
}

void ori_init_vm(VALUE native) {
  sym_add = ID2SYM(rb_intern("+"));
  sym_subtract = ID2SYM(rb_intern("-"));
  sym_multiply = ID2SYM(rb_intern("*"));
  sym_divide = ID2SYM(rb_intern("/"));
  sym_remainder = ID2SYM(rb_intern("%"));
  sym_equal = ID2SYM(rb_intern("=="));
  sym_not_equal = ID2SYM(rb_intern("!="));
  sym_less = ID2SYM(rb_intern("<"));
  sym_less_equal = ID2SYM(rb_intern("<="));
  sym_greater = ID2SYM(rb_intern(">"));
  sym_greater_equal = ID2SYM(rb_intern(">="));
  VALUE codes = rb_hash_new();
#define REGISTER(name) rb_hash_aset(codes, ID2SYM(rb_intern(#name)), INT2FIX(OP_##name));
  OPCODES(REGISTER)
#undef REGISTER
  rb_define_const(native, "OPCODES", rb_obj_freeze(codes));
  rb_define_module_function(native, "execute", execute, 4);
}
