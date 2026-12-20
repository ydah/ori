# frozen_string_literal: true

require_relative "test_helper"

class TestAttrs < Minitest::Test
  PRELUDE = <<~ORI
    enum Tree { Leaf(Int), Node(Tree, Tree), Empty }
    attr Tree.sum: Int = match self {
      Leaf(n) => n
      Node(a, b) => a.sum + b.sum
      Empty => 0
    }
    // An inherited attribute: the depth comes from the parent.
    attr Tree.depth: Int = match self.parent {
      Some(p) => p.depth + 1
      None => 0
    }
    attr Tree.cycle: Int = self.cycle + 1
  ORI

  def run_main(text)
    r = Ori.check(PRELUDE + text, path: "t.ori")
    assert r.success?, r.diagnostics.map(&:render).join
    out = StringIO.new
    Ori::Interp.new(out: out, source: r.source).run(r.ast)
    out.string
  end

  def test_synthesized_and_inherited_attributes
    assert_equal "6\n0 1 2 2\n", run_main(<<~ORI)
      fn main() {
        let t = Node(Leaf(1), Node(Leaf(2), Node(Leaf(3), Empty)))
        print(t.sum)
        match t {
          Node(a, Node(b, c)) => print(t.depth, a.depth, b.depth, c.depth)
          _ => print("?")
        }
      }
    ORI
  end

  def test_cycles_are_reported
    error = assert_raises(Ori::Interp::RuntimeError) { run_main("fn main() { print(Leaf(1).cycle) }") }
    assert_equal "attribute `Tree.cycle` depends on itself", error.message
  end

  def test_attributes_of_syntax_nodes
    r = Ori.check(<<~ORI, path: "t.ori")
      grammar G { pub rule list = "[" item* "]"  rule item = "x" }
      attr Syntax.width: Int = self.span.end - self.span.start
      fn main() {
        match G.list.parse_tree("[xx]").root.children()[0].parent() {
          Some(p) => print(p.width)
          None => print(0)
        }
      }
    ORI
    assert r.success?, r.diagnostics.map(&:render).join
    out = StringIO.new
    Ori::Interp.new(out: out, source: r.source).run(r.ast)
    assert_equal "4\n", out.string
  end

  def test_type_errors
    errors = Ori.check(PRELUDE + "attr Tree.bad: String = self.sum\nattr Nope.x: Int = 1\nattr Tree.sum: Int = 0",
                       path: "t.ori").diagnostics.map { "#{_1.code} #{_1.message}" }
    assert_equal ["E0201 undefined name `Nope`", "E0202 `sum` is already defined", "E0301 expected String, got Int"], errors
  end
end
