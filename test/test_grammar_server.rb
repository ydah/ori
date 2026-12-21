# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"

# The language server that `ori lsp FILE RULE` builds from a grammar's annotations
class TestGrammarServer < Minitest::Test
  URI = "file:///tmp/a.mini"
  GRAMMAR = File.expand_path("fixtures/lsp/mini.ori", __dir__)
  TEXT = <<~MINI
    {
      /// the answer
      let x = 1;
      // note
      let y = x + 2;
      {
        let x = 3;
        x + y;
      }
      x;
    }
  MINI

  def exchange(messages, encodings: nil, rule: "block", text: TEXT, grammar: GRAMMAR)
    init = { id: 1, method: "initialize", params: { capabilities: { general: { positionEncodings: encodings }.compact } } }
    all = [init, { method: "initialized", params: {} },
           { method: "textDocument/didOpen", params: { textDocument: { uri: URI, version: 1, text: text } } },
           *messages, { id: 99, method: "shutdown" }, { method: "exit" }]
    input = all.map { body = JSON.generate(jsonrpc: "2.0", **_1); "Content-Length: #{body.bytesize}\r\n\r\n#{body}" }.join
    output, err, status = Open3.capture3(RbConfig.ruby, File.expand_path("../exe/ori", __dir__), "lsp", grammar, rule, stdin_data: input)
    assert_predicate status, :success?, err
    io = StringIO.new(output.b)
    replies = []
    until io.eof?
      length = io.gets("\r\n\r\n")[/Content-Length: (\d+)/, 1]
      replies << JSON.parse(io.read(Integer(length)), symbolize_names: true)
    end
    replies
  end

  def request(id, method, **params) = { id: id, method: "textDocument/#{method}", params: { textDocument: { uri: URI }, **params } }

  def at(line, char) = { line: line, character: char }

  def result(replies, id) = replies.find { _1[:id] == id }.fetch(:result)

  def range(line, from, to) = { start: at(line, from), end: at(line, to) }

  def test_capabilities_and_diagnostics
    replies = exchange([])
    caps = replies.first.dig(:result, :capabilities)
    assert_equal "utf-16", caps[:positionEncoding]
    assert_equal %w[comment keyword number variable], caps.dig(:semanticTokensProvider, :legend, :tokenTypes)
    diagnostics = replies.find { _1[:method] == "textDocument/publishDiagnostics" }
    assert_equal [], diagnostics.dig(:params, :diagnostics)
    assert_equal "utf-8", exchange([], encodings: %w[utf-8 utf-16]).first.dig(:result, :capabilities, :positionEncoding)
  end

  def test_folding_symbols_and_semantic_tokens
    replies = exchange([request(2, "foldingRange"), request(3, "documentSymbol"), request(4, "semanticTokens/full")])
    assert_equal [{ startLine: 0, endLine: 10 }, { startLine: 5, endLine: 8 }], result(replies, 2)
    symbols = result(replies, 3)
    assert_equal %w[x y x], symbols.map { _1[:name] }
    assert_equal range(2, 6, 7), symbols.first[:selectionRange]
    data = result(replies, 4).fetch(:data).each_slice(5).to_a
    # line 1 "/// the answer": comment; line 2: let keyword and number 1
    assert_equal [[1, 2, 14, 0, 0], [1, 2, 3, 1, 0], [0, 8, 1, 2, 0]], data.first(3)
  end

  def test_name_binding
    replies = exchange([
      request(2, "definition", position: at(7, 4)),
      request(3, "definition", position: at(7, 8)),
      request(4, "references", position: at(2, 6), context: { includeDeclaration: true }),
      request(5, "rename", position: at(9, 2), newName: "z"),
      request(6, "hover", position: at(9, 2))
    ])
    assert_equal range(6, 8, 9), result(replies, 2)[:range]
    assert_equal range(4, 6, 7), result(replies, 3)[:range]
    assert_equal [range(2, 6, 7), range(4, 10, 11), range(9, 2, 3)], result(replies, 4).map { _1[:range] }
    assert_equal [range(2, 6, 7), range(4, 10, 11), range(9, 2, 3)], result(replies, 5).dig(:changes, URI.to_sym).map { _1[:range] }
    assert_equal "the answer", result(replies, 6).dig(:contents, :value)
  end

  def test_definitions_visible_in_their_whole_scope
    replies = exchange([request(2, "definition", position: at(0, 0))], rule: "file", text: "f();\nfn f;\n")
    assert_equal range(1, 3, 4), result(replies, 2)[:range]
  end

  def test_incremental_changes_selection_and_quick_fixes
    change = { method: "textDocument/didChange",
               params: { textDocument: { uri: URI, version: 2 }, contentChanges: [{ range: range(2, 10, 11), text: "(1" }] } }
    replies = exchange([change, request(2, "codeAction", range: range(2, 0, 0), context: { diagnostics: [] }),
                        request(3, "selectionRange", positions: [at(4, 10)])])
    published = replies.select { _1[:method] == "textDocument/publishDiagnostics" }.last
    assert_equal 2, published.dig(:params, :version)
    refute_empty published.dig(:params, :diagnostics)
    action = result(replies, 2).first
    assert_equal "Insert `)`", action[:title]
    assert_equal [{ range: range(2, 12, 12), newText: ")" }], action.dig(:edit, :changes, URI.to_sym)
    chain = []
    node = result(replies, 3).first
    while node
      chain << node[:range]
      node = node[:parent]
    end
    assert_equal range(4, 10, 11), chain.first
    assert_equal({ start: at(0, 0), end: at(11, 0) }, chain.last)
  end

  def test_a_language_server_for_ori_from_its_grammar
    text = "/// Adds one\nfn inc(x: Int) -> Int {\n  let y = x + 1\n  y\n}\n\nfn main() {\n  print(inc(2))\n}\n"
    replies = exchange([
      request(2, "documentSymbol"), request(3, "definition", position: at(7, 9)), request(4, "hover", position: at(7, 9)),
      request(5, "references", position: at(1, 7), context: { includeDeclaration: true }), request(6, "foldingRange")
    ], rule: "program", text: text, grammar: File.expand_path("../grammar/ori.ori", __dir__))
    assert_equal %w[inc main], result(replies, 2).map { _1[:name] }
    assert_equal range(1, 3, 6), result(replies, 3)[:range]
    assert_equal "Adds one", result(replies, 4).dig(:contents, :value)
    assert_equal [range(1, 7, 8), range(2, 10, 11)], result(replies, 5).map { _1[:range] }
    assert_equal [{ startLine: 1, endLine: 4 }, { startLine: 6, endLine: 8 }], result(replies, 6)
  end
end
