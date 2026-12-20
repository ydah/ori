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
