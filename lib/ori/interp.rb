# frozen_string_literal: true

require_relative "interp/compiler"
require_relative "interp/patterns"
require_relative "interp/stdlib"
require_relative "interp/quotes"
require_relative "peg/printer"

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
    # A generator of random values for prop tests
    Gen = Data.define(:draw)
    Generators = Class.new

    # The methods of Eq, Hash and Show that every built-in type has and @derive gives
    STRUCTURAL = {
      "eq" => Builtin.new(nil, ->(a, b) { a == b }),
      "hash" => Builtin.new(nil, ->(a) { a.hash & ((1 << 62) - 1) }),
      "show" => Builtin.new(nil, ->(a) { Interp.show(a) })
    }.freeze
    STRUCTURAL_TYPES = %w[Int Float Bool Char String List Map Span Option Result].freeze

    # Each binding captures its enclosing environment at definition time. Only var bindings share updates.
    class Env
      def initialize(parent = nil, vars = {}, mutable: false)
        @parent, @vars, @mutable = parent, vars, mutable
      end

      def child(vars) = Env.new(self, vars)
      def variable(name, value) = Env.new(self, { name => value }, mutable: true)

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
      @compiled = {}.compare_by_identity
      @globals = {}
      @root = Env.new(nil, @globals)
      @methods = {}
      @owners = {}
      @fields = {}
      @trait_defaults = {}
      @attrs = {}
      @attr_cache = {}.compare_by_identity
      @parents = ObjectSpace::WeakMap.new
      @quote_templates = {}.compare_by_identity
      @quote_types = {}.compare_by_identity
      @rewrite_limit = REWRITE_LIMIT
      @printable = {}
      @printers = {}
      install_builtins
    end

    def load(ast)
      @attributes = ast.children.to_h { [_1.decl, _1.attributes] }.compare_by_identity
      decls = ast.children.map(&:decl)
      lets, others = decls.partition { _1.type == :let }
      traits, others = others.partition { _1.type == :trait_decl }
      traits.each { declare(_1) }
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
      # Only grammar actions run repeatedly. Do not retain one-off REPL expressions.
      code = bindings.empty? ? Compiler.new.compile(node) : (@compiled[node] ||= Compiler.new.compile(node))
      execute(code, @root.child(bindings))
    end

    def run_test(decl)
      failure = catch(:return) { return evaluate(decl[1]) }
      raise RuntimeError.new(stringify(failure.value), failure.loc)
    end

    # Runs a prop's block on values from its generator; a failure names the value it failed on.
    def run_prop(decl, random, cases)
      gen = evaluate(decl[2])
      cases.times do
        value = gen.draw.(random)
        begin
          failure = catch(:return) do
            evaluate(decl[3], bind(decl[1], value))
            nil
          end
          raise RuntimeError.new(stringify(failure.value), failure.loc) if failure
        rescue RuntimeError => e
          raise RuntimeError.new("#{e.message}\nfailing value: #{Interp.show(value)}", e.loc)
        end
      end
    end

    private

    def declare(d)
      name = d[0]&.value
      case d.type
      when :fn_decl
        fn = Closure.new(d[2].children.map { _1[0].value }, Compiler.new.compile(d[4]), @root)
        if d[0].type == :method_name
          @methods[d[0].children.map(&:value)] = fn
        else
          @globals[name] = fn
        end
      when :trait_decl
        @trait_defaults[name] = d[2].children.select { _1.type == :fn_decl }.to_h { [_1[0].value, method_closure(_1)] }
      when :impl_decl
        target = (d[1].type == :type_app ? d[1][0] : d[1])[0].value
        trait = (d[0].type == :type_app ? d[0][0] : d[0])[0].value
        given = d[2].children.to_h { [_1[0].value, method_closure(_1)] }
        @trait_defaults.fetch(trait, {}).merge(given).each { |method, fn| @methods[[target, method]] = fn }
      when :rewrite_decl then declare_rewrite(d)
      when :attr_decl
        @attrs[[name, d[1].value]] = Compiler.new.compile(d[3])
        @track_parents = true unless name == "Syntax"
      when :struct_decl
        derive(d)
        constructor(name, name, d[2].children.map { _1[0].value })
      when :enum_decl
        derive(d)
        syntax = (@attributes&.fetch(d, []) || []).find { _1[0].value == "syntax" }
        @printable[name] = syntax[1][0].value if syntax
        members = d[2].children.to_h do |v|
          ctor = v[0].value
          constructor(name, ctor, v[1] ? v[1].children.map { _1[0]&.value } : [], variant: true)
          [ctor.split("::").last, @globals.fetch(ctor)]
        end
        @globals[name] ||= Namespace.new(members)
      when :grammar_decl
        @globals[name] = PEG::Grammar.new(d, @source, self, attributes: @attributes&.fetch(d, []) || [])
      end
    end

    def method_closure(d) = Closure.new(d[2].children.map { _1[0].value }, Compiler.new.compile(d[4]), @root)

    # @derive(Eq, Hash, Show) gives a type the structural eq, hash and show.
    def derive(d)
      (@attributes&.fetch(d, []) || []).each do |attr|
        next unless attr[0].value == "derive"
        attr[1].children.each do |arg|
          method = { "Eq" => "eq", "Hash" => "hash", "Show" => "show" }[arg.value]
          @methods[[d[0].value, method]] = STRUCTURAL.fetch(method) if method
        end
      end
    end

    def constructor(owner, name, fields, variant: false)
      @owners[name] = owner
      @fields[name] = fields
      @globals[name] = if fields.empty? && variant
                         Variant.new(name, [])
                       else
                         Builtin.new(fields, ->(*args) { @track_parents ? linked(name, args) : Variant.new(name, args) })
                       end
    end

    # A node and the parent links of its children. A child without fields is copied, since
    # every use of such a variant is otherwise the same object.
    def linked(name, args)
      args = args.map { _1.is_a?(Variant) && _1.fields.empty? && !BUILTIN_VARIANTS.include?(_1.name) ? Variant.new(_1.name, []) : _1 }
      node = Variant.new(name, args)
      link = lambda do |child|
        case child
        when Variant then @parents[child] = node
        when Array then child.each(&link)
        end
      end
      args.each(&link)
      node
    end

    BUILTIN_VARIANTS = %w[None].freeze

    def ancestor(node)
      owner = type_name(node)
      current = node
      while (current = @parents[current])
        return current if type_name(current) == owner
      end
      nil
    end

    def attribute(node, name, code)
      cache = @attr_cache[node] ||= {}
      if cache.key?(name)
        raise RuntimeError, "attribute `#{type_name(node)}.#{name}` depends on itself" if cache[name].equal?(Computing)
        return cache[name]
      end
      cache[name] = Computing
      cache[name] = execute(code, @root.child("self" => node))
    rescue StandardError
      cache.delete(name) if cache[name].equal?(Computing)
      raise
    end

    Computing = Object.new.freeze

    def call(f, args, node = nil)
      unless f.is_a?(Builtin) || f.is_a?(Closure)
        raise RuntimeError, "#{Interp.show(f)} is not callable"
      end
      if f.params && args.size != f.params.size
        raise RuntimeError, "wrong number of arguments (expected #{f.params.size}, got #{args.size})"
      end
      return f.fn.call(*args) { node } if f.is_a?(Builtin)

      env = f.env.child(f.params.zip(args).to_h)
      catch(:return) { return execute(f.body, env) }.value
    end

    def order_arguments(f, values, names)
      raise RuntimeError, "named arguments are not supported" unless f.respond_to?(:params) && f.params
      prefix = values.size - names.size
      remaining = (prefix...f.params.size).to_a
      ordered = values.take(prefix)
      names.each_with_index do |name, i|
        if name
          slot = remaining.delete(f.params.index(name))
          raise RuntimeError, "unknown or duplicate argument `#{name}`" unless slot
        else
          slot = remaining.shift or raise RuntimeError, "too many arguments"
        end
        ordered[slot] = values[prefix + i]
      end
      raise RuntimeError, "too few arguments" unless remaining.empty?
      ordered
    end

    def tuple(values) = Tuple.new(values)
    def interpolate(values) = values.map { stringify(_1) }.join
    def closure(spec, env) = Closure.new(*spec, env)

    def propagate(value, node)
      unless value.is_a?(Variant) && %w[Ok Some Err None].include?(value.name)
        raise RuntimeError, "`?` requires an Option or Result"
      end
      return_from(value, node) if %w[Err None].include?(value.name)
      value.fields.first
    end

    def return_from(value, node)
      throw :return, ReturnSignal.new(value, node.loc)
    end

    def execute(code, env)
      site = []
      Native.execute(self, code, env, site)
    rescue RuntimeError => e
      raise if e.loc
      raise RuntimeError.new(e.message, site.first.loc)
    rescue ZeroDivisionError
      raise RuntimeError.new("division by zero", site.first.loc)
    rescue ArgumentError, RangeError, TypeError => e
      raise RuntimeError.new(e.message, site.first.loc)
    end

    def iteration(code, env)
      catch(:break) do
        catch(:continue) { execute(code, env) }
        true
      end
    end

    def for_loop(spec, env, value)
      pattern, body = spec
      name = pattern[0].value if pattern.type == :pat_bind
      each_item(value) do |item|
        bindings = name ? { name => item } : bind(pattern, item)
        break unless iteration(body, env.child(bindings))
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

    def binary(op, l, r, n)
      case op
      when :+, :-, :*, :<, :<=, :>, :>= then checked(l.public_send(op, r))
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

    # A type's own Show is how it appears in strings.
    def stringify(v)
      return v if v.is_a?(String)
      fn = @methods[[type_name(v), "show"]] if v.is_a?(Variant)
      fn.is_a?(Closure) ? call(member(v, "show"), []) : Interp.show(v)
    end
  end
end
