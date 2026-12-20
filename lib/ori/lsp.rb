# frozen_string_literal: true

require "json"
require "uri"

module Ori
  class LSP
    SEVERITY = { error: 1, warning: 2, note: 3 }.freeze

    def run
      @documents = {}
      @published = []
      @state = :starting
      $stdin.binmode
      $stdout.binmode
      while (header = $stdin.gets("\r\n\r\n"))
        length = header[/^Content-Length:[ \t]*(\d+)\r?$/i, 1]
        return 1 unless length
        body = $stdin.read(length.to_i)
        return 1 unless body && body.bytesize == length.to_i
        begin
          message = JSON.parse(body, symbolize_names: true)
          unless message.is_a?(Hash) && message[:method].is_a?(String)
            failure(nil, -32600, "Invalid request")
            next
          end
          return @state == :shutdown ? 0 : 1 if message[:method] == "exit"
          handle(message)
        rescue JSON::ParserError
          failure(nil, -32700, "Parse error")
        rescue KeyError, ArgumentError, TypeError, URI::Error => e
          failure(message[:id], -32602, e.message) if message.key?(:id)
        rescue StandardError, SystemStackError => e
          warn "ori lsp: #{e.message}"
          failure(message[:id], -32603, "Internal error") if message.key?(:id)
        end
      end
      0
    end

    private

    def write(**fields)
      body = JSON.generate(jsonrpc: "2.0", **fields)
      $stdout.write("Content-Length: #{body.bytesize}\r\n\r\n", body)
      $stdout.flush
    end

    def failure(id, code, message)
      write(id: id, error: { code: code, message: message })
    end

    def handle(message)
      id, method, params = message.values_at(:id, :method, :params)
      if @state == :starting && method == "initialize"
        @state = :running
        return write(id: id, result: { capabilities: { textDocumentSync: 1, documentFormattingProvider: true } })
      end
      if @state != :running
        return unless message.key?(:id)
        return failure(id, -32002, "Server not initialized") if @state == :starting
        return failure(id, -32600, "Server has shut down")
      end

      case method
      when "shutdown"
        @state = :shutdown
        write(id: id, result: nil)
      when "textDocument/formatting"
        doc = @documents.fetch(params.fetch(:textDocument).fetch(:uri))
        write(id: id, result: format_edits(doc))
      when "textDocument/didOpen", "textDocument/didChange", "textDocument/didClose"
        doc = params.fetch(:textDocument)
        uri = doc.fetch(:uri)
        return unless uri.is_a?(String)
        if method == "textDocument/didClose"
          @documents.delete(uri)
        else
          if method == "textDocument/didChange"
            change = params.fetch(:contentChanges).last
            return unless @documents.key?(uri) && change && !change.key?(:range)
            doc = doc.merge(text: change.fetch(:text))
          end
          return unless doc[:text].is_a?(String)
          @documents[uri] = doc.merge(path: path(uri))
        end
        diagnose
      else
        failure(id, -32601, "Method not found") if message.key?(:id)
      end
    end

    def format_edits(doc)
      require_relative "formatter"
      text = doc[:text]
      formatted = Formatter.format(text, path: doc[:path])
      return [] if text == formatted
      [{ range: range(Source.new(text), 0...text.bytesize), newText: formatted }]
    rescue Error
      []
    end

    def path(uri)
      return uri unless uri.start_with?("file:")
      File.expand_path(URI::DEFAULT_PARSER.unescape(URI.parse(uri).path))
    end

    def diagnose
      sources = @documents.values.to_h { _1.values_at(:path, :text) }
      reports = @documents.transform_values { [] }
      @documents.each do |uri, doc|
        file = doc[:path]
        result = Ori.check(doc[:text], path: file, sources: sources)
        result.diagnostics.each do |d|
          target = uri
          if d.source.path != file
            next if sources.key?(d.source.path)
            target = "file://#{URI::DEFAULT_PARSER.escape(d.source.path, /[^a-zA-Z0-9._~\/-]/)}"
          end
          (reports[target] ||= []) << { range: range(d.source, d.loc), severity: SEVERITY.fetch(d.severity),
                                       code: d.code, source: "ori", message: d.message }
        end
      end
      (@published | reports.keys).each do |uri|
        data = { uri: uri, version: @documents.dig(uri, :version), diagnostics: reports.fetch(uri, []).uniq }
        write(method: "textDocument/publishDiagnostics", params: data.compact)
      end
      @published = reports.keys
    end

    def range(source, loc)
      { start: position(source, loc.begin), end: position(source, loc.end) }
    end

    def position(source, offset)
      line, col = source.line_col(offset)
      prefix = source.line_text(line)[0, col - 1]
      { line: line - 1, character: prefix.encode("UTF-16LE").bytesize / 2 }
    end
  end
end
