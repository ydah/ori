# frozen_string_literal: true

module Ori
  class Interp
    private

    def builtin(*params, &fn)
      Builtin.new(params.empty? ? nil : params, fn)
    end

    def install_builtins
      constructor("Option", "Some", [nil], variant: true)
      constructor("Option", "None", [], variant: true)
      %w[Ok Err].each { constructor("Result", _1, [nil], variant: true) }
      @globals.merge!(
        "Option" => Namespace.new(@globals.slice("Some", "None")),
        "Result" => Namespace.new(@globals.slice("Ok", "Err")),
        "print" => builtin { |*args| @out.puts(args.map { stringify(_1) }.join(" ")) },
        "eprint" => builtin { |*args| $stderr.puts(args.map { stringify(_1) }.join(" ")) },
        "panic" => builtin { |msg| raise RuntimeError, msg },
        "abs" => builtin { |x| checked(x.abs) },
        "assert" => builtin do |value, &site|
          unless value
            node = site.call
            expr = node.type == :call ? node[1][0] : node[0] if node
            raise RuntimeError, "assertion failed: #{expr && @source ? @source.slice(expr.loc) : 'false'}"
          end
        end,
        "assert_eq" => builtin do |a, b|
          raise RuntimeError, "assert_eq failed: #{Interp.show(a)} != #{Interp.show(b)}" unless a == b
        end,
        "assert_snapshot" => builtin do |v, &site|
          raise RuntimeError, "snapshots are only available in tests" unless @snapshot
          @snapshot.call(v, site.call)
          nil
        end,
        "String" => Namespace.new({ "from_code" => builtin { |c| c.chr(Encoding::UTF_8) } }),
        "Doc" => Namespace.new({
          "text" => builtin { |s| Pretty::Text.new(s) }, "line" => builtin { Pretty::LINE },
          "softline" => builtin { Pretty::SOFTLINE }, "nest" => builtin { |i, d| Pretty::Nest.new(i, d) },
          "group" => builtin { |d| Pretty::Group.new(d) }, "concat" => builtin { |ds| Pretty::Concat.new(ds) }
        }),
        "gen" => Generators.new,
        "Strategy" => Namespace.new(%w[BottomUp TopDown Innermost Once].to_h { [_1, Variant.new("Strategy::#{_1}", [])] }),
        "\0quote" => builtin { |node, *values| quote_value(node, values) },
        "Float" => Namespace.new({ "nan" => builtin { Float::NAN }, "infinity" => builtin { Float::INFINITY } }),
        "Source" => builtin("path", "text") { |path, text| Source.new(text, path: path) },
        "Span" => builtin("start", "end") do |a, b|
          raise RuntimeError, "invalid range for Span" unless a.between?(0, b)
          a...b
        end
      )
    end

    def index(value, key)
      if value.is_a?(Hash) ? value.key?(key) : key.between?(0, value.size - 1)
        value.is_a?(String) ? Char.new(value[key]) : value[key]
      else
        raise RuntimeError, "index out of bounds: #{Interp.show(key)}"
      end
    end

    def type_name(v)
      case v
      when Variant then @owners[v.name]
      when Integer then "Int"
      when Float then "Float"
      when true, false then "Bool"
      when Char then "Char"
      when String then "String"
      when Array then "List"
      when Hash then "Map"
      when Source then "Source"
      when Range then "Span"
      when Diagnostic then "Diagnostic"
      when PEG::Parser, LR::Parser then "Parser"
      when PEG::ParseError then "ParseError"
      when CST::Syntax then "Syntax"
      when CST::Tree then "SyntaxTree"
      end
    end

    def member(v, name)
      if v.is_a?(Variant) && (field = @fields[v.name]&.index(name))
        return v.fields[field]
      end
      if %w[print pretty].include?(name) && v.is_a?(Variant) && (grammar = @printable[type_name(v)])
        printer = @printers[grammar] ||= PEG::Printer.new(@globals.fetch(grammar))
        rule = printer.rule_for(type_name(v))
        return builtin { printer.print(v, rule, 80) } if name == "print"
        return builtin("width") { |width| printer.print(v, rule, width) }
      end
      unless @attrs.empty?
        code = @attrs[[type_name(v), name]]
        return attribute(v, name, code) if code
        return option(ancestor(v)) if name == "parent" && @track_parents && v.is_a?(Variant)
      end
      if !@methods.empty? && (fn = @methods[[type_name(v), name]])
        return builtin { |*args| fn.fn.call(v, *args) } if fn.is_a?(Builtin)
        return Closure.new(fn.params.drop(1), fn.body, fn.env.child(fn.params.first => v))
      end
      if (fn = STRUCTURAL[name]) && !v.is_a?(Namespace) && STRUCTURAL_TYPES.include?(type_name(v))
        return builtin { |*args| fn.fn.call(v, *args) }
      end
      case v
      when Namespace then return v.members.fetch(name) { raise RuntimeError, "undefined name `#{name}`" }
      when Variant then return result_method(v, name) if %w[Some None Ok Err].include?(v.name)
      when String then return string_method(v, name)
      when Array then return list_method(v, name)
      when Hash then return map_method(v, name)
      when Source
        case name
        when "path" then return v.path
        when "text" then return v.text
        when "line_col"
          return builtin do |offset|
            check_offset(v, offset)
            Tuple.new(v.line_col(offset))
          end
        when "slice"
          return builtin do |span|
            check_offset(v, span.begin)
            check_offset(v, span.end)
            v.slice(span)
          end
        end
      when Range
        return v.begin if name == "start"
        return v.end if name == "end"
      when Diagnostic
        case name
        when "code", "message", "notes" then return v.public_send(name)
        when "labels" then return v.labels.map { Tuple.new(_1) }
        when "span" then return v.loc
        when "severity" then return v.severity.to_s
        when "render" then return builtin { v.render }
        end
      when PEG::Grammar then return v.parser(name)
      when Pretty::Text, Pretty::Line, Pretty::Nest, Pretty::Group, Pretty::Concat
        return builtin("width") { |width| Pretty.render(v, width) } if name == "render"
      when Generators then return generator(name)
      when Rewriter
        return builtin("value", "strategy") { |value, strategy| rewrite(v, value, strategy) } if name == "apply"
      when PEG::Parser, LR::Parser
        if %w[parse parse_source parse_partial parse_tree trace].include?(name)
          return builtin { |src| v.public_send(name, src) }
        end
      when CST::Tree
        case name
        when "root", "diagnostics" then return v.public_send(name)
        when "text" then return builtin { v.text }
        when "to_ast" then return builtin { v.value }
        when "edit" then return builtin { |span, text| v.edit(span, text) }
        end
      when CST::Syntax
        case name
        when "kind", "span" then return v.public_send(name)
        when "is_token" then return v.token?
        when "text", "children", "errors" then return builtin { v.public_send(name) }
        when "parent" then return builtin { option(v.parent) }
        when "find" then return builtin { |kind| v.find(kind) }
        when "token_at" then return builtin { |offset| option(v.token_at(offset)) }
        end
      when PEG::ParseError
        return v.diagnostics if name == "diagnostics"
        return builtin { v.render } if name == "render"
      end
      raise RuntimeError, "undefined member `#{name}`"
    end

    def generator(name)
      case name
      when "int" then builtin("min", "max") { |lo, hi| Gen.new(->(r) { r.rand(lo..hi) }) }
      when "bool" then builtin { Gen.new(->(r) { r.rand(2).zero? }) }
      when "one_of" then builtin { |xs| Gen.new(->(r) { xs.sample(random: r) }) }
      when "list" then builtin("elem", "max") { |g, max| Gen.new(->(r) { Array.new(r.rand(0..max)) { g.draw.(r) } }) }
      else
        @globals.each_value do |g|
          next unless g.is_a?(PEG::Grammar) && g.declaration[1].children.any? { _1.type == :rule_decl && _1[2].value == name }
          printer = @printers[g.declaration[0].value] ||= PEG::Printer.new(g)
          return builtin("depth") { |depth| Gen.new(->(r) { printer.generate(name, depth, r) }) }
        end
        raise RuntimeError, "undefined member `#{name}`"
      end
    end

    def option(value) = value ? Variant.new("Some", [value]) : @globals["None"]

    def check_offset(source, offset)
      size = source.text.bytesize
      return if offset == size || (offset.between?(0, size - 1) && source.text.getbyte(offset) & 0xc0 != 0x80)
      raise RuntimeError, "byte offset #{offset} is not a character boundary"
    end

    def result_method(v, name)
      success = %w[Some Ok].include?(v.name)
      value = v.fields.first
      case name
      when "unwrap", "unwrap_err"
        builtin do
          raise RuntimeError, "cannot call `#{name}` on #{v}" unless success == (name == "unwrap")
          value
        end
      when "unwrap_or" then builtin { |fallback| success ? value : fallback }
      when "map" then builtin { |f| success ? Variant.new(v.name, [call(f, [value])]) : v }
      when "and_then" then builtin { |f| success ? call(f, [value]) : v }
      else raise RuntimeError, "undefined method `#{name}`"
      end
    end

    def string_method(v, name)
      case name
      when "len" then builtin { v.length }
      when "slice" then builtin { |start, length| v.slice(start, length) || raise(RuntimeError, "string index out of bounds") }
      when "split" then builtin { |sep| v.split(sep) }
      when "join" then builtin { |parts| parts.join(v) }
      when "chars" then builtin { v.each_char.map { Char.new(_1) } }
      when "starts_with" then builtin { |prefix| v.start_with?(prefix) }
      when "contains" then builtin { |part| v.include?(part) }
      when "to_float" then builtin { Float(v) }
      when "to_int", "to_int_checked"
        builtin do |base = 10|
          i = Integer(v, base, exception: false)
          if i && INT_RANGE.cover?(i)
            name == "to_int" ? i : Variant.new("Ok", [i])
          else
            msg = "cannot convert #{v.inspect} to Int"
            raise RuntimeError, msg if name == "to_int"
            Variant.new("Err", [msg])
          end
        end
      else raise RuntimeError, "undefined method `#{name}`"
      end
    end

    def list_method(v, name)
      case name
      when "len" then builtin { v.size }
      when "is_empty" then builtin { v.empty? }
      when "map" then builtin { |f| v.map { call(f, [_1]) } }
      when "filter" then builtin { |f| v.select { call(f, [_1]) } }
      when "fold" then builtin { |init, f| v.reduce(init) { |acc, x| call(f, [acc, x]) } }
      when "get" then builtin { |i| i.between?(0, v.size - 1) ? Variant.new("Some", [v[i]]) : @globals["None"] }
      when "join" then builtin { |sep = ""| v.join(sep) }
      else raise RuntimeError, "undefined method `#{name}`"
      end
    end

    def map_method(v, name)
      case name
      when "len" then builtin { v.size }
      when "insert" then builtin { |k, x| v.merge(k => x) }
      when "remove" then builtin { |k| v.except(k) }
      when "get" then builtin { |k| v.key?(k) ? Variant.new("Some", [v[k]]) : @globals["None"] }
      when "keys" then builtin { v.keys }
      when "values" then builtin { v.values }
      else raise RuntimeError, "undefined method `#{name}`"
      end
    end
  end
end
