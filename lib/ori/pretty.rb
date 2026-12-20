# frozen_string_literal: true

module Ori
  # Wadler's prettier printer: a document of text, line breaks, nesting and groups. A group is laid
  # out flat when the rest of its line fits in the width, and with every line broken otherwise.
  module Pretty
    Text = Data.define(:text)
    # A newline, or flat when its group fits ("" for a soft line, " " otherwise)
    Line = Data.define(:flat)
    Nest = Data.define(:indent, :doc)
    Group = Data.define(:doc)
    Concat = Data.define(:docs)

    EMPTY = Concat.new([])
    LINE = Line.new(" ")
    SOFTLINE = Line.new("")

    module_function

    def render(doc, width)
      out = +""
      column = 0
      stack = [[0, :break, doc]]
      until stack.empty?
        indent, mode, d = stack.pop
        case d
        when Text
          out << d.text
          column += d.text.size
        when Line
          if mode == :flat
            out << d.flat
            column += d.flat.size
          else
            out.rstrip! if out.end_with?(" ")
            out << "\n" << (" " * indent)
            column = indent
          end
        when Nest then stack << [indent + d.indent, mode, d.doc]
        when Concat then d.docs.reverse_each { stack << [indent, mode, _1] }
        when Group
          flat = mode == :flat || fits?(width - column, [[indent, :flat, d.doc]], stack)
          stack << [indent, flat ? :flat : :break, d.doc]
        end
      end
      out
    end

    # Whether the text up to the next line break that breaks fits in the remaining width
    def fits?(remaining, items, rest)
      rest = rest.dup
      items = items.dup
      while remaining >= 0
        if items.empty?
          return true if rest.empty?
          items << rest.pop
        end
        indent, mode, d = items.pop
        case d
        when Text then remaining -= d.text.size
        when Line
          return true if mode == :break
          remaining -= d.flat.size
        when Nest then items << [indent + d.indent, mode, d.doc]
        when Concat then d.docs.reverse_each { items << [indent, mode, _1] }
        when Group then items << [indent, mode, d.doc]
        end
      end
      false
    end
  end
end
