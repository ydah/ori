# frozen_string_literal: true

module Ori
  module PEG
    class IR
      Rule = Data.define(:params, :token, :recursive, :memo, :body, :gll)
      Frame = Struct.new(:args, :skip, :labels, :cut) do
        def branch = Frame.new(args, skip, {})
      end
      Argument = Data.define(:body, :args)
      Program = Data.define(:code, :operands) do
        def emit(op, operand = nil)
          code << op
          operands << operand
        end
      end
      attr_reader :rules, :skip

      attr_reader :word, :analysis

      # Whether a failed parse can be repeated with automatic recovery
      def recovers? = !@auto.empty?

      # Whether a parse can reuse memo entries after an edit
      def incremental? = @incremental

      def self.position_free?(node)
        return true unless node.is_a?(AST::Node)
        return false if node.type == :magic && node.value == "span"
        return false if node.type == :peg_ref && %w[indent align].include?(node[0].value)
        node.children.all? { position_free?(_1) }
      end

      def initialize(analysis)
        @regexes = analysis.regexes
        @analysis = analysis
        @word = analysis.word_pattern
        @auto = analysis.auto_labels
        @incremental = analysis.gll.empty? && analysis.rules.values.all? { IR.position_free?(_1) }
        @coverage = PEG.coverage
        @skip = compile(analysis.skip) if analysis.skip
        @rules = analysis.rules.transform_values do |rule|
          params = (rule[3]&.children || []).map(&:value)
          recursive = analysis.left_recursive.include?(rule[2].value)
          token = rule.op == :token
          memo = recursive || rule[0].children.any? { _1[0].value == "memo" }
          Rule.new(params, token, recursive, memo, compile(rule[5], token, rule), analysis.gll.include?(rule[2].value))
        end
      end

      private

      def compile(node, token = @token, rule = nil)
        outer, @token = @token, token
        program = Program.new("".b, [])
        if node.type == :peg_choice
          node.children.each_with_index do |alt, index|
            branch = program.code.bytesize
            program.emit("|")
            alt[0].children.each do |item|
              # A nested indent[...] starts right of the enclosing block, so skip without checking alignment.
              program.emit(layout?(item) ? "s" : "S") if @skip && !token
              if (auto = @auto[item]) && auto.repeat
                inner = item.type == :peg_label ? item[1] : item
                program.emit("W", [compile(inner[0]), inner.type == :peg_plus, auto])
                program.emit("=", item[0].value) if item.type == :peg_label
              elsif auto
                label = item[0].value if item.type == :peg_label
                program.emit("H", [compile(item), label, auto])
              else
                emit(program, item)
              end
            end
            if alt[1]
              program.emit("A", alt[1])
            elsif token
              program.emit("T")
            elsif !alt[0].children.one?
              program.emit("U")
            end
            if @coverage && rule
              site = [rule, index].freeze
              @coverage[site] ||= false
              program.emit("V", site)
            end
            program.emit(".")
            program.operands[branch] = program.code.bytesize
          end
        else
          emit(program, node)
          program.emit(".")
        end
        program.code.freeze
        program.operands.freeze
        program
      ensure
        @token = outer
      end

      def emit(program, node)
        case node.type
        when :peg_choice then program.emit("(", compile(node))
        when :peg_lit, :peg_char
          # With an @word rule, keywords such as "in" must not match the start of "index".
          if !@token && node.type == :peg_lit && @analysis.keyword?(node[0].value)
            program.emit("K", node[0].value)
          else
            program.emit("L", node[0].value)
          end
        when :peg_regex then program.emit("R", @regexes.fetch(node))
        when :peg_range then program.emit("-", node[0].value..node[1].value)
        when :peg_ref
          args = (node[1]&.children || []).map { argument(_1) }
          program.emit("C", [node[0].value, args])
        when :peg_label
          emit(program, node[1])
          program.emit("=", node[0].value)
        when :peg_and then program.emit("&", compile(node[0]))
        when :peg_not then program.emit("!", compile(node[0]))
        when :peg_opt then program.emit("?", compile(node[0]))
        when :peg_star then program.emit("*", compile(node[0]))
        when :peg_plus then program.emit("+", compile(node[0]))
        when :peg_cut then program.emit("^")
        when :peg_empty then program.emit("U")
        when :peg_else
          label = node[0][0].value if node[0].type == :peg_label
          program.emit("E", [compile(node[0]), label, node[2].children])
        else raise ArgumentError, "unknown grammar element `#{node.type}`"
        end
      end

      def layout?(item)
        item = item[1] if item.type == :peg_label
        item.type == :peg_ref && item[0].value == "indent"
      end

      def argument(node)
        alt = node[0]
        ref = alt[0][0]
        if node.children.one? && !alt[1] && alt[0].children.one? && ref.type == :peg_ref && !ref[1]
          name = ref[0].value
        end
        [name, compile(node)]
      end
    end
  end
end
