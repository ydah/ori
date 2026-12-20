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
        fmt [--check] FILE             Format a file (use - for stdin and stdout)
        test [--update-snapshots] [--grammar-coverage] FILE
                                       Run tests in declaration order
        repl [FILE]                    Try expressions and grammars interactively
        lsp                            Start the language server over stdin and stdout
        grammar check [--strict] [--json] [--emit-y] [--ll1] FILE...
                                       Check grammars as PEGs and, with Lrama, as CFGs
    TEXT

    def start(argv)
      cmd, *args = argv
      if cmd == "lsp" && args.empty?
        require_relative "lsp"
        return LSP.new.run
      end
      if cmd == "grammar" && args.first == "check"
        require_relative "grammar_check"
        return GrammarCheck.main(args.drop(1))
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
