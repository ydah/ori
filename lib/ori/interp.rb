# frozen_string_literal: true

module Ori
  # A minimal tree-walking interpreter for testing the first prototype without type checking.
  class Interp
    class RuntimeError < Ori::Error; end
    ReturnSignal = Struct.new(:value)
    Variant = Data.define(:name, :fields) do
      def to_s = fields.empty? ? name : "#{name}(#{fields.map { Interp.show(_1) }.join(', ')})"
    end
    Closure = Data.define(:params, :body, :env)

    # Each block has a child scope. Assignments update the scope that defines the variable.
    class Env
      def initialize(parent = nil) = (@vars = {}; @parent = parent)
      def child = Env.new(self)
      def define(name, value) = @vars[name] = value
      def defined?(name) = @vars.key?(name) || (@parent&.defined?(name) || false)

      def get(name)
        return @vars[name] if @vars.key?(name)
        @parent ? @parent.get(name) : raise(KeyError, name)
      end

      def assign(name, value)
        return @vars[name] = value if @vars.key?(name)
        @parent ? @parent.assign(name, value) : raise(RuntimeError, "cannot assign to undefined variable `#{name}`")
      end
    end
    Builtin = Data.define(:name, :fn)

    def self.show(v)
      case v
      when String then v.inspect
      when Array then "[#{v.map { show(_1) }.join(', ')}]"
      when nil then "()"
      else v.to_s
      end
    end

    def initialize(out: $stdout)
      @out = out
      @globals = {
        "print" => Builtin.new("print", ->(args) { @out.puts(args.map { _1.is_a?(String) ? _1 : Interp.show(_1) }.join(" ")) }),
      }
    end

    def run(ast)
      ast.children.each { |decl| declare(decl.type == :pub ? decl[0] : decl) }
      main = @globals.fetch("main") { raise RuntimeError, "missing `main` function" }
      call(main, [])
    end

    private

    def declare(d)
      case d.type
      when :fn_decl
        name = d[0].value
        @globals[name] = Closure.new(d[2].children.map { _1[0].value }, d[4], Env.new)
      when :enum_decl
        d[2].children.each do |v|
          ctor = v[0].value  # Define ctor inside the block so each lambda captures its own value.
          arity = v[1] ? v[1].children.size : 0
          @globals[ctor] = arity.zero? ? Variant.new(ctor, []) : Builtin.new(ctor, ->(args) { Variant.new(ctor, args) })
        end
      end
    end

    def call(f, args)
      case f
      when Builtin then f.fn.call(args)
      when Closure
        env = f.env.child
        f.params.zip(args).each { |name, value| env.define(name, value) }
        begin
          eval_node(f.body, env)
        rescue ReturnSignal => r
          r.value
        end
      else raise RuntimeError, "#{Interp.show(f)} is not callable"
      end
    end

    def lookup(name, env)
      return env.get(name) if env.defined?(name)
      @globals.fetch(name) { raise RuntimeError, "undefined name `#{name}`" }
    end

    def eval_node(n, env)
      case n.type
      when :int, :float, :bool then n.value
      when :string then n.value
      when :interp
        n.children.map.with_index { |c, i| i.even? ? c.value : stringify(eval_node(c, env)) }.join
      when :ident, :const then lookup(n.value, env)
      when :unit then nil
      when :list_lit then n.children.map { eval_node(_1, env) }
      when :tuple then n.children.map { eval_node(_1, env) }
      when :unary
        v = eval_node(n[0], env)
        n.op == :- ? -v : !v
      when :binary then binary(n, env)
      when :call
        f = eval_node(n[0], env)
        call(f, n[1].children.map { eval_node(_1.type == :named_arg ? _1[1] : _1, env) })
      when :block then eval_block(n.children, env)
      when :if
        if eval_node(n[0], env) then eval_node(n[1], env)
        elsif n[2] then eval_node(n[2], env)
        end
      when :match
        v = eval_node(n[0], env)
        n[1].children.each do |arm|
          binds = match(arm[0], v)
          next unless binds
          arm_env = env.child
          binds.each { |k, v| arm_env.define(k, v) }
          next if arm[1] && !eval_node(arm[1], arm_env)
          return eval_node(arm[2], arm_env)
        end
        raise RuntimeError, "no pattern matches #{Interp.show(v)}"
      when :lambda then Closure.new(n[0].children.map { _1[0].value }, n[2], env)
      when :return then raise ReturnSignal.new(n[0] && eval_node(n[0], env))
      else raise RuntimeError, "unimplemented expression `#{n.type}`"
      end
    end

    def eval_block(stmts, env)
      env = env.child
      result = nil
      stmts.each do |s|
        case s.type
        when :let
          binds = match(s[0], eval_node(s[2], env)) or raise RuntimeError, "value does not match the `let` pattern"
          binds.each { |k, v| env.define(k, v) }
          result = nil
        when :var
          env.define(s[0].value, eval_node(s[2], env))
          result = nil
        when :assign
          name = s[0].value
          v = eval_node(s[1], env)
          env.assign(name, s.op == :"=" ? v : env.get(name).public_send(s.op.to_s.delete("="), v))
          result = nil
        when :while
          eval_node(s[1], env) while eval_node(s[0], env)
          result = nil
        else
          result = eval_node(s, env)
        end
      end
      result
    end

    def binary(n, env)
      return eval_node(n[0], env) && eval_node(n[1], env) if n.op == :"&&"
      return eval_node(n[0], env) || eval_node(n[1], env) if n.op == :"||"
      l = eval_node(n[0], env)
      r = eval_node(n[1], env)
      case n.op
      when :+, :-, :*, :<, :<=, :>, :>=, :% then l.public_send(n.op, r)
      when :/ then l.is_a?(Integer) ? l.div(r) : l / r
      when :== then l == r
      when :!= then l != r
      when :"|>" then call(r, [l])
      else raise RuntimeError, "unimplemented operator `#{n.op}`"
      end
    end

    # Return a hash of bindings if the pattern matches, or nil otherwise.
    def match(p, v)
      case p.type
      when :pat_wild then {}
      when :pat_bind then { p[0].value => v }
      when :pat_lit then p[0].value == v ? {} : nil
      when :pat_or then p.children.each { |alt| (b = match(alt, v)) and return b }; nil
      when :pat_as then (b = match(p[0], v)) && b.merge(p[1].value => v)
      when :pat_tuple
        return nil unless v.is_a?(Array) && v.size == p.children.size
        p.children.zip(v).each_with_object({}) { |(pp, vv), acc| (b = match(pp, vv)) ? acc.merge!(b) : (return nil) }
      when :pat_ctor
        name = p[0].children.last.value
        return nil unless v.is_a?(Variant) && v.name == name
        fields = p[1] ? p[1].children : []
        return nil unless fields.size == v.fields.size
        fields.zip(v.fields).each_with_object({}) do |(fp, fv), acc|
          fp = fp[1] if fp.type == :pat_field
          (b = match(fp, fv)) ? acc.merge!(b) : (return nil)
        end
      else raise RuntimeError, "unimplemented pattern `#{p.type}`"
      end
    end

    def stringify(v) = v.is_a?(String) ? v : Interp.show(v)
  end
end
