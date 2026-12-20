# frozen_string_literal: true

require_relative "test_helper"
require "ori/grammar_export"
require "open3"
require "tmpdir"

class TestExport < Minitest::Test
  FIXTURE = File.expand_path("fixtures/lsp/mini.ori", __dir__)

  def export(format, path = FIXTURE)
    Dir.mktmpdir do |dir|
      out, = capture_io { assert_equal 0, Ori::GrammarExport.main([format, path, dir]) }
      files = Dir.glob("**/*", base: dir).select { File.file?(File.join(dir, _1)) }.to_h { [_1, File.read(File.join(dir, _1))] }
      yield files, out, dir
    end
  end

  def test_tree_sitter
    export("tree-sitter") do |files, out, dir|
      js = files.fetch("mini/grammar.js")
      assert_includes js, 'extras: $ => [/[ \t\r\n]+/, $.comment, $.doc],'
      assert_includes js, 'comment: $ => token(seq("//", repeat(/[^\n]/))),'
      assert_includes js, 'let_stmt: $ => seq($.kw_let, field("name", $.ident), "=", field("value", $.expr), ";"),'
      assert_includes files.fetch("mini/queries/highlights.scm"), "(kw_let) @keyword"
      assert_includes out, "Mini: dropped lookahead and cuts in rule `kw_let`"
      skip "node is not installed" unless system("node", "--version", out: File::NULL, err: File::NULL)
      checked, status = Open3.capture2e("node", File.expand_path("../tools/check_tree_sitter.js", __dir__), File.join(dir, "mini/grammar.js"))
      assert_predicate status, :success?, checked
    end
  end

  def test_tree_sitter_reference_grammars
    %w[lang/toml.ori lang/mini.ori lang/indent.ori ok/json.ori].each do |name|
      export("tree-sitter", File.expand_path("fixtures/#{name}", __dir__)) do |files, _out, dir|
        js = files.find { |file, _| file.end_with?("grammar.js") }
        assert js, name
        next unless system("node", "--version", out: File::NULL, err: File::NULL)
        checked, status = Open3.capture2e("node", File.expand_path("../tools/check_tree_sitter.js", __dir__), File.join(dir, js[0]))
        assert_predicate status, :success?, "#{name}: #{checked}"
      end
    end
  end

  def test_textmate
    export("textmate") do |files, out|
      language = JSON.parse(files.fetch("mini.tmLanguage.json"))
      assert_equal "source.mini", language["scopeName"]
      patterns = language["patterns"].reverse.to_h { [_1["name"], Regexp.new(_1["match"])] }
      assert_equal "// a", "// a\nb"[patterns.fetch("comment.line.mini")]
      assert_equal "let", "let x"[patterns.fetch("keyword.control.mini")]
      assert_nil "letter"[/\A#{patterns.fetch("keyword.control.mini")}/]
      assert_includes out, "rule `variable` is not a token rule"
    end
  end

  def test_railroad_diagram
    export("diagram") do |files|
      html = files.fetch("mini.html")
      assert_includes html, "<svg"
      assert_includes html, "let_stmt"
    end
  end
end
