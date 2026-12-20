# frozen_string_literal: true

module Ori
  module Resolve
    # Qualify names within each module so type checking and execution refer to the same declarations.
    class Qualify
      def initialize(aliases, source, errors, imported)
        @aliases = aliases
        @source = source
        @errors = errors
        @imported = imported
      end

      def self.bindings(pat)
        case pat.type
        when :pat_bind, :pat_rest then [pat[0]&.value].compact
        when :pat_as then bindings(pat[0]) + [pat[1].value]
        else pat.children.compact.flat_map { bindings(_1) }
        end
      end

      def rewrite(node, names)
        return unless node
        node = node.with(loc: Source::Location.new(@source, node.loc)) if @imported
        a, b, c, d, e = node.children
        children = case node.type
        when :ident, :const
          return names[node.value] ? node.with(value: names[node.value]) : node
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
          exports = @aliases[base.value] if base&.type == :ident
          if exports.is_a?(Hash)
            target = exports[field.value]
            unless target
              @errors << Diagnostic.new("E0201", "`#{base.value}` does not export `#{field.value}`", node.loc, @source)
            end
            field = field.with(value: target || field.value, loc: node.loc)
            return field if node.type == :member
            [field, *node.children.drop(2)]
          elsif node.type == :member
            [rewrite(a, names), b]
          else
            node.children.map { rewrite(_1, names) }
          end
        when :call
          if a.type == :member && @aliases[a[0].value] == :std && b[0]
            [a.with(children: [rewrite(b[0], names), a[1]]),
             b.with(children: b.children.drop(1).map { rewrite(_1, names) })]
          else
            [rewrite(a, names), rewrite(b, names)]
          end
        when :method_name then [rewrite(a, names), b]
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
    end
  end
end
