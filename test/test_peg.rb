# frozen_string_literal: true

require_relative "test_helper"

class TestPEG < Minitest::Test
  def grammar(rules)
    r = Ori::Parser.parse("grammar G {\n#{rules}\n}")
    assert r.success?, r.diagnostics.map(&:render).join
    Ori::PEG::Grammar.new(r.ast[0], r.source, Ori::Interp.new)
  end

  def parser(rules)
    g = grammar(rules)
    assert_empty g.diagnostics.select { _1.severity == :error }, g.diagnostics.map(&:render).join
    g.parser("start")
  end

  def test_static_errors
    {
      'pub rule start = unknown' => "E0401",
      'pub rule start = empty+ rule empty = re"a*"' => "E0402",
      'pub rule start = x:"a" x:"b" => x' => "E0403",
      'pub rule start = pair["a"] rule pair[a,b] = a b' => "E0404",
      'pub rule start = "a" rule start = "b"' => "E0405",
      'pub rule start = "a" @nope rule other = "b"' => "E0408",
      'pub rule start = a rule a = "x"? start | "y"' => "E0420",
      'pub rule start = re"["' => "E0430"
    }.each do |rules, code|
      assert_includes grammar(rules).diagnostics.map(&:code), code, rules
    end
  end

  def test_regular_expressions_must_run_in_linear_time
    {
      '(a)\\1' => "backreferences are not supported", '(?<x>a)\\k<x>' => "\\k is not supported",
      'a(?=b)' => "lookaround is not supported; use &e or !e", '(?<=a)b' => "lookaround is not supported; use &e or !e",
      '(?>a+)' => "atomic groups are not supported", 'a*+' => "possessive quantifiers are not supported",
      '(?i)a' => "inline options and other (? groups are not supported"
    }.each do |regex, message|
      messages = grammar("pub rule start = re\"#{regex}\"").diagnostics.select { _1.code == "E0430" }.map(&:message)
      assert_equal ["unsupported regular expression: #{message}"], messages, regex
    end
    ['[a-z]+', '\\++', 'a*?b', '[(?=]x', '(?<name>a)', '(?:a|b){2,3}', '\\\\1', '[[:alpha:]]+'].each do |regex|
      assert_empty grammar("pub rule start = re\"#{regex}\"").diagnostics.select { _1.code == "E0430" }, regex
    end
  end

  def test_static_warnings
    g = grammar('pub rule start = "=" | "==" rule unused = any')
    assert_equal %w[W0401 W0404], g.diagnostics.map(&:code).sort
  end

  def test_check_rejects_non_consuming_repetition_in_skip
    result = Ori.check('grammar G { skip = ws* token ws = re" *" pub rule start = "x" }')
    assert_includes result.diagnostics.map(&:code), "E0402"
  end

  def test_check_rejects_repeating_a_rule_that_can_recover_without_consuming
    result = Ori.check(<<~'ORI')
      grammar G {
        pub rule start = missing*
        rule missing = "x" else recover(eof, "missing", "?")
      }
    ORI
    assert_includes result.diagnostics.map(&:code), "E0402"
  end

  def test_skip_and_tokens
    p = parser('skip = re" *" pub rule start = word+ token word = "a" "b"')
    assert_equal ["ab", "ab"], p.parse(" ab  ab ").fields.first
    assert_equal "Err", p.parse(" a b").name
  end

  def test_skip_can_repeat_a_consuming_token
    p = parser('skip = ws* token ws = " " pub rule start = "x"')
    assert_equal "x", p.parse("  x ").fields.first
  end

  def test_lookahead_repetition_and_range
    p = parser(%q{pub token start = &"x" !"xx" 'a'..'z'+ "!"? eof})
    assert_equal "xyz!", p.parse("xyz!").fields.first
    assert_equal "Err", p.parse("xx").name
  end

  def test_furthest_failure_in_source
    p = parser('pub token start = "あ" "b" | "あ" "c" | "d"')
    error = p.parse_source(Ori::Source.new("あx", path: "test.txt")).fields.first
    assert_equal 3, error.diagnostics.first.loc.begin
    assert_includes error.render, "test.txt:1:2"
    assert_includes error.render, '"b" or "c"'
  end

  def test_cut_and_error
    p = parser('pub token start = "(" ^ ")" | "("')
    assert_equal "Err", p.parse("(").name
    p = parser('pub token start = "(" ")" else error("閉じ括弧が必要です")')
    assert_includes p.parse("(").fields.first.render, "閉じ括弧が必要です"
  end

  def test_repetition_can_abort_with_an_error
    p = parser('pub token start = (!eof "a" else error("期待: a"))*')
    assert_equal "aa", p.parse("aa").fields.first
    assert_includes p.parse("ab").fields.first.render, "期待: a"
  end

  def test_memo_and_trace
    p = parser('pub token start = a "!" | a "?" @memo rule a = "x"')
    assert_equal "x?", p.parse("x?").fields.first
    assert_includes p.trace("x?"), "a @0"
    assert_equal "Err", p.parse("y?").name
  end

  def test_trace_events
    g = grammar('pub rule start = a "!" | a "?" @memo rule a = "x"')
    events = g.parser("start").trace_events("x?")
    assert_equal({ event: "enter", rule: "start", pos: 0, depth: 1 }, events.first)
    assert_includes events, { event: "fail", rule: "a", pos: 0, end: nil, depth: 2 }.compact.merge(event: "match", end: 1)
    assert_includes events, { event: "memo", rule: "a", pos: 0, end: 1, depth: 2 }
    assert_equal({ event: "match", rule: "start", pos: 0, end: 2, depth: 1 }, events.last)
    assert_includes g.parser("start").trace("x?"), "  memo a @0..1 \"x\""
  end

  def test_growing_seed_is_left_associative
    p = parser(<<~'ORI')
      skip = " "
      pub rule start: Int = a:start "-" b:num => a - b | num
      token num: Int = re"[0-9]+" => @text.to_int()
    ORI
    assert_equal 4, p.parse("10 - 4 - 2").fields.first
    assert_equal "Err", p.parse("10 -").name
  end

  def test_parameterized_rule_retains_the_callers_arguments
    p = parser(<<~'ORI')
      pub rule start = items[word, ","]
      rule items[item, sep] = x:item rest:(sep y:item => y)* => [x] + rest
      token word = re"[a-z]+"
    ORI
    assert_equal %w[apple pear], p.parse("apple,pear").fields.first
  end

  def test_span_is_a_byte_range_and_excludes_leading_skip
    p = parser('skip = " " pub rule start = any+ => (@text, @span)')
    assert_equal ["あ い", 1...8], p.parse(" あ い").fields.first
  end

  def test_recovery_supplies_label_and_preserves_sync_point
    p = parser('pub rule start = x:"a" else recover(";", "期待: a", "?") ";" => x')
    assert_equal "Err", p.parse("あ;").name
    value, errors = p.parse_partial("あ;")
    assert_equal "Some", value.name
    assert_equal "?", value.fields.first
    assert_equal ["期待: a"], errors.map(&:message)
  end

  def test_parameterized_empty_repetition
    g = grammar('pub rule start = several[()] rule several[x] = x*')
    assert_includes g.diagnostics.map(&:code), "E0402"
  end

  def test_indirect_left_recursion_through_a_parameter
    g = grammar('pub rule start = apply[start] rule apply[x] = x')
    assert_includes g.diagnostics.map(&:code), "E0420"
  end

  def test_seed_growth_with_forwarded_parameters
    p = parser(<<~'ORI')
      pub rule start = chain["a"]
      rule chain[item] = l:chain[item] r:item => l + r | item
    ORI
    assert_equal "aaa", p.parse("aaa").fields.first
  end

  def test_invalid_recovery_point
    g = grammar('pub rule start = "x" else recover(1, "期待: x", "x")')
    assert_includes g.diagnostics.map(&:code), "E0408"
  end

  def test_failed_lookahead_does_not_erase_memoized_expectations
    p = parser('pub token start = !word word @memo token word = "a" "b"')
    assert_includes p.parse("ac").fields.first.render, '"b"'
  end
end
