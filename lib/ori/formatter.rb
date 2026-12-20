# frozen_string_literal: true

require "strscan"

module Ori
  class Formatter
    def self.format(text, path: "(input)")
      text = text.dup.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::BINARY
      input = Parser.parse(text, path: path)
      raise Error, input.diagnostics.map(&:render).join unless input.success?

      formatted = new(input.ast).render(input.source.text)
      output = Parser.parse(formatted, path: path)
      unless output.success? && output.ast.to_sexp == input.ast.to_sexp
        raise Error, "#{path}: formatting would change the syntax tree"
      end
      formatted
    end

    def initialize(ast)
      @starts, @ends, @imports = {}, {}, {}
      classify(ast)
      @out = +""
      @stack = [[0, "{"]]
      @indent = @breaks = @import_end = 0
    end

    def render(text)
      offset = 0
      Native.token_spans(text).each do |loc|
        trivia(text.byteslice(offset...loc.begin))
        token(text.byteslice(loc), loc)
        offset = loc.end
      end
      trivia(text.byteslice(offset..))
      @out << "\n" unless @out.empty?
      @out
    end

    private

    # The same symbol can need different spacing in grammars, unary expressions, and binary expressions.
    def classify(node)
      case node.type
      when :unary, :pat_lit, :peg_label then @starts[node.loc.begin] = node.type
      when :peg_star, :peg_plus then @ends[node.loc.end] = :suffix
      when :peg_ref then @ends[node.loc.end] = :ref
      when :import then @imports[node.loc.begin] = node.loc.end
      when :quote_rule then @starts[node[1].loc.begin] = :quote
      end
      node.children.each { classify(_1) if _1 }
    end

    def token(word, loc)
      @import_end = @imports.fetch(loc.begin, @import_end)
      depth, opener = @stack.last
      if [")", "]", "}"].include?(word)
        depth = @stack.pop.first - 1
      elsif opener == "{" && continuation?(word)
        depth += 1
      end
      put(word, depth, space?(word, loc))
      if ["(", "[", "{"].include?(word)
        base = word == "{" && opener == "{" ? @stack.last.first : @indent
        @stack << [base + 1, word]
      end
      @tight = (word == "-" && @starts[loc.begin]) || (word == ":" && @label)
      @label = @starts[loc.begin] == :peg_label
      @prev = word
      @ending = @ends[loc.end]
      @comment = false
    end

    def continuation?(word)
      %w[. |> && || |].include?(word) ||
        (@ending != :suffix && %w[= => + - * / % && || |>].include?(@prev))
    end

    def space?(word, loc)
      return false unless @prev
      return false if @tight || @ends[loc.end] == :suffix || @starts[loc.begin] == :quote
      return false if [")", "]", ",", ";", ".", "?", ":"].include?(word)
      return false if ["(", "[", ".", "..", "..=", "!", "&"].include?(@prev)
      return false if @prev.end_with?('${') || (word.start_with?("}") && word != "}")
      return false if word == "}" && @prev == "{"
      if loc.begin < @import_end
        return false if @prev == "/" || word == "/" || @prev == "{" || word == "}"
      end
      return @prev == "," if word == ".." || word == "..="
      if word == "(" || word == "["
        return true if %w[if for while in let match return].include?(@prev)
        return true if word == "(" && @ending == :ref
        return false if @prev.match?(/\A(?:[@a-zA-Z_]|[^[:ascii:]])/) || [")", "]", "}", "?"].include?(@prev)
      end
      true
    end

    def put(word, depth, space)
      if @out.empty? || @breaks.positive?
        @indent = depth
        @out << "\n" * [@breaks, 2].min unless @out.empty?
        @out << "  " * depth
      elsif space || @comment
        @out << " "
      end
      @out << word
      @breaks = 0
    end

    def trivia(gap)
      return if gap.empty?
      scan = StringScanner.new(gap)
      until scan.eos?
        if scan.skip(/\s+/)
          @breaks += scan.matched.count("\n")
          next
        end
        start = scan.pos
        if scan.skip(%r{//[^\n]*})
          comment = scan.matched.sub(/[ \t\r]+\z/, "")
        else
          scan.skip(%r{/\*})
          nesting = 1
          while nesting.positive?
            scan.skip_until(%r{/\*|\*/}) or raise Error, "unterminated comment"
            nesting += scan.matched == "/*" ? 1 : -1
          end
          comment = gap.byteslice(start...scan.pos)
        end
        put(comment, @stack.last.first, true)
        @comment = true
      end
    end
  end
end
