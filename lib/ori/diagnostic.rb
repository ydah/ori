# frozen_string_literal: true

module Ori
  Diagnostic = Data.define(:code, :message, :loc, :source) do
    def severity = code.start_with?("N") ? :note : :error

    # Format diagnostics like rustc.
    #   error[E0100]: syntax error, unexpected let, expecting )
    #    --> main.ori:3:3
    #     |
    #   3 |   let y = 3
    #     |   ^^^
    def render
      line, col = source.line_col(loc.begin)
      text = source.line_text(line)
      width = [source.slice(loc).length, 1].max
      gutter = " " * line.to_s.size
      <<~MSG
        #{severity}[#{code}]: #{message}
        #{gutter}--> #{source.path}:#{line}:#{col}
        #{gutter} |
        #{line} | #{text}
        #{gutter} | #{' ' * (col - 1)}#{'^' * width}
      MSG
    end
  end
end
