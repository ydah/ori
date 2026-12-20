# frozen_string_literal: true

module Ori
  module Types
    module Expressions
      include Unification
      private

      LITERALS = { int: INT, float: FLOAT, char: CHAR, string: STRING, bool: BOOL, unit: UNIT }.freeze

      def infer(n, expected = nil)
        actual = expression(n, expected&.resolve).resolve
        unify(n, expected, actual) if expected
        actual
      end

      def expression(n, expected)
        return LITERALS[n.type] if LITERALS.key?(n.type)
        case n.type
        when :ident, :const, :magic
          key = n.type == :magic ? "@#{n.value}" : n.value
          t = lookup(key)&.type
          return undefined(n) unless t
          return t unless t.is_a?(Scheme)
          fresh = t.params.to_h { [_1.resolve, Variable.new] }
          t.params.each { |p| (traits = @bounds[p]) && @pending_bounds << [n, fresh[p.resolve], traits] }
          t.type.resolve.substitute(fresh)
        when :member then member(n)
        when :index
          target = infer(n[0])
          case target.name
          when "String" then infer(n[1], INT); CHAR
          when "List" then infer(n[1], INT); target.args.first
          when "Map" then infer(n[1], target.args.first); target.args.last
          else error(n, "cannot index #{target}")
          end
        when :interp then n.children.each { infer(_1) }; STRING
        when :tuple then type("Tuple", *n.children.map { infer(_1) })
        when :list_lit
          elem = Variable.new
          n.children.each { infer(_1, elem) }
          list(elem)
        when :map_lit
          k, v = Variable.new, Variable.new
          n.children.each { |entry| infer(entry[0], k); infer(entry[1], v) }
          type("Map", k, v)
        when :unary
          n.op == :! ? infer(n[0], BOOL) : numeric(n, infer(n[0]))
        when :binary
          lhs = infer(n[0])
          return call(n[1], [lhs]) if n.op == :"|>"
          binary(n, n.op, lhs, infer(n[1]))
        when :call then call(n)
        when :quote_rule, :quote_lit then quote_expression(n)
        when :try then propagate(n)
        when :lambda then lambda_type(n, expected)
        when :if
          infer(n[0], BOOL)
          yes = infer(n[1])
          n[2] ? unify(n[2], yes, infer(n[2])) : UNIT
        when :match then match_type(n)
        when :block
          scope do
            n.children.reduce(UNIT) do |_, stmt|
              hint = expected if stmt.equal?(n.children.last) && expected&.name == "fn"
              hint ? expression(stmt, hint) : infer(stmt)
            end
          end
        else statement(n)
        end
      end

      def statement(n)
        case n.type
        when :let, :var
          t = infer(n[2], n[1] && annotation(n[1]))
          if n.type == :var
            define(n[0], t, mutable: true)
          elsif n[0].type == :pat_bind && n[2].type == :lambda
            define(n[0][0], generalize(t))
          else
            bind_pattern(n[0], t)
          end
        when :assign
          lhs = infer(n[0])
          if n[0].type != :ident || !lookup(n[0].value)&.mutable
            error(n[0], "can only assign to variables declared with `var`") unless lhs == ERROR
          end
          rhs = infer(n[1])
          n.op == :"=" ? unify(n[1], lhs, rhs) : binary(n, n.op == :"+=" ? :+ : :-, lhs, rhs)
        when :while, :for
          @loop_depth += 1
          scope do
            if n.type == :while
              infer(n[0], BOOL)
            else
              xs = infer(n[1])
              case xs.name
              when "Range", "List" then bind_pattern(n[0], xs.args.first)
              when "String" then bind_pattern(n[0], CHAR)
              else error(n[1], "cannot iterate over #{xs}")
              end
            end
            infer(n.children.last)
          end
          @loop_depth -= 1
        when :break, :continue
          error(n, "cannot use `#{n.type}` outside a loop") if @loop_depth.zero?
          return NEVER
        when :return
          value = n[0] ? infer(n[0]) : UNIT
          @return.is_a?(Symbol) || !@return ? error(n, "cannot use `return` outside a function") : unify(n, @return, value)
          return NEVER
        end
        UNIT
      end

      def numeric(n, t)
        return t if [INT, FLOAT, ERROR].include?(t)
        return unify(n, INT, t) if t.name.nil?
        error(n, "#{t} is not a numeric type")
      end

      def binary(n, op, left, right)
        t = unify(n[1], left, right)
        case op
        when :==, :!=
          error(n, "cannot compare functions") if contains_function?(t)
          BOOL
        when :"&&", :"||" then unify(n, BOOL, t)
        when :<, :<=, :>, :>=
          numeric(n, t) unless [STRING, CHAR].include?(t)
          BOOL
        when :"..", :"..="
          unify(n, INT, t) unless t == CHAR
          type("Range", t)
        when :+ then %w[String List].include?(t.name) ? t : numeric(n, t)
        else numeric(n, t)
        end
      end

      def contains_function?(t, seen = [])
        t = t.resolve
        return true if t.name == "fn"
        return false unless t.is_a?(Type)
        return true if t.args.any? { contains_function?(_1, seen) }
        return false if seen.include?(t.name)
        variants(t).any? { |_, args| args.any? { contains_function?(_1, seen + [t.name]) } }
      end

      def propagate(n)
        t = infer(n[0])
        return error(n, "`?` requires an Option or Result") unless %w[Option Result].include?(t.name)
        unless @return == :test
          return error(n, "a function that uses `?` must return #{t.name}") unless @return
          unify(n, @return, t.with(args: [Variable.new, *t.args.drop(1)]))
        end
        t.args.first
      end

      def lambda_type(n, expected)
        params = items(n[0])
        args = params.map { |p| p[1] ? annotation(p[1]) : Variable.new }
        ret = n[1] ? annotation(n[1]) : Variable.new
        sig = fn(*args, ret)
        unify(n, expected, sig) if expected&.name == "fn" && expected.args.size == sig.args.size
        function(ret) do
          params.zip(args) { |p, t| define(p[0], t) }
          infer(n[2], ret)
        end
        sig
      end

      def call(n, prefix = [])
        callee, args = n.type == :call ? [n[0], items(n[1])] : [n, []]
        count = prefix.size + args.size
        if callee.type == :member
          sig = member(callee, count).resolve
        else
          sig = infer(callee)
        end
        builtin = callee.value if callee.type == :ident && lookup(callee.value).equal?(@scopes.first[callee.value])
        if builtin == "abs" && count == 1 && args.first&.type != :named_arg
          return numeric(n, prefix.first || infer(args.first))
        end
        if sig.name.nil?
          unify(n, sig, fn(*Array.new(count + 1) { Variable.new }))
          sig = sig.resolve
        end
        unless sig.name == "fn"
          args.each { infer(_1.type == :named_arg ? _1[1] : _1) }
          return sig if sig == ERROR
          return error(n, "#{sig} is not callable")
        end
        if sig.args.length != count + 1 && !%w[print eprint].include?(builtin)
          error(n, "wrong number of arguments (expected #{sig.args.length - 1}, got #{count})")
        end
        prefix.each_with_index { |t, i| unify(n, sig.args[i], t) if i < sig.args.size - 1 }
        used = (0...prefix.size).to_a
        args.each do |arg|
          i = argument_index(arg, sig.labels, used)
          actual = arg.type == :named_arg ? arg[1] : arg
          infer(actual, i && i < sig.args.size - 1 ? sig.args[i] : nil)
        end
        sig.args.last
      end

      def argument_index(arg, labels, used)
        if %i[named_arg pat_field].include?(arg.type)
          i = labels&.index(arg[0].value)
          unless i && !used.include?(i)
            error(arg, "invalid argument name `#{arg[0].value}`")
            return
          end
        else
          i = 0
          i += 1 while used.include?(i)
        end
        used << i
        i
      end
    end
  end
end
