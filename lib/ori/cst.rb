# frozen_string_literal: true

module Ori
  # The lossless syntax tree. Green nodes hold kinds, widths and children and are shared between
  # equal subtrees; red nodes add the parent and the absolute offset when they are visited.
  module CST
    GreenToken = Data.define(:kind, :text) do
      def width = text.bytesize
      def token? = true
    end

    GreenNode = Data.define(:kind, :width, :children) do
      def token? = false
    end

    class Syntax
      attr_reader :green, :parent, :offset

      def initialize(green, parent, offset)
        @green, @parent, @offset = green, parent, offset
      end

      def kind = @green.kind
      def token? = @green.token?
      def span = offset...(offset + @green.width)
      def text = token? ? @green.text : children.map(&:text).join

      def children
        return [] if token?
        @children ||= begin
          at = offset
          @green.children.map { |child| Syntax.new(child, self, at).tap { at += child.width } }
        end
      end

      def descendants = children.flat_map { [_1, *_1.descendants] }
      def find(kind) = descendants.select { _1.kind == kind }
      def errors = [self, *descendants].select { %w[ERROR MISSING].include?(_1.kind) }

      # The innermost token whose span contains offset, or the token that ends there
      def token_at(offset)
        return (span.cover?(offset) || offset == span.end ? self : nil) if token?
        children.each do |child|
          next unless child.span.cover?(offset) || (child.span.end == offset && child.equal?(children.last))
          found = child.token_at(offset)
          return found if found
        end
        nil
      end

      def ==(other) = other.is_a?(Syntax) && other.green.equal?(@green) && other.offset == offset
      def inspect = "#{kind}@#{span}"
      alias to_s inspect
    end

    # state: what the parser keeps for the next edit (memo table and shared green nodes)
    Tree = Data.define(:root, :diagnostics, :value, :parser, :state) do
      def initialize(root:, diagnostics:, value:, parser:, state: nil) = super

      def text = root.text

      # A new tree for the text with range (in bytes) replaced; the parser reuses what it can.
      def edit(range, replacement) = parser.reparse(self, range, replacement)
    end

    # Builds the tree from the event stream of a parse:
    #   [:open, kind] [:close] [:token, kind, width] [:trivia, kind, width] [:missing, kind, width]
    # Trivia on the line of the previous token stays with that token's node; other trivia goes to
    # the start of the innermost node that holds the next token.
    class Builder
      # fresh: no token or node has been added yet, only leading trivia
      Draft = Struct.new(:kind, :children, :fresh)

      def self.build(events, text, kind, shared = nil) = new(text, shared).build(events, kind)

      # shared: the tables of an earlier build, so equal subtrees stay the same objects across edits
      def initialize(text, shared = nil)
        @text = text
        @tokens, @nodes = shared || [{}, {}]
      end

      def shared = [@tokens, @nodes]

      def build(events, kind) = Syntax.new(green(draft(events, kind)), nil, 0)

      def draft(events, kind)
        top = Draft.new(kind, [], true)
        stack = [top]
        pending = []
        owner = nil
        owner_at = 0
        pos = 0
        line_end = nil
        events.each do |event|
          case event.first
          when :open
            parent = stack.last
            leading = parent.fresh ? parent.children.slice!(0..) : []
            draft = Draft.new(event[1], leading + pending, true)
            pending.clear
            parent.children << draft
            parent.fresh = false
            stack << draft
          when :close
            draft = stack.pop
            # A node that holds no token gives its trivia back, so it stays empty wherever the
            # parser happened to close it.
            pending = draft.children.slice!(0..) + pending if draft.fresh
          when :trivia
            width = event[2]
            if owner && line_end == pos
              # The trivia up to the end of the line belongs to the previous token.
              newline = @text.byteslice(pos, width).byteindex("\n")
              head = newline ? newline + 1 : width
              owner.children.insert(owner_at, token(event[1], pos, head))
              owner_at += 1
              line_end = newline ? nil : pos + head
              pending << token(event[1], pos + head, width - head) if head < width
            else
              pending << token(event[1], pos, width)
            end
            pos += width
          when :token, :missing
            stack.last.children.concat(pending)
            stack.last.fresh = false
            pending.clear
            if event.first == :missing
              stack.last.children << Draft.new("MISSING", [], false)
            else
              stack.last.children << token(event[1], pos, event[2])
              owner = stack.last
              owner_at = owner.children.size
              pos += event[2]
              line_end = pos
            end
          end
        end
        top.children.concat(pending)
        top = top.children.first if top.children.one? && top.children.first.is_a?(Draft) && top.children.first.kind == kind
        top.children << Draft.new("ERROR", [token("skipped", pos, @text.bytesize - pos)], false) if pos < @text.bytesize
        top
      end

      private

      def token(kind, pos, width)
        text = @text.byteslice(pos, width)
        @tokens[[kind, text]] ||= GreenToken.new(kind, text)
      end

      def green(draft)
        return draft unless draft.is_a?(Draft)
        children = draft.children.map { green(_1) }
        # A rule that only passes another node through does not get a node of its own.
        return children.first if children.one? && !children.first.token? && !%w[ERROR AMBIGUOUS].include?(draft.kind)
        kind = draft.kind.sub(/__\w+\z/, "")
        @nodes[[kind, children.map(&:object_id)]] ||= GreenNode.new(kind, children.sum(&:width), children)
      end
    end
  end
end
