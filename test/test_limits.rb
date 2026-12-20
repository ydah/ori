# frozen_string_literal: true

require_relative "test_helper"

# The C machine and the Ruby reference machine run the same programs: they must agree on values,
# events, diagnostics and the number of steps, so resource limits stop both at the same place.
class TestLimits < Minitest::Test
  def load(path)
    r = Ori.check(File.read(path), path: path)
    assert r.success?, r.diagnostics.map(&:render).join
    Ori::Interp.new(source: r.source).load(r.ast).instance_variable_get(:@globals).values.find { _1.is_a?(Ori::PEG::Grammar) }
  end

  def fixture(name) = File.expand_path("fixtures/#{name}", __dir__)

  def outcome(parser, text)
    session = parser.session(Ori::Source.new(text), tree: true)
    match = session.parse(parser.name)
    [Ori::Interp.show(match&.first), session.events, session.diagnostics.map { [_1.code, _1.message, _1.loc] }, session.steps]
  end

  def corpus
    {
      "ok/json.ori" => ["document", [%({"a": [1, 2.5, true, null], "b": {"c": "d\\n"}}), "[1, 2", "{\"a\" 1}", "[[[]]]"]],
      "lang/toml.ori" => ["document", ["a = 1\n[t]\nb = [1,\n 2]\n", "a = \n", "x = { y = 'z' }\nq = 1979-05-27\n"]],
      "lang/indent.ori" => ["file", ["a:\n  b\n  c:\n    d\ne\n", "a:\n  b\n   c\n"]],
      "lang/mini.ori" => ["block", ["{ let x = (1 + 2) * 3; { x; } }", "{ let = ; x }", "{ letter - 1; }"]],
      "grammar_check/recover.ori" => ["list", ["[1, 2]", "[1, 2 x ]"]]
    }
  end

  def test_c_and_reference_machines_agree
    corpus.each do |path, (rule, inputs)|
      parser = load(fixture(path)).parser(rule)
      inputs.each do |text|
        assert_equal outcome(parser, text), outcome(parser.configure(reference: true), text), "#{path}: #{text.inspect}"
      end
    end
  end

  def test_step_limit_stops_both_machines_at_the_same_place
    parser = load(fixture("ok/json.ori")).parser("document").configure(limits: { steps: 200 })
    text = "[" + Array.new(50, "1").join(", ") + "]"
    c = outcome(parser, text)
    assert_equal "E0901", c[2].last[0]
    assert_equal c, outcome(parser.configure(reference: true), text)
    tree = parser.parse_tree(text)
    assert_equal text, tree.text
    assert_equal "ERROR", tree.root.children.last.kind
  end

  def test_each_limit_has_its_code
    json = load(fixture("ok/json.ori")).parser("document")
    deep = "[" * 40 + "]" * 40
    assert_equal "E0903", json.configure(limits: { depth: 20 }).parse_tree(deep).diagnostics.last.code
    assert_equal "E0904", json.configure(limits: { events: 10 }).parse_tree(deep).diagnostics.last.code
    mini = load(fixture("lang/mini.ori")).parser("block")
    assert_equal "E0902", mini.configure(limits: { memo: 3 }).parse_tree("{ 1 + 2 + 3; }").diagnostics.last.code
    assert_equal "E0905", json.configure(limits: { time: 0 }).parse_tree(deep).diagnostics.last.code
  end

  def test_default_limits_leave_room_for_ordinary_input
    json = load(fixture("ok/json.ori")).parser("document")
    text = "[" + Array.new(2000) { %({"k": [#{_1}, "v", null]}) }.join(",") + "]"
    assert_empty json.parse_tree(text).diagnostics
    deep = "[" * 200 + "]" * 200
    assert_empty json.parse_tree(deep).diagnostics
  end
end
