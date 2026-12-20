# frozen_string_literal: true

require_relative "test_helper"

class TestLiterals < Minitest::Test
  def parse(expr)
    Ori::Parser.parse("let x = #{expr}")
  end

  def test_integer_magnitude_is_not_silently_clamped
    assert_equal 2**63, parse("9223372036854775808").ast[0][2].value
    assert_equal (-2**63), parse("match 1 { -9223372036854775808 => 0 }").ast[0][2][1][0][0][0].value
    refute parse("18446744073709551616").success?
  end

  def test_number_syntax
    %w[0x 0b12 1e2e3].each { |value| refute parse(value).success?, value }
    assert_equal 1234.5, parse("1_234.5").ast[0][2].value
    assert_equal 42, parse("0b101010").ast[0][2].value
  end

  def test_unicode_scalar
    %w[\\u{} \\u{D800} \\u{110000}].each do |escape|
      refute parse("'#{escape}'").success?, escape
    end
    assert_equal "あ", parse("'\\u{3042}'").ast[0][2].value
    refute parse("''").success?
    refute parse("'''").success?
    refute parse("\"\xff\"").success?
  end

  def test_syntax_error_names_expected_token
    result = Ori::Parser.parse("fn main() {\n  print(1\n  let x = 2\n}")
    assert_equal "unexpected `let`, expected `)`", result.diagnostics.first.message
  end

  def test_rule_position_starts_at_first_token
    text = "grammar G {\n  pub rule x = 'x'\n  rule y = 'y'\n}"
    result = Ori::Parser.parse(text)
    assert_equal ["pub rule x = 'x'", "rule y = 'y'"], result.ast[0][1].children.map { result.source.slice(_1.loc) }
  end
end
