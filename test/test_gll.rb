# frozen_string_literal: true

require_relative "test_helper"

class TestGLL < Minitest::Test
  def grammar(source, name)
    result = Ori.check(source, path: "gll.ori")
    assert result.success?, result.diagnostics.map(&:render).join
    interp = Ori::Interp.new(source: result.source).load(result.ast)
    node = result.ast.children.find { _1.decl.type == :grammar_decl && _1.decl[0].value.end_with?(name) }
    Ori::PEG::Grammar.new(node.decl, result.source, interp, attributes: node.attributes)
  end

  def shape(node) = node.token? ? [node.kind, node.span] : [node.kind, node.span, node.children.map { shape(_1) }]

  def test_the_indentation_language_parses_alike_with_peg_and_gll
    source = File.read(File.expand_path("fixtures/lang/indent.ori", __dir__))
    peg = grammar(source, "Indented").parser("file")
    gll = grammar(source.sub("pub grammar Indented {", "@backend(gll)\npub grammar Indented {"), "Indented").parser("file")
    ["a:\n  b\n  c:\n    d\n  e\nf\n", "a\nb:\n  c\n", "a:\n  b:\n    c\n  d\ne\n"].each do |text|
      want, got = peg.parse_tree(text), gll.parse_tree(text)
      assert_empty got.diagnostics, text
      assert_equal shape(want.root), shape(got.root), text
      assert_equal want.value, got.value, text
    end
    assert_includes gll.parse_tree("a:\n  b\n   c\n").diagnostics.first.message, "column 3"
  end

  AMBIGUOUS = <<~ORI
    @backend(gll)
    pub grammar Amb {
      skip = re"[ ]*"
      pub rule e: String = l:e "+" e => l | l:e "*" e => l | re"[0-9]+"
    }
  ORI

  def test_an_ambiguous_span_becomes_an_ambiguous_node
    tree = grammar(AMBIGUOUS, "Amb").parser("e").parse_tree("1 + 2 * 3")
    assert_equal "AMBIGUOUS", tree.root.kind
    assert_equal "1 + 2 * 3", tree.text
    diagnostic = tree.diagnostics.first
    assert_equal ["E0920", 0...9], [diagnostic.code, diagnostic.loc]
    assert_equal ["interpretation 1: (e (e 1 + 2) * 3)", "interpretation 2: (e 1 + (e 2 * 3))"], diagnostic.notes
  end

  def test_every_interpretation_is_counted
    tree = grammar(AMBIGUOUS, "Amb").parser("e").parse_tree("1 + 2 + 3 + 4")
    assert_includes tree.diagnostics.first.message, "has 5 interpretations here"
  end

  def test_a_failed_parse_reports_what_was_expected
    tree = grammar(AMBIGUOUS, "Amb").parser("e").parse_tree("1 + ")
    assert_equal [["E0910", 4...4, "expected [0-9]+"]], tree.diagnostics.map { [_1.code, _1.loc, _1.message] }
  end

  def test_annotations_are_checked
    result = Ori.check(<<~ORI, path: "gll.ori")
      pub grammar G {
        @backend(lr) @reject(nope) @not_followed_by() pub rule a = "a"
      }
    ORI
    messages = result.ast.children.filter_map do |node|
      next unless node.decl.type == :grammar_decl
      Ori::PEG::Grammar.new(node.decl, result.source, attributes: node.attributes).diagnostics.map(&:message)
    end.flatten
    assert_includes messages, "a rule takes `@backend(gll)`; put other backends on the grammar"
    assert_includes messages, "undefined rule `nope`"
    assert_includes messages, "`@not_followed_by` takes rule names and string literals"
  end
end
