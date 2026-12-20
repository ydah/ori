# frozen_string_literal: true

require_relative "test_helper"

class TestVM < Minitest::Test
  def test_reuse_bytecode_with_different_environments
    expr = Ori::Parser.parse("let y = if x > 0 { 2 * x } else { 1 }").ast[0][2]
    code = Ori::Interp::Compiler.new.compile(expr)
    vm = Ori::Interp.new
    [3, -1, 4].zip([6, 1, 8]).each do |x, expected|
      assert_equal expected, Ori::Native.execute(vm, code, Ori::Interp::Env.new(nil, { "x" => x }), [])
    end
  end

  def test_nested_calls_loops_and_short_circuit
    program = Ori.check(<<~ORI)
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
    assert program.success?, program.diagnostics.map(&:render).join
    out = StringIO.new
    Ori::Interp.new(out: out).run(program.ast)
    assert_equal "false true 24\n", out.string
  end

  def test_early_return_from_match_inside_loop
    program = Ori.check(<<~ORI)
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
    assert program.success?, program.diagnostics.map(&:render).join
    out = StringIO.new
    Ori::Interp.new(out: out).run(program.ast)
    assert_equal "Some(2)\n", out.string
  end

  def test_vm_rejects_invalid_instructions
    [[:drop, nil], [:jump, -1], [:call, 10]].each do |op, arg|
      code = [Ori::Native::OPCODES.fetch(op).chr.freeze, [arg], [nil]]
      assert_raises(ArgumentError) { Ori::Native.execute(Ori::Interp.new, code, nil, []) }
    end
  end
end
