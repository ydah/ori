# frozen_string_literal: true

module Ori
  class LSP
    class Symbols
      Entry = Data.define(:kind, :source, :loc)
      COMPLETION_KINDS = { method: 2, function: 3, field: 5, variable: 6, module: 9, enum: 13,
                           variant: 20, struct: 22, type: 25 }.freeze

      def initialize(source, sources)
        @source = source
        @sources = sources
        @members = {}.compare_by_identity
        @imports = {}
      end

      def visible(offset, receiver = nil)
        parsed = Parser.parse(@source.text, path: @source.path)
        return {} unless parsed.ast
        unless receiver == :expression
          names = declarations(parsed.ast, @source, offset: offset)
          descend(parsed.ast, names, offset)
          return names unless receiver
          scope = receiver.reduce(names) { |table, name| members(table[name]) }
          return scope unless scope.empty?
        end
        inferred_members(parsed, offset)
      end

      private

      def recover_statements(node)
        return if node.type == :missing || node.type == :error
        sequence = node.type == :program || node.type == :block
        children = node.children.map do |child|
          next unless child
          recovered = recover_statements(child)
          return unless recovered || sequence
          recovered
        end
        children.compact! if sequence
        node.with(children: children.freeze)
      end

      def inferred_members(parsed, offset)
        unless parsed.success?
          parsed = ParseResult.new(recover_statements(parsed.ast), [], parsed.source)
        end
        ast = Resolve.link(parsed, sources: @sources).ast
        checker = Types::Checker.new(@source)
        type = checker.receiver_type(ast, offset)
        return {} unless type.is_a?(Types::Type)

        names = checker.builtin_members(type).transform_values do |signature|
          Entry.new(COMPLETION_KINDS[signature.name == "fn" ? :method : :field], nil, nil)
        end
        ast.children.each do |item|
          imported = item.loc.is_a?(Source::Location)
          next if imported && item.type != :pub
          source = imported ? item.loc.source : @source
          decl = item.type == :pub ? item[0] : item
          name = decl[0]
          if decl.type == :struct_decl && name.value == type.name
            decl[2].children.each { add(names, _1[0], :field, source) }
          elsif decl.type == :grammar_decl && type.name == "grammar #{name.value}"
            names.merge!(rules(decl, source, public_only: true))
          elsif decl.type == :fn_decl && name.type == :method_name && name[0].value == type.name
            add(names, name[1], :method, source)
          end
        end
        names
      end

      def add(names, token, kind = :variable, source = @source)
        entry = Entry.new(COMPLETION_KINDS.fetch(kind), source, token.loc)
        names[token.value] = entry if token.value
        entry
      end

      def members(entry)
        table = @members[entry]
        table.is_a?(String) ? exports(table) : table || {}
      end

      def declarations(ast, source, public_only: false, offset: nil)
        names = {}
        methods = []
        lets = []
        ast.children.each do |item|
          next if public_only && item.type != :pub
          decl = item.type == :pub ? item[0] : item
          name = decl[0]
          case decl.type
          when :import
            import(names, decl) unless public_only
          when :let
            lets << decl
          when :fn_decl
            if name.type == :method_name
              methods << name
            else
              add(names, name, :function, source)
            end
          when :type_decl
            add(names, name, :type, source)
          when :struct_decl, :enum_decl
            struct = decl.type == :struct_decl
            owner = add(names, name, struct ? :struct : :enum, source)
            fields = @members[owner] = {}
            decl[2].children.each { add(fields, _1[0], struct ? :field : :variant, source) }
            names.merge!(fields) unless struct
          when :grammar_decl
            owner = add(names, name, :module, source)
            @members[owner] = rules(decl, source, public_only: true)
          end
        end
        methods.each do |type|
          owner = names[type[0].value]
          next unless [COMPLETION_KINDS[:struct], COMPLETION_KINDS[:enum]].include?(owner&.kind)
          add(@members.fetch(owner), type[1], :method, source)
        end
        cutoff = offset if offset && lets.any? { _1.loc.cover?(offset) }
        lets.each { bind(names, _1[0], source) unless cutoff && _1.loc.end > cutoff }
        names
      end

      def import(names, decl)
        path, selection, as_name = decl.children
        mod = path.children.map(&:value).join("/")
        if !selection || as_name
          @members[add(names, as_name || path.children.last, :module)] = mod
        end
        names.merge!(exports(mod).slice(*selection.children.map(&:value))) if selection
      end

      def exports(mod)
        @imports[mod] ||= begin
          standard = Resolve::Modules::STANDARD[mod]
          if standard
            standard.to_h { [_1, Entry.new(COMPLETION_KINDS[:function], nil, nil)] }
          else
            path = File.expand_path("#{mod}.ori", File.dirname(@source.path))
            text = @sources.fetch(path) { File.read(path, encoding: "UTF-8") }
            result = Parser.parse(text, path: path)
            result.ast ? declarations(result.ast, result.source, public_only: true) : {}
          end
        end
      rescue SystemCallError
        {}
      end

      def rules(grammar, source, public_only: false)
        grammar[1].children.each_with_object({}) do |rule, names|
          next unless rule.type == :rule_decl
          next if public_only && (!rule[1] || rule[3]&.children&.any?)
          add(names, rule[2], :function, source)
        end
      end

      def bind(names, pat, source = @source)
        case pat.type
        when :pat_bind, :pat_rest then add(names, pat[0], :variable, source) if pat[0]
        when :pat_as
          bind(names, pat[0], source)
          add(names, pat[1], :variable, source)
        else pat.children.compact.each { bind(names, _1, source) }
        end
      end

      def descend(node, names, offset, grammar = nil)
        child = node.children.find { _1&.loc&.cover?(offset) }
        if %i[fn_decl struct_decl enum_decl type_decl].include?(node.type)
          node[1]&.children&.each { add(names, _1, :type) }
        end
        case node.type
        when :block
          node.children.each do |stmt|
            break if stmt.loc.end > offset
            bind(names, stmt[0]) if stmt.type == :let
            add(names, stmt[0]) if stmt.type == :var
          end
        when :fn_decl, :lambda
          params, _, body = node.children.last(3)
          params.children.each { add(names, _1[0]) } if child.equal?(body)
        when :for
          bind(names, node[0]) if child.equal?(node[2])
        when :arm
          bind(names, node[0]) unless child.equal?(node[0])
        when :grammar_decl
          grammar = rules(node, @source)
        when :rule_decl
          node[3]&.children&.each { add(grammar, _1) }
        when :peg_ref
          names.replace(grammar)
        when :peg_alt
          if child && child.equal?(node[1])
            node[0].children.each { add(names, _1[0]) if _1.type == :peg_label }
          end
        end
        descend(child, names, offset, grammar) if child
      end
    end
  end
end
