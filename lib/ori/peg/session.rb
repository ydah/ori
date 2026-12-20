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
      end

      def parse(name)
        match = catch(:abort) { apply(name, skip(0), [], true) }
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

        rule = @ir.rules.fetch(name)
        frame = IR::Frame.new(rule.params.zip(args).to_h, skipping && !rule.token, {})
        return rule.body.call(self, pos, frame) unless rule.memo

        key = [name, pos, args, skipping, @probing]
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
          candidate = rule.body.call(self, pos, frame)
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

      def skip(pos)
        return pos unless @ir.skip
        frame = IR::Frame.new({}, false, {})
        probe do
          loop do
            match = @ir.skip.call(self, pos, frame)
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

      def literal(value, pos)
        stop = pos + value.bytesize
        @text.byteslice(pos...stop) == value ? [value, stop] : expected(pos, value.inspect)
      end

      def scan(regex, pos, label)
        @scanner.pos = pos
        value = @scanner.scan(regex)
        value ? [value, @scanner.pos] : expected(pos, label)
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
