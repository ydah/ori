# frozen_string_literal: true

require_relative "interp/patterns"
require_relative "interp/stdlib"

module Ori
  class Interp
    class RuntimeError < Ori::Error
      attr_reader :loc

      def initialize(message, loc = nil)
        @loc = loc
        super(message)
      end
    end

    ReturnSignal = Data.define(:value, :loc)
    Variant = Data.define(:name, :fields) do
      def to_s
        label = name.split("::").last
        fields.empty? ? label : "#{label}(#{fields.map { Interp.show(_1) }.join(', ')})"
      end
    end
    class Tuple < Array; end
    class Char < String; end
    Namespace = Data.define(:members)
    Closure = Data.define(:params, :body, :env)
    Builtin = Data.define(:params, :fn)

    # Each binding captures its enclosing environment at definition time. Only var bindings share updates.
    class Env
      def initialize(parent = nil, vars = {}, mutable: false)
        @parent, @vars, @mutable = parent, vars, mutable
      end

      def child(vars) = Env.new(self, vars)

      def get(name)
        return @vars[name] if @vars.key?(name)
        raise RuntimeError, "undefined name `#{name}`" unless @parent
        @parent.get(name)
      end

      def assign(name, value)
        return @parent.assign(name, value) if @parent && !@vars.key?(name)
        raise RuntimeError, "cannot reassign `#{name}`" unless @mutable
        @vars[name] = value
      end
    end

    def self.show(v)
      case v
      when String then v.inspect
      when Tuple then "(#{v.map { show(_1) }.join(', ')})"
      when Array then "[#{v.map { show(_1) }.join(', ')}]"
      when Hash then v.empty? ? "[:]" : "[#{v.map { |k, x| "#{show(k)}: #{show(x)}" }.join(', ')}]"
      when Closure, Builtin then "<fn>"
      when nil then "()"
      else v.to_s
      end
    end

    attr_writer :source

    def initialize(out: $stdout, source: nil, &snapshot)
      @out, @source, @snapshot = out, source, snapshot
      @globals = {}
      @root = Env.new(nil, @globals)
      @methods = {}
      @owners = {}
      @fields = {}
      install_builtins
    end

    def load(ast)
      decls = ast.children.map { _1.type == :pub ? _1[0] : _1 }
      lets, others = decls.partition { _1.type == :let }
      others.each { declare(_1) }
      lets.each { |n| @globals.merge!(bind(n[0], evaluate(n[2]))) }
      self
    end

    def run(ast)
      load(ast)
      main = @globals.fetch("main") { raise RuntimeError.new("missing `main` function", ast.loc) }
      call(main, [])
    rescue RuntimeError => e
      raise if e.loc
      raise RuntimeError.new(e.message, ast.loc)
    end

    def evaluate(node, bindings = {})
      eval_node(node, @root.child(bindings))
    end

    def run_test(decl)
      failure = catch(:return) { return evaluate(decl[1]) }
      raise RuntimeError.new(stringify(failure.value), failure.loc)
    end

    private

    def declare(d)
      name = d[0]&.value
      case d.type
      when :fn_decl
        fn = Closure.new(d[2].children.map { _1[0].value }, d[4], @root)
        if d[0].type == :method_name
          @methods[d[0].children.map(&:value)] = fn
        else
          @globals[name] = fn
        end
      when :struct_decl
        constructor(name, name, d[2].children.map { _1[0].value })
      when :enum_decl
        members = d[2].children.to_h do |v|
          ctor = v[0].value
          constructor(name, ctor, v[1] ? v[1].children.map { _1[0]&.value } : [], variant: true)
          [ctor.split("::").last, @globals.fetch(ctor)]
        end
        @globals[name] ||= Namespace.new(members)
      when :grammar_decl
        @globals[name] = PEG::Grammar.new(d, @source, self)
      end
    end

    def constructor(owner, name, fields, variant: false)
      @owners[name] = owner
      @fields[name] = fields
      @globals[name] = if fields.empty? && variant
                         Variant.new(name, [])
                       else
                         Builtin.new(fields, ->(*args) { Variant.new(name, args) })
                       end
    end

    def call(f, args, node = nil)
      unless f.is_a?(Builtin) || f.is_a?(Closure)
        raise RuntimeError, "#{Interp.show(f)} is not callable"
      end
      if f.params && args.size != f.params.size
        raise RuntimeError, "wrong number of arguments (expected #{f.params.size}, got #{args.size})"
      end
      return f.fn.call(*args) { node } if f.is_a?(Builtin)

      env = f.env.child(f.params.zip(args).to_h)
      catch(:return) { return eval_node(f.body, env) }.value
    end

    def invoke(n, env, args = [])
      f = eval_node(n[0], env)
      remaining = nil
      n[1].children.each do |arg|
        if arg.type == :named_arg
          name = arg[0].value
          raise RuntimeError, "named arguments are not supported" unless f.respond_to?(:params) && f.params
          remaining ||= (args.size...f.params.size).to_a
          i = remaining.delete(f.params.index(name))
          raise RuntimeError, "unknown or duplicate argument `#{name}`" unless i
          args[i] = eval_node(arg[1], env)
        elsif remaining
          i = remaining.shift or raise RuntimeError, "too many arguments"
          args[i] = eval_node(arg, env)
        else
          args << eval_node(arg, env)
        end
      end
      raise RuntimeError, "too few arguments" if remaining && !remaining.empty?
      call(f, args, n)
    end

    def eval_node(n, env)
      case n.type
      when :int then checked(n.value)
      when :char then Char.new(n.value)
      when :float, :bool, :string then n.value
      when :interp then n.children.map { stringify(eval_node(_1, env)) }.join
      when :ident, :const then env.get(n.value)
      when :magic then env.get("@#{n.value}")
      when :unit then nil
      when :list_lit then n.children.map { eval_node(_1, env) }
      when :tuple then Tuple.new(n.children.map { eval_node(_1, env) })
      when :map_lit then n.children.to_h { |pair| [eval_node(pair[0], env), eval_node(pair[1], env)] }
      when :index then index(eval_node(n[0], env), eval_node(n[1], env))
      when :member then member(eval_node(n[0], env), n[1].value)
      when :unary
        return !eval_node(n[0], env) if n.op == :!
        checked(-(n[0].type == :int ? n[0].value : eval_node(n[0], env)))
      when :binary then binary(n, env)
      when :call then invoke(n, env)
      when :block then eval_block(n.children, env)
      when :if
        branch = eval_node(n[0], env) ? n[1] : n[2]
        value = eval_node(branch, env) if branch
        n[2] ? value : nil
      when :match then eval_match(n, env)
      when :lambda then Closure.new(n[0].children.map { _1[0].value }, n[2], env)
      when :return then throw :return, ReturnSignal.new(n[0] && eval_node(n[0], env), n.loc)
      when :try
        result = eval_node(n[0], env)
        unless result.is_a?(Variant) && %w[Ok Some Err None].include?(result.name)
          raise RuntimeError, "`?` requires an Option or Result"
        end
        throw :return, ReturnSignal.new(result, n.loc) if %w[Err None].include?(result.name)
        result.fields.first
      when :break, :continue then throw n.type
      when :assign
        name = n[0].value
        old = env.get(name) unless n.op == :"="
        value = eval_node(n[1], env)
        value = checked(old + value) if n.op == :"+="
        value = checked(old - value) if n.op == :"-="
        env.assign(name, value)
        nil
      when :while, :for then eval_loop(n, env)
      else raise RuntimeError, "unsupported expression `#{n.type}`"
      end
    rescue RuntimeError => e
      raise if e.loc
      raise RuntimeError.new(e.message, n.loc)
    rescue ZeroDivisionError
      raise RuntimeError.new("division by zero", n.loc)
    rescue ArgumentError, RangeError, TypeError => e
      raise RuntimeError.new(e.message, n.loc)
    end

    def eval_block(stmts, env)
      result = nil
      stmts.each do |s|
        case s.type
        when :let
          env = env.child(bind(s[0], eval_node(s[2], env)))
          result = nil
        when :var
          env = Env.new(env, { s[0].value => eval_node(s[2], env) }, mutable: true)
          result = nil
        else
          result = eval_node(s, env)
        end
      end
      result
    end

    def eval_loop(n, env)
      catch(:break) do
        if n.type == :while
          while eval_node(n[0], env)
            catch(:continue) { eval_node(n[1], env) }
          end
        else
          each_item(eval_node(n[1], env)) do |item|
            catch(:continue) { eval_node(n[2], env.child(bind(n[0], item))) }
          end
        end
      end
      nil
    end

    def each_item(value)
      if value.is_a?(String)
        value.each_char { yield Char.new(_1) }
      elsif value.is_a?(Range) && value.begin.is_a?(Char)
        Range.new(value.begin.ord, value.end.ord, value.exclude_end?).each do |cp|
          yield Char.new(cp.chr(Encoding::UTF_8)) unless cp.between?(0xd800, 0xdfff)
        end
      else
        value.each { yield _1 }
      end
    end

    def binary(n, env)
      l = eval_node(n[0], env)
      return l && eval_node(n[1], env) if n.op == :"&&"
      return l || eval_node(n[1], env) if n.op == :"||"
      return invoke(n[1], env, [l]) if n.op == :"|>" && n[1].type == :call

      r = eval_node(n[1], env)
      case n.op
      when :+, :-, :*, :<, :<=, :>, :>= then checked(l.public_send(n.op, r))
      when :/ then l.is_a?(Integer) ? checked((l - l.remainder(r)).div(r)) : l / r
      when :% then l.remainder(r)
      when :== then l == r
      when :!= then l != r
      when :"|>" then call(r, [l], n)
      when :".." then l...r
      when :"..=" then l..r
      end
    end

    INT_RANGE = (-(1 << 63)...(1 << 63))

    def checked(value)
      raise RuntimeError, "integer overflow" if value.is_a?(Integer) && !INT_RANGE.cover?(value)
      value
    end

    def stringify(v) = v.is_a?(String) ? v : Interp.show(v)
  end
end
