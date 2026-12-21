# frozen_string_literal: true

require "strscan"

module Ori
  module PEG
    # Resource limits. A parse that reaches one stops with an E090x diagnostic, and the rest of the
    # input goes into an ERROR node. time is in seconds and off by default, so results do not depend
    # on the speed of the machine.
    Limits = Data.define(:steps, :memo, :depth, :events, :time) do
      def self.for(bytes, **overrides)
        new(steps: [1000 * bytes, 1_000_000].max, memo: [32 * bytes, 4096].max, depth: 10_000,
            events: [8 * bytes, 4096].max, time: nil, **overrides)
      end
    end

    class Session
      attr_reader :text, :diagnostics, :events, :steps, :reused, :source
      attr_writer :holes

      # The memo table of the first attempt, which an edit can carry into the next parse
      def memo = @first_memo || @memo

      # The columns of the enclosing indent[...] blocks, innermost last, with where each starts
      def columns = @layout

      # With tree: true the session also records events for the lossless syntax tree.
      # reference: true runs the Ruby machine instead of the C one.
      # memo: entries carried over from the parse before an edit; every rule is then memoized
      def initialize(ir, source, interp, trace = nil, tree: false, limits: nil, reference: false, memo: nil)
        @events = tree ? [] : nil
        @vm = reference ? ReferenceVM : Native
        @limits = limits || Limits.for(source.text.bytesize)
        @steps = 0
        @depth = 0
        # The input read since the innermost memoized rule started, for incremental parsing
        @lo = @hi = 0
        @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @limits.time if @limits.time
        @ir = ir
        @source = source
        @interp = interp
        @trace = trace
        @text = source.text
        @scanner = StringScanner.new(@text)
        @diagnostics = []
        @farthest = -1
        @expected = []
        @memo = memo || {}
        @memo_all = !memo.nil?
        @reused = 0
        # Columns required by enclosing indent[...] blocks, innermost last, with where each block starts
        @layout = []
      end

      # A failed parse runs again with automatic recovery, which leaves accepted input unchanged.
      def parse(name)
        match = attempt(name)
        return match if @diagnostics.empty? || !@ir.recovers? || @recovering || @stopped
        first = [match, @diagnostics, @events]
        @first_memo = @memo
        @recovering = true
        @memo, @diagnostics, @layout, @farthest, @expected = {}, [], [], -1, []
        @events = [] if @events
        match = attempt(name)
        return match if @recovered
        match, @diagnostics, @events = first
        match
      end

      def attempt(name)
        stopped = true
        match = catch(:limit) do
          result = catch(:abort) { apply(name, skip(0), [], !!@ir.skip) }
          stopped = false
          result
        rescue SystemStackError
          limit!("E0903", "the parse nested too deeply", [@farthest, 0].max)
        end
        if stopped
          @stopped = true
          return nil
        end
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
        @depth += 1
        limit!("E0903", "the parse nested more than #{@limits.depth} rules deep", pos) if @depth > @limits.depth
        limit!("E0905", "the parse took more than #{@limits.time} seconds", pos) if @deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) > @deadline
        return enter(name, pos, args, skipping) || (@holes && hole(name, pos)) unless @trace
        @trace << { event: "enter", rule: name, pos: pos, depth: @depth }
        match = enter(name, pos, args, skipping) || (@holes && hole(name, pos))
        @trace << { event: match ? "match" : "fail", rule: name, pos: pos, end: match&.last, depth: @depth }.compact
        match
      ensure
        @depth -= 1
      end

      def charge(steps, pos)
        @steps += steps
        limit!("E0901", "the parse took more than #{@limits.steps} steps", pos) if @steps > @limits.steps
      end

      def limit!(code, message, pos)
        @diagnostics << Diagnostic.new(code: code, message: message, loc: pos...pos, source: @source)
        throw :limit
      end

      # In a quote, a call of a rule that fails at a hole marker reads the hole instead.
      def hole(name, pos)
        rule = @ir.rules[name]
        return unless rule && !rule.token && @text.byteslice(pos, 3) == Interp::HOLE_OPEN
        close = @text.byteindex(Interp::HOLE_CLOSE, pos) or return
        index = @text.byteslice((pos + 3)...close).to_i
        stop = close + Interp::HOLE_CLOSE.bytesize
        [Interp::Hole.new(index), @ir.skip ? skip_trivia(stop) : stop]
      end

      def enter(name, pos, args, skipping)
        return character(nil, pos) if name == "any"
        if name == "eof"
          examine(pos, pos + 1)
          return pos == @text.bytesize ? [nil, pos] : expected(pos, "end of input")
        end
        return layout(name, pos, args.first, skipping) if name == "indent" || name == "align"

        rule = @ir.rules.fetch(name)
        return (@gll ||= GLL.new(self, @ir)).parse(name, pos, skipping) if rule.gll
        frame = IR::Frame.new(rule.params.zip(args).to_h, skipping && !rule.token, {})
        return run_rule(rule, pos, frame) { memoized(name, rule, pos, args, skipping, frame) } if rule.memo || @memo_all
        run_rule(rule, pos, frame) { @vm.peg_run(self, rule.body, pos, frame) }
      end

      # A rule becomes a node of the syntax tree, and a token rule a single token.
      def run_rule(rule, pos, frame)
        return yield unless @events
        start = @events.size
        limit!("E0904", "the parse recorded more than #{@limits.events} events", pos) if start > @limits.events
        @events << [:open, rule_name(rule)] unless rule.token
        match = yield
        if !match
          @events.slice!(start..)
        elsif rule.token
          @events.slice!(start..)
          @events << [:token, rule_name(rule), match.last - pos]
        else
          @events << [:close]
        end
        match
      end

      def rule_name(rule) = (@rule_names ||= @ir.rules.to_h { [_2, _1] }.compare_by_identity)[rule]

      def memoized(name, rule, pos, args, skipping, frame)
        key = [name, pos, args, skipping, @probing, @layout.last]
        if @memo.key?(key)
          match, errors, events, lo, hi, farthest, expected = @memo[key]
          @diagnostics.concat(errors)
          @events&.concat(events)
          examine(lo, hi) if lo
          expected&.each { expected(farthest, _1) }
          @reused += 1
          @trace&.<<({ event: "memo", rule: name, pos: pos, end: match&.last, depth: @depth }.compact)
          return match
        end

        outer = [@lo, @hi, @farthest, @expected]
        @lo = @hi = pos
        @farthest, @expected = -1, []
        # A recursive call at this position sees the longest successful prefix so far.
        seed = nil
        errors = []
        events = []
        mark = @diagnostics.size
        emark = @events&.size
        loop do
          @memo[key] = [seed, errors, events]
          candidate = @vm.peg_run(self, rule.body, pos, frame)
          added = @diagnostics.slice!(mark..)
          recorded = @events ? @events.slice!(emark..) : []
          break unless candidate && (!seed || candidate.last > seed.last)
          seed = candidate
          errors = added
          events = recorded
          break unless rule.recursive
        end
        # The farthest failure inside the rule is part of its result, for the error message.
        @memo[key] = [seed, errors, events, @lo, @hi, @farthest, @expected.dup]
        limit!("E0902", "the parse stored more than #{@limits.memo} memo entries", pos) if @memo.size > @limits.memo
        @diagnostics.concat(errors)
        @events&.concat(events) if seed
        seed
      ensure
        if outer
          inner = [@farthest, @expected]
          @lo = [outer[0], @lo].min
          @hi = [outer[1], @hi].max
          @farthest, @expected = outer[2], outer[3]
          inner[1].each { expected(inner[0], _1) }
        end
      end

      # indent[e]: every line of e starts at the same column, right of the line that opens the block.
      # align[e]: e starts at the column of the enclosing block.
      def layout(name, pos, arg, skipping)
        col = column(pos)
        frame = IR::Frame.new(arg.args, skipping, {})
        if name == "align"
          want = @layout.empty? ? 1 : @layout.last[0]
          return expected(pos, "a line at column #{want}") unless col == want
          return @vm.peg_run(self, arg.body, pos, frame)
        end
        outer = @layout.empty? ? indentation(pos) : @layout.last[0]
        return expected(pos, "indentation deeper than column #{outer}") unless col > outer
        @layout.push([col, pos])
        pushed = true
        @vm.peg_run(self, arg.body, pos, frame)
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
        mark = @events&.size
        pos = skip_trivia(pos)
        return pos if aligned?(pos)
        @events&.slice!(mark..)
        expected(pos, "a line at column #{@layout.last[0]}")
      end

      def skip_trivia(pos)
        return pos unless @ir.skip
        pieces = []
        frame = IR::Frame.new({}, false, {})
        probe do
          loop do
            mark = @events&.size
            match = @vm.peg_run(self, @ir.skip, pos, frame)
            break unless match && match.last > pos
            pieces.concat(@events[mark..].select { _1.first == :token }) if @events
            pos = match.last
          end
        end
        at = pos - pieces.sum(&:last)
        pieces.each do |_, kind, width|
          @events << [:trivia, trivia_kind(kind, at, width), width]
          at += width
        end
        pos
      end

      # Trivia matched by a token rule keeps the rule's name.
      def trivia_kind(kind, pos, width)
        return kind if @ir.rules[kind]&.token
        @text.byteslice(pos, width).match?(/\A\s+\z/) ? "whitespace" : "trivia"
      end

      def probe
        farthest, expected, probing = @farthest, @expected, @probing
        @farthest, @expected, @probing = -1, [], true
        mark = @diagnostics.size
        emark = @events&.size
        catch(:abort) { yield }
      ensure
        @farthest, @expected, @probing = farthest, expected, probing
        @diagnostics.slice!(mark..) if @diagnostics.size > mark
        @events&.slice!(emark..)
      end

      def reference(ref, pos, frame)
        name, arguments = ref
        if (arg = frame.args[name])
          return @vm.peg_run(self, arg.body, pos, IR::Frame.new(arg.args, frame.skip, {}))
        end
        args = arguments.map do |key, body|
          key ? frame.args.fetch(key) { IR::Argument.new(body, {}) } : IR::Argument.new(body, frame.args)
        end
        apply(name, pos, args, frame.skip)
      end

      def lookahead(body, pos, frame, positive)
        match = probe { @vm.peg_run(self, body, pos, frame) }
        !!match == positive ? [nil, pos] : expected(pos, positive ? "positive lookahead to match" : "negative lookahead to succeed")
      end

      def optional(match, pos)
        match ? [Interp::Variant.new("Some", [match.first]), match.last] : [Interp::Variant.new("None", []), pos]
      end

      def recover(operand, pos, frame)
        body, label, args = operand
        match = @vm.peg_run(self, body, pos, frame)
        return match if match
        sync, message, fallback = args.size == 1 ? [nil, args.first, nil] : args
        error(pos, action(message, frame, pos, pos), recover: !!sync)
        @trace&.<<({ event: "label", label: label, pos: pos, message: @diagnostics.last&.message, depth: @depth }.compact)
        rule = [sync.value, []] if sync.type == :ident
        text = action(sync, frame, pos, pos) unless rule
        stop = pos
        while stop < @text.bytesize
          found = rule ? probe { reference(rule, stop, frame) } : @text.byteslice(stop, text.bytesize) == text
          break if found
          stop = next_char(stop)
        end
        value = action(fallback, frame, pos, stop)
        frame.labels[label] = value if label
        # The expected element is missing, and the skipped input becomes an ERROR node.
        if @events
          @events << [:missing, label || "expected", 0]
          @events.push([:open, "ERROR"], [:token, "skipped", stop - pos], [:close]) if stop > pos
        end
        [value, stop]
      end

      def auto_recover(operand, pos, frame, start)
        body, label, auto = operand
        match = @vm.peg_run(self, body, pos, frame)
        return match if match || !@recovering || @probing
        # One error for a run of missing elements at the same place
        unless @diagnostics.last&.loc&.begin == pos
          labels = []
          if auto.opener && (at = @text.byteindex(auto.opener, start)) && at < pos
            labels << [at...(at + auto.opener.bytesize), "`#{auto.opener}` opened here"]
          end
          @recovered = true
          notes = auto.missing ? ["help: insert `#{auto.missing}`"] : []
          @diagnostics << Diagnostic.new(code: "E0910", message: auto.message, loc: pos...pos, source: @source,
                                         labels: labels, notes: notes)
        end
        stop = pos
        stop = next_char(stop) until auto.sync.empty? || stop >= @text.bytesize || follows?(auto.sync, stop)
        @trace&.<<({ event: "recover", message: auto.message, pos: pos, end: stop, depth: @depth })
        frame.labels[label] = nil if label
        if @events
          @events << [:missing, label || "expected", 0]
          @events.push([:open, "ERROR"], [:token, "skipped", stop - pos], [:close]) if stop > pos
        end
        [nil, stop]
      end

      # A repetition, which in a recovering parse skips input that neither repeats nor follows it
      def repeat(operand, pos, frame)
        body, plus, auto = operand
        values = []
        loop do
          mark = @events&.size
          at = frame.skip ? skip(pos) : pos
          match = at && @vm.peg_run(self, body, at, frame)
          if match
            error(at, "repetition consumed no input") if match.last <= at
            values << match.first
            pos = match.last
            next
          end
          @events&.slice!(mark..)
          break if !@recovering || @probing || follows?(auto.sync, pos)
          start = probe { skip_trivia(pos) }
          break if start >= @text.bytesize
          pos = skip_trivia(pos)
          stop = next_char(start)
          stop = next_char(stop) until stop >= @text.bytesize || follows?(auto.sync, stop) || probe { resumes?(body, stop, frame) }
          # Report where the repetition failed, as a parse without recovery would.
          at, message = @farthest >= start ? [@farthest, "expected #{@expected.join(' or ')}"] : [start, "unexpected input"]
          unless @diagnostics.last&.loc&.begin == at
            @diagnostics << Diagnostic.new(code: "E0910", message: message, loc: at...at, source: @source)
          end
          @recovered = true
          @events.push([:open, "ERROR"], [:token, "skipped", stop - start], [:close]) if @events
          pos = stop
        end
        return expected(pos, "repetition") if plus && values.empty?
        [values, pos]
      end

      def resumes?(body, pos, frame)
        at = frame.skip ? skip(pos) : pos
        match = at && @vm.peg_run(self, body, at, frame)
        match && match.last > at
      end

      def follows?(sync, pos)
        at = probe { skip_trivia(pos) }
        sync.any? do |start|
          case start
          in :eof then at >= @text.bytesize
          in String then @text.byteslice(at, start.bytesize) == start
          in [:rule, name] then probe { apply(name, at, [], false) }
          in [:regex, pattern] then !pattern.match(@text, at)[0].nil?
          end
        end
      end

      def next_char(pos) = pos + (@text.byteslice(pos, 4).force_encoding(Encoding::UTF_8).scrub[0] || " ").bytesize

      def scan(pattern, pos)
        stop, lo, hi = pattern.match(@text, pos)
        examine(lo, hi)
        return expected(pos, pattern.source) unless stop
        @events << [:token, "regex", stop - pos] if @events
        [@text.byteslice(pos...stop), stop]
      end

      # Widen the input that the innermost memoized rule depends on.
      def examine(lo, hi)
        @lo = lo if lo < @lo
        @hi = hi if hi > @hi
      end

      def cover(site)
        PEG.coverage[site] = true if PEG.coverage
      end

      def keyword(literal, pos)
        examine(pos, pos + literal.bytesize + 1)
        if @text.byteslice(pos, literal.bytesize) == literal
          stop, lo, hi = @ir.word.match(@text, pos)
          examine(lo, hi)
          unless stop && stop - pos > literal.bytesize
            @events << [:token, literal, literal.bytesize] if @events
            return [literal, pos + literal.bytesize]
          end
        end
        expected(pos, literal.inspect)
      end

      def character(range, pos)
        examine(pos, pos + 5)
        @scanner.pos = pos
        value = @scanner.getch
        if value && (!range || range.cover?(value))
          @events << [:token, "char", @scanner.pos - pos] if @events
          return [value, @scanner.pos]
        end
        expected(pos, range ? range.inspect : "any character")
      end

      def action(expr, frame, start, stop)
        return expr.value if expr.type == :string
        span = start...stop
        @interp.evaluate(expr, frame.labels.merge("@span" => span, "@text" => @text.byteslice(span)))
      rescue StandardError
        # After recovery an action may see a missing value; the parse has already failed.
        raise unless @recovering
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
        @diagnostics << Diagnostic.new(code: "E0910", message: message, loc: pos...pos, source: @source)
        throw :abort unless recover
      end
    end
  end
end
