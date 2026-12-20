# frozen_string_literal: true

module Ori
  Diagnostic = Data.define(:code, :message, :loc, :source, :labels, :notes) do
    def initialize(code:, message:, loc:, source:, labels: [], notes: [])
      source = loc.source if loc.is_a?(Source::Location)
      super
    end

    def severity
      case code[0]
      when "N" then :note
      when "W" then :warning
      else :error
      end
    end

    def render
      line, col = source.line_col(loc.begin)
      text = source.line_text(line)
      width = [source.slice(loc).lines.first.to_s.chomp.length, 1].max
      gutter = " " * line.to_s.size
      output = <<~MSG
        #{severity}[#{code}]: #{message}
        #{gutter}--> #{source.path}:#{line}:#{col}
        #{gutter} |
        #{line} | #{text}
        #{gutter} | #{' ' * (col - 1)}#{'^' * width}
      MSG
      labels.each do |span, label|
        output << "#{gutter} = #{source.path}:#{source.line_col(span.begin).join(':')} #{label}\n"
      end
      notes.each { |note| output << "#{gutter} = #{note}\n" }
      output
    end
  end
end
