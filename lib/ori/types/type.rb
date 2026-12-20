# frozen_string_literal: true

module Ori
  module Types
    Type = Data.define(:name, :args, :labels) do
      def resolve = self
      def contains?(var) = args.any? { _1.resolve.contains?(var) }

      def substitute(bindings)
        return self if args.empty?
        with(args: args.map { _1.resolve.substitute(bindings) })
      end

      def to_s
        case name
        when "fn" then "fn(#{args[0...-1].join(', ')}) -> #{args.last}"
        when "Tuple" then "(#{args.join(', ')})"
        else args.empty? ? name : "#{name}[#{args.join(', ')}]"
        end
      end
    end

    # A declared T is rigid inside the definition, fresh at each use.
    class Variable
      def name = @name && :parameter
      attr_writer :binding

      def initialize(name = nil)
        @name = name
      end

      def resolve = @binding ? @binding = @binding.resolve : self
      def contains?(var) = equal?(var)
      def substitute(bindings) = bindings.fetch(self, self)
      def to_s = @binding ? @binding.to_s : @name || "_"
    end

    Binding = Data.define(:type, :mutable)

    Scheme = Data.define(:params, :type) do
      def instantiate
        type.resolve.substitute(params.to_h { [_1.resolve, Variable.new] })
      end
    end

    module Unification
      def type(name, *args) = Type.new(name, args, nil)
      def fn(*args, labels: nil) = Type.new("fn", args, labels)
      def list(t) = type("List", t)
      def option(t) = type("Option", t)
      def result(t, err) = type("Result", t, err)

      INT, FLOAT, BOOL, CHAR, STRING, SPAN, SOURCE, DIAGNOSTIC, PARSE_ERROR, SYNTAX =
        %w[Int Float Bool Char String Span Source Diagnostic ParseError Syntax].map { Type.new(_1, [], nil) }
      UNIT = Type.new("Tuple", [], nil)
      NEVER = Type.new("Never", [], nil)
      ERROR = Type.new("<error>", [], nil)

      def free_variables(t)
        t = t.resolve
        return t.name ? [] : [t] if t.is_a?(Variable)
        t.args.flat_map { free_variables(_1) }.uniq
      end

      def generalize(t)
        vars = free_variables(t)
        @scopes.each do |scope|
          scope.each_value do |binding|
            return t if vars.empty?
            outer = binding.type
            if outer.is_a?(Scheme)
              vars -= free_variables(outer.type) - outer.params
            else
              vars -= free_variables(outer)
            end
          end
        end
        Scheme.new(vars, t)
      end

      def unify(node, expected, actual)
        left, right = expected.resolve, actual.resolve
        return right if left.equal?(right) || left == NEVER
        return left if right == NEVER
        return ERROR if left == ERROR || right == ERROR

        if left.name.nil? || right.name.nil?
          var, target = left.name.nil? ? [left, right] : [right, left]
          return error(node, "recursive type: #{target}") if target.contains?(var)
          var.binding = target
        elsif left.is_a?(Type) && left.name == right.name && right.is_a?(Type) && left.args.size == right.args.size
          left.args.zip(right.args) { |x, y| unify(node, x, y) }
          left
        else
          error(node, "expected #{left}, got #{right}")
        end
      end
    end
  end
end
