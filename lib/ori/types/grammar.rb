# frozen_string_literal: true

module Ori
  module Types
    module Grammar
      include Unification
      private

      Rule = Data.define(:decl, :params, :ret, :public)

      def declare_grammar(d)
        duplicate(d[0]) if @arities.key?(d[0].value)
        name = "grammar #{d[0].value}"
        define(d[0], type(name))
        @grammars[name] = {}
        items(d[1]).each do |r|
          next unless r.type == :rule_decl
          ret = r[4] ? annotation(r[4]) : Variable.new
          @grammars[name][r[2].value] = Rule.new(r, items(r[3]).map(&:value), ret, !!r[1])
        end
      end

      def check_grammar(d)
        @rules = @grammars.fetch("grammar #{d[0].value}")
        @active = {}
        @checked = {}
        @rules.each_value { check_rule(_1, []) if _1.params.empty? }
        @rules.each_value { check_rule(_1, []) unless @checked[_1] }
        items(d[1]).each { peg(_1[0], {}) if _1.type == :skip_decl }
      end

      def check_rule(rule, args)
        return @active[rule] if @active[rule]
        return rule.ret if rule.params.empty? && @checked[rule]
        # Each use of a parameterized rule may receive different element types.
        ret = rule.params.any? && !rule.decl[4] ? Variable.new : rule.ret
        @active[rule] = ret
        @checked[rule] = true
        params = rule.params.zip(args).to_h.transform_values { _1 || Variable.new }
        outer = @scopes
        @scopes = [outer.first]
        peg_choice(rule.decl[5], params, ret, rule.decl.op == :token)
        @scopes = outer
        @active.delete(rule)
        ret
      end

      def peg_choice(n, params, ret, token = false)
        n.children.each do |alt|
          scope do
            @scopes.last["@span"] = Binding.new(SPAN, false)
            @scopes.last["@text"] = Binding.new(STRING, false)
            parts = items(alt[0]).map { peg(_1, params) }
            if alt[1]
              infer(alt[1], ret)
            elsif token
              unify(alt, ret, STRING)
            elsif parts.one?
              unify(alt, ret, parts.first)
            else
              unify(alt, ret, UNIT)
            end
          end
        end
        ret
      end

      def peg(n, params)
        case n.type
        when :peg_choice then peg_choice(n, params, Variable.new)
        when :peg_label
          t = peg(n[1], params)
          @scopes.last[n[0].value] = Binding.new(t, false)
          t
        when :peg_ref
          name = n[0].value
          return UNIT if name == "eof"
          return STRING if name == "any"
          return peg(n[1][0], params) if %w[indent align].include?(name) && n[1]&.children&.one?
          return params[name] if params.key?(name)
          args = items(n[1]).map { peg(_1, params) }
          @rules[name] ? check_rule(@rules[name], args) : ERROR
        when :peg_opt then option(peg(n[0], params))
        when :peg_star, :peg_plus then list(peg(n[0], params))
        when :peg_empty, :peg_cut then UNIT
        when :peg_and, :peg_not then peg(n[0], params); UNIT
        when :peg_else
          t = peg(n[0], params)
          args = items(n[2])
          if n[1].value == "recover"
            infer(args[0], STRING) if args[0] && !%i[ident char].include?(args[0].type)
            infer(args[1], STRING) if args[1]
            infer(args[2], t) if args[2]
          elsif args.first
            infer(args.first, STRING)
          end
          t
        else STRING
        end
      end
    end
  end
end
