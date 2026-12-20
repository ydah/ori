# frozen_string_literal: true

module Ori
  class REPL
    def run(path = nil)
      @path = path || "(repl)"
      @text = path ? File.read(path, encoding: "UTF-8") : ""
      @result = Ori.check(@text, path: @path)
      @result.diagnostics.each { warn _1.render }
      return 1 unless @result.success?
      @interp = Interp.new(source: @result.source).load(@result.ast)
      loop do
        print "ori> " if $stdin.tty?
        line = $stdin.gets&.strip
        break if !line || line == ":quit"
        next if line.empty?
        begin
          input(line)
        rescue Interp::RuntimeError => e
          warn "error[E0900]: #{e.message}"
        end
      end
      0
    rescue Interp::RuntimeError => e
      warn Diagnostic.new("E0900", e.message, e.loc || (0...0), @result.source).render
      1
    end

    private

    def input(line)
      case line
      when ":trace"
        return warn "run :parse first" unless @last_parse
        line = ":trace #{@last_parse}"
      when /\A:parse (.+)/
        @last_parse = $1
      end

      if line.start_with?(":parse ", ":trace ")
        command, rule, string = line.split(/\s+/, 3)
        return warn "Usage: #{command} Grammar.rule \"input\"" unless string
        rule = qualified(rule) unless rule.include?(".")
        return unless rule
        line = "#{rule}.#{command.delete_prefix(':')}(#{string})"
      end
      declaration = line.match?(/\A(?:pub |import |let |type |struct |enum |grammar |fn\s+\w)/)
      snippet = declaration ? line : "test \"(repl)\" { #{line} }"
      text = "#{@text}\n#{snippet}"
      result = Ori.check(text, path: @path)
      unless result.success?
        result.diagnostics.each { warn _1.render }
        return
      end
      @interp.source = result.source
      if declaration
        previous = @result.ast.children
        @interp.load(result.ast.with(children: result.ast.children - previous))
        @text, @result = text, result
      else
        value = @interp.run_test(result.ast.children.last)
        puts(value.is_a?(String) ? value : Interp.show(value)) unless value.nil?
      end
    end

    def qualified(rule)
      matches = @result.ast.children.filter_map do |node|
        decl = node.type == :pub ? node[0] : node
        next unless decl.type == :grammar_decl
        decl[0].value if decl[1].children.any? { _1.type == :rule_decl && _1[1] && _1[2].value == rule }
      end
      return "#{matches.first}.#{rule}" if matches.one?
      warn "specify the grammar and rule as Grammar.rule"
    end
  end
end
