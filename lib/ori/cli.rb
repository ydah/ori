# frozen_string_literal: true

require_relative "test_runner"
require_relative "repl"
require "json"

module Ori
  module CLI
    module_function

    USAGE = <<~TEXT
      Usage: ori <command> [arguments]
        run FILE                       Run the main function
        parse FILE                     Print the syntax tree as an S-expression
        check FILE                     Check names, types, and grammars
        fmt [--check] FILE             Format a file (use - for stdin and stdout)
        test [--update-snapshots] [--grammar-coverage] FILE
                                       Run tests in declaration order
        repl [FILE]                    Try expressions and grammars interactively
        lsp                            Start the language server over stdin and stdout
        lsp FILE RULE                  Serve the language of a grammar's public rule, from its annotations
        trace [--json] FILE RULE INPUT Show every rule a parse of INPUT tried, in order
        playground [--port N]          Try grammars in the browser: syntax tree, diagnostics and trace
        grammar check [--strict] [--json] [--emit-y] [--ll1] FILE...
                                       Check grammars as PEGs and, with Lrama, as CFGs
        grammar export (tree-sitter|textmate|diagram|orib) FILE DIR
                                       Write grammars as tree-sitter or TextMate grammars, railroad diagrams,
                                       or .orib files for the C runtime
        grammar messages [--update] FILE
                                       Check the .messages file of @backend(lr) grammars
    TEXT

    def start(argv)
      cmd, *args = argv
      if cmd == "lsp" && args.empty?
        require_relative "lsp"
        return LSP.new.run
      end
      return grammar_server(*args) if cmd == "lsp" && args.size == 2
      if cmd == "playground" && (args.empty? || (args.size == 2 && args.first == "--port"))
        require_relative "playground"
        return Playground.serve(Integer(args.fetch(1, "8000")))
      end
      if cmd == "trace"
        json = !args.delete("--json").nil?
        return trace(*args, json: json) if args.size == 3
      end
      if cmd == "grammar" && args.first == "check"
        require_relative "grammar_check"
        return GrammarCheck.main(args.drop(1))
      end
      return grammar_messages(args.drop(1)) if cmd == "grammar" && args.first == "messages"
      if cmd == "grammar" && args.first == "export"
        require_relative "grammar_export"
        return GrammarExport.main(args.drop(1))
      end
      if cmd == "fmt"
        check = args.first == "--check"
        args.shift if check
        return format_file(args.first, check) if args.one?
      end
      update = args.delete("--update-snapshots") if cmd == "test"
      coverage = args.delete("--grammar-coverage") if cmd == "test"
      return REPL.new.run(args.first) if cmd == "repl" && args.size <= 1
      unless %w[run parse check test].include?(cmd) && args.size == 1
        warn USAGE
        return 2
      end

      path = args.first
      text = File.read(path, encoding: "UTF-8")
      result = cmd == "parse" ? Parser.parse(text, path: path) : Ori.check(text, path: path)
      result.diagnostics.each { warn _1.render }
      return 1 unless result.success?

      case cmd
      when "parse" then puts result.ast.to_sexp
      when "run" then Interp.new(source: result.source).run(result.ast)
      when "test" then return TestRunner.new(result.source, update: update, coverage: !coverage.nil?).run(result.ast)
      end
      0
    rescue Interp::RuntimeError => e
      warn Diagnostic.new("E0900", e.message, e.loc || (0...0), result.source).render
      1
    rescue SystemCallError => e
      warn "ori: #{e.message}"
      1
    rescue SystemStackError
      warn "error[E0900]: recursion limit exceeded"
      1
    end

    # Every state of an @backend(lr) parser where an error can be detected needs a message.
    def grammar_messages(args)
      update = !args.delete("--update").nil?
      unless args.one?
        warn "usage: ori grammar messages [--update] FILE"
        return 2
      end
      path = args.first
      result = Ori.check(File.read(path, encoding: "UTF-8"), path: path)
      result.diagnostics.each { warn _1.render }
      return 1 unless result.success?
      interp = Interp.new(source: result.source).load(result.ast)
      parsers = result.ast.children.filter_map do |node|
        decl = node.decl
        next unless decl.type == :grammar_decl
        grammar = PEG::Grammar.new(decl, result.source, interp, attributes: node.attributes)
        next unless grammar.lr?
        decl[1].children.select { _1.type == :rule_decl && _1[1] && !_1[3] }.map { grammar.parser(_1[2].value) }
      end.flatten
      file = LR::Messages.path(path)
      problems = LR::Messages.check(parsers, file, update: update)
      problems.each { puts _1 }
      puts "#{file}: #{update ? 'added sentences for' : 'found'} #{problems.size} problem#{problems.size == 1 ? '' : 's'}" unless problems.empty?
      problems.empty? || update ? 0 : 1
    end

    def grammar_server(path, rule)
      require_relative "lsp"
      require_relative "lsp/grammar_server"
      grammar = grammar_with(path, rule)
      return 1 unless grammar
      GrammarServer.new(grammar, rule).run
    rescue Interp::RuntimeError => e
      warn "ori: #{e.message}"
      1
    end

    def trace(path, rule, input, json:)
      grammar = grammar_with(path, rule)
      return 1 unless grammar
      parser = grammar.parser(rule)
      text = File.read(input, encoding: "UTF-8")
      json ? puts(JSON.generate(parser.trace_events(text))) : puts(parser.trace(text))
      0
    rescue Interp::RuntimeError, SystemCallError => e
      warn "ori: #{e.message}"
      1
    end

    # The grammar in path that has a rule with this name
    def grammar_with(path, rule)
      result = Ori.check(File.read(path, encoding: "UTF-8"), path: path)
      result.diagnostics.each { warn _1.render }
      return unless result.success?
      interp = Interp.new(source: result.source).load(result.ast)
      grammar = result.ast.children.filter_map do |node|
        decl = node.decl
        next unless decl.type == :grammar_decl && decl[1].children.any? { _1.type == :rule_decl && _1[2].value == rule }
        PEG::Grammar.new(decl, result.source, interp, attributes: node.attributes)
      end.first
      warn "ori: no grammar in #{path} has a rule named `#{rule}`" unless grammar
      grammar
    end

    def format_file(path, check)
      require_relative "formatter"
      stdin = path == "-"
      text = stdin ? $stdin.read : File.read(path, encoding: "UTF-8")
      formatted = Formatter.format(text, path: path)
      if check
        return 0 if text == formatted
        warn "#{path}: file needs formatting"
        return 1
      end
      if stdin
        $stdout.write(formatted)
      elsif text != formatted
        stat = File.lstat(path)
        raise Error, "#{path}: refusing to overwrite a link or non-regular file" unless stat.file? && stat.nlink == 1
        Tempfile.create("ori-fmt", File.dirname(path)) do |file|
          file.write(formatted)
          file.chmod(stat.mode & 0o777)
          file.close
          unless File.lstat(path).file? && File.binread(path) == text.b
            raise Error, "#{path}: file changed during formatting"
          end
          File.rename(file.path, path)
        end
      end
      0
    rescue Error => e
      warn e.message
      1
    end
  end
end
