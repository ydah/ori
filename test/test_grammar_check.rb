# frozen_string_literal: true

require_relative "test_helper"
require "ori/grammar_check"
require "ori/cli"

# `ori grammar check` reads grammars as PEGs and, through Lrama, as CFGs.
class TestGrammarCheck < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)

  def check(path, **opts)
    status, records, out = Ori::GrammarCheck.check(path, **opts)
    [status, records.map { _1[:code] }, out]
  end

  def test_calculators_have_no_conflicts
    %w[ok/calc_grammar.ori v1/precedence.ori grammar_check/lalr.ori].each do |file|
      status, codes, out = check("#{FIXTURES}/#{file}", strict: true)
      assert_equal 0, status, out
      assert_empty codes, out
      assert_includes out, "no conflicts when read as a CFG"
    end
  end

  def test_ambiguous_expression_reports_counterexamples
    status, codes, out = check("#{FIXTURES}/grammar_check/amb.ori")
    assert_equal 0, status
    assert_equal ["W0410"], codes
    assert_equal 4, out.scan("shift/reduce conflict on token").size
    assert_includes out, "Shift derivation"
    assert_equal 1, check("#{FIXTURES}/grammar_check/amb.ori", strict: true).first
  end

  def test_dangling_else_order_and_expect
    _, codes, out = check("#{FIXTURES}/grammar_check/dangling.ori")
    assert_includes codes, "W0402"
    assert_includes out, %(shift/reduce conflict on token "else":)
    status, codes, = check("#{FIXTURES}/grammar_check/dangling_expect.ori", strict: true)
    assert_equal 0, status
    assert_equal ["N0410"], codes
  end

  def test_inheritance_and_cut_approximation
    status, codes, out = check("#{FIXTURES}/v1/extends.ori", strict: true)
    assert_equal 0, status, out
    assert_empty codes
    assert_includes out, "approximation without cuts"
  end

  def test_recover_sync_rule_counts_as_used
    status, codes, = check("#{FIXTURES}/grammar_check/recover.ori", strict: true)
    assert_equal 0, status
    refute_includes codes, "W0404"
  end

  def test_peg_lints_skip_counterexamples
    status, codes, out = check("#{FIXTURES}/grammar_check/lints.ori")
    assert_equal 1, status
    %w[E0401 W0401 E0402 E0420 W0404].each { assert_includes codes, _1 }
    assert_includes out, "counterexamples were not computed"
  end

  def test_emit_y_and_ll1
    _, codes, out = check("#{FIXTURES}/grammar_check/dangling_expect.ori", emit_y: true, ll1: true)
    assert_includes out, "%define lr.type ielr"
    assert_includes codes, "N0412"
  end

  # Each deliberately broken grammar declares the diagnostic it must produce.
  Dir["#{FIXTURES}/grammar_check/broken/*.ori"].each do |path|
    define_method("test_detects_#{File.basename(path, '.ori')}") do
      expected = File.foreach(path).first[/expect: (\S+)/, 1]
      _, codes, out = check(path)
      assert_includes codes, expected, out
    end
  end

  def test_detection_corpus_size
    assert_operator Dir["#{FIXTURES}/grammar_check/broken/*.ori"].size, :>=, 30
  end

  def test_cli_json
    out, = capture_io { assert_equal 0, Ori::CLI.start(["grammar", "check", "--json", "#{FIXTURES}/grammar_check/dangling_expect.ori"]) }
    record = JSON.parse(out).first
    assert_equal "N0410", record["code"]
    assert_equal 7, record["line"]
  end
end
