# frozen_string_literal: true

module Ori
  module Resolve
    # Qualify names within each module so type checking and execution refer to the same declarations.
    class Qualify
      def initialize(source, errors, imported, types)
        @source = source
        @errors = errors
        @imported = imported
        @types = types
      end

      def self.bindings(pat)
        case pat.type
        when :pat_bind, :pat_rest then [pat[0]&.value].compact
        when :pat_as then bindings(pat[0]) + [pat[1].value]
        else pat.children.compact.flat_map { bindings(_1) }
        end
      end

      def standard_method(callee, names)
        return callee if callee.type == :ident && names[callee.value] == :standard
        return unless callee.type == :member && callee[0].type == :ident
        exports = names[callee[0].value]
        callee[1] if exports.is_a?(Hash) && exports[callee[1].value] == :standard
      end

      def rewrite(node, names)
        return unless node
        node = node.with(loc: Source::Location.new(@source, node.loc)) if @imported
        a, b, c, d, e = node.children
        children = case node.type
        when :ident, :const
          target = names[node.value]
          return node.with(value: target) if target.is_a?(String)
          @errors << Diagnostic.new("E0201", "cannot use `#{node.value}` as a value", node.loc, @source) if target
          return node
        when :fn_decl, :lambda
          params, ret, body = node.type == :fn_decl ? [c, d, e] : [a, b, c]
          scope = names.except(*params.children.map { _1[0].value })
          head = node.type == :fn_decl ? [rewrite(a, names), b] : []
          head + [rewrite(params, names), rewrite(ret, names), rewrite(body, scope)]
        when :block
          scope = names.dup
          node.children.map do |stmt|
            case stmt.type
            when :let, :var
              locals = stmt.type == :let ? self.class.bindings(stmt[0]) : [stmt[0].value]
              init = rewrite(stmt[2], scope)
              locals.each { scope.delete(_1) }
              stmt.with(children: [rewrite(stmt[0], scope), rewrite(stmt[1], scope), init])
            else rewrite(stmt, scope)
            end
          end
        when :arm, :for
          scope = names.except(*self.class.bindings(a))
          [rewrite(a, scope), rewrite(b, node.type == :for ? names : scope), rewrite(c, scope)]
        when :member, :type_name, :ctor_path
          base, field = node.type == :type_name ? [b, a] : [a, b]
          exports = names[base.value] if base&.type == :ident
          if exports.is_a?(Hash)
            target = exports[field.value]
            unless target.is_a?(String)
              @errors << Diagnostic.new("E0201", "`#{base.value}` does not export `#{field.value}`", node.loc, @source)
            end
            field = field.with(value: target || field.value, loc: node.loc)
            return field if node.type == :member
            [field, *node.children.drop(2)]
          elsif node.type == :member
            [rewrite(a, names), b]
          elsif node.type == :type_name && !@types.key?(names[a.value])
            # A variant such as Json.Bool does not hide the built-in type Bool.
            node.children
          else
            node.children.map { rewrite(_1, names) }
          end
        when :call
          method = standard_method(a, names)
          if method && b[0]
            receiver = rewrite(b[0], names)
            member = AST::Node.new(:member, nil, nil, [receiver, method], a.loc)
            [member, b.with(children: b.children.drop(1).map { rewrite(_1, names) })]
          else
            [rewrite(a, names), rewrite(b, names)]
          end
        when :method_name then [rewrite(a, names), b]
        # Method and attribute names belong to their type, not to the module.
        when :impl_decl then [rewrite(a, names), rewrite(b, names), c.with(children: c.children.map { keep_name(_1, names) }.freeze)]
        when :trait_decl then [rewrite(a, names), b, c.with(children: c.children.map { keep_name(_1, names) }.freeze)]
        when :attr_decl then [rewrite(a, names), b, rewrite(c, names), rewrite(d, names)]
        when :named_arg, :field_decl, :variant_field, :param, :pat_field, :peg_label
          [a, rewrite(b, names)]
        when :rule_decl
          [a, b, c, d, rewrite(e, names), rewrite(node[5], names)]
        when :peg_ref then [a, rewrite(b, names)]
        when :peg_alt
          labels = a.children.filter_map { _1[0].value if _1.type == :peg_label }
          [rewrite(a, names), rewrite(b, names.except(*labels))]
        else node.children.map { rewrite(_1, names) }
        end
        node.with(children: children.freeze)
      end

      def keep_name(fn, names)
        rewritten = rewrite(fn, names)
        rewritten.with(children: [rewritten[0].with(value: fn[0].value), *rewritten.children.drop(1)].freeze)
      end
    end
  end
end
