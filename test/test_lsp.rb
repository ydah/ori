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
    assert_equal 1, replies.shift.dig(:result, :capabilities, :textDocumentSync)
    assert_equal({ jsonrpc: "2.0", id: 9, result: nil }, replies.pop)
    replies
  end

  def opened(text, uri = URI)
    { method: "textDocument/didOpen", params: { textDocument: { uri: uri, version: 1, text: text } } }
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
