# frozen_string_literal: true

module Ori
  module AST
    # An immutable Ruby value that mirrors a C node.
    #   type gives the node kind (e.g. :binary), op the operator (e.g. :+), and value the literal or name.
    #   children is an array of child nodes and loc is a range of byte offsets.
    Node = Data.define(:type, :op, :value, :children, :loc) do
      def [](index) = children[index]

      # The declaration inside `pub` and attribute wrappers.
      def decl = %i[pub attributed].include?(type) ? children.last.decl : self
      def public? = type == :pub || (type == :attributed && children.last.public?)

      def attributes
        return children.first.children + children.last.attributes if type == :attributed
        []
      end

      def to_sexp
        head = [type, op, value].compact.map { _1.is_a?(String) ? _1.inspect : _1.to_s }.join(" ")
        return "(#{head})" if children.empty?
        "(#{head} #{children.map { _1 ? _1.to_sexp : 'nil' }.join(' ')})"
      end
    end
  end
end
