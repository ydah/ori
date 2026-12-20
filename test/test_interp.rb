# frozen_string_literal: true

require_relative "test_helper"

class TestRuntime < Minitest::Test
  def parse(src)
    result = Ori::Parser.parse(src)
    assert result.success?, result.diagnostics.map(&:render).join
    result
  end

  def execute(src)
    result = parse(src)
    out = StringIO.new
    Ori::Interp.new(out: out, source: result.source).run(result.ast)
    out.string
  end

  def test_tour
    src = File.read(File.join(__dir__, "fixtures/ok/tour.ori"))
    assert_equal "total=12 dist=7\n", execute(src)
  end

  def test_integer_arithmetic
    assert_equal "-3 -1 -3 1\n", execute("fn main() { print(-7/2, -7%2, 7/-2, 7%-2) }")
    ["9223372036854775807 + 1", "(-9223372036854775807 - 1) / -1",
     "abs(-9223372036854775807 - 1)", "1 / 0"].each do |expr|
      error = assert_raises(Ori::Interp::RuntimeError) { execute("fn main() { print(#{expr}) }") }
      assert_equal 18, error.loc.begin
    end
  end

  def test_control_flow_and_capture
    assert_equal "1 4 9 10 ()\n", execute(<<~ORI)
      fn main() {
        var sum = 0
        let inc = fn(x) { sum += x; sum }
        for i in 1..=8 {
          if i == 6 { break }
          if i % 2 == 0 { continue }
          inc(i)
        }
        var j = 0
        while true {
          j += 1
          if j < 2 { continue }
          break
        }
        print(1, j * 2, sum, inc(1), if true { 1 })
      }
    ORI
  end

  def test_immutable_binding
    error = assert_raises(Ori::Interp::RuntimeError) { execute("fn main() { let x = 1; x = 2 }") }
    assert_match(/x/, error.message)
  end

  def test_named_arguments_and_nested_patterns
    assert_equal "5 [2, 3] 1 true\n", execute(<<~ORI)
      struct Box { x: Int, f: fn(Int) -> Int }
      enum Item { Empty, Pair(value: Box, tag: Char) }
      let item = Pair(tag: 'z', value: Box(f: fn(x) => x + 1, x: 4))
      fn main() {
        match item {
          Pair(tag: 'a'..'z', value: b) => {
            let (x, [first, ..tail]) = (b.f(b.x), [1, 2, 3])
            print(x, tail, first, match item { Pair(value: _, ..) => true, _ => false })
          }
          _ => panic("unreachable")
        }
      }
    ORI
  end

  def test_option_result_and_early_returns
    assert_equal "Ok(6) bad None 3\n", execute(<<~ORI)
      fn double(s: String) -> Result[Int, String] {
        let n = s.to_int_checked()?
        if n < 0 { return Err("bad") }
        Ok(n * 2)
      }
      fn succ(x: Option[Int]) -> Option[Int] { Some(x? + 1) }
      fn main() {
        print(double("3"), double("-1").unwrap_err(), succ(None),
          succ(Some(1)).map(fn(x) => x + 1).unwrap_or(0))
        assert_eq(double("a").and_then(fn(x) => Ok(x)).unwrap_or(-1), -1)
      }
    ORI
  end

  def test_unicode_collections_and_spans
    assert_equal "3 い う い 3 15 あ:い:う\n1 None [4] (1, 2) い\n", execute(<<~ORI)
      fn main() {
        let s = "あいう"
        print(s.len(), s[1], s.slice(2, 1), String.from_code(12356),
          s.chars().len(), "f".to_int(16), s.chars().join(":"))
        let a = ["x": 1]
        let b = a.remove("x").insert("y", 2)
        let src = Source("test", s)
        print(a["x"], b.get("x"), b.values().map(fn(x) => x * 2),
          src.line_col(3), src.slice(Span(3, 6)))
        assert_eq([1, 2, 3].filter(fn(x) => x > 1).get(0), Some(2))
        assert_eq([1].get(-1), None)
      }
    ORI
  end

  def test_source_equality
    assert_equal "true false false\n", execute(<<~ORI)
      fn main() {
        let src = Source("a", "b")
        print(src == Source("a", "b"), src == Source("c", "b"), src == Source("a", "c"))
      }
    ORI
  end

  def test_source_map_keys
    assert_equal "Some(1) None None\n", execute(<<~ORI)
      fn main() {
        let entries = [Source("a", "b"): 1]
        print(entries.get(Source("a", "b")), entries.get(Source("c", "b")), entries.get(Source("a", "c")))
      }
    ORI
  end

  def test_source_does_not_expose_mutable_key_fields
    path = +"a"
    text = +"b"
    src = Ori::Source.new(text, path: path)
    path.replace("c")
    text.replace("d")
    assert_equal "a", src.path
    assert_equal "b", src.text
    assert_predicate src.path, :frozen?
    assert_predicate src.text, :frozen?
  end

  def test_test_declarations
    result = parse(<<~ORI)
      test "snapshot" { assert_snapshot([1]) }
      test "assert" { assert(1 == 2) }
      test "propagation" { Err("failed")? }
    ORI
    snapshots = []
    interp = Ori::Interp.new(source: result.source) { |v, n| snapshots << [v, n.type] }
    interp.load(result.ast)
    interp.run_test(result.ast[0])
    assert_equal [[[1], :call]], snapshots
    ["1 == 2", "failed"].each_with_index do |message, i|
      error = assert_raises(Ori::Interp::RuntimeError) { interp.run_test(result.ast[i + 1]) }
      assert_includes error.message, message
      assert_equal i + 2, result.source.line_col(error.loc.begin).first
    end
  end

  def test_unicode_errors_have_locations
    %w[src.line_col(1) src.line_col(-1) src.line_col(4) src.slice(Span(1,2))
       src.slice(Span(0,4)) String.from_code(55296)].each do |expr|
      src = %(fn main() { let src = Source("x", "あ"); print(#{expr}) })
      e = assert_raises(Ori::Interp::RuntimeError) { execute(src) }
      assert_equal expr, src.byteslice(e.loc)
    end
  end

  def test_string_iteration_and_primitive_methods
    assert_equal "あい 12 5\n", execute(<<~ORI)
      fn Int.plus(self, n: Int) -> Int { self + n }
      fn main() {
        var chars = []
        for c in "あい" { chars += [c] }
        var digits = []
        for d in '1'..'3' { digits += [d] }
        print(chars.join(), digits.join(), 2.plus(3))
      }
    ORI
  end

  def test_mixed_named_arguments_are_evaluated_left_to_right
    assert_equal "1 2\n", execute(<<~ORI)
      struct P { x: Int, y: Int }
      fn main() {
        var i = 0
        let tick = fn() { i += 1; i }
        let p = P(x: tick(), tick())
        print(p.x, p.y)
      }
    ORI
  end

  def test_qualified_enum_constructors_and_mixed_field_patterns
    assert_equal "1 2\n", execute(<<~ORI)
      enum Pair { Both(left: Int, right: Int) }
      fn main() {
        match Pair.Both(1, 2) {
          Pair.Both(right: y, x) => print(x, y)
        }
      }
    ORI
  end

  def test_missing_main_and_invalid_arity_have_locations
    ["", "fn main(x: Int) {}"].each do |src|
      error = assert_raises(Ori::Interp::RuntimeError) { execute(src) }
      refute_nil error.loc
    end
  end
end
