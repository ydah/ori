# frozen_string_literal: true

require_relative "peg/analysis"
require_relative "peg/gir"
require_relative "peg/ir"
require_relative "peg/session"
require_relative "peg/gll"
require_relative "peg/reference_vm"
require_relative "cst"
require_relative "lr"

module Ori
  module PEG
    class << self
      # When set to a Hash, grammars compiled afterwards record which rule alternatives matched.
      attr_accessor :coverage
    end

    ParseError = Data.define(:diagnostics) do
      def render = diagnostics.map(&:render).join
      def to_s = render
    end

    class Grammar
      attr_reader :diagnostics, :declaration, :interp

      # attributes: those written on the grammar declaration, such as @backend(lr)
      def initialize(declaration, source, interp = nil, attributes: [])
        @declaration = declaration
        @source = source
        lexer = attributes.find { _1[0].value == "lexer" }
        @lexer = lexer&.[](1)&.children&.first&.value
        backend = attributes.find { _1[0].value == "backend" }
        @backend = backend&.[](1)&.children&.first&.then { _1.type == :ident ? _1.value : _1.value.to_s }
        @analysis = Analysis.new(declaration, source, backend: @backend)
        @diagnostics = @analysis.diagnostics
        @interp = interp
        if lexer && (@lexer != "ori" || !lr?)
          @diagnostics << Diagnostic.new(code: "E0408", message: "`@lexer(ori)` is the only external lexer, and it needs `@backend(lr)`",
                                         loc: lexer.loc, source: @source)
        end
        check_backend(backend) if backend
        @parsers = {}
      end

      def lr? = @backend == "lr"

      # "ori" when the grammar reads the tokens of Ori's own C lexer (@lexer(ori))
      attr_reader :lexer

      def ir = @ir ||= IR.new(@analysis)

      # A parser for quotes, which may use any rule without parameters
      def quote_parser(name)
        rule = @analysis.rules[name]
        raise Interp::RuntimeError, "expected a rule named `#{name}` with no parameters" unless rule && !rule[3]
        error = @diagnostics.find { _1.severity == :error }
        raise Interp::RuntimeError, error.message if error
        Parser.new(ir, name, @interp)
      end

      def parser(name)
        rule = @analysis.rules[name]
        raise Interp::RuntimeError, "expected a public rule named `#{name}` with no parameters" unless rule && rule[1] && !rule[3]
        error = @diagnostics.find { _1.severity == :error }
        raise Interp::RuntimeError, error.message if error
        return Parser.new(ir, name, @interp) unless lr?
        @parsers[name] ||= LR::Parser.new(self, LR::Compiler.new(@declaration, @analysis), name, @interp, @source.path)
      end

      private

      def check_backend(attr)
        unless %w[peg lr gll].include?(@backend)
          return @diagnostics << Diagnostic.new(code: "E0408", message: "expected `@backend(peg)`, `@backend(lr)` or `@backend(gll)`", loc: attr.loc, source: @source)
        end
        return unless lr? && @diagnostics.none? { _1.severity == :error }
        @analysis.rules.each_value do |rule|
          next unless rule[1] && !rule[3]
          compiler = LR::Compiler.new(@declaration, @analysis)
          automaton = LR::Automaton.new(compiler.to_lrama(compiler.start(rule[2].value)))
          next if automaton.conflicts.zero? || rule[0].children.any? { _1[0].value == "expect" }
          @diagnostics << Diagnostic.new(code: "E0441", message: "rule `#{rule[2].value}` has #{automaton.conflicts} LR conflicts; " \
                                         "run `ori grammar check` for counterexamples", loc: rule[2].loc, source: @source)
        rescue LR::Error => e
          @diagnostics << Diagnostic.new(code: e.code, message: e.message, loc: e.node.loc, source: @source)
          break
        end
      end
    end

    # limits: a Hash of Limits fields that replace the defaults; reference: run the Ruby machine
    # Text view of trace events: rules nest by depth, and each ends with what it matched
    module Trace
      module_function

      def format(events, text)
        events.map do |e|
          indent = "  " * (e[:depth] - 1)
          span = e[:end] ? "@#{e[:pos]}..#{e[:end]} #{text.byteslice(e[:pos]...e[:end]).inspect}" : "@#{e[:pos]}"
          case e[:event]
          when "enter" then "#{indent}#{e[:rule]} @#{e[:pos]}"
          when "match" then "#{indent}ok #{e[:rule]} #{span}"
          when "fail" then "#{indent}fail #{e[:rule]} #{span}"
          when "memo" then "#{indent}memo #{e[:rule]} #{span}"
          else "#{indent}#{e[:event]} #{span}: #{e[:message]}"
          end
        end.join("\n")
      end
    end

    Parser = Data.define(:ir, :name, :interp, :options) do
      def initialize(ir:, name:, interp:, options: {}) = super

      def configure(**options) = Parser.new(ir, name, interp, self.options.merge(options))

      def parse(text) = parse_source(Source.new(text))

      # The tree of a quasi-quote's text, where each hole marker became an Interp::Hole
      def parse_quote(text)
        session = session(Source.new(text))
        session.holes = true
        value = session.parse(name)
        error = session.diagnostics.first
        raise Interp::RuntimeError, "the quote does not parse as rule `#{name}`: #{error.message}" if error
        value.first
      end

      def session(source, *trace, tree: false, memo: nil)
        limits = Limits.for(source.text.bytesize, **options.fetch(:limits, {}))
        Session.new(ir, source, interp, *trace, tree: tree, limits: limits, reference: options.fetch(:reference, false), memo: memo)
      end

      def parse_source(source)
        session = session(source)
        value = session.parse(name)
        if session.diagnostics.empty?
          Interp::Variant.new("Ok", [value.first])
        else
          Interp::Variant.new("Err", [ParseError.new(session.diagnostics)])
        end
      end

      def parse_partial(text)
        session = session(Source.new(text))
        value = session.parse(name)
        option = value ? Interp::Variant.new("Some", [value.first]) : Interp::Variant.new("None", [])
        Interp::Tuple.new([option, session.diagnostics])
      end

      def parse_tree(text, memo: nil, shared: nil)
        session = session(Source.new(text), tree: true, memo: memo || (ir.incremental? ? {} : nil))
        value = session.parse(name)
        builder = CST::Builder.new(text, shared)
        root = builder.build(session.events, name)
        value = value ? Interp::Variant.new("Some", [value.first]) : Interp::Variant.new("None", [])
        CST::Tree.new(root, session.diagnostics, value, self, { memo: session.memo, shared: builder.shared, reused: session.reused })
      end

      # Dubroy and Warth's incremental parsing: memo entries that read none of the edited bytes stay,
      # moved by the change in length, and the parse from the root reuses them. Layout constraints
      # read columns before their position, and actions that use @span hold positions, so grammars
      # with either are parsed again in full.
      def reparse(tree, range, replacement)
        text = tree.text
        edited = text.byteslice(0, range.begin) + replacement + text.byteslice(range.end..)
        return parse_tree(edited) unless ir.incremental? && tree.state
        delta = replacement.bytesize - (range.end - range.begin)
        memo = {}
        tree.state[:memo].each do |key, entry|
          match, errors, events, lo, hi, farthest, expected = entry
          next unless lo && errors.empty?
          if hi <= range.begin
            memo[key] = entry
          elsif lo >= range.end && (lo > range.begin || range.begin == range.end)
            moved = key.dup
            moved[1] += delta
            memo[moved] = [match && [match[0], match[1] + delta], errors, events, lo + delta, hi + delta,
                           farthest.negative? ? farthest : farthest + delta, expected]
          end
        end
        parse_tree(edited, memo: memo, shared: tree.state[:shared])
      end

      # Every rule the parse tried, with where it started and how it ended, nested by depth
      def trace(text) = Trace.format(trace_events(text), text)

      # The events of a parse in order, for `ori trace --json`: enter, match, fail and memo
      # for rules, label for a labeled failure, recover for an automatic recovery
      def trace_events(text)
        events = []
        session(Source.new(text), events).parse(name)
        events
      end
    end
  end
end
