# frozen_string_literal: true

module Ori
  # Source text and a line index for mapping byte offsets to lines and columns.
  class Source
    class Location < Range
      attr_reader :source

      def initialize(source, range)
        @source = source
        super(range.begin, range.end, true)
      end
    end

    attr_reader :path, :text

    def initialize(text, path: "(input)")
      @text = text.encode(Encoding::UTF_8).freeze
      @path = path.dup.freeze
      @line_starts = [0]
      @text.each_byte.with_index { |b, i| @line_starts << i + 1 if b == 10 }
    end

    def ==(other)
      other.is_a?(Source) && @path.eql?(other.path) && @text.eql?(other.text)
    end
    alias eql? ==

    def hash = [@path, @text].hash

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

    def slice(range)
      text = range.is_a?(Location) ? range.source.text : @text
      text.byteslice(range)
    end
  end
end
