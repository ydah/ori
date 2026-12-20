# frozen_string_literal: true

require_relative "test_helper"

class TestParser < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)
  SNAPSHOTS = File.expand_path("snapshots", __dir__)

  # All valid programs should parse without errors.
  Dir["#{FIXTURES}/ok/*.ori"].each do |path|
    name = File.basename(path, ".ori")
    define_method("test_ok_#{name}") do
      result = Ori::Parser.parse(File.read(path), path: path)
      assert result.success?, result.diagnostics.map(&:render).join
    end

    # Set UPDATE=1 to regenerate the expected syntax trees.
    define_method("test_snapshot_#{name}") do
      sexp = Ori::Parser.parse(File.read(path), path: path).ast.to_sexp
      snap = File.join(SNAPSHOTS, "#{name}.sexp")
      if ENV["UPDATE"] == "1"
        File.write(snap, sexp + "\n")
        skip "snapshot written: #{snap}"
      end
      assert_equal File.read(snap).chomp, sexp
    end
  end

  # v1 syntax: precedence blocks, inheritance, quasi-quotes, traits, and attributes
  Dir["#{FIXTURES}/v1/*.ori"].each do |path|
    name = File.basename(path, ".ori")
    define_method("test_v1_#{name}") do
      result = Ori::Parser.parse(File.read(path), path: path)
      assert result.success?, result.diagnostics.map(&:render).join
    end
  end

  Dir["#{FIXTURES}/err/*.ori"].each do |path|
    name = File.basename(path, ".ori")
    define_method("test_diagnostics_#{name}") do
      result = Ori::Parser.parse(File.read(path), path: path)
      refute result.success?
      diagnostics = result.diagnostics.map { |d| "#{d.loc} #{d.code} #{d.message}\n" }.join
      assert_equal File.read("#{SNAPSHOTS}/#{name}.diag"), diagnostics
    end
  end

  def test_trailing_commas_in_type_and_rule_arguments
    result = Ori::Parser.parse(<<~ORI)
      type Rows[T,] = List[T,]
      grammar G {
        rule wrap[x,] = x
        pub rule a = wrap["a",]
      }
    ORI
    assert result.success?, result.diagnostics.map(&:render).join
  end

  def test_function_and_assignment_spans
    result = Ori::Parser.parse("fn f[T,](x: T,) -> T { var a = -1; a = 0; a += 2; a -= 1; x }")
    assert result.success?, result.diagnostics.map(&:render).join
    fn = result.ast[0]
    assert_equal ["f", "T", "x: T", "T"], fn.children.take(4).map { result.source.slice(_1.loc) }
    assignments = fn[4].children.select { _1.type == :assign }
    assert_equal %i[= += -=], assignments.map(&:op)
    assert_equal ["a = 0", "a += 2", "a -= 1"], assignments.map { result.source.slice(_1.loc) }
  end

  def test_precedence
    ast = Ori::Parser.parse("fn f() { 1 + 2 * 3 - 4 }").ast
    expr = ast[0][4][0]
    assert_equal "(binary - (binary + (int 1) (binary * (int 2) (int 3))) (int 4))", expr.to_sexp
  end

  def test_newline_inside_parens_is_ignored
    ast = Ori::Parser.parse("fn f() {\n  g(1,\n    2)\n}").ast
    assert_equal :call, ast[0][4][0].type
  end

  def test_leading_pipe_continues_line
    ast = Ori::Parser.parse("fn f() {\n  xs\n    |> g()\n}").ast
    assert_equal :"|>", ast[0][4][0].op
  end

  def test_contextual_keywords_are_identifiers_elsewhere
    src = "fn f() {\n  let token = 1\n  let rule = token\n  let test = rule\n  test\n}"
    assert Ori::Parser.parse(src).success?
  end

  def test_error_has_location
    result = Ori::Parser.parse("fn main() {\n  let = 3\n}", path: "x.ori")
    refute result.success?
    d = result.diagnostics.first
    assert_equal "E0100", d.code
    assert_equal [2, 7], result.source.line_col(d.loc.begin)
  end

  def test_recovers_unclosed_call_and_block_at_eof
    source = "fn f() { print(x"
    result = Ori::Parser.parse(source)
    assert_equal %w[E0100 N0101 N0101], result.diagnostics.map(&:code)
    assert result.diagnostics.all? { _1.loc == (source.bytesize...source.bytesize) }
    assert_equal :call, result.ast[0][4][0].type
  end

  def test_multiple_errors_are_reported
    src = "fn main() {\n  let = 3\n  print(1)\n}\nfn g() -> Int {\n  1 +\n}"
    errors = Ori::Parser.parse(src).diagnostics.select { _1.severity == :error }
    assert_equal 2, errors.size
  end
end

class TestInterp < Minitest::Test
  def run_ori(src)
    out = StringIO.new
    Ori::Interp.new(out: out).run(Ori::Parser.parse(src).ast)
    out.string
  end

  def test_hello
    assert_equal "Hello\n", run_ori(%(fn main() {\n  print("Hello")\n}))
  end

  def test_match_and_enum
    src = File.read(File.expand_path("fixtures/ok/calc_ast.ori", __dir__))
    assert_equal "Add(Num(1), Mul(Num(2), Num(3))) = 7\n", run_ori(src)
  end
end
