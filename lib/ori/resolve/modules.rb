# frozen_string_literal: true

module Ori
  module Resolve
    def self.link(result, sources: {})
      return result unless result.success?
      Modules.new(result, sources).link
    end

    class Modules
      STANDARD = {
        "std/list" => %w[len is_empty map filter fold get join],
        "std/map" => %w[get insert remove keys values len],
        "std/string" => %w[len slice split join chars starts_with to_int to_int_checked to_float]
      }.freeze

      def initialize(result, sources)
        @sources = sources
        @root = result
        @loaded = {}
        @errors = []
        @declarations = []
        @types = {}
      end

      def link
        visit(@root, nil)
        program = PEG::GIR.inherit(@root.ast.with(children: @declarations.freeze), @root.source, @errors)
        ParseResult.new(program, @errors, @root.source)
      end

      def visit(result, prefix)
        path = File.expand_path(result.source.path)
        @loaded[path] = nil
        names = {}
        exports = {}
        body = []
        PEG::GIR.expand(result.ast, result.source, @errors).children.each do |node|
          decl = node.decl
          if decl.type == :import
            import(decl, result.source, names)
            next
          end
          next if prefix && %i[test_decl prop_decl].include?(decl.type)
          body << node
          declared(decl).each do |name|
            qualified = prefix ? "#{prefix}::#{name}" : name
            if names.key?(name) && names[name] != qualified
              @errors << Diagnostic.new("E0202", "`#{name}` is already defined", decl.loc, result.source)
            end
            names[name] = qualified
            @types[qualified] = true if %i[enum_decl struct_decl type_decl trait_decl].include?(decl.type) && name == decl[0].value
            exports[name] = qualified if node.public?
          end
        end
        if prefix || names.any? { |key, value| key != value }
          scope = Qualify.new(result.source, @errors, !prefix.nil?, @types)
          body = body.map { scope.rewrite(_1, names) }
        end
        @declarations.concat(body)
        @loaded[path] = exports
      end

      def declared(decl)
        case decl.type
        when :enum_decl then [decl[0].value] + decl[2].children.map { _1[0].value }
        when :let then Qualify.bindings(decl[0])
        when :fn_decl then decl[0].type == :method_name ? [] : [decl[0].value]
        when :test_decl, :prop_decl, :impl_decl, :attr_decl then []
        else [decl[0].value]
        end
      end

      def import(decl, source, names)
        name = decl[0].children.map(&:value).join("/")
        alias_name = decl[2]&.value || decl[0].children.last.value
        if (methods = STANDARD[name])
          exports = methods.to_h { [_1, :standard] }
        else
          path = File.expand_path("#{name}.ori", File.dirname(source.path))
          unless @loaded.key?(path)
            text = @sources.fetch(path) { File.read(path, encoding: "UTF-8") }
            result = Parser.parse(text, path: path)
            @errors.concat(result.diagnostics)
            return unless result.success?
            visit(result, path.delete_suffix(".ori"))
          end
          exports = @loaded[path]
          unless exports
            @errors << Diagnostic.new("E0203", "circular import of `#{name}`", decl.loc, source)
            return
          end
        end
        if !decl[1] || decl[2]
          if names.key?(alias_name)
            @errors << Diagnostic.new("E0202", "`#{alias_name}` is already defined", decl.loc, source)
          end
          names[alias_name] = exports
        end
        decl[1]&.children&.each do |item|
          key = item.value
          if names.key?(key)
            @errors << Diagnostic.new("E0202", "`#{key}` is already defined", item.loc, source)
          elsif !exports.key?(key)
            @errors << Diagnostic.new("E0201", "`#{name}` does not export `#{key}`", item.loc, source)
          else
            names[key] = exports[key]
          end
        end
      rescue SystemCallError => e
        @errors << Diagnostic.new("E0201", "cannot import `#{name}` (#{e.message})", decl.loc, source)
      end
    end
  end
end

require_relative "qualify"
