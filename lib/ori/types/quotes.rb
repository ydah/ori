# frozen_string_literal: true

module Ori
  module Types
    # Quasi-quotes (Grammar.rule`...${hole}...`) and rewrite declarations (design 10.3, 10.4)
    module Quotes
      include Unification
      private

      STRATEGIES = %w[BottomUp TopDown Innermost Once].freeze

      def builtin_rewriting
        strategy = type("Strategy")
        @constructors["Strategy"] = STRATEGIES.to_h { [_1, Scheme.new([], strategy)] }
      end

      # The type a quote builds: its rule's, or inside a rewrite the rewrite's type
      def quote_type(rule_node, n)
        if rule_node
          grammar, rule = rule_node[0], rule_node[1]
          grammar = grammar[0] if grammar.type == :ctor_path
          found = @grammars["grammar #{grammar.value}"]&.[](rule.value)
          return undefined(grammar) && ERROR unless @grammars.key?("grammar #{grammar.value}")
          return error(rule, "grammar #{grammar.value.split('::').last} has no rule `#{rule.value}`", "E0201") unless found
          return error(rule, "rules with parameters cannot be quoted") unless found.params.empty?
          return found.ret
        end
        return error(n, "a quote outside `rewrite` names its rule, as in Grammar.rule`...`") unless @rewrite_type
        @rewrite_type
      end

      def quote_expression(n)
        rule_node, lit = n.type == :quote_rule ? [n[0], n[1]] : [nil, n]
        t = quote_type(rule_node, n)
        lit.children.each_with_index { |part, i| i.odd? ? infer(part) : check_capture(part) }
        t
      end

      # A quote pattern matches by structure; its holes are patterns of any type.
      def quote_pattern(n, t, bindings)
        rule_node, lit = n.type == :quote_rule ? [n[0], n[1]] : [nil, n]
        unify(n, t, quote_type(rule_node, n))
        # A name in two holes matches equal trees there.
        lit.children.each_with_index do |part, i|
          next unless i.odd?
          own = {}
          pattern(part, Variable.new, own)
          own.each do |name, (id, t)|
            bindings.key?(name) ? unify(id, bindings[name].last, t) : bindings[name] = [id, t]
          end
        end
        @quoted = true
        nil
      end

      # Hygiene is only checked (design 10.3): a name written in quoted text that is also a local
      # variable where the quote is was likely meant as a hole.
      def check_capture(part)
        part.value.scan(/[A-Za-z_][A-Za-z0-9_]*/).uniq.each do |name|
          next unless @scopes.size > 1 && @scopes.drop(1).any? { _1.key?(name) }
          error(part, "the quote names `#{name}`, which is also a variable here; write ${#{name}} to use the variable", "W0310")
        end
      end

      def declare_rewrite(d)
        define(d[0], type("Rewrite", annotation(d[1])))
      end

      def check_rewrite(d)
        target = annotation(d[1])
        @rewrite_type = target
        unless @grammars.values.any? { |rules| rules.values.any? { _1.params.empty? && _1.ret.resolve == target } }
          error(d[1], "no grammar rule produces #{target}, so quotes cannot be read") if quotes?(d[2])
        end
        items(d[2]).each do |arm|
          scope do
            bind_pattern(arm[0], target)
            infer(arm[1], BOOL) if arm[1]
            infer(arm[2], target)
          end
        end
      ensure
        @rewrite_type = nil
      end

      def quotes?(node)
        return false unless node.is_a?(AST::Node)
        %i[quote_lit pat_quote].include?(node.type) || node.children.any? { quotes?(_1) }
      end
    end
  end
end
