# frozen_string_literal: true

module Ori
  module PEG
    class Analysis
      attr_reader :diagnostics, :rules, :skip, :left_recursive, :regexes

      def initialize(declaration, source)
        @source = source
        @diagnostics = []
        @rules = {}
        @regexes = {}.compare_by_identity
        @references = Hash.new { |h, k| h[k] = [] }
        declaration[1].children.each do |node|
          if node.type == :skip_decl
            report("E0407", node, "duplicate `skip` declaration") if @skip
            @skip = node[0]
            next
          end
          name = node[2].value
          report("E0407", node[2], "duplicate rule `#{name}`") if @rules.key?(name) || %w[any eof].include?(name)
          @rules[name] = node
        end
        @rules.each do |name, rule|
          rule[0].children.each do |attr|
            report("E0408", attr, "unknown attribute") unless attr[0].value == "memo" && !attr[1]
          end
          params = (rule[3]&.children || []).map(&:value)
          report("E0407", rule[3], "duplicate rule parameter") if params.uniq != params
          inspect_expression(rule[5], name, params)
        end
        inspect_expression(@skip, nil, []) if @skip
        check_recursion
        warn_unused
      end

      private

      def report(code, node, message)
        @diagnostics << Diagnostic.new(code: code, message: message, loc: node.loc, source: @source)
      end

      def inspect_expression(node, name, params, labels = [])
        case node.type
        when :peg_choice
          prefixes = []
          node.children.each do |alt|
            first = alt[0][0]
            if %i[peg_lit peg_char].include?(first.type)
              if first[0].value.start_with?(*prefixes)
                report("W0401", first, "unreachable alternative because an earlier alternative matches its prefix")
              end
              prefixes << first[0].value if alt[0].children.one?
            end
            inspect_expression(alt[0], name, params, [])
          end
        when :peg_seq
          node.children.each { inspect_expression(_1, name, params, labels) }
        when :peg_label
          key = node[0].value
          report("E0402", node[0], "duplicate label `#{key}`") if labels.include?(key)
          labels << key
          inspect_expression(node[1], name, params, labels)
        when :peg_ref
          ref = node[0].value
          arguments = node[1]&.children || []
          unless params.include?(ref) || %w[any eof].include?(ref)
            if @rules.key?(ref)
              @references[name] << ref
            else
              report("E0401", node, "undefined rule `#{ref}`")
              return
            end
          end
          expected = params.include?(ref) ? 0 : (@rules[ref]&.[](3)&.children&.length || 0)
          report("E0406", node, "wrong number of arguments for rule `#{ref}` (expected #{expected}, got #{arguments.size})") unless arguments.size == expected
          arguments.each { inspect_expression(_1, name, params) }
        when :peg_regex
          begin
            @regexes[node] = Regexp.new(node[0].value)
          rescue RegexpError => e
            report("E0405", node, "invalid regular expression: #{e.message}")
          end
        when :peg_else
          kind = node[1].value
          args = node[2].children
          unless (kind == "error" && args.size == 1) || (kind == "recover" && args.size == 3)
            report("E0408", node, "expected `error(message)` or `recover(sync, message, value)` after `else`")
          end
          if kind == "recover" && args.size == 3 && !%i[string char ident].include?(args.first.type)
            report("E0408", args.first, "expected a string, character, or rule name as the synchronization point")
          elsif kind == "recover" && args.first&.type == :ident
            ref = args.first.value
            if @rules.key?(ref)
              @references[name] << ref
              report("E0406", args.first, "a synchronization rule cannot take arguments") if @rules[ref][3]
            elsif !params.include?(ref) && !%w[any eof].include?(ref)
              report("E0401", args.first, "undefined rule `#{ref}`")
            end
          end
          inspect_expression(node[0], name, params, labels)
        when :peg_star, :peg_plus, :peg_opt, :peg_and, :peg_not
          inspect_expression(node[0], name, params, labels)
        end
      end

      def warn_unused
        used = @rules.keys.select { @rules[_1][1] } + @references[nil]
        used.uniq!
        used.each { |name| used.concat(@references[name] - used) }
        (@rules.keys - used).each do |name|
          report("W0402", @rules[name][2], "unused rule `#{name}`")
        end
      end

      First = Data.define(:nullable, :names)
      EMPTY = First.new(true, [])
      TERMINAL = First.new(false, [])

      def first(node, params)
        case node.type
        when :peg_choice
          alternatives = node.children.map { first(_1[0], params) }
          First.new(alternatives.any?(&:nullable), alternatives.flat_map(&:names).uniq)
        when :peg_seq
          items = node.children.map { first(_1, params) }
          leading = []
          nullable = items.all? do |item|
            leading |= item.names
            item.nullable
          end
          First.new(nullable, leading)
        when :peg_ref
          name = node[0].value
          return params.fetch(name) if params.key?(name)
          return EMPTY if name == "eof"
          return TERMINAL unless (rule = @rules[name])
          args = (node[1]&.children || []).map { first(_1, params) }
          names = (rule[3]&.children || []).map(&:value)
          return TERMINAL unless names.size == args.size
          key = [name, names.zip(args).to_h]
          @nullable[key] = false unless @nullable.key?(key)
          First.new(@nullable[key], [name])
        when :peg_label then first(node[1], params)
        when :peg_else
          child = first(node[0], params)
          First.new(child.nullable || node[1].value == "recover", child.names)
        when :peg_star, :peg_plus, :peg_and, :peg_not, :peg_opt
          child = first(node[0], params)
          if %i[peg_star peg_plus].include?(node.type) && child.nullable
            @empty_loops[node] = true
          end
          First.new(node.type != :peg_plus || child.nullable, child.names)
        when :peg_lit then node[0].value.empty? ? EMPTY : TERMINAL
        when :peg_regex then @regexes[node]&.match?("") ? EMPTY : TERMINAL
        when :peg_empty, :peg_cut then EMPTY
        else TERMINAL
        end
      end

      def check_recursion
        @empty_loops = {}.compare_by_identity
        @nullable = {}
        @rules.each do |name, rule|
          params = (rule[3]&.children || []).to_h { [_1.value, TERMINAL] }
          @nullable[[name, params]] = false
        end
        # Parameterized rules need one pass per distinct argument behavior, not per input.
        graph = @rules.transform_values { [] }
        loop do
          before = @nullable.dup
          first(@skip, {}) if @skip
          before.each_key do |key|
            name, params = key
            info = first(@rules[name][5], params)
            @nullable[key] = info.nullable
            graph[name] |= info.names
          end
          break if @nullable == before
        end
        @empty_loops.each_key { report("E0403", _1, "cannot repeat an expression that matches empty input") }
        @left_recursive = graph.keys.select { graph[_1].delete(_1) }
        graph.each_key do |name|
          reachable = graph[name].dup
          reachable.each { |ref| reachable.concat(graph[ref] - reachable) }
          report("E0404", @rules[name][2], "indirect left recursion in rule `#{name}`") if reachable.include?(name)
        end
      end
    end
  end
end
