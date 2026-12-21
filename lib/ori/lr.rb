# frozen_string_literal: true

require "lrama"
require "stringio"
require "strscan"

module Ori
  # The LR backend of `@backend(lr)` grammars. The grammar is read as a CFG with parameterized
  # rules instantiated per argument list, Lrama builds IELR(1) tables, and a table-driven parser
  # runs them over tokens from a longest-match lexer built from the token rules and literals.
  module LR
    Error = Class.new(StandardError) do
      attr_reader :code, :node

      def initialize(code, message, node)
        super(message)
        @code, @node = code, node
      end
    end

    # semantic: [:alt, labels, action, single] | [:empty_list] | [:list_one] | [:list_append] |
    #           [:none] | [:some] | [:body, index]
    Production = Data.define(:lhs, :rhs, :semantic)
    Terminal = Data.define(:kind, :key, :shown, :priority)

    class Compiler
      attr_reader :productions, :terminals, :kinds, :nonterminals

      def initialize(decl, analysis)
        @analysis = analysis
        @rules = analysis.rules
        @token_order = @rules.values.select { _1.op == :token }.each_with_index.to_h { |r, i| [r[2].value, i] }
        @productions = []
        @terminals = {}
        @nonterminals = {}
        @kinds = {}
        @name = decl[0].value.split("::").last
      end

      # The nonterminal for rule name, with the productions it reaches
      def start(name) = instance(name, [], {})

      def layout? = @terminals.key?([:indent])

      def to_lrama(start)
        terms = @terminals.values.map { |t| %(%token #{t.key} "#{t.shown.gsub(/["\\]/) { "\\#{_1}" }}") }
        body = @productions.each_with_index.group_by { _1[0].lhs }.map do |lhs, prods|
          alts = prods.map { |p, i| "#{p.rhs.empty? ? '%empty' : p.rhs.join(' ')} { /*@#{i}*/ }" }
          "#{lhs}\n    : #{alts.join("\n    | ")}\n    ;"
        end
        <<~Y
          %define lr.type ielr
          #{terms.join("\n")}
          %start #{start}
          %%
          #{body.join("\n")}
          %%
        Y
      end

      private

      def instance(name, args, env)
        rule = @rules.fetch(name)
        key = [name, args.map { |arg, arg_env| shape(arg, arg_env) }]
        return @nonterminals[key] if @nonterminals.key?(key)
        nt = @nonterminals[key] = nonterminal(name)
        params = (rule[3]&.children || []).map(&:value)
        inner = params.zip(args).to_h
        rule[5].children.each { alternative(nt, _1, inner) }
        nt
      end

      def bare_reference(arg)
        return unless arg.type == :peg_choice && arg.children.one? && !arg[0][1] && arg[0][0].children.one?
        ref = arg[0][0][0]
        ref[0].value if ref.type == :peg_ref && !ref[1]
      end

      # An argument as text with the parameters it names replaced by their arguments, so equal
      # arguments from different call sites share one instance.
      def shape(node, env)
        return "nil" unless node
        if node.type == :peg_ref && !node[1] && env.key?(node[0].value)
          arg, arg_env = env[node[0].value]
          return shape(arg, arg_env)
        end
        head = [node.type, node.op, node.value].compact.map { _1.is_a?(String) ? _1.inspect : _1.to_s }.join(" ")
        "(#{head} #{node.children.map { shape(_1, env) }.join(' ')})"
      end

      def nonterminal(kind)
        nt = "n#{@kinds.size}"
        @kinds[nt] = kind
        nt
      end

      def alternative(lhs, alt, env)
        labels = {}
        rhs = []
        alt[0].children.each do |item|
          label = item[0].value if item.type == :peg_label
          symbol = item_symbol(label ? item[1] : item, env)
          next unless symbol
          labels[rhs.size] = label if label
          rhs << symbol
        end
        single = alt[0].children.one? && rhs.one?
        @productions << Production.new(lhs, rhs, [:alt, labels, alt[1], single])
      end

      # The one grammar symbol for an element of a sequence, or nil for one that reads nothing
      def item_symbol(e, env)
        case e.type
        when :peg_lit, :peg_char then terminal(:lit, e[0].value)
        when :peg_regex then terminal(:regex, e[0].value)
        when :peg_cut, :peg_empty then nil
        when :peg_else then item_symbol(e[0], env)
        when :peg_label then item_symbol(e[1], env)
        when :peg_and, :peg_not
          raise Error.new("E0440", "lookahead cannot be used in rules of a grammar with @backend(lr); use it in a token rule", e)
        when :peg_ref then reference(e, env)
        when :peg_star, :peg_plus, :peg_opt then repetition(e, env)
        when :peg_choice then group(e, env)
        when :peg_seq then group_alts(e, env) { |nt| alternative(nt, AST::Node.new(:peg_alt, nil, nil, [e, nil].freeze, e.loc), env) }
        else raise Error.new("E0440", "#{e.type} cannot be used with @backend(lr)", e)
        end
      end

      def reference(e, env)
        name = e[0].value
        return nil if name == "eof"
        if env.key?(name)
          arg, arg_env = env[name]
          return group(arg, arg_env)
        end
        # A bare parameter passed on keeps its binding, so recursive instances share one nonterminal.
        args = (e[1]&.children || []).map do |arg|
          ref = bare_reference(arg)
          ref && env.key?(ref) ? env[ref] : [arg, env]
        end
        case name
        when "any" then raise Error.new("E0440", "`any` cannot be used in rules of a grammar with @backend(lr); use it in a token rule", e)
        when "align" then group(args[0][0], env)
        when "indent"
          group_alts(e, env) do |nt|
            body = group(args[0][0], env)
            @productions << Production.new(nt, [terminal(:indent, "INDENT"), body, terminal(:dedent, "DEDENT")], [:body, 1])
          end
        else
          rule = @rules.fetch(name)
          return terminal(:token, name) if rule.op == :token
          instance(name, args, env)
        end
      end

      def repetition(e, env)
        group_alts(e, env) do |nt|
          item = group(e[0], env)
          case e.type
          when :peg_star
            @productions << Production.new(nt, [], [:empty_list])
            @productions << Production.new(nt, [nt, item], [:list_append])
          when :peg_plus
            @productions << Production.new(nt, [item], [:list_one])
            @productions << Production.new(nt, [nt, item], [:list_append])
          else
            @productions << Production.new(nt, [], [:none])
            @productions << Production.new(nt, [item], [:some])
          end
        end
      end

      def group(choice, env)
        if choice.type == :peg_choice && choice.children.one? && !choice[0][1] && choice[0][0].children.one?
          item = choice[0][0][0]
          return item_symbol(item, env) unless item.type == :peg_label
        end
        return item_symbol(choice, env) unless choice.type == :peg_choice
        group_alts(choice, env) { |nt| choice.children.each { alternative(nt, _1, env) } }
      end

      # An auxiliary nonterminal, which does not become a node of the syntax tree
      def group_alts(node, env)
        key = [node.object_id, env.object_id]
        return @nonterminals[key] if @nonterminals.key?(key)
        nt = @nonterminals[key] = nonterminal(nil)
        yield nt
        nt
      end

      def terminal(kind, text)
        key = kind == :indent || kind == :dedent ? [kind] : [kind, text]
        return @terminals[key].key if @terminals.key?(key)
        @terminals[key] = begin
          priority = case kind
                     when :lit then 0
                     when :token then 1 + @token_order.fetch(text)
                     else 1 + @token_order.size
                     end
          shown = case kind
                  when :lit then text.inspect
                  when :regex then "re#{text.inspect}"
                  else text
                  end
          Terminal.new(kind, "t#{@terminals.size}", shown, priority)
        end
        @terminals[key].key
      end
    end

    # Tables for one start rule
    class Automaton
      attr_reader :context, :rules, :symbols, :conflicts, :lrama_states

      def initialize(text)
        pipeline = Lrama::Pipeline.new(tracer: Lrama::Tracer.new(StringIO.new))
        grammar = pipeline.build_grammar(text, "(lr)")
        states = pipeline.compute_states(grammar)
        @context = Lrama::Context.new(states)
        @lrama_states = states.states
        @conflicts = states.states.sum { _1.conflicts.size }
        # Lrama numbers the rules from 0 with $accept first; the tables count from 1.
        @rules = grammar.rules.map { |r| r.token_code&.s_value.to_s[/@(\d+)/, 1]&.to_i }
        @symbols = grammar.terms.to_h { [_1.name, _1.number] }
        @names = grammar.symbols.to_h { [_1.number, _1.name] }
      end

      def name(number) = @names[number]

      # The action for a state and lookahead: [:shift, state], [:reduce, rule], [:accept] or [:error]
      def action(state, token)
        c = @context
        return [:accept] if state == c.yyfinal
        n = c.yypact[state]
        unless n == c.yypact_ninf
          i = n + token
          if i.between?(0, c.yylast) && c.yycheck[i] == token
            t = c.yytable[i]
            return [:error] if t == c.yytable_ninf
            return t.positive? ? [:shift, t] : [:reduce, -t]
          end
        end
        rule = c.yydefact[state]
        rule.zero? ? [:error] : [:reduce, rule]
      end

      def goto(state, lhs)
        c = @context
        i = c.yypgoto[lhs - c.yyntokens] + state
        i.between?(0, c.yylast) && c.yycheck[i] == state ? c.yytable[i] : c.yydefgoto[lhs - c.yyntokens]
      end

      # The terminals that do not lead to an error in a state, as numbers
      def expected(state)
        (3...@context.yyntokens).select { action(state, _1) != [:error] }
      end

      def error_state?(state)
        @context.yypact[state] != @context.yypact_ninf && (0...@context.yyntokens).any? { action(state, _1) == [:error] }
      end

      def states = @context.yynstates
    end

    class Parser
      Token = Data.define(:symbol, :terminal, :value, :start, :stop, :trivia)

      attr_reader :name

      # path: the grammar's file; error messages come from the .messages file beside it
      def initialize(grammar, compiler, name, interp, path = nil)
        @grammar, @compiler, @name, @interp, @path = grammar, compiler, name, interp, path
        start = compiler.start(name)
        @automaton = Automaton.new(compiler.to_lrama(start))
        @terminals = compiler.terminals.values.sort_by(&:priority)
      end

      attr_reader :automaton, :compiler, :grammar

      def target = "#{@grammar.declaration[0].value.split('::').last}.#{@name}"

      def messages
        @messages ||= Messages.entries(Messages.path(@path)).select { _1.target == target && !_1.message.empty? }
                              .filter_map { |e| (state = sentence_state(e.sentence)) && [state, e.message] }.to_h
      end

      # The state in which a sentence of shown terminals fails on its last token
      def sentence_state(sentence)
        keys = @compiler.terminals.values.to_h { [_1.shown, _1.key] }
        symbols = sentence.map { |shown| shown == "EOF" ? 0 : @automaton.symbols[keys[shown]] }
        symbols.all? ? error_state(symbols) : nil
      end

      # Pottier's reachability, approximated: the shortest sentence that reaches each state where an
      # error can be detected, followed by a token that fails there, checked by running it.
      def error_sentences
        yields = shortest_yields
        paths = { 0 => [] }
        queue = [0]
        until queue.empty?
          state = @automaton.lrama_states[queue.shift]
          state.transitions.each do |t|
            next if paths.key?(t.to_state.id)
            step = t.next_sym.term? ? [t.next_sym.name] : yields[t.next_sym.name]
            next unless step
            paths[t.to_state.id] = paths[state.id] + step
            queue << t.to_state.id
          end
        end
        shown = @compiler.terminals.values.to_h { [_1.key, _1.shown] }
        numbers = @automaton.symbols
        paths.keys.sort.filter_map do |state|
          next unless @automaton.error_state?(state)
          prefix = paths[state].map { numbers.fetch(_1) }
          bad = (0...@automaton.context.yyntokens).find { |t| t != 1 && t != 2 && error_state(prefix + [t]) == state }
          next unless bad
          [state, (paths[state].map { shown.fetch(_1) } + [bad.zero? ? "EOF" : shown.fetch(@automaton.name(bad))])]
        end
      end

      def parse(text) = parse_source(Source.new(text))

      def parse_source(source)
        run = run(source)
        return Interp::Variant.new("Ok", [run[:value]]) if run[:diagnostics].empty?
        Interp::Variant.new("Err", [PEG::ParseError.new(run[:diagnostics])])
      end

      def parse_partial(text)
        run = run(Source.new(text))
        option = run[:accepted] ? Interp::Variant.new("Some", [run[:value]]) : Interp::Variant.new("None", [])
        Interp::Tuple.new([option, run[:diagnostics]])
      end

      def parse_tree(text)
        run = run(Source.new(text))
        root = CST::Builder.build(run[:events], text, @name)
        value = run[:accepted] ? Interp::Variant.new("Some", [run[:value]]) : Interp::Variant.new("None", [])
        CST::Tree.new(root, run[:diagnostics], value, self)
      end

      def trace(_text) = raise(Interp::RuntimeError, "trace is not available for a grammar with @backend(lr)")

      # The LR backend parses the whole text again after an edit.
      def reparse(tree, range, replacement)
        text = tree.text
        parse_tree(text.byteslice(0, range.begin) + replacement + text.byteslice(range.end..))
      end

      # The state the parser is in when it fails on the last token of a sentence, or nil
      def error_state(tokens)
        stack = [0]
        tokens.each_with_index do |symbol, i|
          loop do
            act = @automaton.action(stack.last, symbol)
            case act[0]
            when :shift
              stack << act[1]
              break
            when :reduce then reduce_states(stack, act[1])
            else return i == tokens.size - 1 && act[0] == :error ? stack.last : nil
            end
          end
        end
        nil
      end

      def symbol_number(key) = @automaton.symbols.fetch(key)

      private

      # The shortest string of terminals each nonterminal derives
      def shortest_yields
        yields = {}
        loop do
          changed = false
          @compiler.productions.each do |p|
            parts = p.rhs.map { |s| @compiler.terminals.values.any? { _1.key == s } ? [s] : yields[s] }
            next unless parts.all?
            candidate = parts.flatten
            next if yields[p.lhs] && yields[p.lhs].size <= candidate.size
            yields[p.lhs] = candidate
            changed = true
          end
          break unless changed
        end
        yields
      end

      # Whether the parser, after any reductions, shifts this token
      def acceptable?(states, symbol)
        states = states.dup
        loop do
          act = @automaton.action(states.last, symbol)
          case act[0]
          when :shift, :accept then return true
          when :reduce then reduce_states(states, act[1])
          else return false
          end
        end
      end

      def reduce_states(stack, rule)
        c = @automaton.context
        stack.pop(c.yyr2[rule])
        stack << @automaton.goto(stack.last, c.yyr1[rule])
      end

      def run(source)
        lexer = (@grammar.lexer == "ori" ? OriLexer : Lexer).new(@grammar, source, @interp, @terminals, @compiler.layout?, @automaton)
        diagnostics = []
        stack = [[0, nil, 0, 0, []]] # state, value, start, stop, events
        fits = ->(symbol) { acceptable?(stack.map(&:first), symbol) }
        token = lexer.next(&fits)
        accepted = false
        loop do
          act = @automaton.action(stack.last[0], token.symbol)
          case act[0]
          when :shift
            stack << [act[1], token.value, token.start, token.stop, token.trivia + token_events(token)]
            token = lexer.next(&fits)
          when :reduce
            reduce(stack, act[1], source)
          when :accept
            accepted = true
            break
          else
            diagnostics << syntax_error(stack.last[0], token, source)
            break
          end
        end
        diagnostics.unshift(*lexer.diagnostics)
        events = stack.drop(1).flat_map { _1[4] }
        { value: accepted ? stack[1]&.[](1) : nil, accepted: accepted && diagnostics.empty?, diagnostics: diagnostics, events: events }
      end

      # Literals are named by their text, as in PEG trees; INDENT, DEDENT and the end of input take no room.
      def token_events(token)
        terminal = token.terminal
        return [] if terminal.nil? || %i[indent dedent].include?(terminal.kind)
        kind = case terminal.kind
               when :lit then terminal.shown.undump
               when :regex then "regex"
               else terminal.shown
               end
        [[:token, kind, token.stop - token.start]]
      end

      def reduce(stack, rule, source)
        c = @automaton.context
        n = c.yyr2[rule]
        children = n.zero? ? [] : stack.pop(n)
        production = @compiler.productions.fetch(@automaton.rules.fetch(rule - 1))
        start = children.first ? children.first[2] : stack.last[3]
        stop = children.last ? children.last[3] : start
        value = semantic(production, children.map { _1[1] }, source, start, stop)
        events = children.flat_map { _1[4] }
        kind = @compiler.kinds[production.lhs]
        if kind
          # Leading trivia stays in front of the node, where a PEG parse puts it.
          lead = events.take_while { _1[0] == :trivia }
          events = [*lead, [:open, kind], *events.drop(lead.size), [:close]]
        end
        stack << [@automaton.goto(stack.last[0], c.yyr1[rule]), value, start, stop, events]
      end

      def semantic(production, values, source, start, stop)
        case production.semantic
        in [:alt, labels, action, single]
          if action
            return action.value if action.type == :string
            bindings = labels.to_h { |i, label| [label, values[i]] }
            span = start...stop
            @interp.evaluate(action, bindings.merge("@span" => span, "@text" => source.text.byteslice(span)))
          elsif single
            values.first
          end
        in [:empty_list] then []
        in [:list_one] then [values[0]]
        in [:list_append] then values[0] + [values[1]]
        in [:none] then Interp::Variant.new("None", [])
        in [:some] then Interp::Variant.new("Some", [values[0]])
        in [:body, index] then values[index]
        end
      end

      def syntax_error(state, token, source)
        expected = @automaton.expected(state).filter_map { |n| shown(@automaton.name(n)) }
        found = token.terminal ? token.terminal.shown : "end of input"
        message = messages[state] || "unexpected #{found}; expected #{expected.join(' or ')}"
        Diagnostic.new(code: "E0910", message: message, loc: token.start...token.start, source: source)
      end

      def shown(key)
        @shown ||= @compiler.terminals.values.to_h { [_1.key, _1.shown] }
        @shown[key]
      end
    end

    # The error messages of LR parsers, written per state as in Menhir's .messages files:
    #   ## Grammar.rule
    #   "let" ident "=" ";"
    #   : expected an expression after `=`
    module Messages
      Entry = Data.define(:target, :sentence, :message, :line)

      module_function

      def path(grammar_path) = grammar_path && "#{grammar_path.delete_suffix('.ori')}.messages"

      def entries(path)
        return [] unless path && File.file?(path)
        target = nil
        sentence = nil
        File.readlines(path, chomp: true).each_with_index.filter_map do |line, i|
          case line
          when /\A##\s*(\S+)/
            target = Regexp.last_match(1)
            nil
          when /\A\s*(#|\z)/ then nil
          when /\A:\s?(.*)/
            Entry.new(target, sentence[0], Regexp.last_match(1).strip, sentence[1]) if sentence
          else
            sentence = [line.scan(/re"(?:[^"\\]|\\.)*"|"(?:[^"\\]|\\.)*"|\S+/), i + 1]
            nil
          end
        end
      end

      # Checks a .messages file against the parsers: every error state needs a message, and every
      # sentence must still fail. With update, sentences for the missing states are appended.
      def check(parsers, path, update: false)
        entries = entries(path)
        problems = []
        additions = []
        parsers.each do |parser|
          mine = entries.select { _1.target == parser.target }
          covered = {}
          mine.each do |e|
            state = parser.sentence_state(e.sentence)
            if state.nil?
              problems << "#{path}:#{e.line}: this sentence no longer ends in a syntax error"
            elsif covered.key?(state)
              problems << "#{path}:#{e.line}: this sentence fails in the same state as line #{covered[state]}"
            else
              covered[state] = e.line
              problems << "#{path}:#{e.line}: write a message for this sentence" if e.message.empty?
            end
          end
          missing = parser.error_sentences.reject { covered.key?(_1[0]) }
          missing.each { |_, s| problems << "#{parser.target}: no message for #{s.join(' ')}" }
          additions << "## #{parser.target}\n" + missing.map { |_, s| "#{s.join(' ')}\n: \n" }.join("\n") unless missing.empty?
        end
        if update && !additions.empty?
          File.write(path, [File.file?(path) ? File.read(path).chomp : nil, *additions].compact.join("\n\n") + "\n")
        end
        problems
      end
    end

    # Longest-match tokens among those the parser can take next, as in tree-sitter; among equally
    # long matches a literal wins, then the token rule written first. With indent[...], a change of
    # column at the start of a line makes INDENT and DEDENT.
    class Lexer
      attr_reader :diagnostics

      def initialize(grammar, source, interp, terminals, layout, automaton)
        @grammar = grammar
        @source = source
        @text = source.text
        @session = PEG::Session.new(grammar.ir, source, interp, tree: true)
        @terminals = terminals
        @layout = layout
        @automaton = automaton
        @columns = [1]
        @pending = []
        @pos = 0
        @diagnostics = []
        @regexes = {}
      end

      def next(&fits)
        @fits = fits
        return @pending.shift unless @pending.empty?
        mark = @session.events.size
        pos = @session.skip_trivia(@pos)
        trivia = @session.events.slice!(mark..)
        if pos >= @text.bytesize
          dedents(pos, trivia) if @layout
          return @pending.shift unless @pending.empty?
          return Token.new(0, nil, nil, pos, pos, trivia)
        end
        best = longest(pos)
        unless best
          stop = @session.next_char(pos)
          @diagnostics << Diagnostic.new(code: "E0910", message: "unexpected character #{@text.byteslice(pos...stop).inspect}",
                                         loc: pos...stop, source: @source)
          trivia << [:trivia, "ERROR", stop - pos]
          @pos = stop
          return self.next.then { _1.with(trivia: trivia + _1.trivia) }
        end
        terminal, value, stop = best
        @pos = stop
        token = Token.new(symbol(terminal.key), terminal, value, pos, stop, trivia)
        return token unless @layout && line_start?(pos)
        indentation(pos, token)
      end

      private

      Token = Parser::Token

      def symbol(key) = @automaton.symbols.fetch(key)

      def longest(pos)
        candidates = @terminals.filter_map do |terminal|
          next if %i[indent dedent].include?(terminal.kind)
          match = match(terminal, pos)
          [terminal, *match] if match
        end
        candidates = candidates.sort_by.with_index { |(terminal, _, stop), i| [-stop, terminal.priority, i] }
        candidates.find { @fits.nil? || @fits.call(symbol(_1[0].key)) } || candidates.first
      end

      def match(terminal, pos)
        name = terminal.shown
        case terminal.kind
        when :lit
          text = name.undump
          return nil unless @text.byteslice(pos, text.bytesize) == text
          return nil if @grammar.ir.word && @session.probe { @session.keyword(text, pos) }.nil?
          [text, pos + text.bytesize]
        when :token then @session.probe { @session.apply(name, pos, [], false) }
        when :regex
          pattern = @regexes[name] ||= PEG::Pattern.compile(name.delete_prefix("re").undump)
          stop, = pattern.match(@text, pos)
          stop && stop > pos ? [@text.byteslice(pos...stop), stop] : nil
        end
      end

      def line_start?(pos)
        start = @text.byterindex("\n", pos - 1) if pos.positive?
        @text.byteslice((start || -1) + 1...pos).match?(/\A[ \t]*\z/)
      end

      def indentation(pos, token)
        col = @session.column(pos)
        if col > @columns.last
          @columns << col
          @pending << token.with(trivia: [])
          return layout_token(:indent, pos, token.trivia)
        end
        dedents(pos, token.trivia)
        if col != @columns.last
          @diagnostics << Diagnostic.new(code: "E0910", message: "this line does not line up with an enclosing block",
                                         loc: pos...pos, source: @source)
        end
        return token if @pending.empty?
        @pending << token.with(trivia: [])
        @pending.shift
      end

      def dedents(pos, trivia)
        col = pos >= @text.bytesize ? 1 : @session.column(pos)
        while @columns.size > 1 && col < @columns.last
          @columns.pop
          @pending << layout_token(:dedent, pos, @pending.empty? ? trivia : [])
        end
      end

      def layout_token(kind, pos, trivia)
        terminal = @terminals.find { _1.kind == kind }
        Token.new(symbol(terminal.key), terminal, nil, pos, pos, trivia)
      end
    end
    # The tokens of Ori's C lexer, for grammars marked @lexer(ori) such as grammar/ori.ori. Keywords
    # and punctuation become the literals of the same text; tokens that carry a value become token
    # rules (NAMES), whose value is Leaf(kind, text) of the grammar's enum.
    class OriLexer
      NAMES = {
        "identifier" => "lident", "type name" => "uident", "@name" => "at_ident", "integer" => "int_lit",
        "float" => "float_lit", "string" => "string_lit", "char literal" => "char_lit", "regex" => "regex_lit",
        "string start" => "str_head", "string middle" => "str_mid", "string end" => "str_tail",
        "newline" => "nl", "#Label" => "hash_label", "quote" => "quote", "quote start" => "quote_head",
        "quote middle" => "quote_mid", "quote end" => "quote_tail"
      }.freeze

      attr_reader :diagnostics

      def initialize(_grammar, source, _interp, terminals, _layout, automaton)
        @source = source
        @text = source.text
        tokens, diagnostics = Native.tokens(@text)
        @tokens = tokens
        @diagnostics = diagnostics.map { |code, message, loc| Diagnostic.new(code: code, message: message, loc: loc, source: source) }
        @terminals = terminals.to_h { [[_1.kind, _1.kind == :lit ? _1.shown.undump : _1.shown], _1] }
        @automaton = automaton
        @pos = 0
      end

      def next(&)
        name, start, stop, leaf = @tokens.shift
        start ||= @text.bytesize
        trivia = trivia(@pos, start)
        @pos = stop || start
        return Parser::Token.new(0, nil, nil, start, start, trivia) unless name
        terminal = @terminals[NAMES.key?(name) ? [:token, NAMES[name]] : [:lit, name]]
        unless terminal
          @diagnostics << Diagnostic.new(code: "E0910", message: "the grammar does not use the token #{name.inspect}",
                                         loc: start...stop, source: @source)
          return self.next.then { _1.with(trivia: trivia + _1.trivia) }
        end
        value = leaf ? Interp::Variant.new("Leaf", [leaf.type.to_s, leaf.value.is_a?(String) ? leaf.value.inspect : leaf.value.to_s]) : name
        Parser::Token.new(@automaton.symbols.fetch(terminal.key), terminal, value, start, stop, trivia)
      end

      private

      # Whitespace and comments between tokens, as the grammar's whitespace and comment tokens
      def trivia(from, to)
        gap = @text.byteslice(from...to)
        gap.enum_for(:scan, %r{\s+|//[^\n]*|(?<c>/\*(?:[^*/]|\*(?!/)|/(?!\*)|\g<c>)*\*/)|.}m).map do
          piece = Regexp.last_match[0]
          kind = if piece.match?(/\A\s/) then "whitespace"
                 elsif piece.start_with?("//", "/*") then "comment"
                 else "trivia"
                 end
          [:trivia, kind, piece.bytesize]
        end
      end
    end
  end
end
