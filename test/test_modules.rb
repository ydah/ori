# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

class TestModules < Minitest::Test
  def resolve(main, files)
    Dir.mktmpdir do |dir|
      files.each { |name, code| File.write("#{dir}/#{name}.ori", code) }
      input = Ori::Parser.parse(main, path: "#{dir}/main.ori")
      assert input.success?, input.diagnostics.map(&:render).join
      return Ori::Resolve.link(input)
    end
  end

  def test_imported_functions_keep_private_helpers_and_separate_names
    one = "fn local() -> Int { 1 }; pub fn get() -> Int { local() }"
    result = resolve(<<~ORI, "one" => one, "two" => "pub fn get() -> Int { 2 }")
      import one.{get}
      import two as m
      fn main() { print(get() + m.get()) }
    ORI
    assert result.success?, result.diagnostics.map(&:render).join
    out = StringIO.new
    Ori::Interp.new(out: out).run(result.ast)
    assert_equal "3\n", out.string
  end

  def test_imported_body_has_its_own_location
    result = resolve("import x", "x" => "pub fn f() -> Int { missing }")
    body = result.ast[0][0][4]
    error = Ori::Diagnostic.new("E0201", "missing", body[0].loc, result.source)
    assert_includes error.render, "x.ori:1:21"
  end

  def test_private_names_are_not_exported
    result = resolve("import x.{f}", "x" => "fn f() {}")
    assert_equal ["E0201"], result.diagnostics.map(&:code)
  end

  def test_cycles_and_missing_modules
    refute resolve("import x", "x" => "import y", "y" => "import x").success?
    refute resolve("import x", {}).success?
  end
end
