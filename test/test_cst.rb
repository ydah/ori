# frozen_string_literal: true

require_relative "test_helper"

class TestCST < Minitest::Test
  def load(path)
    r = Ori.check(File.read(path), path: path)
    assert r.success?, r.diagnostics.map(&:render).join
    interp = Ori::Interp.new(source: r.source).load(r.ast)
    interp.instance_variable_get(:@globals).values.find { _1.is_a?(Ori::PEG::Grammar) }
  end

  def fixture(name) = File.expand_path("fixtures/#{name}", __dir__)

  def kinds(node) = node.children.map { [_1.kind, _1.token? ? _1.text : kinds(_1)] }

  def test_trivia_attaches_to_tokens_and_nodes
    tree = load(fixture("lang/mini.ori")).parser("block").parse_tree("{ let x = 1; // note\n  x; }")
    assert_equal [
      ["{", "{"], ["whitespace", " "],
      ["let_stmt", [["kw_let", "let"], ["whitespace", " "], ["ident", "x"], ["whitespace", " "], ["=", "="],
                    ["whitespace", " "], ["term", [["number", "1"]]], [";", ";"], ["whitespace", " "],
                    ["comment", "// note"], ["whitespace", "\n"]]],
      ["expr_stmt", [["variable", [["whitespace", "  "], ["ident", "x"]]], [";", ";"], ["whitespace", " "]]],
      ["}", "}"]
    ], kinds(tree.root)
  end

  def test_error_and_missing_nodes
    tree = load(fixture("grammar_check/recover.ori")).parser("list").parse_tree("[1, 2 x ]")
    assert_equal %w[MISSING ERROR], tree.root.errors.map(&:kind)
    assert_equal "x ]", tree.root.find("ERROR").first.text
    assert_equal 1, tree.diagnostics.size
  end

  def test_equal_subtrees_share_green_nodes
    tree = load(fixture("ok/json.ori")).parser("document").parse_tree("[[1, 2], [1, 2]]")
    inner = tree.root.find("value").select { _1.text == "[1, 2]" }
    assert_equal 2, inner.size
    assert_same inner[0].green, inner[1].green
  end

  def test_token_at_and_parent
    tree = load(fixture("lang/toml.ori")).parser("document").parse_tree("a.b = [1, 2]\n")
    token = tree.root.token_at(10)
    assert_equal "2", token.text
    assert_equal 10...11, token.span
    assert_includes token.parent.span, 10
    assert_nil tree.root.parent
  end

  # Whatever the input, the tree holds exactly the parsed text.
  def test_round_trip_on_mutated_inputs
    random = Random.new(7)
    {
      "ok/json.ori" => ["document", %({"a": [1, 2.5, true, null], "b": {"c": "d\\n"}}\n)],
      "lang/toml.ori" => ["document", "# c\n[t]\nk = 'v' # x\narr = [1,\n 2]\n"],
      "lang/indent.ori" => ["file", "a:\n  b\n  c:\n    d\ne\n"],
      "lang/mini.ori" => ["block", "{ let x = (1 + 2) * 3; { x; } }"]
    }.each do |path, (rule, text)|
      parser = load(fixture(path)).parser(rule)
      assert_empty parser.parse_tree(text).diagnostics, path
      60.times do
        mutated = text.dup
        i = random.rand(mutated.size)
        case random.rand(3)
        when 0 then mutated.slice!(i)
        when 1 then mutated.insert(i, text[random.rand(text.size)])
        else mutated = mutated[0, i]
        end
        tree = parser.parse_tree(mutated)
        assert_equal mutated, tree.text, "#{path}: #{mutated.inspect}"
        assert_equal mutated.bytesize, tree.root.span.end
      end
    end
  end
end
