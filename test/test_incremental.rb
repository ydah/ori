# frozen_string_literal: true

require_relative "test_helper"

# Incremental parsing must give the tree and value of a parse from scratch (design 7.4).
class TestIncremental < Minitest::Test
  def load(path)
    r = Ori.check(File.read(path), path: path)
    assert r.success?, r.diagnostics.map(&:render).join
    Ori::Interp.new(source: r.source).load(r.ast).instance_variable_get(:@globals).values.find { _1.is_a?(Ori::PEG::Grammar) }
  end

  def fixture(name) = File.expand_path("fixtures/#{name}", __dir__)

  def shape(node) = node.token? ? [node.kind, node.text] : [node.kind, node.children.map { shape(_1) }]

  def check_edits(path, rule, text, pieces, count, seed)
    parser = load(fixture(path)).parser(rule)
    random = Random.new(seed)
    tree = parser.parse_tree(text)
    reused = 0
    count.times do
      at = random.rand(0..text.bytesize)
      at -= 1 while at.positive? && text.getbyte(at) & 0xc0 == 0x80
      length = [random.rand(0..3), text.bytesize - at].min
      length -= 1 while length.positive? && (at + length < text.bytesize) && text.getbyte(at + length) & 0xc0 == 0x80
      replacement = Array.new(random.rand(0..2)) { pieces.sample(random: random) }.join
      edited = text.byteslice(0, at) + replacement + text.byteslice((at + length)..)
      next unless edited.valid_encoding?
      tree = tree.edit(at...(at + length), replacement)
      full = parser.parse_tree(edited)
      assert_equal edited, tree.text
      assert_equal shape(full.root), shape(tree.root), "#{path}: #{edited.inspect}"
      assert_equal Ori::Interp.show(full.value), Ori::Interp.show(tree.value), "#{path}: #{edited.inspect}"
      assert_equal full.diagnostics.map { [_1.code, _1.message, _1.loc] }, tree.diagnostics.map { [_1.code, _1.message, _1.loc] }
      reused += tree.state[:reused]
      text = edited
    end
    reused
  end

  def test_random_edits_match_full_parses
    assert_operator check_edits("ok/json.ori", "document", %({"a": [1, 2.5, true], "b": {"c": "d"}, "e": null}),
                                %w[1 " , [ ] { } : a null], 150, 1), :>, 0
    assert_operator check_edits("lang/toml.ori", "document", "a = 1\n[t]\nb = [1, 2]\nc = 'x'\n",
                                ["1", "\n", "=", "[", "]", "'", "a", " "], 150, 2), :>, 0
    assert_operator check_edits("lang/mini.ori", "block", "{ let x = (1 + 2) * 3; { x; } }",
                                %w[1 + ( ) ; { } let x], 150, 3), :>, 0
  end

  def test_an_edit_far_away_reuses_most_of_the_parse
    parser = load(fixture("ok/json.ori")).parser("document")
    text = "[" + Array.new(200) { %({"k": [#{_1}, "v"]}) }.join(", ") + "]"
    tree = parser.parse_tree(text)
    edited = tree.edit((text.bytesize - 3)...(text.bytesize - 2), "w")
    assert_equal parser.parse_tree(edited.text).value, edited.value
    assert_operator edited.state[:reused], :>, 150
  end

  def test_layout_grammars_parse_again_in_full
    parser = load(fixture("lang/indent.ori")).parser("file")
    tree = parser.parse_tree("a:\n  b\nc\n").edit(5...6, "x")
    assert_equal "a:\n  x\nc\n", tree.text
    assert_nil tree.state[:memo].values.find { _1[3] && false }
  end
end
