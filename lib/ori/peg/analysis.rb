# frozen_string_literal: true

module Ori
  module PEG
    # A grammar's regular expression, run by the linear-time engine in ext/ori/regex.c
    Pattern = Data.define(:source, :native) do
      def self.compile(source) = new(source, Native.regex_new(source))

      # [end or nil, lo, hi], where lo...hi is the input the match read
      def match(text, pos) = Native.regex_match(native, text, pos)

      def empty? = !match("", 0)[0].nil?
    end

    class Analysis
      LAYOUT = %w[indent align].freeze
      BUILTINS = (%w[any eof] + LAYOUT).freeze
      attr_reader :diagnostics, :rules, :skip, :left_recursive, :regexes
      # Rules parsed with GLL when called from PEG: those marked @backend(gll), or all with a GLL grammar
      attr_reader :gll

      # Automatic recovery for an element that must follow a literal used only once in the grammar
      # (sync lists the literals that can follow, and :eof for the end of the input.) A repetition
      # with a known follower recovers by skipping input that neither repeats nor follows it.
      AutoLabel = Data.define(:message, :sync, :opener, :missing, :repeat)
      CLOSERS = { ")" => "(", "]" => "[", "}" => "{" }.freeze

      # backend: the grammar's @backend; the checks of choice order, keywords and left recursion
      # are about PEG, so LR grammars and GLL rules skip them.
      def initialize(declaration, source, backend: nil)
        @source = source
        @lr = backend == "lr"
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
        @gll = @rules.select { |_, rule| rule.op != :token && (backend == "gll" || backend(rule) == "gll") }.keys
        @rules.each do |name, rule|
          rule[0].children.each do |attr|
            report("E0408", attr, "unknown attribute `@#{attr[0].value}`") unless GIR::KNOWN_ATTRIBUTES.include?(attr[0].value)
            report("E0408", attr, "`@memo` takes no arguments") if attr[0].value == "memo" && attr[1]
          end
          @word ||= word_regex(rule) if rule[0].children.any? { _1[0].value == "word" }
          check_gll_attributes(rule)
          params = (rule[3]&.children || []).map(&:value)
          report("E0405", rule[3], "duplicate rule parameter") if params.uniq != params
          inspect_expression(rule[5], name, params)
        end
        inspect_expression(@skip, nil, []) if @skip
        check_recursion
        warn_unused
        check_keywords unless @lr
      end

      # The regular expression of an identifier rule marked @word, used to keep keywords from matching
      # the start of identifiers.
      attr_reader :word, :word_pattern

      def keyword?(text) = @word && !text.empty? && @word.match?(text)

      # Medeiros, Alvez Junior and Mascarenhas's "unique" heuristic: once a sequence has matched a
      # literal that appears nowhere else in the grammar, no other alternative can parse that input,
      # so the failure of a later element is an error in the input. Recovery then records the
      # error, skips to a literal that can follow, and goes on.
      def auto_labels
        @auto_labels ||= begin
          @follow = Hash.new { |h, k| h[k] = [] }
          @rules.each { |name, rule| @follow[name] = [:eof] if rule[1] }
          resilient = @rules.reject { |_, rule| rule.op == :token }
          loop do
            before = @follow.transform_values(&:dup)
            resilient.each { |name, rule| walk(rule[5], @follow[name], rule, nil) }
            break if before == @follow
          end
          labels = {}.compare_by_identity
          unique = unique_literals
          resilient.each do |name, rule|
            next if rule[0].children.any? { _1[0].value == "manual_recovery" }
            walk(rule[5], @follow[name], rule, [labels, unique])
          end
          labels
        end
      end

      private

      def backend(rule) = rule[0].children.find { _1[0].value == "backend" }&.[](1)&.children&.first&.value

      def check_gll_attributes(rule)
        rule[0].children.each do |attr|
          args = attr[1]&.children || []
          case attr[0].value
          when "backend"
            report("E0408", attr, "a rule takes `@backend(gll)`; put other backends on the grammar") unless args.size == 1 && args[0].value == "gll"
          when "reject", "not_followed_by"
            report("E0408", attr, "`@#{attr[0].value}` takes rule names and string literals") if args.empty?
            args.each do |arg|
              next if arg.type == :string
              report("E0401", arg, "undefined rule `#{arg.value}`") unless arg.type == :ident && @rules.key?(arg.value)
            end
          end
        end
      end

      def report(code, node, message)
        @diagnostics << Diagnostic.new(code: code, message: message, loc: node.loc, source: @source)
      end

      def inspect_expression(node, name, params, labels = [])
        case node.type
        when :peg_choice
          check_alternatives(node) unless @lr || @gll.include?(name)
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
            @regexes[node] = Pattern.compile(node[0].value)
          rescue ArgumentError => e
            report("E0430", node, "unsupported regular expression: #{e.message}")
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
          @word_pattern = Pattern.compile(item[0].value)
          return Regexp.new("\\A(?:#{item[0].value})\\z")
        end
        report("E0408", rule[2], "a rule marked `@word` must consist of one regular expression")
        nil
      rescue RegexpError, ArgumentError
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

      def unique_literals
        counts = Hash.new(0)
        all = []
        @rules.each_value do |rule|
          each_terminal(rule[5]) do |lit|
            all << lit[0].value
            counts[lit[0].value] += 1 unless rule.op == :token
          end
        end
        counts.select do |text, count|
          count == 1 && !text.empty? && all.none? { _1 != text && _1.start_with?(text) } &&
            (@word || !text.match?(/\A\w+\z/))
        end.keys
      end

      def each_terminal(n, &blk)
        return unless n.is_a?(AST::Node)
        return yield n if %i[peg_lit peg_char].include?(n.type)
        n.children.each { each_terminal(_1, &blk) }
      end

      def each_sequence(n, &blk)
        return unless n.is_a?(AST::Node)
        return if %i[peg_not peg_and].include?(n.type)
        yield n if n.type == :peg_seq
        n.children.each { each_sequence(_1, &blk) }
      end

      # Pass the literals that can follow each expression down the tree: first to grow the FOLLOW
      # sets of the rules, then, with labeling, to place recovery.
      def walk(n, after, rule, labeling)
        case n.type
        when :peg_choice then n.children.each { walk(_1[0], after, rule, labeling) }
        when :peg_seq
          params = (rule[3]&.children || []).to_h { [_1.value, TERMINAL] }
          afters = []
          n.children.reverse_each do |item|
            afters.unshift(after)
            after = first(item, params).nullable ? literal_starts(item) | after : literal_starts(item)
          end
          n.children.each_with_index { |item, i| walk(item, afters[i], rule, labeling) }
          label_sequence(n, afters, params, *labeling) if labeling
        when :peg_star, :peg_plus then walk(n[0], literal_starts(n[0]) | after, rule, labeling)
        when :peg_opt, :peg_else then walk(n[0], after, rule, labeling)
        when :peg_label then walk(n[1], after, rule, labeling)
        when :peg_ref
          target = @rules[n[0].value]
          @follow[n[0].value] |= after if target && target.op != :token && !labeling
          (n[1]&.children || []).each { walk(_1, after, rule, labeling) }
        end
      end

      def label_sequence(seq, afters, params, labels, unique)
        committed = nil
        seq.children.each_with_index do |item, i|
          inner = item.type == :peg_label ? item[1] : item
          if %i[peg_star peg_plus].include?(inner.type)
            labels[item] = AutoLabel.new("unexpected input", afters[i], nil, nil, true) unless afters[i].empty? || afters[i].include?(:unknown)
          elsif committed && !%i[peg_cut peg_and peg_not peg_else].include?(inner.type) && !first(item, params).nullable &&
                !(inner.type == :peg_ref && params.key?(inner[0].value))
            missing = inner[0].value if %i[peg_lit peg_char].include?(inner.type)
            opener = CLOSERS[missing] if seq.children[0...i].any? { %i[peg_lit peg_char].include?(_1.type) && _1[0].value == CLOSERS[missing] }
            sync = missing || afters[i].include?(:unknown) ? [] : afters[i]
            labels[item] = AutoLabel.new("expected #{describe(inner)}", sync, opener, missing, false)
          end
          committed ||= %i[peg_lit peg_char].include?(inner.type) && unique.include?(inner[0].value)
        end
      end

      # What can start an expression: literals, :eof, [:rule, name] for a token rule and
      # [:regex, regex]; :unknown when that cannot be checked without parsing
      def literal_starts(n, seen = {})
        case n.type
        when :peg_regex then @regexes[n] ? [[:regex, @regexes[n]]] : [:unknown]
        when :peg_lit, :peg_char then [n[0].value]
        when :peg_label then literal_starts(n[1], seen)
        when :peg_seq
          n.children.each_with_object([]) do |item, starts|
            starts.concat(literal_starts(item, seen))
            break starts unless first(item, {}).nullable
          end
        when :peg_choice then n.children.flat_map { literal_starts(_1[0], seen) }
        when :peg_star, :peg_plus, :peg_opt, :peg_else then literal_starts(n[0], seen)
        when :peg_ref
          name = n[0].value
          return [:eof] if name == "eof"
          return literal_starts(n[1][0], seen) if LAYOUT.include?(name) && n[1]&.children&.one?
          rule = @rules[name]
          return [:unknown] if !rule || rule[3]
          return [[:rule, name]] if rule.op == :token
          return [] if seen[rule]
          seen[rule] = true
          literal_starts(rule[5], seen)
        when :peg_and, :peg_not, :peg_cut, :peg_empty then []
        else [:unknown]
        end
      end

      def describe(n)
        case n.type
        when :peg_lit, :peg_char then "`#{n[0].value}`"
        when :peg_ref then n[0].value
        when :peg_label, :peg_plus then describe(n.type == :peg_label ? n[1] : n[0])
        when :peg_choice then n.children.map { describe(_1[0]) }.uniq.join(" or ")
        when :peg_seq then n.children.empty? ? "input" : describe(n[0])
        else "input"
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
        when :peg_regex then @regexes[node]&.empty? ? EMPTY : TERMINAL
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
        # GLL handles any left recursion in the rules it runs.
        generalized = @gll.dup
        generalized.each { |name| generalized.concat(@references[name].reject { generalized.include?(_1) || @rules[_1].op == :token }) }
        graph.each_key do |name|
          next if @lr || generalized.include?(name)
          reachable = graph[name].dup
          reachable.each { |ref| reachable.concat(graph[ref] - reachable) }
          report("E0420", @rules[name][2], "indirect left recursion in rule `#{name}`") if reachable.include?(name)
        end
      end
    end
  end
end
