# frozen_string_literal: true

module Ori
  module PEG
    class Analysis
      LAYOUT = %w[indent align].freeze
      BUILTINS = (%w[any eof] + LAYOUT).freeze
      attr_reader :diagnostics, :rules, :skip, :left_recursive, :regexes

      def initialize(declaration, source)
        @source = source
        @diagnostics = []
        @rules = {}
        @regexes = {}.compare_by_identity
        @references = Hash.new { |h, k| h[k] = [] }
        declaration[1].children.each do |node|
          if node.type == :skip_decl
            report("E0405", node, "duplicate `skip` declaration") if @skip
            @skip = node[0]
            next
          end
          name = node[2].value
          report("E0405", node[2], "duplicate rule `#{name}`") if @rules.key?(name) || BUILTINS.include?(name)
          @rules[name] = node
        end
        @rules.each do |name, rule|
          rule[0].children.each do |attr|
            report("E0408", attr, "unknown attribute `@#{attr[0].value}`") unless GIR::KNOWN_ATTRIBUTES.include?(attr[0].value)
            report("E0408", attr, "`@memo` takes no arguments") if attr[0].value == "memo" && attr[1]
          end
          @word ||= word_regex(rule) if rule[0].children.any? { _1[0].value == "word" }
          params = (rule[3]&.children || []).map(&:value)
          report("E0405", rule[3], "duplicate rule parameter") if params.uniq != params
          inspect_expression(rule[5], name, params)
        end
        inspect_expression(@skip, nil, []) if @skip
        check_recursion
        warn_unused
        check_keywords
      end

      # The regular expression of an identifier rule marked @word, used to keep keywords from matching
      # the start of identifiers.
      attr_reader :word, :word_pattern

      def keyword?(text) = @word && !text.empty? && @word.match?(text)

      private

      def report(code, node, message)
        @diagnostics << Diagnostic.new(code: code, message: message, loc: node.loc, source: @source)
      end

      def inspect_expression(node, name, params, labels = [])
        case node.type
        when :peg_choice
          check_alternatives(node)
          node.children.each { inspect_expression(_1[0], name, params, []) }
        when :peg_seq
          node.children.each { inspect_expression(_1, name, params, labels) }
        when :peg_label
          key = node[0].value
          report("E0403", node[0], "duplicate label `#{key}`") if labels.include?(key)
          labels << key
          inspect_expression(node[1], name, params, labels)
        when :peg_ref
          ref = node[0].value
          arguments = node[1]&.children || []
          unless params.include?(ref) || BUILTINS.include?(ref)
            if @rules.key?(ref)
              @references[name] << ref
            else
              report("E0401", node, "undefined rule `#{ref}`")
              return
            end
          end
          expected = if params.include?(ref) then 0
                     elsif LAYOUT.include?(ref) then 1
                     else @rules[ref]&.[](3)&.children&.length || 0
                     end
          report("E0404", node, "wrong number of arguments for rule `#{ref}` (expected #{expected}, got #{arguments.size})") unless arguments.size == expected
          arguments.each { inspect_expression(_1, name, params) }
        when :peg_regex
          begin
            @regexes[node] = Regexp.new(node[0].value)
          rescue RegexpError => e
            report("E0430", node, "invalid regular expression: #{e.message}")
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
              report("E0404", args.first, "a synchronization rule cannot take arguments") if @rules[ref][3]
            elsif !params.include?(ref) && !%w[any eof].include?(ref)
              report("E0401", args.first, "undefined rule `#{ref}`")
            end
          end
          inspect_expression(node[0], name, params, labels)
        when :peg_star, :peg_plus, :peg_opt, :peg_and, :peg_not
          inspect_expression(node[0], name, params, labels)
        end
      end

      # PEG commits to the first alternative that matches, so a later alternative never runs when an
      # earlier one matches a prefix of everything it can match.
      def check_alternatives(choice)
        shapes = choice.children.map { |alt| alt[0].children.map { shape(_1) } }
        choice.children.each_with_index do |alt, i|
          earlier = (0...i).find { |j| shapes[j] == shapes[i] }
          if earlier
            report("W0403", alt, "this alternative repeats alternative #{earlier + 1}")
            next
          end
          earlier = (0...i).find { |j| shapes[j].size < shapes[i].size && shapes[i].first(shapes[j].size) == shapes[j] && !shapes[j].empty? }
          if earlier
            report("W0402", alt, "unreachable alternative because alternative #{earlier + 1} matches its prefix first; put the longer alternative first")
            next
          end
          first = alt[0][0]
          next unless %i[peg_lit peg_char].include?(first.type)
          shadow = (0...i).find do |j|
            other = choice.children[j][0]
            other.children.one? && %i[peg_lit peg_char].include?(other[0].type) && first[0].value.start_with?(other[0][0].value)
          end
          report("W0401", first, "unreachable alternative because alternative #{shadow + 1} matches its prefix") if shadow
        end
      end

      # The structure of an expression without labels and locations
      def shape(n)
        return n.inspect unless n.is_a?(AST::Node)
        return shape(n[1]) if n.type == :peg_label
        return "#{n.type}:#{n.value.inspect}" if n.children.empty?
        "(#{n.type} #{n.op} #{n.children.map { shape(_1) }.join(' ')})"
      end

      def word_regex(rule)
        alt = rule[5].children.first
        item = alt && alt[0].children.one? ? alt[0][0] : nil
        item = item[1] if item&.type == :peg_label
        if item&.type == :peg_regex
          @word_pattern = Regexp.new(item[0].value)
          return Regexp.new("\\A(?:#{item[0].value})\\z")
        end
        report("E0408", rule[2], "a rule marked `@word` must consist of one regular expression")
        nil
      rescue RegexpError
        nil
      end

      # Without @word, a keyword such as "in" also matches the start of the identifier "index".
      def check_keywords
        return if @word
        identifiers = @rules.values.filter_map do |rule|
          next unless rule.op == :token
          alt = rule[5].children.first
          item = alt && alt[0].children.one? ? alt[0][0] : nil
          item = item[1] if item&.type == :peg_label
          [rule, Regexp.new("\\A(?:#{item[0].value})")] if item&.type == :peg_regex
        rescue RegexpError
          nil
        end
        return if identifiers.empty?
        seen = {}
        @rules.each_value do |rule|
          next if rule.op == :token
          each_literal(rule[5]) do |lit|
            text = lit[0].value
            id = identifiers.find { |_, re| (m = re.match(text + "a")) && m[0].size > text.size }
            next unless id && text.match?(/\A\w+\z/) && !seen[text]
            seen[text] = true
            report("W0406", lit, "keyword #{text.inspect} also matches the start of identifiers such as #{(text + 'a').inspect}; mark rule `#{id[0][2].value}` with @word")
          end
        end
      end

      # Skip literals followed by a negative lookahead, which already guards the identifier boundary.
      def each_literal(n, &blk)
        return unless n.is_a?(AST::Node)
        if n.type == :peg_lit
          yield n
        elsif n.type == :peg_seq
          n.children.each_with_index do |item, i|
            next if item.type == :peg_lit && n.children[i + 1]&.type == :peg_not
            each_literal(item, &blk)
          end
        elsif !%i[peg_not peg_and].include?(n.type)
          n.children.each { each_literal(_1, &blk) }
        end
      end

      def warn_unused
        used = @rules.keys.select { @rules[_1][1] } + @references[nil]
        used.uniq!
        used.each { |name| used.concat(@references[name] - used) }
        (@rules.keys - used).each do |name|
          report("W0404", @rules[name][2], "unused rule `#{name}`")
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
          return first(node[1][0], params) if LAYOUT.include?(name) && node[1]&.children&.one?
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
        @empty_loops.each_key { report("E0402", _1, "cannot repeat an expression that matches empty input") }
        @left_recursive = graph.keys.select { graph[_1].delete(_1) }
        graph.each_key do |name|
          reachable = graph[name].dup
          reachable.each { |ref| reachable.concat(graph[ref] - reachable) }
          report("E0420", @rules[name][2], "indirect left recursion in rule `#{name}`") if reachable.include?(name)
        end
      end
    end
  end
end
