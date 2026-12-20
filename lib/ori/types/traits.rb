# frozen_string_literal: true

module Ori
  module Types
    # trait, impl, @derive and bounds on type parameters (design 10.6, 13.4)
    module Traits
      include Unification
      private

      # methods: name => [Scheme over Self, the default fn_decl or nil]
      Trait = Data.define(:name, :self_type, :methods)

      # Traits whose method follows from the structure of a type, with what @derive gives
      DERIVABLE = { "Eq" => "eq", "Hash" => "hash", "Show" => "show" }.freeze
      STRUCTURAL = %w[Int Float Bool Char String List Map Option Result Tuple Span].freeze

      def builtin_traits
        @traits = {}
        @impls = {}
        @bounds = {}.compare_by_identity
        @pending_bounds = []
        DERIVABLE.each do |name, method|
          me = Variable.new("Self")
          ret = { "eq" => BOOL, "hash" => INT, "show" => STRING }.fetch(method)
          args = method == "eq" ? [me, me] : [me]
          @traits[name] = Trait.new(name, me, { method => [Scheme.new([me], fn(*args, ret, labels: %w[self other].take(args.size))), nil] })
          STRUCTURAL.each { @impls[[name, _1]] = true }
        end
      end

      def declare_trait(d)
        name = d[0].value
        return duplicate(d[0]) if @traits.key?(name) && !DERIVABLE.key?(name)
        me = Variable.new("Self")
        vars = parameters(d).merge("Self" => me)
        @bounds[me] = [name]
        methods = {}
        items(d[2]).each do |item|
          sig_node = item
          id = sig_node[0]
          next duplicate(id) if methods.key?(id.value)
          params = items(sig_node[2])
          unless params.first && params.first[0].value == "self" && !params.first[1]
            error(sig_node, "the first parameter of a trait method must be `self`")
            next
          end
          own = vars.merge(parameters(sig_node))
          args = [me] + params.drop(1).map { |p| p[1] ? annotation(p[1], own) : error(p, "`#{p[0].value}` requires a type annotation") }
          ret = sig_node[3] ? annotation(sig_node[3], own) : UNIT
          scheme = Scheme.new([me, *own.values].uniq, fn(*args, ret, labels: params.map { _1[0].value }))
          methods[id.value] = [scheme, item.type == :fn_decl ? item : nil]
        end
        @traits[name] = Trait.new(name, me, methods)
      end

      # The type an impl is for, and the variables that stand for its type arguments
      def impl_target(node)
        path = node.type == :type_app ? node[0] : node
        name = path[0].value
        return [undefined(path[0]), nil] unless @arities.key?(name)
        [type(name, *Array.new(@arities[name]) { Variable.new }), name]
      end

      def declare_impl(d)
        trait = trait_named(d[0]) or return
        target, name = impl_target(d[1])
        return unless name
        key = [trait.name, name]
        return error(d, "#{name} already implements #{trait.name}", "E0202") if @impls[key] && !STRUCTURAL.include?(name)
        @impls[key] = true
        given = items(d[2]).to_h { [_1[0].value, _1] }
        given.each do |method, f|
          next error(f[0], "`#{method}` is not a method of trait #{trait.name}", "E0201") unless trait.methods.key?(method)
          register_method(name, method, f[0], expected_signature(trait, method, target))
        end
        trait.methods.each do |method, (_scheme, default)|
          next if given.key?(method)
          next error(d, "impl #{trait.name} for #{name} is missing `#{method}`", "E0305") unless default
          register_method(name, method, d, expected_signature(trait, method, target))
        end
        @impl_bodies << [d, trait, target]
      end

      def trait_named(node)
        path = node.type == :type_app ? node[0] : node
        trait = @traits[path[0].value]
        trait || (undefined(path[0]) && nil)
      end

      # A trait method's signature with Self replaced by the impl's type
      def expected_signature(trait, method, target)
        scheme = trait.methods.fetch(method).first
        fresh = scheme.params.to_h { [_1, _1.equal?(trait.self_type) ? target : Variable.new] }
        scheme.type.substitute(fresh)
      end

      def register_method(receiver, method, node, sig)
        key = [receiver, method]
        return error(node, "`#{method}` is already defined for #{receiver}", "E0202") if @methods.key?(key) || @fields.dig(receiver, 1, method)
        @methods[key] = Scheme.new(free_variables(sig), sig)
      end

      def check_impl((d, trait, target))
        items(d[2]).each do |f|
          next unless trait.methods.key?(f[0].value)
          sig = expected_signature(trait, f[0].value, target)
          params = items(f[2])
          if params.size != sig.args.size - 1 || params.first&.[](0)&.value != "self"
            error(f, "`#{f[0].value}` must take #{sig.args.size - 1} parameters, the first `self`, as trait #{trait.name} declares")
            next
          end
          ret = f[3] ? annotation(f[3]) : UNIT
          unify(f[3] || f, sig.args.last, ret)
          function(ret) do
            params.zip(sig.args).each_with_index do |(p, t), i|
              unify(p[1], t, annotation(p[1])) if p[1] && i.positive?
              define(p[0], t)
            end
            infer(f[4], @return)
          end
        end
      end

      # Default method bodies are checked once, with self of the trait's Self type.
      def check_trait_defaults(d)
        trait = @traits[d[0].value]
        return unless trait
        trait.methods.each_value do |scheme, default|
          next unless default
          sig = scheme.type
          function(sig.args.last) do
            items(default[2]).zip(sig.args) { |p, t| define(p[0], t) }
            infer(default[4], @return)
          end
        end
      end

      def derive(decl, attributes)
        attributes.each do |attr|
          next unless attr[0].value == "derive"
          items(attr[1]).each do |arg|
            trait = @traits[arg.value]
            next error(arg, "cannot derive #{arg.value}; only #{DERIVABLE.keys.join(', ')} can be derived", "E0305") unless DERIVABLE.key?(arg.value)
            next undefined(arg) unless trait
            method = DERIVABLE[arg.value]
            others = trait.methods.keys - [method]
            unless others.all? { trait.methods[_1].last }
              next error(arg, "cannot derive #{arg.value}: it requires methods other than `#{method}`", "E0305")
            end
            name = decl[0].value
            @impls[[arg.value, name]] = true
            target = type(name, *Array.new(@arities.fetch(name, 0)) { Variable.new })
            register_method(name, method, arg, expected_signature(trait, method, target))
          end
        end
      end

      def implements?(trait, t)
        t = t.resolve
        return true if t == ERROR || t.name.nil?
        return (@bounds[t] || []).include?(trait) if t.is_a?(Variable)
        @impls.key?([trait, t.name])
      end

      # A trait method reached through a bound on a type parameter or a structural impl
      def trait_member(t, name)
        traits = t.is_a?(Variable) ? (@bounds[t] || []) : @traits.keys.select { @impls.key?([_1, t.name]) }
        traits.each do |trait_name|
          trait = @traits[trait_name]
          next unless trait&.methods&.key?(name)
          sig = expected_signature(trait, name, t)
          return sig.with(args: sig.args.drop(1), labels: sig.labels&.drop(1))
        end
        nil
      end

      def bounded_parameters(d, vars)
        items(d[1]).each do |p|
          next unless p.type == :type_param && p[1]
          @bounds[vars.fetch(p[0].value)] = items(p[1]).filter_map do |b|
            name = (b.type == :type_app ? b[0] : b)[0].value
            @traits.key?(name) ? name : undefined((b.type == :type_app ? b[0] : b)[0]) && nil
          end
        end
      end

      def check_bounds
        @pending_bounds.each do |node, var, traits|
          t = var.resolve
          traits.each do |trait|
            error(node, "#{t} does not implement #{trait}", "E0306") unless implements?(trait, t)
          end
        end
        @pending_bounds.clear
      end
    end
  end
end
