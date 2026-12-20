# frozen_string_literal: true

require "json"
require "uri"
require_relative "lsp/symbols"

module Ori
  class LSP
    SEVERITY = { error: 1, warning: 2, note: 3 }.freeze

    CAPABILITIES = {
      textDocumentSync: 1, documentFormattingProvider: true, definitionProvider: true,
      completionProvider: { triggerCharacters: ["."] }
    }.freeze
    IDENTIFIER = /\A(?:[a-zA-Z_]|[^[:ascii:]])(?:\w|[^[:ascii:]])*\z/
    KEYWORDS = %w[as break continue else enum false fn for if import in let match pub return struct true var while
                  grammar type test rule token skip].freeze
    BUILTINS = {
      3 => %w[print eprint panic abs assert assert_eq assert_snapshot],
      14 => KEYWORDS,
      20 => %w[Some None Ok Err],
      25 => Types::Checker::ARITY.keys
    }.flat_map { |kind, labels| labels.map { [_1, kind] } }.to_h.freeze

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
        return write(id: id, result: { capabilities: CAPABILITIES })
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
      when "textDocument/completion", "textDocument/definition"
        doc = @documents.fetch(params.fetch(:textDocument).fetch(:uri))
        write(id: id, result: lookup(doc, params.fetch(:position), completion: method == "textDocument/completion"))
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

    def byte_offset(text, position)
      line, units = position.fetch(:line), position.fetch(:character)
      unless [line, units].all? { _1.is_a?(Integer) && _1 >= 0 }
        raise ArgumentError, "Invalid position"
      end
      offset = 0
      line.times do
        newline = text.byteindex("\n", offset)
        raise ArgumentError, "Invalid line" unless newline
        offset = newline + 1
      end
      text.byteslice(offset..).each_char do |char|
        break if units.zero? || char == "\n" || char == "\r"
        units -= char.ord > 0xffff ? 2 : 1
        raise ArgumentError, "Invalid UTF-16 position" if units.negative?
        offset += char.bytesize
      end
      offset
    end

    def identifier_at(source, offset, completion)
      # Inside a comment or string, the placeholder at the cursor will not form an identifier token.
      text = completion ? source.text.dup.bytesplice(offset, 0, "x") : source.text
      spans = Native.token_spans(text)
      i = spans.bsearch_index { _1.end > offset } || spans.size
      unless completion || (spans[i]&.cover?(offset) && IDENTIFIER.match?(text.byteslice(spans[i])))
        i -= 1 if i.positive? && spans[i - 1].end == offset
      end
      word = spans[i]
      return unless word && word.begin <= offset && IDENTIFIER.match?(text.byteslice(word))

      receiver = nil
      while i.positive? && text.byteslice(spans[i - 1]) == "."
        if i < 2 || !IDENTIFIER.match?(text.byteslice(spans[i - 2]))
          receiver = :expression
          break
        end
        (receiver ||= []).unshift(text.byteslice(spans[i - 2]))
        i -= 2
      end
      word = word.begin...(word.end - 1) if completion
      placeholder = completion && (word.size.zero? || (receiver && KEYWORDS.include?(source.slice(word))))
      context = placeholder ? Source.new(text, path: source.path) : source
      [word, receiver, context]
    end

    def lookup(doc, position, completion:)
      source = Source.new(doc[:text], path: doc[:path])
      offset = byte_offset(source.text, position)
      word, receiver, context = identifier_at(source, offset, completion)
      return completion ? [] : nil unless word

      entries = Symbols.new(context, @sources).visible(word.begin, receiver)
      unless completion
        entry = entries[source.slice(word)]
        return { uri: uri_for(entry.source), range: range(entry.source, entry.loc) } if entry&.source
        return nil
      end

      if word.size.zero?
        entries.delete_if { |_, entry| entry.source.equal?(context) && entry.loc.begin == offset }
      end
      prefix = source.slice(word.begin...offset)
      edit = range(source, word)
      kinds = entries.transform_values(&:kind)
      kinds = BUILTINS.merge(kinds) unless receiver
      kinds.filter_map do |label, kind|
        next unless label.start_with?(prefix)
        { label: label, kind: kind, textEdit: { range: edit, newText: label } }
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

    def uri_for(source)
      @uris.fetch(source.path) do
        "file://#{URI::DEFAULT_PARSER.escape(source.path, /[^a-zA-Z0-9._~\/-]/)}"
      end
    end

    def diagnose
      @sources = @documents.values.to_h { _1.values_at(:path, :text) }
      @uris = @documents.to_h { |uri, doc| [doc[:path], uri] }
      reports = @documents.transform_values { [] }
      @documents.each_value do |doc|
        result = Ori.check(doc[:text], path: doc[:path], sources: @sources)
        result.diagnostics.each do |d|
          target = uri_for(d.source)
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
