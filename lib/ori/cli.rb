# frozen_string_literal: true

require_relative "test_runner"
require_relative "repl"

module Ori
  module CLI
    module_function

    USAGE = <<~TEXT
      Usage: ori <command> [arguments]
        run FILE                       Run the main function
        parse FILE                     Print the syntax tree as an S-expression
        check FILE                     Check names, types, and grammars
        test [--update-snapshots] FILE Run tests in declaration order
        repl [FILE]                    Try expressions and grammars interactively
        lsp                            Start the language server over stdin and stdout
    TEXT

    def start(argv)
      cmd, *args = argv
      if cmd == "lsp" && args.empty?
        require_relative "lsp"
        return LSP.new.run
      end
      update = args.delete("--update-snapshots") if cmd == "test"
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
      when "test" then return TestRunner.new(result.source, update: update).run(result.ast)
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
  end
end
