# frozen_string_literal: true

module Ori
  module PEG
    # Generalized parsing for rules marked @backend(gll), in the style of GLL (Scott and
    # Johnstone) and Johnson's memoized continuations: each rule call at a position runs once, and
    # every way it ends is passed to every caller, so left recursion and ambiguity are fine. The
    # result is a shared packed parse forest: one node per (rule, start, end), holding every
    # derivation of that span. Tokens, skip and lookahead run on the PEG session.
    #
    # Declarations narrow the forest: precedence blocks already expand to unambiguous rules,
    # @reject(...) drops a rule's spans that another rule or literal matches exactly, and
    # @not_followed_by(...) drops spans followed by a rule or literal. What is still ambiguous
    # becomes an AMBIGUOUS node with a diagnostic that lists each interpretation.
    #
    # ponytail: continuations recurse on the Ruby stack, so very long inputs stop with E0903;
    # an explicit descriptor queue would lift that.
    class GLL
      # A span of a rule; alts holds [alternative, items] for each derivation.
      Node = Struct.new(:rule, :start, :stop, :alts)
      Leaf = Data.define(:kind, :start, :stop, :value)
      Skip = Data.define(:start, :stop)
      Entry = Struct.new(:ends, :conts)
      Context = Data.define(:skip, :layout, :env)
      # Interpretations listed in a diagnostic
      SHOWN = 8

      def initialize(session, ir)
        @session = session
        @ir = ir
        @analysis = ir.analysis
        @text = session.text
        @memo = {}
        @skips = {}
      end

      # Parses rule name at pos as the PEG session would call it; returns [value, end] and records
      # the syntax tree events of the chosen derivation.
      def parse(name, pos, skipping)
        mark = @session.events&.size
        roots = {}
        call(name, {}, pos, Context.new(skipping, @session.columns.dup.freeze, {})) { |stop, node| roots[stop] = node }
        @session.events&.slice!(mark..)
        return nil if roots.empty?
        node = roots[roots.keys.max]
        report_ambiguities(node)
        emit(node) if @session.events
        [value(node), node.stop]
      end

      private

      def rule(name) = @analysis.rules.fetch(name)

      def token?(name) = rule(name).op == :token

      def alternatives(body)
        return body.children.map { [_1, _1[0].children] } if body.type == :peg_choice
        [[nil, [body]]]
      end

      def env_key(env) = env.map { |name, (node, outer)| [name, node.object_id, env_key(outer)] }

      # Calls k with each (end, node) of the rule at pos, now or when found later.
      def call(name, env, pos, ctx, &k)
        key = [name, env_key(env), pos, ctx.skip, ctx.layout]
        if (entry = @memo[key])
          entry.conts << k
          entry.ends.values.each { k.(_1.stop, _1) }
          return
        end
        entry = @memo[key] = Entry.new({}, [k])
        inner = Context.new(ctx.skip && !token?(name), ctx.layout, env)
        alternatives(rule(name)[5]).each do |alt, items|
          sequence(items, 0, pos, inner, nil) do |stop, acc|
            next unless allowed?(name, pos, stop, ctx)
            if (node = entry.ends[stop])
              node.alts << [alt, list(acc)]
            else
              node = entry.ends[stop] = Node.new(name, pos, stop, [[alt, list(acc)]])
              i = 0
              while i < entry.conts.size
                entry.conts[i].(stop, node)
                i += 1
              end
            end
          end
        end
      end

      def list(acc)
        out = []
        while acc
          out << acc[0]
          acc = acc[1]
        end
        out.reverse
      end

      def sequence(items, i, pos, ctx, acc, &k)
        return k.(pos, acc) if i == items.size
        item = items[i]
        at = pos
        if ctx.skip
          at = layout?(item) ? skip_trivia(pos) : skip(pos, ctx.layout)
          return unless at
          acc = [Skip.new(pos, at), acc] if at > pos
        end
        expression(item, at, ctx) { |stop, d| sequence(items, i + 1, stop, ctx, [d, acc], &k) }
      end

      def layout?(item)
        item = item[1] if item.type == :peg_label
        item.type == :peg_ref && item[0].value == "indent"
      end

      def expression(node, pos, ctx, &k)
        @session.charge(1, pos)
        case node.type
        when :peg_choice
          alternatives(node).each do |alt, items|
            sequence(items, 0, pos, ctx, nil) { |stop, acc| k.(stop, [:group, alt, list(acc), pos, stop]) }
          end
        when :peg_seq then sequence(node.children, 0, pos, ctx, nil) { |stop, acc| k.(stop, [:group, nil, list(acc), pos, stop]) }
        when :peg_lit, :peg_char then literal(node[0].value, pos, &k)
        when :peg_regex then leaf(@session.scan(@analysis.regexes.fetch(node), pos), "regex", pos, &k)
        when :peg_range then leaf(@session.character(node[0].value..node[1].value, pos), "char", pos, &k)
        when :peg_ref then reference(node, pos, ctx, &k)
        when :peg_label then expression(node[1], pos, ctx) { |stop, d| k.(stop, [:label, node[0].value, d]) }
        when :peg_and, :peg_not
          found = @session.probe { ends(node[0], pos, ctx).any? }
          positive = node.type == :peg_and
          return k.(pos, [:none]) if found == positive
          @session.expected(pos, positive ? "positive lookahead to match" : "negative lookahead to succeed")
        when :peg_opt
          k.(pos, [:opt, nil])
          expression(node[0], pos, ctx) { |stop, d| k.(stop, [:opt, d]) if stop > pos }
        when :peg_star, :peg_plus then repeat(node[0], pos, ctx, [], node.type == :peg_plus, &k)
        when :peg_cut, :peg_empty then k.(pos, [:none])
        when :peg_else then expression(node[0], pos, ctx, &k)
        else raise ArgumentError, "unknown grammar element `#{node.type}`"
        end
      end

      def ends(node, pos, ctx)
        found = []
        expression(node, pos, ctx) { |stop, _| found << stop }
        found
      end

      def repeat(body, pos, ctx, done, plus, &k)
        k.(pos, [:rep, done]) unless plus && done.empty?
        at = ctx.skip ? skip(pos, ctx.layout) : pos
        return unless at
        expression(body, at, ctx) do |stop, d|
          next unless stop > at
          repeat(body, stop, ctx, done + (at > pos ? [Skip.new(pos, at), d] : [d]), false, &k)
        end
      end

      def literal(text, pos, &k)
        if @analysis.keyword?(text)
          leaf(@session.keyword(text, pos), text, pos, &k)
        elsif @text.byteslice(pos, text.bytesize) == text
          k.(pos + text.bytesize, Leaf.new(text, pos, pos + text.bytesize, text))
        else
          @session.expected(pos, text.inspect)
        end
      end

      def leaf(match, kind, pos)
        yield match.last, Leaf.new(kind, pos, match.last, match.first) if match
      end

      def reference(node, pos, ctx, &k)
        name = node[0].value
        arguments = node[1]&.children || []
        if (bound = ctx.env[name])
          arg, env = bound
          return expression(arg, pos, ctx.with(env: env)) { |stop, d| k.(stop, [:param, d]) }
        end
        case name
        when "any" then return leaf(@session.character(nil, pos), "char", pos, &k)
        when "eof" then return pos == @text.bytesize ? k.(pos, [:none]) : @session.expected(pos, "end of input")
        when "indent", "align" then return layout(name, arguments.first, pos, ctx, &k)
        end
        if token?(name)
          match = @session.apply(name, pos, [], false)
          return unless match && allowed?(name, pos, match.last, ctx)
          return k.(match.last, Leaf.new(name, pos, match.last, match.first))
        end
        params = (rule(name)[3]&.children || []).map(&:value)
        env = params.zip(arguments).to_h do |param, arg|
          ref = argument_ref(arg)
          [param, ref && ctx.env[ref] ? ctx.env[ref] : [arg, ref ? {} : ctx.env]]
        end
        call(name, env, pos, ctx, &k)
      end

      # The rule a bare argument names
      def argument_ref(arg)
        alt = arg[0]
        ref = alt[0][0]
        ref[0].value if arg.children.one? && !alt[1] && alt[0].children.one? && ref.type == :peg_ref && !ref[1]
      end

      # indent[e] and align[e] keep the column rules of the PEG session (6.5).
      def layout(name, arg, pos, ctx, &k)
        col = @session.column(pos)
        if name == "align"
          want = ctx.layout.empty? ? 1 : ctx.layout.last[0]
          return @session.expected(pos, "a line at column #{want}") unless col == want
          return expression(arg, pos, ctx) { |stop, d| k.(stop, [:param, d]) }
        end
        outer = ctx.layout.empty? ? @session.indentation(pos) : ctx.layout.last[0]
        return @session.expected(pos, "indentation deeper than column #{outer}") unless col > outer
        inner = ctx.with(layout: (ctx.layout + [[col, pos]]).freeze)
        expression(arg, pos, inner) { |stop, d| k.(stop, [:param, d]) }
      end

      def skip_trivia(pos) = @skips[pos] ||= @session.skip_trivia(pos)

      def skip(pos, layout)
        at = skip_trivia(pos)
        return at if aligned?(at, layout)
        @session.expected(at, "a line at column #{layout.last[0]}")
      end

      def aligned?(pos, layout)
        return true if layout.empty? || pos >= @text.bytesize || pos <= layout.last[1]
        start = @session.line_start(pos)
        return true unless @text.byteslice(start, pos - start).match?(/\A[ \t]*\z/)
        return true if @text.getbyte(pos) == 10 || @text.getbyte(pos) == 13
        @session.column(pos) == layout.last[0]
      end

      # ---- disambiguation ----

      def allowed?(name, start, stop, ctx)
        attrs = rule(name)[0].children
        attrs.each do |attr|
          args = attr[1]&.children || []
          case attr[0].value
          when "reject" then return false if args.any? { matches?(_1, start, ctx) == stop }
          when "not_followed_by" then return false if args.any? { matches?(_1, stop, ctx) }
          end
        end
        true
      end

      # The end of the longest match of a literal or rule at pos, or nil
      def matches?(arg, pos, ctx)
        return (@text.byteslice(pos, arg.value.bytesize) == arg.value ? pos + arg.value.bytesize : nil) if arg.type == :string
        name = arg.value
        return @session.probe { @session.apply(name, pos, [], false) }&.last if token?(name)
        found = []
        @session.probe { call(name, {}, pos, Context.new(false, ctx.layout, {})) { |stop, _| found << stop } }
        found.max
      end

      # Each outermost ambiguous span gets one diagnostic that counts and lists whole
      # interpretations, nested ambiguities included.
      def report_ambiguities(root)
        seen = {}.compare_by_identity
        stack = [root]
        until stack.empty?
          d = stack.pop
          next if seen[d]
          seen[d] = true
          case d
          when Node
            next ambiguity(d) if d.alts.size > 1
            stack.concat(d.alts.first[1])
          when Array then stack.concat(d.grep(Node) + d.grep(Array))
          end
        end
      end

      def ambiguity(node)
        count = count(node, {}.compare_by_identity, {}.compare_by_identity)
        shown = trees(node, {}.compare_by_identity)
        more = count > shown.size ? ["and #{count - shown.size} more"] : []
        @session.diagnostics << Diagnostic.new(
          code: "E0920", loc: node.start...node.stop, source: @session.source,
          message: "the input is ambiguous: rule `#{kind(node.rule)}` has #{count} interpretations here",
          notes: shown.each_with_index.map { |text, i| "interpretation #{i + 1}: #{text}" } + more
        )
      end

      def kind(name) = name.sub(/__\w+\z/, "")

      # Derivations that lead back to a node being counted are cycles, which add no tree.
      def count(d, memo, active)
        case d
        when Node
          return memo[d] if memo.key?(d)
          return 0 if active[d]
          active[d] = true
          total = d.alts.sum { |_, items| items.map { count(_1, memo, active) }.inject(1, :*) }
          active.delete(d)
          memo[d] = total
        when Array then parts(d).map { count(_1, memo, active) }.inject(1, :*)
        else 1
        end
      end

      def parts(d)
        case d.first
        when :label, :param then [d.last]
        when :opt then d[1] ? [d[1]] : []
        when :rep then d[1]
        when :group then d[2]
        else []
        end
      end

      # Up to SHOWN interpretations as text, such as (expr (expr 1 + 2) + 3)
      def trees(d, active)
        case d
        when Node
          return [] if active[d]
          active[d] = true
          shown = d.alts.flat_map do |_, items|
            combine(items, active).map { |words| words.one? ? words.first : "(#{kind(d.rule)} #{words.join(' ')})" }
          end
          active.delete(d)
          shown.first(SHOWN)
        when Leaf then [@text.byteslice(d.start...d.stop)]
        when Skip then [nil]
        when Array then combine(parts(d), active).map { _1.empty? ? nil : _1.join(" ") }
        end
      end

      def combine(items, active)
        items.inject([[]]) do |acc, item|
          acc.flat_map { |words| trees(item, active).map { words + [_1].compact } }.first(SHOWN)
        end
      end

      # ---- the chosen tree ----

      def emit(d)
        events = @session.events
        case d
        when Node
          ambiguous = d.alts.size > 1
          events << [:open, "AMBIGUOUS"] if ambiguous
          events << [:open, d.rule]
          d.alts.first[1].each { emit(_1) }
          events << [:close]
          events << [:close] if ambiguous
        when Leaf then events << [:token, d.kind, d.stop - d.start]
        when Skip then @session.skip_trivia(d.start)
        when Array
          case d.first
          when :label, :param then emit(d[2] || d[1])
          when :opt then emit(d[1]) if d[1]
          when :rep then d[1].each { emit(_1) }
          when :group then d[2].each { emit(_1) }
          end
        end
      end

      def value(d)
        case d
        when Node
          alt, items = d.alts.first
          alternative_value(alt, items, d.start, d.stop, token?(d.rule))
        when Leaf then d.value
        when Array
          case d.first
          when :label then value(d[2])
          when :param then value(d[1])
          when :opt then d[1] ? Interp::Variant.new("Some", [value(d[1])]) : Interp::Variant.new("None", [])
          when :rep then d[1].reject { _1.is_a?(Skip) }.map { value(_1) }
          when :group then alternative_value(d[1], d[2], d[3], d[4], false)
          end
        end
      end

      def alternative_value(alt, items, start, stop, token)
        items = items.reject { _1.is_a?(Skip) }
        labels = {}
        items.each { labels[_1[1]] = value(_1[2]) if _1.is_a?(Array) && _1.first == :label }
        return @session.action(alt[1], IR::Frame.new({}, false, labels), start, stop) if alt&.[](1)
        return @text.byteslice(start...stop) if token
        items.one? ? value(items.first) : nil
      end
    end
  end
end
