# frozen_string_literal: true

module Ori
  module PEG
    # Normalizes grammar blocks before name resolution and type checking.
    #   expand:  per module, turns precedence blocks and #Label alternatives into ordinary rules and
    #            actions, and generates the syntax tree enums of @ast grammars.
    #   inherit: after linking, copies the rules of parent grammars into grammars that use `extends`.
    module GIR
      KNOWN_ATTRIBUTES = %w[memo override expect word doc manual_recovery highlight symbol fold scope def ref
                            backend tight reject not_followed_by].freeze
      LEVEL_KINDS = %w[left right nonassoc prefix postfix].freeze

      module_function

      def node(type, children = [], loc = 0...0, op: nil, value: nil)
        AST::Node.new(type, op, value, children.freeze, loc)
      end

      def ident(name, loc, type = :ident) = node(type, [], loc, value: name)

      def expand(ast, source, errors)
        children = ast.children.flat_map do |top|
          decl = top.decl
          next [top] unless decl.type == :grammar_decl
          Expander.new(decl, source, errors, top.attributes.any? { _1[0].value == "ast" }, top.public?).run(top)
        end
        ast.with(children: children.freeze)
      end

      # Replace the declaration inside pub and attribute wrappers.
      def rewrap(top, decl)
        case top.type
        when :attributed then top.with(children: [top[0], rewrap(top[1], decl)].freeze)
        when :pub then top.with(children: [rewrap(top[0], decl)].freeze)
        else decl
        end
      end

      class Expander
        def initialize(decl, source, errors, ast, public)
          @decl, @source, @errors, @ast, @public = decl, source, errors, ast, public
          @rules = decl[1].children.select { _1.type == :rule_decl }.to_h { [_1[2].value, _1] }
        end

        def run(top)
          items = @decl[1].children.flat_map { _1.type == :rule_decl ? expand_rule(_1) : [_1] }
          enums = @ast ? generate(items) : []
          items = items.map { |r| r.type == :rule_decl && @types&.key?(r[2].value) ? typed(r) : r }
          grammar = @decl.with(children: [@decl[0], @decl[1].with(children: items.freeze), @decl[2]].freeze)
          # Syntax tree types compare, hash and print by structure (design 10.6).
          derive = GIR.node(:attribute, [GIR.ident("derive", @decl.loc, :magic),
                                         GIR.node(:list, %w[Eq Hash Show].map { GIR.ident(_1, @decl.loc, :const) }, @decl.loc)], @decl.loc)
          syntax = GIR.node(:attribute, [GIR.ident("syntax", @decl.loc, :magic),
                                         GIR.node(:list, [GIR.ident(@decl[0].value, @decl.loc, :const)], @decl.loc)], @decl.loc)
          enums.map do |enum|
            enum = GIR.node(:pub, [enum], enum.loc) if @public
            GIR.node(:attributed, [GIR.node(:list, [derive, syntax], enum.loc), enum], enum.loc)
          end + [GIR.rewrap(top, grammar)]
        end

        private

        def error(code, node, message)
          @errors << Diagnostic.new(code, message, node.loc, @source)
        end

        def expand_rule(rule)
          body = rule[5]
          prec = body.children.flat_map { _1[0].children }.find { _1.type == :peg_prec }
          return [rule.with(children: [*rule.children.take(5), labels(body)].freeze)] unless prec
          unless body.children.one? && body[0][0].children.one?
            error("E0408", prec, "a precedence block must be the whole body of its rule")
            return [rule]
          end
          levels(rule, prec)
        end

        # #Label alternatives construct the variant from their labeled items.
        def labels(choice)
          alts = choice.children.map do |alt|
            next alt.with(children: [labels_in(alt[0]), alt[1]].freeze) unless alt[2]
            fields = alt[0].children.filter_map { _1[0] if _1.type == :peg_label }
            ctor = GIR.ident(alt[2].value, alt[2].loc, :const)
            action = fields.empty? ? ctor : call(ctor, fields.map { GIR.ident(_1.value, _1.loc) }, alt[2].loc)
            alt.with(children: [labels_in(alt[0]), action].freeze)
          end
          choice.with(children: alts.freeze)
        end

        def labels_in(n)
          return n unless n.is_a?(AST::Node)
          return labels(n) if n.type == :peg_choice
          n.with(children: n.children.map { labels_in(_1) }.freeze)
        end

        def call(callee, args, loc)
          GIR.node(:call, [callee, GIR.node(:list, args, loc)], loc)
        end

        # Each precedence level becomes a rule that falls through to the next, tighter level.
        #   left and postfix levels are left-recursive, right and prefix levels recurse on the right.
        def levels(rule, prec)
          name = rule[2].value
          levels = prec[1].children
          names = levels.each_index.map { _1.zero? ? name : "#{name}__#{_1 + 1}" }
          levels.each_with_index.map do |level, i|
            kind = level[0].value
            error("E0408", level[0], "expected one of #{LEVEL_KINDS.join(', ')}") unless LEVEL_KINDS.include?(kind)
            this = names[i]
            tighter = names[i + 1] ? GIR.node(:peg_ref, [GIR.ident(names[i + 1], level.loc), nil], level.loc) : prec[0]
            alts = level[1].children.map { operator(kind, this, tighter, _1) }
            alts << GIR.node(:peg_alt, [GIR.node(:peg_seq, [tighter], level.loc), nil], level.loc)
            choice = GIR.node(:peg_choice, alts, level.loc)
            head = i.zero? ? rule.children.take(5) : [rule[0], nil, GIR.ident(this, rule[2].loc), nil, rule[4]]
            GIR.node(:rule_decl, [*head, choice], i.zero? ? rule.loc : level.loc, op: :rule)
          end
        end

        def operator(kind, this, tighter, op)
          loc = op.loc
          ref = ->(n) { GIR.node(:peg_ref, [GIR.ident(n, loc), nil], loc) }
          self_ref = ref.(this)
          label = ->(n, e) { GIR.node(:peg_label, [GIR.ident(n, loc), e], loc) }
          items, args = case kind
          when "left" then [[label.("lhs", self_ref), op[0], label.("rhs", tighter)], %w[lhs rhs]]
          when "right" then [[label.("lhs", tighter), op[0], label.("rhs", self_ref)], %w[lhs rhs]]
          when "nonassoc" then [[label.("lhs", tighter), op[0], label.("rhs", tighter)], %w[lhs rhs]]
          when "prefix" then [[op[0], label.("operand", self_ref)], %w[operand]]
          else [[label.("operand", self_ref), op[0]], %w[operand]]
          end
          action = call(op[1], args.map { GIR.ident(_1, loc) }, loc)
          GIR.node(:peg_alt, [GIR.node(:peg_seq, items, loc), action], loc)
        end

        # ---- @ast: one enum per group of rules that produce the same syntax tree type ----

        def generate(items)
          rules = items.select { _1.type == :rule_decl && _1.op == :rule && !_1[4] }
          by_name = rules.to_h { [_1[2].value, _1] }
          @parent = by_name.keys.to_h { [_1, _1] }
          rules.each do |r|
            r[5].children.each do |alt|
              target = passthrough(alt)
              union(r[2].value, target) if target && by_name.key?(target)
            end
          end
          # Only groups with at least one labeled alternative or operator become enums.
          variants = Hash.new { |h, k| h[k] = [] }
          @variant_rules = {}
          rules.each do |r|
            r[5].children.each do |alt|
              ctor = constructor(alt) or next
              variants[find(r[2].value)] << [ctor, alt]
            end
          end
          @types = {}
          by_name.each_key { |n| @types[n] = type_name(find(n)) if variants.key?(find(n)) }
          variants.map do |root, list|
            vs = list.uniq { _1[0] }.map do |ctor, alt|
              fields = alt[0].children.select { _1.type == :peg_label }.map do |l|
                GIR.node(:variant_field, [l[0], field_type(l[1], l)], l.loc)
              end
              GIR.node(:variant, [GIR.ident(ctor, alt.loc, :const), fields.empty? ? nil : GIR.node(:list, fields, alt.loc)], alt.loc)
            end
            GIR.node(:enum_decl, [GIR.ident(type_name(root), @decl[0].loc, :const), nil, GIR.node(:list, vs, @decl.loc)], @decl.loc)
          end
        end

        # A rule whose alternative only passes through another rule's value shares that rule's type.
        def passthrough(alt)
          items = alt[0].children
          action = alt[1]
          if action.nil? && items.one? && items[0].type == :peg_ref && !items[0][1]
            items[0][0].value
          elsif action&.type == :ident
            label = items.find { _1.type == :peg_label && _1[0].value == action.value }
            label[1][0].value if label && label[1].type == :peg_ref && !label[1][1]
          end
        end

        # The variant an alternative builds: Name(...) from #Name or a precedence operator.
        def constructor(alt)
          action = alt[1]
          return unless action&.type == :call || action&.type == :const
          callee = action.type == :call ? action[0] : action
          return unless callee.type == :const
          args = action.type == :call ? action[1].children : []
          labels = alt[0].children.select { _1.type == :peg_label }.map { _1[0].value }
          callee.value if args.all? { _1.type == :ident } && args.map(&:value) == labels
        end

        def field_type(e, at)
          case e.type
          when :peg_ref
            name = e[0].value
            return named("String", at) if name == "any"
            rule = @rules[name]
            return named(@types[name], at) if @types.key?(name)
            return rule[4] if rule && rule[4]
            return named("String", at) if rule&.op == :token
            error("E0409", at, "cannot derive the type of `#{at[0].value}`; declare the type of rule `#{name}`")
            named("String", at)
          when :peg_lit, :peg_char, :peg_range, :peg_regex then named("String", at)
          when :peg_star, :peg_plus then app("List", field_type(e[0], at), at)
          when :peg_opt then app("Option", field_type(e[0], at), at)
          when :peg_choice
            if e.children.one? && e[0][0].children.one? && !e[0][1]
              field_type(e[0][0][0], at)
            else
              error("E0409", at, "cannot derive the type of `#{at[0].value}` from a group")
              named("String", at)
            end
          else
            error("E0409", at, "cannot derive the type of `#{at[0].value}`")
            named("String", at)
          end
        end

        def named(name, at) = GIR.node(:type_name, [GIR.ident(name, at.loc, :const)], at.loc)
        def app(name, arg, at) = GIR.node(:type_app, [named(name, at), GIR.node(:list, [arg], at.loc)], at.loc)

        def typed(rule)
          rule.with(children: [*rule.children.take(4), named(@types[rule[2].value], rule[2]), rule[5]].freeze)
        end

        def type_name(rule) = rule.split("_").reject(&:empty?).map(&:capitalize).join

        def find(x) = @parent[x] == x ? x : (@parent[x] = find(@parent[x]))

        def union(a, b)
          ra, rb = find(a), find(b)
          return if ra == rb
          # Keep the rule declared first as the representative so it names the type.
          keys = @parent.keys
          keys.index(ra) < keys.index(rb) ? @parent[rb] = ra : @parent[ra] = rb
        end
      end

      # ---- extends ----

      def inherit(program, source, errors)
        grammars = program.children.map(&:decl).select { _1.type == :grammar_decl }.to_h { [_1[0].value, _1] }
        resolved = {}
        children = program.children.map do |top|
          decl = top.decl
          next top unless decl.type == :grammar_decl && decl[2]
          rewrap(top, flatten(decl, grammars, source, errors, resolved, []))
        end
        program.with(children: children.freeze)
      end

      def flatten(decl, grammars, source, errors, resolved, seen)
        return decl unless decl[2]
        name = decl[0].value
        return resolved[name] if resolved.key?(name)
        report = ->(code, n, msg) { errors << Diagnostic.new(code: code, message: msg, loc: n.loc, source: source) }
        parent = grammars[decl[2].value]
        if !parent || seen.include?(name)
          report.("E0410", decl[2], parent ? "grammar `#{name}` inherits from itself" : "unknown parent grammar `#{decl[2].value}`")
          return decl.with(children: [decl[0], decl[1], nil].freeze)
        end
        parent = flatten(parent, grammars, source, errors, resolved, seen + [name])
        items = parent[1].children.dup
        index = ->(n) { items.index { _1.type == :rule_decl && _1[2].value == n } }
        decl[1].children.each do |item|
          if item.type == :skip_decl
            items.reject! { _1.type == :skip_decl }
            items.unshift(item)
            next
          end
          rule = item[2].value
          overriding = item[0].children.any? { _1[0].value == "override" }
          if (i = index.(rule))
            report.("E0406", item[2], "rule `#{rule}` is defined in the parent grammar; add `override` to replace it") unless overriding
            old = items[i]
            items[i] = old.with(children: [old[0], nil, GIR.ident("#{rule}__super", old[2].loc), *old.children.drop(3)].freeze)
            items << replace_super(item, "#{rule}__super")
          else
            report.("E0407", item[2], "rule `#{rule}` has `override` but the parent grammar has no such rule") if overriding
            items << replace_super(item, nil)
          end
        end
        resolved[name] = decl.with(children: [decl[0], decl[1].with(children: items.freeze), nil].freeze)
      end

      def replace_super(n, target)
        return n unless n.is_a?(AST::Node)
        if n.type == :peg_ref && n[0].value == "super" && target
          return n.with(children: [n[0].with(value: target), *n.children.drop(1)].freeze)
        end
        n.with(children: n.children.map { replace_super(_1, target) }.freeze)
      end
    end
  end
end
