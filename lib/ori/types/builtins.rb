# frozen_string_literal: true

module Ori
  module Types
    module Builtins
      include Unification
      private

      def builtins
        a, b = Variable.new, Variable.new
        @constructors["Option"] = {
          "Some" => Scheme.new([a], fn(a, option(a))),
          "None" => Scheme.new([a], option(a))
        }
        @constructors["Result"] = {
          "Ok" => Scheme.new([a, b], fn(a, result(a, b))),
          "Err" => Scheme.new([a, b], fn(b, result(a, b)))
        }
        builtin = {
          "String" => type("StringType"),
          "Float" => type("FloatType"),
          "Source" => fn(STRING, STRING, SOURCE, labels: %w[path text]),
          "Span" => fn(INT, INT, SPAN, labels: %w[start end]),
          "print" => fn(a, UNIT), "eprint" => fn(a, UNIT), "panic" => fn(STRING, NEVER),
          "abs" => fn(INT, INT), "assert" => fn(BOOL, UNIT), "assert_eq" => fn(a, a, UNIT),
          "assert_snapshot" => fn(a, UNIT),
          "Doc" => type("DocType"), "gen" => type("GenNamespace")
        }
        builtin.each { |name, t| @scopes.last[name] = Binding.new(Scheme.new([a], t), false) }
        @constructors.each_value do |ctors|
          ctors.each { |name, scheme| @scopes.last[name] = Binding.new(scheme, false) }
        end
        # Declarations may shadow built-in namespaces such as Float.
        @shadowable = %w[String Float Doc gen].to_h { [_1, @scopes.last[_1]] }
      end

      def qualified_constructor(owner, id)
        prefix = owner.rpartition("::").first
        key = prefix.empty? || id.include?("::") ? id : "#{prefix}::#{id}"
        @constructors.dig(owner, key)
      end

      def member(node, count = nil)
        name = node[1].value
        if node[0].type == :const && node[1].type == :const && (ctor = qualified_constructor(node[0].value, name))
          return ctor.instantiate
        end
        t = infer(node[0])
        if @receiver_offset == node[1].loc.begin && !node.loc.is_a?(Source::Location)
          @receiver_type = t
        end
        return ERROR if t == ERROR
        if (rules = @grammars[t.name])
          rule = rules[name]
          return error(node, "rule `#{name}` is not public", "E0201") unless rule&.public
          return error(node, "rules with parameters can only be called inside a grammar") unless rule.params.empty?
          return type("Parser", rule.ret)
        end
        if (fields = @fields[t.name]) && (field = fields.last[name])
          return field.substitute(fields.first.zip(t.args).to_h)
        end
        if (attr = @attr_types[[t.name, name]])
          return attr
        end
        # Nodes of a type with attributes know their nearest ancestor of the same type.
        if name == "parent" && t.name != "Syntax" && @attr_types.each_key.any? { _1[0] == t.name }
          return option(t)
        end
        # print() fits lines in 80 columns, pretty(width:) in the given width.
        if @printable[t.name] && %w[print pretty].include?(name)
          return name == "print" ? fn(STRING) : fn(INT, STRING, labels: %w[width])
        end
        if (method = @methods[[t.name, name]])
          sig = method.instantiate
          unify(node, sig.args.first, t)
          return sig.with(args: sig.args.drop(1), labels: sig.labels.drop(1))
        end
        builtin_members(t, count)[name] || trait_member(t, name) || error(node[1], "#{t} has no member `#{name}`", "E0201")
      end

      public

      def builtin_members(t, count = nil)
        return {} unless t.is_a?(Type)
        a, b = t.args
        x = Variable.new
        case t.name
        when "StringType" then { "from_code" => fn(INT, STRING) }
        when "Rewrite" then { "apply" => fn(a, type("Strategy"), a, labels: %w[value strategy]) }
        when "FloatType" then { "nan" => fn(FLOAT), "infinity" => fn(FLOAT) }
        when "String"
          radix = count == 1 ? [INT] : []
          { "len" => fn(INT), "slice" => fn(INT, INT, STRING), "split" => fn(STRING, list(STRING)),
            "join" => fn(list(STRING), STRING), "chars" => fn(list(CHAR)), "starts_with" => fn(STRING, BOOL),
            "contains" => fn(STRING, BOOL),
            "to_int" => fn(*radix, INT), "to_int_checked" => fn(*radix, result(INT, STRING)),
            "to_float" => fn(FLOAT) }
        when "List"
          members = { "len" => fn(INT), "is_empty" => fn(BOOL), "map" => fn(fn(a, x), list(x)),
                      "filter" => fn(fn(a, BOOL), t), "fold" => fn(x, fn(x, a, x), x),
                      "get" => fn(INT, option(a)) }
          if [nil, "String", "Char"].include?(a.resolve.name)
            members["join"] = count == 1 ? fn(STRING, STRING) : fn(STRING)
          end
          members
        when "Map"
          { "len" => fn(INT), "keys" => fn(list(a)), "values" => fn(list(b)),
            "insert" => fn(a, b, t), "remove" => fn(a, t), "get" => fn(a, option(b)) }
        when "Result", "Option"
          mapped = b ? result(x, b) : option(x)
          members = { "unwrap" => fn(a), "unwrap_or" => fn(a, a), "map" => fn(fn(a, x), mapped),
                      "and_then" => fn(fn(a, mapped), mapped) }
          members["unwrap_err"] = fn(b) if b
          members
        when "Source"
          { "path" => STRING, "text" => STRING, "slice" => fn(SPAN, STRING),
            "line_col" => fn(INT, type("Tuple", INT, INT)) }
        when "Span" then { "start" => INT, "end" => INT }
        when "DocType"
          doc = type("Doc")
          { "text" => fn(STRING, doc), "line" => fn(doc), "softline" => fn(doc), "nest" => fn(INT, doc, doc),
            "group" => fn(doc, doc), "concat" => fn(list(doc), doc) }
        when "Doc" then { "render" => fn(INT, type("String"), labels: %w[width]) }
        when "GenNamespace" then generators
        when "Parser"
          { "parse" => fn(STRING, result(a, PARSE_ERROR)), "parse_source" => fn(SOURCE, result(a, PARSE_ERROR)),
            "parse_partial" => fn(STRING, type("Tuple", option(a), list(DIAGNOSTIC))), "trace" => fn(STRING, STRING),
            "parse_tree" => fn(STRING, type("SyntaxTree", a)) }
        when "SyntaxTree"
          { "root" => SYNTAX, "text" => fn(STRING), "diagnostics" => list(DIAGNOSTIC), "to_ast" => fn(option(a)),
            "edit" => fn(SPAN, STRING, type("SyntaxTree", a)) }
        when "Syntax"
          { "kind" => STRING, "span" => SPAN, "is_token" => BOOL, "text" => fn(STRING), "children" => fn(list(SYNTAX)),
            "parent" => fn(option(SYNTAX)), "find" => fn(STRING, list(SYNTAX)), "token_at" => fn(INT, option(SYNTAX)),
            "errors" => fn(list(SYNTAX)) }
        when "ParseError"
          { "diagnostics" => list(DIAGNOSTIC), "render" => fn(STRING) }
        when "Diagnostic"
          { "code" => STRING, "severity" => STRING, "message" => STRING, "span" => SPAN,
            "labels" => list(type("Tuple", SPAN, STRING)), "notes" => list(STRING), "render" => fn(STRING) }
        else {}
        end
      end

      # gen.int(min, max), gen.bool(), gen.one_of(xs), gen.list(g, max), and gen.rule(depth: n) for
      # each rule that builds a syntax tree type
      def generators
        x = Variable.new
        gen = ->(t) { type("Gen", t) }
        members = { "int" => fn(INT, INT, gen.(INT), labels: %w[min max]), "bool" => fn(gen.(BOOL)),
                    "one_of" => fn(list(x), gen.(x)), "list" => fn(gen.(x), INT, gen.(list(x)), labels: %w[elem max]) }
        @grammars.each_value do |rules|
          rules.each do |name, rule|
            ret = rule.ret.resolve
            members[name] ||= fn(INT, gen.(ret), labels: %w[depth]) if rule.params.empty? && @printable[ret.name]
          end
        end
        members
      end
    end
  end
end
