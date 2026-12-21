# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "grammar_check"

module Ori
  # `ori grammar export`: writes a grammar in other tools' formats. Each is an approximation, and the
  # constructs it could not carry over are listed.
  #   tree-sitter  grammar.js and queries/highlights.scm
  #   textmate     a .tmLanguage.json from the token rules marked @highlight
  #   diagram      HTML railroad diagrams of the CFG reading, drawn by Lrama
  module GrammarExport
    FORMATS = %w[tree-sitter textmate diagram orib].freeze
    TEXTMATE_SCOPES = {
      "comment" => "comment.line", "keyword" => "keyword.control", "number" => "constant.numeric",
      "string" => "string.quoted", "variable" => "variable.other", "type" => "entity.name.type",
      "function" => "entity.name.function", "operator" => "keyword.operator", "constant" => "constant.language"
    }.freeze

    module_function

    def main(argv)
      format, path, dir = argv
      unless argv.size == 3 && FORMATS.include?(format)
        warn "usage: ori grammar export (#{FORMATS.join('|')}) FILE DIR"
        return 2
      end
      result = Resolve.link(Parser.parse(File.read(path, encoding: "UTF-8"), path: path))
      result.diagnostics.each { warn _1.render }
      return 1 unless result.success?
      nodes = result.ast.children.select { _1.decl.type == :grammar_decl && !_1.decl.loc.is_a?(Source::Location) }
      status = 0
      nodes.each do |node|
        decl = node.decl
        files, notes = format == "orib" ? orib(node, result.source) : export(format, decl)
        files.each do |name, content|
          file = File.join(dir, name)
          FileUtils.mkdir_p(File.dirname(file))
          File.write(file, content)
          puts "wrote #{file}"
        end
        notes.each { puts "#{decl[0].value}: #{_1}" }
      rescue Error => e
        warn "#{decl[0].value}: #{e.message}"
        status = 1
      end
      status
    end

    Error = Class.new(StandardError)

    # Returns [{file name => content}, notes]
    def export(format, decl)
      case format
      when "tree-sitter" then TreeSitter.new(decl).files
      when "textmate" then TextMate.new(decl).files
      else diagram(decl)
      end
    end

    # The PEG programs for the C runtime (ext/ori/ori.h)
    def orib(node, source)
      require_relative "peg/orib"
      grammar = PEG::Grammar.new(node.decl, source, attributes: node.attributes)
      raise Error, "the C runtime runs PEG grammars, not @backend(lr) ones" if grammar.lr?
      raise Error, grammar.diagnostics.first.message unless grammar.diagnostics.empty?
      [{ "#{snake(node.decl[0].value)}.orib" => PEG::Orib.dump(grammar.ir) }, []]
    rescue PEG::Orib::Error => e
      raise Error, e.message
    end

    def diagram(decl)
      y = GrammarCheck::CFG.new(decl).to_lrama or raise Error, "the grammar has no rule to start from"
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "g.y"), y)
        _out, err, status = Open3.capture3({ "LANG" => "C.UTF-8" }, *GrammarCheck.lrama_command, "--diagram=#{dir}/g.html",
                                           "-o", File::NULL, "#{dir}/g.y")
        raise Error, "Lrama failed: #{err.lines.first&.strip}" unless status.success? && File.size?("#{dir}/g.html")
        [{ "#{snake(decl[0].value)}.html" => File.read("#{dir}/g.html") }, []]
      end
    end

    def snake(name) = name.split("::").last.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase

    def rules(decl) = decl[1].children.select { _1.type == :rule_decl }.to_h { [_1[2].value, _1] }

    def attribute(rule, name)
      found = rule[0].children.find { _1[0].value == name }
      found && (found[1]&.children&.map(&:value) || [])
    end

    # Ruby-style escapes and classes that JavaScript and Oniguruma spell differently
    def portable_regex(source)
      posix = { "alpha" => "A-Za-z", "digit" => "0-9", "alnum" => "A-Za-z0-9", "upper" => "A-Z", "lower" => "a-z",
                "space" => "\\s", "xdigit" => "0-9A-Fa-f", "word" => "\\w" }
      source.gsub(/\[:(\w+):\]/) { |m| posix.fetch(m[2..-3], m) }.gsub("\\h", "[0-9A-Fa-f]").gsub("\\e", "\\x1b")
    end

    class TreeSitter
      def initialize(decl)
        @decl = decl
        @name = GrammarExport.snake(decl[0].value)
        @rules = GrammarExport.rules(decl)
        @notes = []
        @externals = []
      end

      def files
        start = @rules.values.find { _1[1] && !_1[3] } or raise Error, "the grammar has no public rule without parameters"
        order = [start, *@rules.values.reject { _1.equal?(start) || _1[3] }]
        bodies = order.map do |r|
          body = expr(r[5], r, {}, r.op == :token)
          "    #{rule_name(r[2].value)}: $ => #{r.op == :token ? "token(#{body})" : body},"
        end
        word = @rules.values.find { GrammarExport.attribute(_1, "word") }
        skip = @decl[1].children.find { _1.type == :skip_decl }
        lines = ["// #{@decl[0].value}, exported by `ori grammar export tree-sitter`", "module.exports = grammar({",
                 "  name: #{@name.to_json},"]
        lines << "  extras: $ => [#{extras(skip[0]).join(', ')}]," if skip
        lines << "  word: $ => $.#{word[2].value}," if word
        lines << "  externals: $ => [#{@externals.uniq.map { "$.#{_1}" }.join(', ')}]," unless @externals.empty?
        lines += ["  rules: {", *bodies, "  },", "});", ""]
        @notes << "indent[...] needs an external scanner for _indent and _dedent" unless @externals.empty?
        @notes << "tree-sitter was not run, so its conflicts are not listed; run `tree-sitter generate` in the output directory"
        [{ "#{@name}/grammar.js" => lines.join("\n"), "#{@name}/queries/highlights.scm" => highlights }, @notes.uniq]
      end

      private

      def rule_name(name) = name.include?("__") ? "_#{name.sub('__', '_')}" : name

      def extras(skip)
        inner = skip
        inner = inner[0][0].children.first while inner.type == :peg_choice && inner.children.one? && inner[0][0].children.one?
        inner = inner[0] if %i[peg_star peg_plus].include?(inner.type)
        alts = inner.type == :peg_choice ? inner.children.map { _1[0] } : [inner]
        alts.map { expr(_1, nil, {}, false) }
      end

      def highlights
        @rules.values.filter_map do |r|
          kind = GrammarExport.attribute(r, "highlight")&.first
          "(#{rule_name(r[2].value)}) @#{kind}" if kind && !r[2].value.include?("__")
        end.join("\n") + "\n"
      end

      # env maps a parameterized rule's parameters to their arguments; inside a token rule,
      # references to other token rules are expanded because token() cannot refer to rules.
      def expr(e, rule, env, in_token, depth = 0)
        raise Error, "parameterized rules nest too deeply to expand" if depth > 50
        sub = ->(x) { expr(x, rule, env, in_token, depth) }
        case e.type
        when :peg_choice
          alts = e.children.map { sub.(_1) }
          alts.one? ? alts.first : "choice(#{alts.join(', ')})"
        when :peg_alt then sub.(e[0])
        when :peg_seq
          items = []
          kids = e.children
          i = 0
          while i < kids.size
            # !c any, the usual way to write "any character but c", is a negated class.
            if kids[i].type == :peg_not && (cls = char_class(kids[i][0])) && kids[i + 1]&.type == :peg_ref && kids[i + 1][0].value == "any"
              items << "/[^#{cls}]/"
              i += 2
              next
            end
            items << sub.(kids[i])
            i += 1
          end
          items.reject!(&:empty?)
          items.empty? ? "blank()" : items.one? ? items.first : "seq(#{items.join(', ')})"
        when :peg_lit, :peg_char then e[0].value.to_json
        when :peg_range then "/[#{Regexp.escape(e[0].value)}-#{Regexp.escape(e[1].value)}]/"
        when :peg_regex then "/#{GrammarExport.portable_regex(e[0].value).gsub('/', '\\/')}/"
        when :peg_label then in_token ? sub.(e[1]) : "field(#{e[0].value.to_json}, #{sub.(e[1])})"
        when :peg_else then sub.(e[0])
        when :peg_star then "repeat(#{sub.(e[0])})"
        when :peg_plus then "repeat1(#{sub.(e[0])})"
        when :peg_opt then "optional(#{sub.(e[0])})"
        when :peg_ref then ref(e, rule, env, in_token, depth)
        when :peg_and, :peg_not, :peg_cut
          @notes << "dropped lookahead and cuts in rule `#{rule ? rule[2].value : 'skip'}`"
          ""
        when :peg_empty then "blank()"
        else raise Error, "cannot export #{e.type}"
        end
      end

      # The characters an expression matches, as the inside of a regex class, if it is a set of characters
      def char_class(e)
        case e.type
        when :peg_char then Regexp.escape(e[0].value)
        when :peg_lit then e[0].value.size == 1 ? Regexp.escape(e[0].value) : nil
        when :peg_range then "#{Regexp.escape(e[0].value)}-#{Regexp.escape(e[1].value)}"
        when :peg_choice
          parts = e.children.map { _1[0].children.one? ? char_class(_1[0][0]) : nil }
          parts.all? ? parts.join : nil
        when :peg_seq then e.children.one? ? char_class(e[0]) : nil
        end
      end

      def ref(e, rule, env, in_token, depth)
        name = e[0].value
        return env[name] if env.key?(name)
        return "" if name == "eof"
        return "/(.|\\n)/" if name == "any"
        if %w[indent align].include?(name)
          body = e[1].children.map { expr(_1, rule, env, in_token, depth) }.join(", ")
          return body if name == "align"
          @externals.push("_indent", "_dedent")
          return "seq($._indent, #{body}, $._dedent)"
        end
        target = @rules[name] or raise Error, "undefined rule `#{name}`"
        if target[3]
          args = e[1].children.map { expr(_1, rule, env, in_token, depth) }
          return expr(target[5], target, target[3].children.map(&:value).zip(args).to_h, in_token, depth + 1)
        end
        in_token ? expr(target[5], target, {}, true, depth + 1) : "$.#{rule_name(name)}"
      end
    end

    class TextMate
      def initialize(decl)
        @decl = decl
        @name = GrammarExport.snake(decl[0].value)
        @rules = GrammarExport.rules(decl)
        @notes = []
      end

      def files
        patterns = @rules.values.filter_map do |r|
          kind = GrammarExport.attribute(r, "highlight")&.first
          next unless kind
          unless r.op == :token
            @notes << "rule `#{r[2].value}` is not a token rule, so only its token rules are colored"
            next
          end
          { "name" => "#{TEXTMATE_SCOPES.fetch(kind, kind)}.#{@name}", "match" => regex(r[5], {}) }
        end
        language = { "$schema" => "https://raw.githubusercontent.com/martinring/tmlanguage/master/tmlanguage.json",
                     "name" => @decl[0].value, "scopeName" => "source.#{@name}", "patterns" => patterns }
        [{ "#{@name}.tmLanguage.json" => "#{JSON.pretty_generate(language)}\n" }, @notes]
      end

      private

      # An Oniguruma pattern for a token expression; PEG choice is ordered, and so is regex alternation.
      def regex(e, env, depth = 0)
        raise Error, "token rules nest too deeply to expand" if depth > 50
        sub = ->(x) { regex(x, env, depth) }
        case e.type
        when :peg_choice then e.children.one? ? sub.(e[0]) : "(?:#{e.children.map { sub.(_1) }.join('|')})"
        when :peg_alt then sub.(e[0])
        when :peg_seq then e.children.map { sub.(_1) }.join
        when :peg_lit, :peg_char then Regexp.escape(e[0].value)
        when :peg_range then "[#{Regexp.escape(e[0].value)}-#{Regexp.escape(e[1].value)}]"
        when :peg_regex then "(?:#{GrammarExport.portable_regex(e[0].value)})"
        when :peg_label, :peg_else then sub.(e.type == :peg_label ? e[1] : e[0])
        when :peg_star then "(?:#{sub.(e[0])})*"
        when :peg_plus then "(?:#{sub.(e[0])})+"
        when :peg_opt then "(?:#{sub.(e[0])})?"
        when :peg_and then "(?=#{sub.(e[0])})"
        when :peg_not then "(?!#{sub.(e[0])})"
        when :peg_cut, :peg_empty then ""
        when :peg_ref
          name = e[0].value
          return env[name] if env.key?(name)
          return "\\z" if name == "eof"
          return "(?:.|\\n)" if name == "any"
          target = @rules[name] or raise Error, "undefined rule `#{name}`"
          args = e[1]&.children&.map { sub.(_1) } || []
          regex(target[5], (target[3]&.children&.map(&:value) || []).zip(args).to_h, depth + 1)
        else raise Error, "cannot export #{e.type}"
        end
      end
    end
  end
end
