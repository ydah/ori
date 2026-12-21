# frozen_string_literal: true

require_relative "test_helper"
require "ori/grammar_check"
require "ori/cli"

# Reference languages: their tests pass and their grammars check without unexplained warnings.
class TestLang < Minitest::Test
  LANGS = Dir[File.expand_path("fixtures/lang/*.ori", __dir__)] +
          %w[ok/json.ori v1/extends.ori v1/precedence.ori].map { File.expand_path("fixtures/#{_1}", __dir__) }

  LANGS.each do |path|
    name = File.basename(path, ".ori")
    define_method("test_grammar_check_#{name}") do
      status, records, out = Ori::GrammarCheck.check(path, strict: true)
      assert_equal 0, status, out
      assert_empty records.reject { _1[:severity] == :note }, out
    end
  end

  (Dir[File.expand_path("fixtures/lang/*.ori", __dir__)] + %w[roundtrip gll].map { File.expand_path("fixtures/v1/#{_1}.ori", __dir__) }).each do |path|
    define_method("test_ori_test_#{File.basename(path, '.ori')}") do
      out, err = capture_io { assert_equal 0, Ori::CLI.start(["test", path]) }
      assert_match(/^0 of /, out, err)
    end
  end

  def test_grammar_coverage_lists_unmatched_alternatives
    out, = capture_io { Ori::CLI.start(["test", "--grammar-coverage", File.expand_path("fixtures/lang/mini.ori", __dir__)]) }
    assert_match(/grammar coverage: \d+ of \d+ alternatives matched/, out)
    assert_includes out, "rule `ident_char` alternative 2 never matched"
  end
end
