# frozen_string_literal: true

module Ori
  class Interp
    class Compiler
      def initialize
        @ops = "".b
        @args = []
        @sites = []
      end

      def compile(node)
        expression(node)
        [@ops.freeze, @args.freeze, @sites.freeze].freeze
      end

      def compile_while_iteration(condition, body)
        expression(condition)
        emit(:while_guard, condition)
        compile(body)
      end

      private

      # One opcode byte per instruction. Operands and source sites share its index.
      def emit(op, node, arg = nil)
        @ops << Native::OPCODES.fetch(op)
        @args << arg
        @sites << node
        @args.size - 1
      end

      def expression(n)
        case n.type
        when :int then emit(:integer, n, n.value)
        when :char then emit(:push, n, Char.new(n.value).freeze)
        when :float, :bool, :string, :unit then emit(:push, n, n.value)
        when :ident, :const then emit(:get, n, n.value)
        when :magic then emit(:get, n, "@#{n.value}")
        when :list_lit, :tuple, :map_lit, :interp
          items = n.type == :map_lit ? n.children.flat_map(&:children) : n.children
          items.each { expression(_1) }
          emit(n.type, n, items.size)
        when :index
          expression(n[0])
          expression(n[1])
          emit(:index, n)
        when :member
          expression(n[0])
          emit(:member, n, n[1].value)
        when :unary
          if n.op == :- && n[0].type == :int
            emit(:integer, n, -n[0].value)
          else
            expression(n[0])
            emit(n.op == :! ? :not : :negate, n)
          end
        when :binary
          expression(n[0])
          if n.op == :"&&" || n.op == :"||"
            jump = emit(n.op == :"&&" ? :and : :or, n)
            expression(n[1])
            @args[jump] = @ops.bytesize
          elsif n.op == :"|>" && n[1].type == :call
            invocation(n[1], :pipe)
          else
            expression(n[1])
            emit(:binary, n, n.op)
          end
        when :call then invocation(n, :call)
        when :quote_rule, :quote_lit
          lit = n.type == :quote_rule ? n[1] : n
          emit(:get, n, "\0quote")
          emit(:push, n, n)
          holes = lit.children.select.with_index { |_, i| i.odd? }
          holes.each { expression(_1) }
          emit(:call, n, holes.size + 1)
        when :block
          local = n.children.any? { |s| s.type == :let || s.type == :var }
          emit(:enter, n) if local
          emit(:push, n) if n.children.empty?
          n.children.each_with_index do |stmt, i|
            emit(:drop, stmt) unless i.zero?
            expression(stmt)
          end
          emit(:leave, n) if local
        when :let, :var
          expression(n[2])
          emit(n.type, n, n.type == :let ? n[0] : n[0].value)
        when :assign
          name = n[0].value
          emit(:get, n, name) unless n.op == :"="
          expression(n[1])
          emit(:binary, n, n.op == :"+=" ? :+ : :-) unless n.op == :"="
          emit(:assign, n, name)
        when :if
          expression(n[0])
          otherwise = emit(:unless, n)
          expression(n[1])
          emit(:drop, n) unless n[2]
          done = emit(:jump, n) if n[2]
          @args[otherwise] = @ops.bytesize
          n[2] ? expression(n[2]) : emit(:push, n)
          @args[done] = @ops.bytesize if done
        when :match
          expression(n[0])
          arms = n[1].children.map { |a| [a[0], a[1] && Compiler.new.compile(a[1]), Compiler.new.compile(a[2])] }
          emit(:match, n, arms)
        when :lambda
          emit(:closure, n, [n[0].children.map { _1[0].value }, Compiler.new.compile(n[2])])
        when :while
          start = @ops.bytesize
          emit(:iteration, n, Compiler.new.compile_while_iteration(n[0], n[1]))
          emit(:again, n, start)
          emit(:push, n)
        when :for
          expression(n[1])
          emit(:for, n, [n[0], Compiler.new.compile(n[2])])
        when :return, :try
          n[0] ? expression(n[0]) : emit(:push, n)
          emit(n.type, n)
        when :break, :continue then emit(n.type, n)
        else raise RuntimeError.new("unsupported expression `#{n.type}`", n.loc)
        end
      end

      def invocation(n, op)
        expression(n[0])
        args = n[1].children
        names = args.map do |arg|
          if arg.type == :named_arg
            expression(arg[1])
            arg[0].value
          else
            expression(arg)
            nil
          end
        end
        emit(op, n, names.any? ? names.freeze : args.size)
      end
    end
  end
end
