# frozen_string_literal: true

module Ori
  module Types
    module Patterns
      include Unification
      private

      # nil matches anything. Lists become Nil / Cons so the same matrix handles
      # nested constructors, tuples, lists and partial matches such as Some(true).
      Pattern = Data.define(:tag, :parts)

      def match_type(n)
        target = infer(n[0])
        matrix = []
        output = NEVER
        items(n[1]).each do |arm|
          scope do
            @quoted = false
            pat = bind_pattern(arm[0], target)
            if !witness(matrix, [pat], [target])
              error(arm[0], "unreachable match arm", "W0301")
            end
            # A quote matches only some trees of its type, like a guarded arm.
            arm[1] ? infer(arm[1], BOOL) : (matrix << [pat] unless @quoted)
            output = unify(arm[2], output, infer(arm[2]))
          end
        end
        if target != ERROR && (missing = witness(matrix, [nil], [target]))
          error(n, "missing pattern for `#{missing.first}`", "E0304")
        end
        output
      end

      def bind_pattern(n, t)
        bindings = {}
        pat = pattern(n, t, bindings)
        bindings.each_value { |id, value| define(id, value) }
        pat
      end

      def bind_name(node, t, bindings)
        duplicate(node) if bindings.key?(node.value)
        bindings[node.value] = [node, t]
        nil
      end

      def pattern(n, t, bindings)
        case n.type
        when :pat_wild then nil
        when :pat_bind then bind_name(n[0], t, bindings)
        when :pat_as
          bind_name(n[1], t, bindings)
          pattern(n[0], t, bindings)
        when :pat_or
          first = nil
          choices = n.children.map do |alt|
            vars = {}
            pat = pattern(alt, t, vars)
            first ||= vars
            if vars.keys.sort != first.keys.sort
              error(alt, "all alternatives must bind the same variables")
            else
              vars.each { |key, (id, value)| unify(id, first[key].last, value) }
            end
            pat
          end
          first.each_value { |id, value| bind_name(id, value, bindings) }
          Pattern.new(:or, choices)
        when :pat_lit
          infer(n[0], t)
          Pattern.new(n[0].value, [])
        when :pat_range
          unify(n, t, CHAR)
          Pattern.new(n[0].value..n[1].value, [])
        when :pat_tuple
          args = Array.new(n.children.size) { Variable.new }
          unify(n, t, type("Tuple", *args))
          Pattern.new(:tuple, n.children.zip(args).map { |p, a| pattern(p, a, bindings) })
        when :pat_list
          elem = Variable.new
          unify(n, t, list(elem))
          tail = Pattern.new(:empty, [])
          n.children.reverse_each do |p|
            if p.type == :pat_rest
              error(p, "`..` must come last") unless p.equal?(n.children.last)
              bind_name(p[0], t, bindings) if p[0]
              tail = nil
            else
              tail = Pattern.new(:cons, [pattern(p, elem, bindings), tail])
            end
          end
          tail
        when :pat_ctor then constructor_pattern(n, t, bindings)
        when :quote_rule, :pat_quote then quote_pattern(n, t, bindings)
        end
      end

      def constructor_pattern(n, t, bindings)
        id = n[0].children.last
        owner = n[0].children[-2]&.value
        scheme = owner ? qualified_constructor(owner, id.value) : lookup(id.value)&.type
        unless scheme.is_a?(Scheme)
          undefined(id)
          return
        end
        sig = scheme.instantiate
        args = sig.name == "fn" ? sig.args[0...-1] : []
        target = sig.name == "fn" ? sig.args.last : sig
        unify(n, target, t)
        unless qualified_constructor(target.name, id.value)
          error(id, "`#{id.value}` is not a constructor")
          return
        end
        used = []
        fields = Array.new(args.size)
        pats = items(n[1])
        pats.each do |p|
          next if p.type == :pat_rest
          i = argument_index(p, sig.labels, used)
          next unless i && args[i]
          fields[i] = pattern(p.type == :pat_field ? p[1] : p, args[i], bindings)
        end
        if used.size > args.size || (used.size < args.size && pats.last&.type != :pat_rest)
          error(n, "wrong number of arguments in pattern")
        end
        Pattern.new(@constructors[target.name].find { |_, ctor| ctor.equal?(scheme) }.first, fields)
      end

      def variants(t)
        t = t.resolve
        case t.name
        when "Bool" then { true => [], false => [] }
        when "Tuple" then { tuple: t.args }
        when "List" then { empty: [], cons: [t.args.first, t] }
        else
          return {} unless @constructors.key?(t.name)
          @constructors[t.name].transform_values do |scheme|
            next [] unless scheme.type.name == "fn"
            subst = scheme.params.zip(t.args).to_h
            scheme.type.args[0...-1].map { _1.substitute(subst) }
          end
        end
      end

      def expand(row)
        return [row] unless row.first&.tag == :or
        row.first.parts.flat_map { |p| expand([p, *row.drop(1)]) }
      end

      # Maranget's usefulness test returns a concrete missing case or nil.
      def witness(matrix, row, types)
        return matrix.empty? ? [] : nil if row.empty?
        if row.first&.tag == :or
          expand(row).each { |alt| (found = witness(matrix, alt, types)) && (return found) }
          return
        end
        rows = matrix.flat_map { expand(_1) }
        heads = rows.filter_map(&:first).map(&:tag)
        variants = variants(types.first)
        if row.first.nil? && (variants.empty? || !(variants.keys - heads).empty?)
          default = rows.select { _1.first.nil? }.map { _1.drop(1) }
          tail = witness(default, row.drop(1), types.drop(1))
          return unless tail
          tag = (variants.keys - heads).first
          return [tag.nil? ? "_" : show_case(tag, Array.new(variants[tag].size, "_")), *tail]
        end

        tags = row.first ? [row.first.tag] : variants.keys
        tags.each do |tag|
          fields = variants.fetch(tag, [])
          special = rows.filter_map do |p, *rest|
            next [*Array.new(fields.size), *rest] unless p
            next unless p.tag == tag || (p.tag.is_a?(Range) && p.tag.cover?(tag))
            [*p.parts, *rest]
          end
          parts = row.first ? row.first.parts : Array.new(fields.size)
          next unless parts.size == fields.size
          found = witness(special, parts + row.drop(1), fields + types.drop(1))
          return [show_case(tag, found.shift(fields.size)), *found] if found
        end
        nil
      end

      def show_case(tag, fields)
        case tag
        when :empty then "[]"
        when :cons then "[#{fields.first}, ..]"
        when :tuple then "(#{fields.join(', ')})"
        else fields.empty? ? tag.to_s : "#{tag}(#{fields.join(', ')})"
        end
      end
    end
  end
end
