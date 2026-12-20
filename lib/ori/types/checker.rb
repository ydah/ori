# frozen_string_literal: true

require_relative "type"
require_relative "expressions"
require_relative "builtins"
require_relative "patterns"
require_relative "grammar"
require_relative "traits"
require_relative "quotes"

module Ori
  module Types
    class Checker
      include Unification
      include Expressions
      include Builtins
      include Patterns
      include Grammar
      include Traits
      include Quotes

      ARITY = { "List" => 1, "Map" => 2, "Result" => 2, "Option" => 1, "Parser" => 1, "SyntaxTree" => 1, "Rewrite" => 1,
                "Gen" => 1, **%w[Int Float Bool Char String Span Source Diagnostic ParseError Syntax Strategy Doc].to_h { [_1, 0] } }.freeze

      def initialize(source)
        @source = source
        @diagnostics = []
        @scopes = [{}]
        @arities = ARITY.dup
        @aliases = {}
        @methods = {}
        @fields = {}
        @constructors = {}
        @signatures = {}
        @grammars = {}
        @loop_depth = 0
        @params = {}
        @impl_bodies = []
        @attr_types = {}
        @printable = {}
        @decl_attributes = {}.compare_by_identity
        builtins
        builtin_traits
        builtin_rewriting
      end

      def check(ast)
        ast.children.each { @decl_attributes[_1.decl] = _1.attributes }
        decls = ast.children.map(&:decl)
        dependencies, entry = decls.partition { _1.loc.is_a?(Source::Location) }
        check_declarations(dependencies) unless dependencies.empty?
        check_declarations(entry)
        @diagnostics
      end

      def receiver_type(ast, offset)
        @receiver_offset = offset
        check(ast)
        @receiver_type&.resolve
      end

      private

      def check_declarations(decls)
        decls.reject! do |d|
          next false unless %i[type_decl enum_decl struct_decl].include?(d.type)
          name = d[0].value
          next duplicate(d[0]) if @arities.key?(name)
          @arities[name] = items(d[1]).size
          @aliases[name] = d if d.type == :type_decl
          false
        end

        decls.each do |d|
          case d.type
          when :struct_decl, :enum_decl then data_type(d)
          when :type_decl then annotation(d[2], parameters(d))
          when :grammar_decl then declare_grammar(d)
          when :trait_decl then declare_trait(d)
          end
        end
        decls.each { derive(_1, @decl_attributes.fetch(_1, [])) if %i[struct_decl enum_decl].include?(_1.type) }
        # Syntax tree types of @ast grammars print through their grammar.
        decls.each do |d|
          next unless d.type == :enum_decl && @decl_attributes.fetch(d, []).any? { _1[0].value == "syntax" }
          @printable[d[0].value] = true
        end
        decls.each { declare_fn(_1) if _1.type == :fn_decl }
        decls.each { declare_rewrite(_1) if _1.type == :rewrite_decl }
        decls.each { declare_impl(_1) if _1.type == :impl_decl }
        decls.each { declare_attr(_1) if _1.type == :attr_decl }
        decls.each { infer(_1) if _1.type == :let }
        decls.each { check_grammar(_1) if _1.type == :grammar_decl }
        decls.each do |d|
          case d.type
          when :fn_decl then check_fn(d)
          when :test_decl then function(:test) { infer(d[1]) }
          when :prop_decl
            elem = Variable.new
            infer(d[2], type("Gen", elem))
            function(:test) do
              bind_pattern(d[1], elem)
              infer(d[3])
            end
          when :trait_decl then check_trait_defaults(d)
          when :attr_decl then check_attr(d)
          when :rewrite_decl then check_rewrite(d)
          end
        end
        @impl_bodies.each { check_impl(_1) }
        @impl_bodies.clear
        check_bounds
      end

      def items(node) = node&.children || []

      def error(node, message, code = "E0301")
        @diagnostics << Diagnostic.new(code: code, message: message, loc: node.loc, source: @source)
        ERROR
      end

      def duplicate(node) = error(node, "`#{node.value}` is already defined", "E0202")
      def undefined(node) = error(node, "undefined name `#{node.value}`", "E0201")

      def scope
        @scopes.push({})
        yield
      ensure
        @scopes.pop
      end

      def function(ret)
        old = [@return, @loop_depth]
        @return, @loop_depth = ret, 0
        scope { yield }
      ensure
        @return, @loop_depth = old
      end

      def define(node, t, mutable: false)
        existing = @scopes.last[node.value]
        duplicate(node) if existing && !(@shadowable && @shadowable[node.value].equal?(existing))
        @scopes.last[node.value] = Binding.new(t, mutable)
      end

      def lookup(name)
        @scopes.reverse_each { |scope| return scope[name] if scope.key?(name) }
        nil
      end

      def parameters(d)
        vars = {}
        items(d[1]).each do |id|
          id = id[0] if id.type == :type_param
          duplicate(id) if vars.key?(id.value)
          vars[id.value] = Variable.new(id.value)
        end
        vars
      end

      def annotation(n, params = @params, seen = [])
        case n.type
        when :type_tuple then return type("Tuple", *items(n[0]).map { annotation(_1, params, seen) })
        when :type_fn then return fn(*items(n[0]).map { annotation(_1, params, seen) }, annotation(n[1], params, seen))
        end
        path = n.type == :type_app ? n[0] : n
        return undefined(path[1]) if path[1]
        id = path[0]
        name = id.value
        return params[name] if params.key?(name) && n.type == :type_name
        args = n.type == :type_app ? items(n[1]).map { annotation(_1, params, seen) } : []
        return undefined(id) unless @arities.key?(name)
        return error(n, "wrong number of type arguments for #{name}") unless args.size == @arities[name]
        return type(name, *args) unless (decl = @aliases[name])
        return error(n, "cyclic type alias `#{name}`") if seen.include?(name)
        annotation(decl[2], items(decl[1]).map(&:value).zip(args).to_h, seen + [name])
      end

      def data_type(d)
        name = d[0].value
        vars = parameters(d)
        t = type(name, *vars.values)
        @constructors[name] = {}
        struct = d.type == :struct_decl
        (struct ? [d] : items(d[2])).each do |variant|
          fields = items(struct ? d[2] : variant[1])
          labels = fields.map { _1[0]&.value }
          fields.each_with_index { |f, i| duplicate(f[0]) if f[0] && labels.index(labels[i]) != i }
          values = fields.map { annotation(_1[1], vars) }
          @fields[name] = [vars.values, labels.zip(values).to_h] if struct
          ctor = !struct && values.empty? ? t : fn(*values, t, labels: labels)
          @constructors[name][variant[0].value] = Scheme.new(vars.values, ctor)
          define(variant[0], @constructors[name][variant[0].value])
        end
      end

      def declare_fn(d)
        vars = parameters(d)
        bounded_parameters(d, vars)
        method = d[0].type == :method_name
        receiver = d[0][0].value if method
        undefined(d[0][0]) if method && !@arities.key?(receiver)
        params = items(d[2])
        args = params.map.with_index do |p, i|
          if p[1]
            annotation(p[1], vars)
          elsif method && i.zero? && p[0].value == "self"
            arity = @arities.fetch(receiver, 0)
            if vars.size < arity
              error(p, "#{receiver} requires type arguments")
            else
              type(receiver, *vars.values.take(arity))
            end
          else
            error(p, "`#{p[0].value}` requires a type annotation")
          end
        end
        ret = d[3] ? annotation(d[3], vars) : UNIT
        sig = fn(*args, ret, labels: params.map { _1[0].value })
        @signatures[d] = [vars, sig]
        scheme = Scheme.new(vars.values, sig)
        return define(d[0], scheme) unless method
        key = [receiver, d[0][1].value]
        duplicate(d[0][1]) if @methods.key?(key) || @fields.dig(receiver, 1, key.last)
        unless params.any? && params.first[0].value == "self" && args.first.name == receiver
          return error(d[0], "the first parameter of a method must be `self`")
        end
        @methods[key] = scheme
      end

      # attr T.name: R = e, computed on demand for each node of type T (design 10.1)
      def declare_attr(d)
        owner = d[0].value
        return undefined(d[0]) unless @arities.key?(owner)
        key = [owner, d[1].value]
        return duplicate(d[1]) if @attr_types.key?(key) || @fields.dig(owner, 1, d[1].value) || @methods.key?(key)
        @attr_types[key] = annotation(d[2])
      end

      def check_attr(d)
        owner = d[0].value
        return unless (t = @attr_types[[owner, d[1].value]])
        function(t) do
          define(d[1].with(value: "self"), type(owner, *Array.new(@arities[owner]) { Variable.new }))
          infer(d[3], t)
        end
      end

      def check_fn(d)
        @params, sig = @signatures[d]
        function(sig.args.last) do
          items(d[2]).zip(sig.args) { |p, t| define(p[0], t) }
          infer(d[4], @return)
        end
        @params = {}
      end
    end
  end
end
