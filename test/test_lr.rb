# frozen_string_literal: true

require_relative "test_helper"
require "ori/cli"
require "tmpdir"

class TestLR < Minitest::Test
  def fixture(name) = File.expand_path("fixtures/#{name}", __dir__)

  def grammars(text, path)
    r = Ori.check(text, path: path)
    assert r.success?, r.diagnostics.map(&:render).join
    interp = Ori::Interp.new(source: r.source).load(r.ast)
    interp.instance_variable_get(:@globals).values.select { _1.is_a?(Ori::PEG::Grammar) }
  end

  # The same grammar read by both backends
  def both(path)
    text = File.read(fixture(path))
    peg = grammars(text, path).first
    lr = grammars(text.sub(/^(pub )?grammar /, "@backend(lr)\n\\0"), path).first
    assert lr.lr?
    [peg, lr]
  end

  def shape(node) = node.token? ? [node.kind, node.text] : [node.kind, node.children.map { shape(_1) }]

  def test_lr_and_peg_build_the_same_values_and_trees
    {
      "ok/json.ori" => ["document", [%({"a": [1, 2.5, {"b": null}], "c": "x\\ny"} ), "[]", " [ [ ] , { } ] "]],
      "lang/indent.ori" => ["file", ["a:\n  b\n  c:\n    d\n  e\nf\n", "a\n"]],
      "lang/toml.ori" => ["document", ["# c\n[t]\nk = 'v' # x\narr = [1,\n 2]\n[[p]]\n"]]
    }.each do |path, (rule, inputs)|
      peg, lr = both(path)
      inputs.each do |input|
        a = peg.parser(rule).parse_tree(input)
        b = lr.parser(rule).parse_tree(input)
        assert_empty b.diagnostics.map(&:message), "#{path}: #{input.inspect}"
        assert_equal Ori::Interp.show(a.value), Ori::Interp.show(b.value), "#{path}: #{input.inspect}"
        assert_equal shape(a.root), shape(b.root), "#{path}: #{input.inspect}"
      end
    end
  end

  def test_calculator_fixture
    out, err = capture_io { assert_equal 0, Ori::CLI.start(["test", fixture("lr/calc.ori")]) }
    assert_match(/^0 of 3 tests failed/, out, err)
    capture_io { assert_equal 0, Ori::CLI.start(["grammar", "messages", fixture("lr/calc.ori")]) }
  end

  def test_error_messages_come_from_the_messages_file
    calc = grammars(File.read(fixture("lr/calc.ori")), fixture("lr/calc.ori")).first.parser("expr")
    errors = ->(text) { calc.parse(text).fields.first.diagnostics.map(&:message) }
    assert_equal ["expected an operand after the operator"], errors.("1 + * 2")
    assert_equal ["expected `)` to close the parenthesis"], errors.("(1 2")
    assert_equal ["expected an argument after `,`"], errors.("f(1,)")
  end

  def test_messages_check_finds_missing_and_stale_sentences
    Dir.mktmpdir do |dir|
      path = File.join(dir, "calc.ori")
      File.write(path, File.read(fixture("lr/calc.ori")))
      capture_io { assert_equal 0, Ori::CLI.start(["grammar", "messages", "--update", path]) }
      skeleton = File.read(File.join(dir, "calc.messages"))
      assert_equal 11, skeleton.scan(/^: $/).size
      out, = capture_io { assert_equal 1, Ori::CLI.start(["grammar", "messages", path]) }
      assert_includes out, "write a message for this sentence"
      File.write(File.join(dir, "calc.messages"), File.read(fixture("lr/calc.messages")) + "\nnumber \"+\" number\n: never fails\n")
      out, = capture_io { assert_equal 1, Ori::CLI.start(["grammar", "messages", path]) }
      assert_match(/calc.messages:\d+: this sentence no longer ends in a syntax error/, out)
    end
  end

  def test_lr_rejects_lookahead_and_conflicts
    rules = {
      'pub rule s = "a" !"b" "c"' => "E0440",
      'pub rule s = e rule e = e "+" e | "x"' => "E0441"
    }
    rules.each do |body, code|
      r = Ori.check("@backend(lr)\ngrammar G {\n#{body}\n}\n")
      assert_includes r.diagnostics.map(&:code), code, body
    end
    assert_includes Ori.check("@backend(glr)\ngrammar G { pub rule s = \"a\" }").diagnostics.map(&:code), "E0408"
  end

  def test_lr_lexer_prefers_literals_and_longest_matches
    g = grammars(<<~ORI, "kw.ori").first
      @backend(lr)
      grammar K {
        skip = re"[ ]*"
        pub rule s: List[String] = xs:item* => xs
        rule item: String = "if" => "kw" | "<=" => "le" | "<" => "lt" | n:name => n
        @word token name: String = re"[a-z]+"
      }
    ORI
    assert_equal '["kw", "iffy", "le", "lt", "kw"]', Ori::Interp.show(g.parser("s").parse("if iffy <= < if").fields.first)
  end
end
