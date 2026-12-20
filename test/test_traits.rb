# frozen_string_literal: true

require_relative "test_helper"

class TestTraits < Minitest::Test
  PRELUDE = <<~ORI
    trait Describe {
      fn describe(self) -> String
      fn twice(self) -> String {
        self.describe() + self.describe()
      }
    }
    struct P { x: Int }
    @derive(Eq, Show)
    enum Color { Red, Green }
    impl Describe for P {
      fn describe(self) -> String { "P${self.x}" }
    }
    impl Describe for Int {
      fn describe(self) -> String { "int" }
    }
    fn all[T: Describe](xs: List[T]) -> String { xs.map(fn(x) => x.twice()).join(",") }
    fn shown[T: Show](x: T) -> String { x.show() }
  ORI

  def errors(text) = Ori.check(PRELUDE + text, path: "t.ori").diagnostics.map { "#{_1.code} #{_1.message}" }

  def output(text)
    r = Ori.check(PRELUDE + text, path: "t.ori")
    assert r.success?, r.diagnostics.map(&:render).join
    out = StringIO.new
    Ori::Interp.new(out: out, source: r.source).run(r.ast)
    out.string
  end

  def test_impls_defaults_bounds_and_derive
    assert_equal "P1P1,P2P2\nintint,intint\nRed [1, 2]\nint Green true\n", output(<<~ORI)
      fn main() {
        print(all([P(x: 1), P(x: 2)]))
        print(all([1, 2]))
        print(shown(Color.Red), shown([1, 2]))
        print(5.describe(), Color.Green.show(), Color.Red.eq(Color.Red))
      }
    ORI
  end

  def test_show_is_used_in_strings
    assert_equal "<3>\n", output("impl Show for P { fn show(self) -> String { \"<${self.x}>\" } }\nfn main() { print(\"${P(x: 3)}\") }")
  end

  def test_errors
    assert_equal ["E0306 String does not implement Describe"], errors('fn main() { print(all(["a"])) }')
    assert_equal ["E0306 P does not implement Show"], errors("fn main() { print(shown(P(x: 1))) }")
    assert_equal ["E0201 `other` is not a method of trait Describe", "E0305 impl Describe for Color is missing `describe`"],
                 errors("impl Describe for Color { fn other(self) -> Int { 1 } }")
    assert_equal ["E0202 P already implements Describe"], errors("impl Describe for P { fn describe(self) -> String { \"\" } }")
    assert_equal ["E0305 cannot derive Describe; only Eq, Hash, Show can be derived"], errors("@derive(Describe) struct Q { y: Int }")
    assert_equal ["E0201 T has no member `describe`"], errors("fn f[T](x: T) -> String { x.describe() }")
    assert_equal ["E0301 expected String, got Int"], errors("impl Describe for Bool { fn describe(self) -> Int { 1 } }")
  end

  def test_syntax_tree_types_derive_structural_traits
    path = File.expand_path("fixtures/v1/precedence.ori", __dir__)
    r = Ori.check(File.read(path) + "\nfn f[T: Eq + Show](x: T) -> String { x.show() }\nfn main() { print(f(Num(1))) }", path: path)
    assert r.success?, r.diagnostics.map(&:render).join
  end
end
