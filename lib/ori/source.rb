# frozen_string_literal: true

module Ori
  # Source text and a line index for mapping byte offsets to lines and columns.
  class Source
    attr_reader :path, :text

    def initialize(text, path: "(input)")
      @text = text.encode(Encoding::UTF_8)
      @path = path
      @line_starts = [0]
      @text.each_byte.with_index { |b, i| @line_starts << i + 1 if b == 10 }
    end

    # Return a one-based [line, column] pair, counting columns in characters.
    def line_col(offset)
      line = @line_starts.bsearch_index { _1 > offset } || @line_starts.size
      start = @line_starts[line - 1]
      [line, @text.byteslice(start, offset - start).length + 1]
    end

    def line_text(line)
      start = @line_starts[line - 1]
      stop = @line_starts[line] || @text.bytesize
      @text.byteslice(start, stop - start).chomp
    end

    def slice(range) = @text.byteslice(range.begin, range.end - range.begin)
  end
end
