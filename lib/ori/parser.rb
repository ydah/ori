# frozen_string_literal: true

module Ori
  ParseResult = Data.define(:ast, :diagnostics, :source) do
    def success? = diagnostics.none? { _1.severity == :error }
  end

  module Parser
    module_function

    def parse(text, path: "(input)")
      source = Source.new(text, path: path)
      ast, raw = Native.parse(source.text)
      diags = raw.map { |code, msg, loc| Diagnostic.new(code: code, message: msg, loc: loc, source: source) }
      ParseResult.new(ast: ast, diagnostics: diags, source: source)
    end
  end
end
