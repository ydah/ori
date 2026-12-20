# frozen_string_literal: true

require_relative "test_helper"

# The linear-time engine must agree with Ruby's backtracking engine on the patterns both accept.
class TestRegex < Minitest::Test
  ATOMS = %w[a b c . [ab] [^a] \d \w \s (a|b) (ab|a) (a|ab) x\b ^ $].freeze
  QUANTIFIERS = ["", "", "*", "+", "?", "*?", "+?", "??", "{2}", "{1,2}", "{,2}", "{2,}"].freeze

  def pattern(random, depth = 0)
    Array.new(random.rand(1..3)) do
      atom = depth < 2 && random.rand(4).zero? ? "(?:#{pattern(random, depth + 1)})" : ATOMS.sample(random: random)
      # Ruby treats repeated anchors specially, so anchors are not repeated here.
      %w[^ $ x\b].include?(atom) ? atom : atom + QUANTIFIERS.sample(random: random)
    end.join.then { random.rand(5).zero? ? "#{_1}|#{pattern(random, depth + 1)}" : _1 }
  end

  def test_agrees_with_ruby_on_random_patterns
    random = Random.new(42)
    500.times do
      source = pattern(random)
      native = Ori::Native.regex_new(source)
      ruby = Regexp.new(source)
      5.times do
        text = Array.new(random.rand(0..8)) { "abcx 1\n".chars.sample(random: random) }.join
        pos = random.rand(0..text.size)
        m = ruby.match(text, pos)
        want = m && m.begin(0) == pos ? m.end(0) : nil
        assert_equal want, Ori::Native.regex_match(native, text, pos)[0], "#{source.inspect} on #{text.inspect} at #{pos}"
      end
    end
  end

  def test_reports_the_input_it_read
    re = Ori::Native.regex_new('"[^"]*"')
    assert_equal [5, 0, 5], Ori::Native.regex_match(re, '"abc" x', 0)
    assert_equal [nil, 0, 5], Ori::Native.regex_match(re, '"abc', 0)
    word = Ori::Native.regex_new('\bx')
    assert_equal [3, 1, 3], Ori::Native.regex_match(word, "a x", 2)
  end

  def test_runs_in_linear_time
    re = Ori::Native.regex_new("(a*)*b")
    text = "a" * 20_000
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_nil Ori::Native.regex_match(re, text, 0)[0]
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 2
  end
end
