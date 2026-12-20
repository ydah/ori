# frozen_string_literal: true

require_relative "test_helper"

class TestVM < Minitest::Test
  def assert_output_from_ori(expected, text)
    program = Ori.check(text)
    assert program.success?, program.diagnostics.map(&:render).join
    out = StringIO.new
    Ori::Interp.new(out: out).run(program.ast)
    assert_equal expected, out.string
  end

  def test_reuse_bytecode_with_different_environments
    expr = Ori::Parser.parse("let y = if x > 0 { 2 * x } else { 1 }").ast[0][2]
    code = Ori::Interp::Compiler.new.compile(expr)
    vm = Ori::Interp.new
    [3, -1, 4].zip([6, 1, 8]).each do |x, expected|
      assert_equal expected, Ori::Native.execute(vm, code, Ori::Interp::Env.new(nil, { "x" => x }), [])
    end
  end

  def test_integer_arithmetic_across_representation_boundaries
    assert_output_from_ori(<<~OUT, <<~ORI)
      4611686018427387904 -4611686018427387905 4611686018427387904 4611686018427387904
      -9223372036854775808 4611686018427387903 -3 -1
      true true true true true true
    OUT
      fn main() {
        let high = 4611686018427387903
        let low = -4611686018427387904
        print(high + 1, low - 1, -low, low / -1)
        print(low * 2, 4611686018427387904 - 1, 7 / -2, -7 % 2)
        print(high == high, low != high, low < high, high > low, low <= low, high >= high)
      }
    ORI
  end

  def test_integer_arithmetic_error_locations
    {
      "-4611686018427387904 * -2" => "integer overflow",
      "1 % 0" => "division by zero"
    }.each do |expr, message|
      node = Ori::Parser.parse("let value = #{expr}").ast[0][2]
      error = assert_raises(Ori::Interp::RuntimeError) { Ori::Interp.new.evaluate(node) }
      assert_equal message, error.message
      assert_equal node.loc, error.loc
    end
  end

  def test_nested_calls_loops_and_short_circuit
    assert_output_from_ori("false true 24\n", <<~ORI)
      fn count(n: Int) -> Int {
        var total = 0
        for x in 0..n {
          var y = 0
          while y < n {
            y += 1
            if y == 2 { continue }
            if y > 3 { break }
            total += x
          }
        }
        total
      }
      fn main() {
        let twice = fn(x) => count(x) + count(x)
        print(false && 1 / 0 == 0, true || 1 / 0 == 0, twice(4))
      }
    ORI
  end

  def test_early_return_from_match_inside_loop
    assert_output_from_ori("Some(2)\n", <<~ORI)
      fn pick(xs: List[Option[Int]]) -> Option[Int] {
        for item in xs {
          match item {
            Some(n) if n > 1 => { return Some(n) }
            _ => { continue }
          }
        }
        None
      }
      fn main() { print(pick([None, Some(1), Some(2), Some(3)])) }
    ORI
  end

  def test_closures_capture_each_iteration_binding
    assert_output_from_ori("1 2\n", <<~ORI)
      fn main() {
        var first = fn() => 0
        var second = fn() => 0
        for item in [1, 2] {
          if item == 1 { first = fn() => item } else { second = fn() => item }
        }
        print(first(), second())
      }
    ORI
  end

  def test_break_in_while_condition_exits_the_inner_loop
    assert_output_from_ori("2\n", <<~ORI)
      fn main() {
        var n = 0
        while n < 2 {
          while { break } { print(0) }
          n += 1
        }
        print(n)
      }
    ORI
  end

  def test_continue_in_while_condition_rechecks_the_condition
    assert_output_from_ori("1\n3\n4\n", <<~ORI)
      fn main() {
        var n = 0
        while {
          n += 1
          if n == 2 { continue }
          n < 4
        } { print(n) }
        print(n)
      }
    ORI
  end

  def test_vm_rejects_invalid_instructions
    [[:drop, nil], [:jump, -1], [:call, 10]].each do |op, arg|
      code = [Ori::Native::OPCODES.fetch(op).chr.freeze, [arg], [nil]]
      assert_raises(ArgumentError) { Ori::Native.execute(Ori::Interp.new, code, nil, []) }
    end
  end
end
