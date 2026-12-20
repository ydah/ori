# frozen_string_literal: true

module Ori
  class Error < StandardError; end
end

require_relative "ori/version"
require_relative "ori/ast"
require_relative "ori/source"
require_relative "ori/diagnostic"
require_relative "ori/ori_ext"   # Load the Lrama-generated C parser after ast.rb.
require_relative "ori/parser"
require_relative "ori/interp"
require_relative "ori/resolve/modules"
require_relative "ori/peg"
require_relative "ori/types/checker"

module Ori
  def self.check(text, path: "(input)", sources: {})
    result = Resolve.link(Parser.parse(text, path: path), sources: sources)
    return result unless result.success?

    result.ast.children.each do |node|
      decl = node.type == :pub ? node[0] : node
      next unless decl.type == :grammar_decl
      result.diagnostics.concat(PEG::Grammar.new(decl, result.source).diagnostics)
    end
    result.diagnostics.concat(Types::Checker.new(result.source).check(result.ast))
    result
  end
end
