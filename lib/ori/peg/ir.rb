# frozen_string_literal: true

module Ori
  module PEG
    # Each compiled expression returns [value, byte offset] on success and nil on failure.
    class IR
      Rule = Data.define(:params, :token, :recursive, :memo, :body)
      Frame = Struct.new(:args, :skip, :labels, :cut)
      Argument = Data.define(:body, :args)
      attr_reader :rules, :skip

      def initialize(analysis)
        @regexes = analysis.regexes
        @skip = compile(analysis.skip) if analysis.skip
        @rules = analysis.rules.transform_values do |rule|
          params = (rule[3]&.children || []).map(&:value)
          recursive = analysis.left_recursive.include?(rule[2].value)
          token = rule.op == :token
          Rule.new(params, token, recursive, recursive || !rule[0].children.empty?, choice(rule[5], token))
        end
      end

      private

      def choice(node, token)
        alts = node.children.map { |alt| [alt[0].children.map { compile(_1) }, alt[1]] }
        lambda do |run, start, outer|
          alts.each do |items, action|
            frame = Frame.new(outer.args, outer.skip, {})
            mark = run.diagnostics.size
            pos = start
            match = nil
            items.each do |item|
              pos = run.skip(pos) if frame.skip
              match = item.call(run, pos, frame)
              break unless match
              pos = match.last
            end
            if match
              value = if action
                        run.action(action, frame, start, pos)
                      elsif token
                        run.text.byteslice(start...pos)
                      elsif items.one?
                        match.first
                      end
              return [value, pos]
            end
            throw :abort if frame.cut
            run.diagnostics.slice!(mark..) if run.diagnostics.size > mark
          end
          nil
        end
      end

      def compile(node)
        case node.type
        when :peg_choice then choice(node, false)
        when :peg_lit, :peg_char
          text = node[0].value
          ->(run, pos, _) { run.literal(text, pos) }
        when :peg_regex
          regex = @regexes.fetch(node)
          ->(run, pos, _) { run.scan(regex, pos, regex.source) }
        when :peg_range
          range = node[0].value..node[1].value
          ->(run, pos, _) { run.character(range, pos) }
        when :peg_ref
          reference(node[0].value, (node[1]&.children || []).map { argument(_1) })
        when :peg_label
          key = node[0].value
          item = compile(node[1])
          lambda do |run, pos, frame|
            match = item.call(run, pos, frame)
            frame.labels[key] = match.first if match
            match
          end
        when :peg_and, :peg_not
          item = compile(node[0])
          positive = node.type == :peg_and
          lambda do |run, pos, frame|
            match = run.probe { item.call(run, pos, frame) }
            !!match == positive ? [nil, pos] : run.expected(pos, positive ? "positive lookahead to match" : "negative lookahead to succeed")
          end
        when :peg_opt
          item = compile(node[0])
          lambda do |run, pos, frame|
            match = item.call(run, pos, frame)
            match ? [Interp::Variant.new("Some", [match.first]), match.last] : [Interp::Variant.new("None", []), pos]
          end
        when :peg_star, :peg_plus
          repeat(compile(node[0]), node.type == :peg_plus)
        when :peg_cut then ->(_, pos, frame) { frame.cut = true; [nil, pos] }
        when :peg_empty then ->(_, pos, _) { [nil, pos] }
        when :peg_else then recovery(node)
        end
      end

      def argument(node)
        body = compile(node)
        alt = node[0]
        ref = alt[0][0]
        if node.children.one? && !alt[1] && alt[0].children.one? && ref.type == :peg_ref && !ref[1]
          return ->(args) { args.fetch(ref[0].value) { Argument.new(body, {}) } }
        end
        ->(args) { Argument.new(body, args) }
      end

      def reference(name, arguments)
        lambda do |run, pos, frame|
          if (arg = frame.args[name])
            arg.body.call(run, pos, Frame.new(arg.args, frame.skip, {}))
          else
            args = arguments.map { _1.call(frame.args) }
            run.apply(name, pos, args, frame.skip)
          end
        end
      end

      def repeat(item, required)
        lambda do |run, pos, frame|
          values = []
          loop do
            start = frame.skip ? run.skip(pos) : pos
            match = item.call(run, start, frame)
            break unless match
            run.error(start, "repetition consumed no input") if match.last == start
            values << match.first
            pos = match.last
          end
          [values, pos] unless required && values.empty?
        end
      end

      def recovery(node)
        item = compile(node[0])
        label = node[0][0].value if node[0].type == :peg_label
        args = node[2].children
        sync, message, fallback = args.size == 1 ? [nil, args.first, nil] : args
        sync_rule = reference(sync.value, []) if sync&.type == :ident
        lambda do |run, pos, frame|
          match = item.call(run, pos, frame)
          return match if match
          description = run.action(message, frame, pos, pos)
          run.error(pos, description, recover: !!sync)
          text = run.action(sync, frame, pos, pos) unless sync_rule
          stop = pos
          while stop < run.text.bytesize
            found = run.probe { sync_rule ? sync_rule.call(run, stop, frame) : run.literal(text, stop) }
            break if found
            stop = run.character(nil, stop).last
          end
          value = run.action(fallback, frame, pos, stop)
          frame.labels[label] = value if label
          [value, stop]
        end
      end
    end
  end
end
