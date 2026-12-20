# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"

class TestLSP < Minitest::Test
  URI = "file:///tmp/ori%20project/main.ori"

  def exchange(*messages)
    input = messages.map do |message|
      body = JSON.generate(jsonrpc: "2.0", **message)
      "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
    end.join
    output, err, status = Open3.capture3(RbConfig.ruby, File.expand_path("../exe/ori", __dir__), "lsp", stdin_data: input)
    assert_predicate status, :success?, err
    io = StringIO.new(output.b)
    replies = []
    until io.eof?
      length = io.gets("\r\n\r\n")[/Content-Length: (\d+)/, 1]
      replies << JSON.parse(io.read(Integer(length)), symbolize_names: true)
    end
    replies
  end

  def session(*messages)
    replies = exchange({ id: 1, method: "initialize", params: {} }, { method: "initialized", params: {} },
                       *messages, { id: 9, method: "shutdown" }, { method: "exit" })
    capabilities = replies.shift.dig(:result, :capabilities)
    assert_equal 1, capabilities[:textDocumentSync]
    assert_equal true, capabilities[:definitionProvider]
    assert_equal ["."], capabilities.dig(:completionProvider, :triggerCharacters)
    assert_equal({ jsonrpc: "2.0", id: 9, result: nil }, replies.pop)
    replies
  end

  def opened(text, uri = URI)
    { method: "textDocument/didOpen", params: { textDocument: { uri: uri, version: 1, text: text } } }
  end

  def query(method, prefix, id = 2)
    position = { line: prefix.count("\n"), character: prefix.split("\n", -1).last.to_s.encode("UTF-16LE").bytesize / 2 }
    { id: id, method: "textDocument/#{method}", params: { textDocument: { uri: URI }, position: position } }
  end

  def test_completion_and_definition_use_utf16_and_local_scope
    prefix = 'fn main() { print("😀"); let price = 3; print(pr'
    replies = session(opened(prefix + "ice) }"), query(:completion, prefix), query(:definition, prefix, 3))
    items = replies[-2].fetch(:result)
    assert_equal %w[price print], items.map { _1[:label] }.sort
    edit = items.find { _1[:label] == "price" }.fetch(:textEdit)
    assert_equal "price", edit[:newText]
    assert_equal prefix.length - 1, edit.dig(:range, :start, :character)
    assert_equal prefix.length + 4, edit.dig(:range, :end, :character)
    start = prefix.index("price") + 1
    assert_equal({ uri: URI, range: { start: { line: 0, character: start }, end: { line: 0, character: start + 5 } } },
                 replies.last.fetch(:result))
  end

  def test_dot_completion_and_definition_follow_unsaved_imports
    dep = URI.sub("main.ori", "lib.ori")
    prefix = "import lib as m\r\nfn main() { m."
    replies = session(
      opened("fn internal() {}\npub fn hello() {}", dep), opened(prefix + " }"), query(:completion, prefix),
      { method: "textDocument/didChange", params: { textDocument: { uri: URI, version: 2 },
                                                 contentChanges: [{ text: prefix + "hello() }" }] } },
      query(:definition, prefix + "he", 3)
    )
    assert_equal ["hello"], replies.find { _1[:id] == 2 }.fetch(:result).map { _1[:label] }
    assert_equal({ uri: dep, range: { start: { line: 1, character: 7 }, end: { line: 1, character: 12 } } },
                 replies.last.fetch(:result))
  end

  def test_completion_in_an_unfinished_call_at_end_of_file
    prefix = "fn f(arg: Int) { let local = 1; print("
    reply = session(opened(prefix), query(:completion, prefix)).last
    labels = reply.fetch(:result).map { _1[:label] }
    assert_includes labels, "arg"
    assert_includes labels, "local"
    refute_includes labels, "x"
  end

  def test_indexed_generic_result_and_method_definition
    prefix = "struct P { x: Int }\nfn P.coord(self) -> Int { self.x }\n" \
             "fn id[T](v: T) -> T { v }\nfn main() { let ps = [id(P(3))]; print(ps[0]."
    replies = session(opened(prefix + "coord()) }"), query(:completion, prefix), query(:definition, prefix + "co", 3))
    assert_equal %w[coord x], replies[-2].fetch(:result).map { _1[:label] }.sort
    assert_equal({ line: 1, character: 5 }, replies.last.fetch(:result).dig(:range, :start))
  end

  def test_nested_generic_field_and_lambda_parameter
    prefix = "struct P { x: Int }; struct Box[T] { value: T }; fn main() { [Box(P(1))].map(fn(b) => b.value."
    result = session(opened(prefix + ") }"), query(:completion, prefix)).last.fetch(:result)
    assert_equal ["x"], result.map { _1[:label] }
  end

  def test_builtin_completion_after_a_chain_and_incomplete_call
    prefix = 'fn main() { print(["😀"].map(fn(s) => s.slice(0, 1)).get(0).unwrap().to_'
    replies = session(opened(prefix), query(:completion, prefix))
    items = replies.last.fetch(:result)
    assert_equal %w[to_float to_int to_int_checked], items.map { _1[:label] }.sort
    assert_equal prefix.length + 1, items.first.dig(:textEdit, :range, :end, :character)
  end

  def test_member_prefix_that_is_also_a_keyword
    prefix = 'fn main() { let nums = ["a": 1]; nums.in'
    items = session(opened(prefix + " }"), query(:completion, prefix)).last.fetch(:result)
    assert_equal ["insert"], items.map { _1[:label] }
  end

  def test_completion_in_method_declaration_keeps_the_declared_name
    prefix = "struct P { x: Int }; fn P.value"
    items = session(opened(prefix + "(self) -> Int { self.x }"), query(:completion, prefix)).last.fetch(:result)
    assert_equal ["value"], items.map { _1[:label] }
  end

  def test_incomplete_sibling_statements_do_not_hide_member_types
    prefix = "struct P { x: Int }; fn f(p: P) { let = 3; print(p."
    items = session(opened(prefix + "x); let y = }"), query(:completion, prefix)).last.fetch(:result)
    assert_equal ["x"], items.map { _1[:label] }
  end

  def test_inferred_import_uses_the_right_type_and_tracks_edits
    dep = URI.sub("main.ori", "lib.ori")
    lib = 'pub struct P { name: String }; pub fn make() -> P { P("a") }'
    prefix = "import lib as m; struct P { shadow: Int }; fn main() { print(m.make()."
    replies = session(
      opened(lib, dep), opened(prefix + "name) }"), query(:completion, prefix), query(:definition, prefix + "na", 3),
      { method: "textDocument/didChange", params: { textDocument: { uri: dep, version: 2 },
                                                 contentChanges: [{ text: lib.sub("name", "title") }] } },
      query(:completion, prefix, 4)
    )
    results = replies.select { _1.key?(:id) }.map { _1.fetch(:result) }
    assert_equal ["name"], results.first.map { _1[:label] }
    assert_equal dep, results[1][:uri]
    assert_equal lib.index("name"), results[1].dig(:range, :start, :character)
    assert_equal ["title"], results.last.map { _1[:label] }
  end

  def test_completion_during_syntax_recovery_does_not_offer_synthetic_names
    prefix = "fn price() { let = 3; pr"
    replies = session(opened(prefix + " }"), query(:completion, "fn pr"), query(:completion, prefix, 3))
    replies.last(2).each do |reply|
      assert_equal %w[price print], reply.fetch(:result).map { _1[:label] }.sort
    end
  end

  def test_ignores_comments_strings_and_unknown_names
    prefix = 'fn main() { print("pr'
    code = prefix + '"); missing } // pr'
    replies = session(opened(code), query(:completion, prefix), query(:completion, code, 3),
                      query(:definition, prefix + '"); miss', 4))
    assert_equal [[], [], nil], replies.last(3).map { _1.fetch(:result) }
  end

  def test_utf16_positions_and_updated_diagnostics
    prefix = '  print("あ😀", '
    replies = session(
      opened("fn main() {\n#{prefix}missing)\n}"),
      { method: "textDocument/didChange", params: { textDocument: { uri: URI, version: 2 },
                                                 contentChanges: [{ text: "fn main() {}" }] } },
      { method: "textDocument/didClose", params: { textDocument: { uri: URI } } }
    )
    assert_equal ["textDocument/publishDiagnostics"] * 3, replies.map { _1[:method] }
    report = replies[0][:params]
    assert_equal URI, report[:uri]
    problem = report[:diagnostics].first
    assert_equal ["E0201", 1, "undefined name `missing`"], problem.values_at(:code, :severity, :message)
    assert_equal({ line: 1, character: prefix.size + 1 }, problem.dig(:range, :start))
    assert_equal({ line: 1, character: prefix.size + 8 }, problem.dig(:range, :end))
    assert_equal 2, replies[1].dig(:params, :version)
    assert_empty replies[1].dig(:params, :diagnostics)
    assert_empty replies[2].dig(:params, :diagnostics)
  end

  def test_reads_unsaved_imports_and_reports_errors_on_their_own_uri
    dep = URI.sub("main.ori", "lib.ori")
    replies = session(opened("import lib; fn main() { print(lib.x()) }"),
                      opened("pub fn x() -> Int { missing }", dep))
    reports = replies.to_h { |r| [r[:params][:uri], r[:params][:diagnostics]] }
    assert_equal [], reports.fetch(URI)
    assert_equal ["E0201"], reports.fetch(dep).map { _1[:code] }
    assert_includes reports.fetch(dep).first[:message], "missing"
  end

  def test_bad_notifications_do_not_poison_later_checks
    replies = session(opened(nil, "file:///bad.ori"), opened("fn main() {}"))
    assert_equal [URI], replies.map { _1.dig(:params, :uri) }
  end

  def test_circular_imports_report_the_open_document_that_closes_the_cycle
    dep = URI.sub("main.ori", "lib.ori")
    replies = session(opened("import lib"), opened("import main", dep))
    reports = replies.to_h { |r| [r[:params][:uri], r[:params][:diagnostics]] }
    [URI, dep].each { |uri| assert_equal ["E0203"], reports.fetch(uri).map { _1[:code] } }
  end

  def test_formatting_uses_the_open_buffer
    text = 'fn  main(){print("😀")}'
    request = { id: 2, method: "textDocument/formatting", params: { textDocument: { uri: URI }, options: {} } }
    replies = session(opened(text), request)
    edit = replies.last.fetch(:result).first
    assert_equal "fn main() { print(\"😀\") }\n", edit[:newText]
    assert_equal({ line: 0, character: text.length + 1 }, edit.dig(:range, :end))
    assert_empty session(opened(edit[:newText]), request).last.fetch(:result)
    assert_empty session(opened("fn f("), request).last.fetch(:result)
  end

  def test_unknown_requests_and_syntax_errors_do_not_end_session
    replies = session({ id: "x", method: "unknown" }, opened("fn main() { let = 2 }"))
    assert_equal(-32601, replies.first.dig(:error, :code))
    assert_equal "x", replies.first[:id]
    assert_includes replies.last[:params][:diagnostics].map { _1[:code] }, "E0100"
  end
end
