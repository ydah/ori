# frozen_string_literal: true

require_relative "test_helper"
require "ori/peg/orib"
require "ori/grammar_export"
require "ori/playground"
require "json"
require "open3"
require "tmpdir"

# The C runtime (ext/ori/runtime.c) runs .orib files and must build the syntax tree that the Ruby
# session builds, with the same first diagnostic.
class TestRuntime < Minitest::Test
  FIXTURES = %w[lang/mini.ori lang/toml.ori ok/json.ori ok/calc_grammar.ori v1/json.ori v1/precedence.ori lsp/mini.ori].freeze
  ROOT = File.expand_path("..", __dir__)

  def grammars(name)
    path = File.expand_path("fixtures/#{name}", __dir__)
    result = Ori.check(File.read(path), path: path)
    interp = Ori::Interp.new(source: result.source).load(result.ast)
    result.ast.children.filter_map do |node|
      next unless node.decl.type == :grammar_decl
      grammar = Ori::PEG::Grammar.new(node.decl, result.source, interp, attributes: node.attributes)
      grammar unless grammar.lr?
    end
  end

  def red(node)
    return [node.kind, node.span.begin, node.span.end] if node.token?
    [node.kind, node.span.begin, node.span.end, node.children.map { red(_1) }]
  end

  # The first attempt of the Ruby session: the C runtime does not run automatic recovery.
  def ruby_parse(grammar, rule, text)
    session = grammar.parser(rule).session(Ori::Source.new(text), tree: true)
    session.attempt(rule)
    [red(Ori::CST::Builder.build(session.events, text, rule)), session.diagnostics.map { [_1.code, _1.loc.begin, _1.message] }]
  end

  def inputs(grammar, rule, random)
    printer = Ori::PEG::Printer.new(grammar)
    printed = 15.times.filter_map { printer.print(printer.generate(rule, 4, random), rule) rescue nil } # rubocop:disable Style/RescueModifier
    mutated = printed.reject(&:empty?).map do |text|
      text.dup.tap { |m| random.rand(2).zero? ? m[random.rand(m.size)] = "" : m.insert(random.rand(m.size), "(+x;\"]"[random.rand(6)]) }
    end
    printed + mutated + ["", "x", "1 +", "(("]
  end

  def test_trees_and_errors_match_the_ruby_session
    random = Random.new(42)
    count = 0
    FIXTURES.each do |name|
      grammars(name).each do |grammar|
        bytes = Ori::PEG::Orib.dump(grammar.ir)
        grammar.ir.rules.each do |rule, ir|
          next if ir.token || !ir.params.empty? || !grammar.declaration[1].children.any? { _1.type == :rule_decl && _1[1] && _1[2].value == rule }
          inputs(grammar, rule, random).each do |text|
            tree, diagnostics = ruby_parse(grammar, rule, text)
            ctree, cdiagnostics = Ori::Native.orib_parse(bytes, rule, text)
            assert_equal tree, ctree, "#{name} #{rule} #{text.inspect}"
            if diagnostics.empty?
              assert_empty cdiagnostics, "#{name} #{rule} #{text.inspect}"
            else
              assert_equal diagnostics.first, cdiagnostics.first, "#{name} #{rule} #{text.inspect}"
            end
            count += 1
          end
        end
      end
    end
    assert_operator count, :>, 100
  end

  def calc
    @calc ||= Ori::PEG::Orib.dump(grammars("ok/calc_grammar.ori").first.ir)
  end

  def test_limits_stop_the_parse
    deep = "#{'(' * 5000}1#{')' * 5000}"
    _tree, diagnostics = Ori::Native.orib_parse(calc, "expr", deep)
    assert_equal ["E0903", "the parse nested too deeply"], diagnostics.first.values_at(0, 2)
  end

  def test_damaged_files_are_rejected_without_crashing
    assert_raises(ArgumentError) { Ori::Native.orib_parse("ORIB", "expr", "1") }
    assert_raises(ArgumentError) { Ori::Native.orib_parse(calc.sub("ORIB", "XXXX"), "expr", "1") }
    assert_raises(ArgumentError) { Ori::Native.orib_parse(calc.dup.tap { _1.setbyte(4, 9) }, "expr", "1") }
    assert_raises(ArgumentError) { Ori::Native.orib_parse(calc, "nope", "1") }
    random = Random.new(7)
    500.times do
      bytes = calc.dup
      if random.rand(3).zero?
        bytes = bytes[0, random.rand(bytes.size)]
      else
        4.times { bytes.setbyte(random.rand(bytes.size), random.rand(256)) }
      end
      begin
        Ori::Native.orib_parse(bytes, "expr", "1 + (2 * 3)")
      rescue ArgumentError
        nil
      end
    end
  end

  def test_sections_a_reader_does_not_know_are_skipped
    extra = [99, 3].pack("V2") + "abc"
    bytes = calc[0, 20] + extra + calc[20..]
    assert_equal Ori::Native.orib_parse(calc, "expr", "1 + 2"), Ori::Native.orib_parse(bytes, "expr", "1 + 2")
  end

  def test_export_writes_orib_files
    Dir.mktmpdir do |dir|
      out, = capture_io { assert_equal 0, Ori::GrammarExport.main(["orib", File.expand_path("fixtures/ok/calc_grammar.ori", __dir__), dir]) }
      assert_includes out, "calc.orib"
      assert_equal calc, File.binread(File.join(dir, "calc.orib"))
    end
  end

  def test_standalone_c_build
    skip "no C compiler" unless system("cc", "--version", out: File::NULL, err: File::NULL)
    Dir.mktmpdir do |dir|
      exe = File.join(dir, "orib_parse")
      sources = %w[ext/ori/runtime.c ext/ori/regex.c wasm/ori_json.c].map { File.join(ROOT, _1) }
      out, status = Open3.capture2e("cc", "-std=c11", "-Wall", "-Werror", "-DORI_JSON_MAIN", *sources, "-o", exe)
      assert_predicate status, :success?, out
      File.binwrite(File.join(dir, "calc.orib"), calc)
      json, status = Open3.capture2(exe, File.join(dir, "calc.orib"), "expr", stdin_data: "1 + (2 * x")
      assert_predicate status, :success?
      tree, diagnostics = Ori::Native.orib_parse(calc, "expr", "1 + (2 * x")
      assert_equal [tree, diagnostics], from_json(JSON.parse(json))
    end
  end

  def test_webassembly_build
    module_file = File.join(ROOT, "wasm/build/ori_runtime.mjs")
    skip "run `rake wasm` to build the WebAssembly runtime" unless File.exist?(module_file)
    skip "node is not installed" unless system("node", "--version", out: File::NULL, err: File::NULL)
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, "calc.orib"), calc)
      ["1 + 2 * (3 + 4)", "1 + (2 * x", "é + 1"].each do |text|
        json, status = Open3.capture2("node", File.join(ROOT, "wasm/parse.mjs"), File.join(dir, "calc.orib"), "expr", stdin_data: text)
        assert_predicate status, :success?
        assert_equal Ori::Native.orib_parse(calc, "expr", text), from_json(JSON.parse(json)), text
      end
    end
  end

  def from_json(result)
    node = lambda do |n|
      n["children"] ? [n["kind"], n["start"], n["end"], n["children"].map(&node)] : [n["kind"], n["start"], n["end"]]
    end
    [node.(result["tree"]), result["diagnostics"].map { [_1["code"], _1["start"], _1["message"]] }]
  end

  def test_playground
    source = "pub grammar G { skip = re\"[ ]*\"\n pub rule list = \"[\" item (\",\" item)* \"]\"\n rule item = re\"[a-z]+\" }"
    result = Ori::Playground.run("source" => source, "rule" => "list", "input" => "[a, b]")
    assert_empty result["diagnostics"]
    assert_equal "list", result["tree"]["kind"]
    assert_equal({ event: "enter", rule: "list", pos: 0, depth: 1 }, result["trace"].first)
    failed = Ori::Playground.run("source" => source, "rule" => "list", "input" => "[a,")
    assert_equal "E0910", failed["diagnostics"].first["code"]
    assert_equal ["no grammar has a public rule named `nope`"],
                 Ori::Playground.run("source" => source, "rule" => "nope", "input" => "")["diagnostics"].map { _1["message"] }
  end
end
