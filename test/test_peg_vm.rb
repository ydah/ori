# frozen_string_literal: true

require_relative "test_helper"

class TestPEGVM < Minitest::Test
  def parser(rules)
    result = Ori::Parser.parse("grammar G { pub rule start = #{rules} }")
    assert result.success?, result.diagnostics.map(&:render).join
    Ori::PEG::Grammar.new(result.ast[0], result.source, Ori::Interp.new).parser("start")
  end

  def test_bytecode_runs_multiple_times_with_independent_captures
    p = parser('x:"あ" "!" => x | y:"あ"+ z:"?"? => (y, z)')
    assert_kind_of String, p.ir.rules["start"].body.code
    assert_equal [%w[あ あ], Ori::Interp::Variant.new("Some", ["?"])], p.parse("ああ?").fields.first
    assert_equal "あ", p.parse("あ!").fields.first
    assert_equal [%w[あ], Ori::Interp::Variant.new("None", [])], p.parse("あ").fields.first
  end

  def test_backtracking_discards_recovery_diagnostics
    p = parser('x:"a" else recover(stop, "bad", "?") "!" => x | "字;" token stop = ";"')
    assert_equal "Ok", p.parse("字;").name
  end

  def test_repetition_checks_progress_at_runtime
    p = parser('re"(?=x)"*')
    assert_includes p.parse("x").fields.first.render, "repetition consumed no input"
  end

  def test_invalid_bytecode_is_rejected
    p = parser('"a"')
    session = Ori::PEG::Session.new(p.ir, Ori::Source.new("a"), Ori::Interp.new)
    frame = Ori::PEG::IR::Frame.new({}, false, {})
    body = p.ir.rules["start"].body
    { "" => [], "\xff".b => [nil], "|." => [1, nil], "|" => [0] }.each do |code, operands|
      broken = body.with(code: code.freeze, operands: operands.freeze)
      assert_raises(ArgumentError) { Ori::Native.peg_run(session, broken, 0, frame) }
    end
  end
end
