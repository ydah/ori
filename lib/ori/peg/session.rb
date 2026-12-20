# frozen_string_literal: true

require "strscan"

module Ori
  module PEG
    class Session
      attr_reader :text, :diagnostics

      def initialize(ir, source, interp, trace = nil)
        @ir = ir
        @source = source
        @interp = interp
        @trace = trace
        @text = source.text
        @scanner = StringScanner.new(@text)
        @diagnostics = []
        @farthest = -1
        @expected = []
        @memo = {}
        # Columns required by enclosing indent[...] blocks, innermost last, with where each block starts
        @layout = []
      end

      def parse(name)
        match = catch(:abort) { apply(name, skip(0), [], !!@ir.skip) }
        if match
          stop = skip(match.last)
          return match if stop == @text.bytesize
          expected(stop, "end of input")
        end
        if @diagnostics.empty?
          expected(0, name) if @farthest.negative?
          error(@farthest, "expected #{@expected.join(' or ')}", recover: true)
        end
        match
      end

      def apply(name, pos, args, skipping)
        @trace << "#{name} @#{pos}" if @trace
        return character(nil, pos) if name == "any"
        return pos == @text.bytesize ? [nil, pos] : expected(pos, "end of input") if name == "eof"
        return layout(name, pos, args.first, skipping) if name == "indent" || name == "align"

        rule = @ir.rules.fetch(name)
        frame = IR::Frame.new(rule.params.zip(args).to_h, skipping && !rule.token, {})
        return Native.peg_run(self, rule.body, pos, frame) unless rule.memo

        key = [name, pos, args, skipping, @probing, @layout.last]
        if @memo.key?(key)
          match, errors = @memo[key]
          @diagnostics.concat(errors)
          return match
        end

        # A recursive call at this position sees the longest successful prefix so far.
        seed = nil
        errors = []
        mark = @diagnostics.size
        loop do
          @memo[key] = [seed, errors]
          candidate = Native.peg_run(self, rule.body, pos, frame)
          added = @diagnostics.slice!(mark..)
          break unless candidate && (!seed || candidate.last > seed.last)
          seed = candidate
          errors = added
          break unless rule.recursive
        end
        @memo[key] = [seed, errors]
        @diagnostics.concat(errors)
        seed
      end

      # indent[e]: every line of e starts at the same column, right of the line that opens the block.
      # align[e]: e starts at the column of the enclosing block.
      def layout(name, pos, arg, skipping)
        col = column(pos)
        frame = IR::Frame.new(arg.args, skipping, {})
        if name == "align"
          want = @layout.empty? ? 1 : @layout.last[0]
          return expected(pos, "a line at column #{want}") unless col == want
          return Native.peg_run(self, arg.body, pos, frame)
        end
        outer = @layout.empty? ? indentation(pos) : @layout.last[0]
        return expected(pos, "indentation deeper than column #{outer}") unless col > outer
        @layout.push([col, pos])
        pushed = true
        Native.peg_run(self, arg.body, pos, frame)
      ensure
        @layout.pop if pushed
      end

      def line_start(pos) = pos.zero? ? 0 : (@text.byterindex("\n", pos - 1) || -1) + 1

      def column(pos)
        start = line_start(pos)
        @text.byteslice(start, pos - start).length + 1
      end

      # The indentation of the last line before pos that has a token
      def indentation(pos)
        i = pos - 1
        i -= 1 while i >= 0 && [9, 10, 13, 32].include?(@text.getbyte(i))
        return 1 if i.negative?
        start = line_start(i)
        start += 1 while [9, 32].include?(@text.getbyte(start))
        column(start)
      end

      # Inside indent[...], a token that starts a line must sit at the block's column.
      def aligned?(pos)
        return true if @layout.empty? || pos >= @text.bytesize || pos <= @layout.last[1]
        start = line_start(pos)
        return true unless @text.byteslice(start, pos - start).match?(/\A[ \t]*\z/)
        return true if @text.getbyte(pos) == 10 || @text.getbyte(pos) == 13
        column(pos) == @layout.last[0]
      end

      def skip(pos)
        pos = skip_trivia(pos)
        aligned?(pos) ? pos : expected(pos, "a line at column #{@layout.last[0]}")
      end

      def skip_trivia(pos)
        return pos unless @ir.skip
        frame = IR::Frame.new({}, false, {})
        probe do
          loop do
            match = Native.peg_run(self, @ir.skip, pos, frame)
            break unless match && match.last > pos
            pos = match.last
          end
        end
        pos
      end

      def probe
        farthest, expected, probing = @farthest, @expected, @probing
        @farthest, @expected, @probing = -1, [], true
        mark = @diagnostics.size
        catch(:abort) { yield }
      ensure
        @farthest, @expected, @probing = farthest, expected, probing
        @diagnostics.slice!(mark..) if @diagnostics.size > mark
      end

      def reference(ref, pos, frame)
        name, arguments = ref
        if (arg = frame.args[name])
          return Native.peg_run(self, arg.body, pos, IR::Frame.new(arg.args, frame.skip, {}))
        end
        args = arguments.map do |key, body|
          key ? frame.args.fetch(key) { IR::Argument.new(body, {}) } : IR::Argument.new(body, frame.args)
        end
        apply(name, pos, args, frame.skip)
      end

      def lookahead(body, pos, frame, positive)
        match = probe { Native.peg_run(self, body, pos, frame) }
        !!match == positive ? [nil, pos] : expected(pos, positive ? "positive lookahead to match" : "negative lookahead to succeed")
      end

      def optional(match, pos)
        match ? [Interp::Variant.new("Some", [match.first]), match.last] : [Interp::Variant.new("None", []), pos]
      end

      def recover(operand, pos, frame)
        body, label, args = operand
        match = Native.peg_run(self, body, pos, frame)
        return match if match
        sync, message, fallback = args.size == 1 ? [nil, args.first, nil] : args
        error(pos, action(message, frame, pos, pos), recover: !!sync)
        rule = [sync.value, []] if sync.type == :ident
        text = action(sync, frame, pos, pos) unless rule
        stop = pos
        while stop < @text.bytesize
          found = rule ? probe { reference(rule, stop, frame) } : @text.byteslice(stop, text.bytesize) == text
          break if found
          stop = character(nil, stop).last
        end
        value = action(fallback, frame, pos, stop)
        frame.labels[label] = value if label
        [value, stop]
      end

      def scan(regex, pos)
        @scanner.pos = pos
        value = @scanner.scan(regex)
        value ? [value, @scanner.pos] : expected(pos, regex.source)
      end

      def cover(site)
        PEG.coverage[site] = true if PEG.coverage
      end

      def keyword(literal, pos)
        if @text.byteslice(pos, literal.bytesize) == literal
          @scanner.pos = pos
          length = @scanner.match?(@ir.word)
          return [literal, pos + literal.bytesize] unless length && length > literal.bytesize
        end
        expected(pos, literal.inspect)
      end

      def character(range, pos)
        @scanner.pos = pos
        value = @scanner.getch
        return [value, @scanner.pos] if value && (!range || range.cover?(value))
        expected(pos, range ? range.inspect : "any character")
      end

      def action(expr, frame, start, stop)
        return expr.value if expr.type == :string
        span = start...stop
        @interp.evaluate(expr, frame.labels.merge("@span" => span, "@text" => @text.byteslice(span)))
      end

      def expected(pos, label)
        if pos > @farthest
          @farthest = pos
          @expected = []
        end
        @expected << label if pos == @farthest && !@expected.include?(label)
        nil
      end

      def error(pos, message, recover: false)
        @diagnostics << Diagnostic.new(code: "E0901", message: message, loc: pos...pos, source: @source)
        throw :abort unless recover
      end
    end
  end
end
