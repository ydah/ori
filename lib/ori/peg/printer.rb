# frozen_string_literal: true

require_relative "../pretty"

module Ori
  module PEG
    # Prints syntax trees of an @ast grammar back as text (design 10.5), and makes random trees for
    # prop tests. A tree prints through the alternative that built it; a rule that cannot build it
    # directly reaches it through alternatives that pass another rule's value on, adding the fewest
    # tokens, so parentheses appear only where precedence needs them.
    #
    # A rule marked @tight prints its tokens with no space between them.
    class Printer
      OPENERS = ["(", "["].freeze
      CLOSERS = [")", "]", ",", ";", "."].freeze
      BRACKETS = [")", "]", "}"].freeze

      def initialize(grammar)
        @grammar = grammar
        @rules = grammar.declaration[1].children.select { _1.type == :rule_decl }.to_h { [_1[2].value, _1] }
        @spaced = grammar.declaration[1].children.any? { _1.type == :skip_decl }
        @paths = {}
        @tokens = {}
      end

      # The first rule, public ones before others, whose type is type
      def rule_for(type)
        candidates = @rules.values.select { |r| !r[3] && r[4]&.type == :type_name && r[4][0].value == type }
        (candidates.find { _1[1] } || candidates.first)&.then { _1[2].value }
      end

      def print(value, rule, width = 80) = Pretty.render(rule_doc(rule, value), width)

      def generate(rule, depth, random)
        leaves, others = reachable(rule).partition { |_, alt| leaf?(alt) }
        choices = depth <= 0 && !leaves.empty? ? leaves : leaves + others
        raise Interp::RuntimeError, "rule `#{rule}` builds no syntax tree to generate" if choices.empty?
        _owner, alt = choices.sample(random: random)
        args = constructor_args(alt).map do |label|
          item = alt[0].children.find { _1.type == :peg_label && _1[0].value == label }
          generate_item(item[1], depth - 1, random)
        end
        ctor = constructor(alt)
        args.empty? ? Interp::Variant.new(ctor, []) : @grammar.interp.send(:node_of, ctor, args)
      end

      private

      # ---- printing ----

      def rule_doc(rule, value)
        ctor = value.is_a?(Interp::Variant) ? value.name : nil
        path = ctor && path_to(rule, ctor)
        raise Interp::RuntimeError, "rule `#{rule}` cannot print #{Interp.show(value)}" unless path
        build(path, value)
      end

      def build(path, value)
        (rule, alt), *rest = path
        if rest.empty?
          labels = constructor_args(alt)
          docs = alt[0].children.map do |item|
            next field_doc(item[1], value.fields[labels.index(item[0].value)]) if item.type == :peg_label
            item_doc(item)
          end
        else
          target = passthrough(alt)
          docs = alt[0].children.map do |item|
            through = item.type == :peg_label ? item[1] : item
            through.type == :peg_ref && through[0].value == target ? build(rest, value) : item_doc(item)
          end
        end
        layout(rule, docs.compact)
      end

      def layout(rule, docs)
        return Pretty::EMPTY if docs.empty?
        tight = !@spaced || attribute?(rule, "tight")
        parts = [docs.first]
        docs.each_cons(2) do |a, b|
          unless tight || (a.is_a?(Pretty::Text) && OPENERS.include?(a.text)) || (b.is_a?(Pretty::Text) && CLOSERS.include?(b.text))
            # A line may break before a token, which then stays with what follows it.
            parts << (a.is_a?(Pretty::Text) && !b.is_a?(Pretty::Text) ? Pretty::Text.new(" ") : Pretty::LINE)
          end
          parts << b
        end
        # A closing bracket lines up with the line that opened it.
        if parts.size > 2 && parts.last.is_a?(Pretty::Text) && BRACKETS.include?(parts.last.text)
          return Pretty::Group.new(Pretty::Concat.new([Pretty::Nest.new(2, Pretty::Concat.new(parts[0...-2])), *parts.last(2)]))
        end
        Pretty::Group.new(Pretty::Nest.new(2, Pretty::Concat.new(parts)))
      end

      def item_doc(item)
        case item.type
        when :peg_lit, :peg_char then Pretty::Text.new(item[0].value)
        when :peg_ref
          name = item[0].value
          return if %w[eof].include?(name)
          text = fixed_text(name) or raise Interp::RuntimeError, "cannot print rule `#{name}`: it has no fixed text"
          Pretty::Text.new(text)
        when :peg_and, :peg_not, :peg_cut, :peg_opt, :peg_star then nil
        when :peg_seq then layout(nil, item.children.filter_map { item_doc(_1) })
        else raise Interp::RuntimeError, "cannot print #{item.type}"
        end
      end

      def field_doc(e, value)
        case e.type
        when :peg_ref
          rule = @rules[e[0].value]
          return rule_doc(rule[2].value, value) if rule && rule.op == :rule
          token_doc(e[0].value, value)
        when :peg_star, :peg_plus
          items = value.map { field_doc(e[0], _1) }
          return Pretty::EMPTY if items.empty?
          Pretty::Concat.new(items.flat_map { [Pretty::LINE, _1] }.drop(1))
        when :peg_opt then value.name == "Some" ? field_doc(e[0], value.fields.first) : nil
        when :peg_choice
          inner = e[0][0].children
          inner.one? && e.children.one? ? field_doc(inner.first, value) : token_doc(nil, value)
        else token_doc(nil, value)
        end
      end

      def token_doc(rule, value)
        case value
        when String then Pretty::Text.new(value)
        when Integer, Float then Pretty::Text.new(value.to_s)
        else raise Interp::RuntimeError, "cannot print #{Interp.show(value)}#{" of token `#{rule}`" if rule}"
        end
      end

      # The text of a token rule that matches one string, such as kw_let = "let" !ident_char
      def fixed_text(name)
        rule = @rules[name] or return
        alts = rule[5].children
        return unless alts.one?
        pieces = alts[0][0].children.reject { %i[peg_and peg_not peg_cut].include?(_1.type) }
        return unless pieces.all? { %i[peg_lit peg_char].include?(_1.type) }
        pieces.map { _1[0].value }.join
      end

      def attribute?(rule, name) = rule && @rules[rule]&.[](0)&.children&.any? { _1[0].value == name }

      # [[rule, alternative], ...]: alternatives that pass a value on, then the one that builds ctor,
      # with the fewest alternatives that add tokens (a 0-1 breadth-first search)
      def path_to(rule, ctor)
        @paths.fetch([rule, ctor]) do
          @paths[[rule, ctor]] = nil
          found = nil
          queue = [[rule, []]]
          seen = {}
          until queue.empty?
            name, path = queue.shift
            next if seen[name]
            seen[name] = true
            r = @rules[name] or next
            r[5].children.each do |alt|
              if (built = constructor(alt)) == ctor
                found = path + [[name, alt]]
                break
              elsif !built && (target = passthrough(alt)) && @rules.key?(target)
                step = [target, path + [[name, alt]]]
                alt[0].children.size == 1 ? queue.unshift(step) : queue.push(step)
              end
            end
            break if found
          end
          @paths[[rule, ctor]] = found
        end
      end

      def constructor(alt)
        action = alt[1]
        return unless action && %i[call const].include?(action.type)
        callee = action.type == :call ? action[0] : action
        callee.type == :const ? callee.value : nil
      end

      def constructor_args(alt) = alt[1].type == :call ? alt[1][1].children.map(&:value) : []

      def passthrough(alt)
        items = alt[0].children
        if alt[1].nil?
          items[0][0].value if items.one? && items[0].type == :peg_ref
        elsif alt[1].type == :ident
          label = items.find { _1.type == :peg_label && _1[0].value == alt[1].value }
          label[1][0].value if label && label[1].type == :peg_ref
        end
      end

      # ---- generating ----

      def reachable(rule)
        seen = {}
        found = []
        queue = [rule]
        until queue.empty?
          name = queue.shift
          next if seen[name] || !@rules[name]
          seen[name] = true
          @rules[name][5].children.each do |alt|
            if constructor(alt)
              found << [name, alt]
            elsif (target = passthrough(alt))
              queue << target
            end
          end
        end
        found.uniq { constructor(_2) }
      end

      # An alternative whose fields need no further tree
      def leaf?(alt)
        alt[0].children.select { _1.type == :peg_label }.all? do |l|
          e = l[1]
          %i[peg_star peg_opt].include?(e.type) || !(e.type == :peg_ref && @rules[e[0].value]&.op == :rule)
        end
      end

      def generate_item(e, depth, random)
        case e.type
        when :peg_ref
          rule = @rules[e[0].value]
          rule && rule.op == :rule ? generate(rule[2].value, depth, random) : token_value(e[0].value, random)
        when :peg_star, :peg_plus
          count = depth <= 0 ? (e.type == :peg_plus ? 1 : 0) : random.rand(e.type == :peg_plus ? 1..3 : 0..3)
          Array.new(count) { generate_item(e[0], depth, random) }
        when :peg_opt
          depth.positive? && random.rand(2).zero? ? Interp::Variant.new("Some", [generate_item(e[0], depth, random)]) : Interp::Variant.new("None", [])
        else raise Interp::RuntimeError, "cannot generate #{e.type}"
        end
      end

      ALPHABET = [*"a".."z", *"0".."9", "_"].freeze

      # Text that the token rule reads in full and that is not one of the grammar's keywords, and
      # the value the rule makes of it
      def token_value(name, random)
        parser, keywords = @tokens[name] ||= [@grammar.quote_parser(name), literals]
        500.times do
          text = Array.new(random.rand(1..6)) { ALPHABET.sample(random: random) }.join
          next if keywords.include?(text)
          result = parser.parse(text)
          return result.fields.first if result.name == "Ok"
        end
        raise Interp::RuntimeError, "cannot generate text for token `#{name}`"
      end

      def literals
        found = []
        walk = lambda do |n|
          next unless n.is_a?(AST::Node)
          found << n[0].value if n.type == :peg_lit
          n.children.each(&walk)
        end
        @rules.each_value { walk.(_1[5]) }
        found
      end
    end
  end
end
