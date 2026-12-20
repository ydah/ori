# frozen_string_literal: true

require_relative "peg/analysis"
require_relative "peg/gir"
require_relative "peg/ir"
require_relative "peg/session"
require_relative "peg/reference_vm"
require_relative "cst"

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
      attr_reader :diagnostics

      def initialize(declaration, source, interp = nil)
        @analysis = Analysis.new(declaration, source)
        @diagnostics = @analysis.diagnostics
        @interp = interp
      end

      def parser(name)
        rule = @analysis.rules[name]
        raise Interp::RuntimeError, "expected a public rule named `#{name}` with no parameters" unless rule && rule[1] && !rule[3]
        error = @diagnostics.find { _1.severity == :error }
        raise Interp::RuntimeError, error.message if error
        Parser.new(@ir ||= IR.new(@analysis), name, @interp)
      end
    end

    # limits: a Hash of Limits fields that replace the defaults; reference: run the Ruby machine
    Parser = Data.define(:ir, :name, :interp, :options) do
      def initialize(ir:, name:, interp:, options: {}) = super

      def configure(**options) = Parser.new(ir, name, interp, self.options.merge(options))

      def parse(text) = parse_source(Source.new(text))

      def session(source, *trace, tree: false)
        limits = Limits.for(source.text.bytesize, **options.fetch(:limits, {}))
        Session.new(ir, source, interp, *trace, tree: tree, limits: limits, reference: options.fetch(:reference, false))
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

      def parse_tree(text)
        session = session(Source.new(text), tree: true)
        value = session.parse(name)
        root = CST::Builder.build(session.events, text, name)
        CST::Tree.new(root, session.diagnostics, value && Interp::Variant.new("Some", [value.first]) || Interp::Variant.new("None", []), self)
      end

      def trace(text)
        lines = []
        session(Source.new(text), lines).parse(name)
        lines.join("\n")
      end
    end
  end
end
