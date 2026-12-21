# frozen_string_literal: true

require_relative "test_helper"

# grammar/ori.ori reads the tokens of the C lexer and builds the trees of ext/ori/parser.y as values.
class TestSelfHost < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def parser
    @parser ||= begin
      source = File.read(File.join(ROOT, "grammar/ori.ori"))
      result = Ori.check(source, path: "grammar/ori.ori")
      assert result.success?, result.diagnostics.map(&:render).join
      assert_empty result.diagnostics.map(&:render)
      interp = Ori::Interp.new(source: result.source).load(result.ast)
      node = result.ast.children.find { _1.decl.type == :grammar_decl }
      Ori::PEG::Grammar.new(node.decl, result.source, interp, attributes: node.attributes).parser("program")
    end
  end

  # The S-expression of an Ast value, as AST::Node#to_sexp writes it
  def sexp(value)
    case value.name
    when "Nil" then "nil"
    when "Leaf" then "(#{value.fields[0]} #{value.fields[1]})"
    else
      head, kids = value.fields
      kids.empty? ? "(#{head})" : "(#{head} #{kids.map { sexp(_1) }.join(' ')})"
    end
  end

  def corpus
    files = Dir[File.join(ROOT, "{grammar,test/fixtures}/**/*.ori")].to_h { [_1, File.read(_1)] }
    Dir[File.join(ROOT, "test/*.rb")].each do |rb|
      File.read(rb).scan(/<<~ORI[^\n]*\n(.*?)^\s*ORI$/m).each_with_index do |(text), i|
        files["#{rb}:#{i}"] = text.gsub(/^#{text[/\A */]}/, "")
      end
    end
    files
  end

  def test_the_grammar_builds_the_trees_of_the_c_parser
    checked = 0
    corpus.each do |name, text|
      want, diagnostics = Ori::Native.parse(text)
      result = parser.parse(text)
      unless diagnostics.empty?
        assert_equal "Err", result.name, "#{name} has errors, yet the grammar accepts it"
        next
      end
      assert_equal "Ok", result.name, "#{name}: #{result.fields[0]}"
      assert_equal want.to_sexp, sexp(result.fields[0]), name
      checked += 1
    end
    assert_operator checked, :>=, 90
  end

  def test_operators_lambdas_and_patterns
    [
      "let x = a |> f || b && c == d < e .. g + h * -i",
      "let f = 1 + fn(x) => x * 2",
      "let g = a |> fn(x) => x + 1 |> h",
      "fn f() {\n  match x {\n    A(a) | B(..) as y => 1\n    -1 | 'a'..'z' => 2\n    [a, ..rest] => 3\n  }\n}",
      "let s = \"a${b}c${d}e\"",
      "let q = expr`1 + ${x}`",
      "trait T {\n  fn f(self) -> Int\n  fn g(self) -> Int { 1 }\n}"
    ].each do |text|
      want, diagnostics = Ori::Native.parse(text)
      assert_empty diagnostics, text
      result = parser.parse(text)
      assert_equal "Ok", result.name, "#{text}: #{result.fields[0]}"
      assert_equal want.to_sexp, sexp(result.fields[0]), text
    end
  end

  def test_the_external_lexer_needs_the_lr_backend
    result = Ori.check("@lexer(ori)\ngrammar G {\n  rule a = \"x\"\n}\n", path: "g.ori")
    assert(result.diagnostics.any? { _1.code == "E0408" && _1.message.include?("@lexer(ori)") })
  end
end
