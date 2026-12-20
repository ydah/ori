# frozen_string_literal: true

require_relative "test_helper"
require "ori/cli"
require "tmpdir"

class TestCLI < Minitest::Test
  def cli(*args, input: "")
    previous = $stdin
    $stdin = StringIO.new(input)
    status = nil
    stdout, stderr = capture_io { status = Ori::CLI.start(args) }
    [status, stdout, stderr]
  ensure
    $stdin = previous
  end

  def file(text)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "program.ori")
      File.write(path, text)
      yield path
    end
  end

  def test_check_precedes_execution
    file('fn main() { print("oops"); let x: Bool = 1 }') do |path|
      %w[check run test].each do |cmd|
        status, out, err = cli(cmd, path)
        assert_equal [1, ""], [status, out]
        assert_includes err, "E03"
      end
      assert_equal 0, cli("parse", path).first
    end
  end

  def test_trace
    file('pub grammar G { pub rule start = "a" "b" }') do |path|
      input = File.join(File.dirname(path), "input.txt")
      File.write(input, "ab")
      status, out, = cli("trace", "--json", path, "start", input)
      assert_equal 0, status
      assert_equal [{ "event" => "enter", "rule" => "start", "pos" => 0, "depth" => 1 },
                    { "event" => "match", "rule" => "start", "pos" => 0, "end" => 2, "depth" => 1 }], JSON.parse(out)
      assert_equal "start @0\nok start @0..2 \"ab\"\n", cli("trace", path, "start", input)[1]
      assert_equal 1, cli("trace", path, "missing", input).first
    end
  end

  def test_failing_prop_reports_value_and_seed
    file('prop "small" for n in gen.int(0, 100) { assert(n < 50) }') do |path|
      ENV["ORI_SEED"] = "7"
      status, out, err = cli("test", path)
      assert_equal [1, "1 of 1 test failed\n"], [status, out]
      assert_includes err, "failed small (ORI_SEED=7)"
      assert_match(/failing value: \d+/, err)
    ensure
      ENV.delete("ORI_SEED")
    end
  end

  def test_runtime_error
    file("fn main() { print(1 / 0) }") do |path|
      status, _, err = cli("run", path)
      assert_equal 1, status
      assert_match(/error\[E0900\]: division by zero\n --> .*program.ori:1:19/, err)
    end
  end

  def test_format_file_and_check
    original = "fn  main(){print(1+2)}"
    expected = "fn main() { print(1 + 2) }\n"
    assert_equal [0, expected, ""], cli("fmt", "-", input: original)
    file(original) do |path|
      File.chmod(0o640, path)
      assert_equal 1, cli("fmt", "--check", path).first
      assert_equal original, File.read(path)
      assert_equal [0, "", ""], cli("fmt", path)
      assert_equal expected, File.read(path)
      assert_equal 0o640, File.stat(path).mode & 0o777
      assert_equal [0, "", ""], cli("fmt", "--check", path)
    end
  end

  def test_format_preserves_invalid_input
    file("fn main( {") do |path|
      status, out, err = cli("fmt", path)
      assert_equal [1, ""], [status, out]
      assert_includes err, "E0100"
      assert_equal "fn main( {", File.read(path)
    end
  end

  def test_format_does_not_replace_links
    file("fn main(){}") do |path|
      link = "#{path}.link"
      File.symlink(path, link)
      assert_equal 1, cli("fmt", link).first
      assert File.symlink?(link)
      assert_equal "fn main(){}", File.read(path)
    end
  end

  def test_test_blocks_continue_and_quote_assertion
    file(<<~ORI) do |path|
      test "false" { assert(1 + 1 == 3) }
      test "propagate" { Err("oops")? }
      test "last" { print("ran") }
    ORI
      status, out, err = cli("test", path)
      assert_equal 1, status
      assert_includes err, "1 + 1 == 3"
      assert_includes err, "oops"
      assert_includes out, "ran"
    end
  end

  def test_snapshots_require_opt_in_and_are_distinct
    file('test "../x" { assert_snapshot(1); assert_snapshot(2) }') do |path|
      assert_equal 1, cli("test", path).first
      assert_equal 0, cli("test", "--update-snapshots", path).first
      assert_equal 0, cli("test", path).first
      snapshots = Dir[File.join(File.dirname(path), "__snapshots__/*.snap")]
      assert_equal ["1", "2"], snapshots.map { File.read(_1).chomp }.sort
      File.write(snapshots.first, "different")
      assert_equal 1, cli("test", path).first
      assert_equal "different", File.read(snapshots.first)
    end
  end

  def test_examples
    dir = File.join(__dir__, "fixtures/ok")
    Dir["#{dir}/*.ori"].each do |path|
      status, _, err = cli("check", path)
      assert_equal 0, status, err
    end
    status, out, err = cli("run", "#{dir}/json.ori")
    assert_equal 0, status, err
    assert_equal "Object([(\"a\", Array([Number(1.0), Number(2.0), Null]))])\n", out
    status, out, err = cli("test", "#{dir}/calc_grammar.ori")
    assert_equal 0, status, err
    assert_includes out, "0 of 2 tests failed"
  end

  def test_repl_keeps_declarations_and_recovers_from_errors
    status, out, err = cli("repl", input: <<~ORI)
      let x = 3
      nope
      assert(1 > 2)
      x * 2
      grammar G { pub rule digit = '0'..'9' }
      :parse G.digit "4"
      :trace
    ORI
    assert_equal 0, status
    assert_includes err, "nope"
    assert_includes err, "1 > 2"
    assert_match(/6.*4.*digit @0/m, out)
  end
end
