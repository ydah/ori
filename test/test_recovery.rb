# frozen_string_literal: true

require_relative "test_helper"

class TestRecovery < Minitest::Test
  GRAMMAR = <<~ORI
    skip = re"[ \\t\\n]*"
    pub rule start = "{" stmt* "}"
    %<attr>s rule stmt = "let" name "=" expr ";" | expr ";"
    rule expr = name | "(" expr ")"
    @word token name = re"[a-z]+"
  ORI

  def parser(attr = "")
    r = Ori::Parser.parse("grammar G {\n#{format(GRAMMAR, attr: attr)}\n}")
    assert r.success?, r.diagnostics.map(&:render).join
    g = Ori::PEG::Grammar.new(r.ast[0], r.source, Ori::Interp.new)
    assert_empty g.diagnostics.select { _1.severity == :error }, g.diagnostics.map(&:render).join
    g.parser("start")
  end

  def errors(result) = result.name == "Err" ? result.fields.first.diagnostics : []

  def test_reports_each_error_and_goes_on
    diags = errors(parser.parse("{ let x = (y; let = z; }"))
    assert_equal ["expected `)`", "expected name"], diags.map(&:message)
    assert_equal [12, 18], diags.map { _1.loc.begin }
    assert_equal [[10...11, "`(` opened here"]], diags[0].labels
    assert_equal ["help: insert `)`"], diags[0].notes
  end

  def test_accepted_input_is_unchanged
    assert_equal "Ok", parser.parse("{ let x = (y); z; }").name
  end

  def test_missing_and_error_nodes
    tree = parser.parse_tree("{ let x = (y; let = z; }")
    assert_equal "{ let x = (y; let = z; }", tree.text
    assert_equal %w[MISSING MISSING], tree.root.errors.map(&:kind)
  end

  def test_skips_to_a_literal_that_can_follow
    diags = errors(parser.parse("{ let x = ) ) ; y; }"))
    assert_equal ["expected expr"], diags.map(&:message)
    tree = parser.parse_tree("{ let x = ) ) ; y; }")
    assert_equal [") ) "], tree.root.find("ERROR").map(&:text)
  end

  def test_manual_recovery_turns_off_the_rule
    diags = errors(parser("@manual_recovery").parse("{ let x = (y; let = z; }"))
    assert_equal "expected `)`", diags.first.message
    refute_includes diags.map(&:message), "expected name"
  end
end
