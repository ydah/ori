# frozen_string_literal: true

module Ori
  module CLI
    module_function

    USAGE = <<~TEXT
      Usage: ori <command> [arguments]
        run FILE       Run the program
        parse FILE     Print the syntax tree as an S-expression
        check FILE     Check syntax only
    TEXT

    def start(argv)
      cmd, path = argv
      unless %w[run parse check].include?(cmd) && path
        warn USAGE
        return 2
      end
      result = Parser.parse(File.read(path, encoding: "UTF-8"), path: path)
      result.diagnostics.each { warn _1.render }
      return 1 unless result.success?

      case cmd
      when "parse" then puts result.ast.to_sexp
      when "run" then Interp.new.run(result.ast)
      end
      0
    rescue Interp::RuntimeError => e
      warn "runtime error: #{e.message}"
      1
    end
  end
end
