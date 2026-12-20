# frozen_string_literal: true

module Ori
  ParseResult = Data.define(:ast, :diagnostics, :source) do
    def success? = diagnostics.none? { _1.severity == :error }
  end

  module Parser
    module_function

    def parse(text, path: "(input)")
      source = Source.new(text, path: path)
      unless source.text.valid_encoding?
        source = Source.new(source.text.scrub, path: path)
        error = Diagnostic.new("E0001", "source is not valid UTF-8", 0...0, source)
        return ParseResult.new(nil, [error], source)
      end

      ast, raw = Native.parse(source.text)
      diags = raw.map do |code, msg, loc|
        msg = syntax_message(msg) if code == "E0100"
        Diagnostic.new(code, msg, loc, source)
      end
      ParseResult.new(ast, diags, source)
    end

    def syntax_message(message)
      case message
      when /\Asyntax error, unexpected (.+?)(?:, expecting (.+))?\z/
        unexpected, expected = $1, $2
        msg = "unexpected `#{unexpected}`"
        msg += ", expected `#{expected.gsub(' or ', '` or `')}`" if expected
        msg
      else message
      end
    end
  end
end
