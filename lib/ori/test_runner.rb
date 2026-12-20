# frozen_string_literal: true

require "tempfile"

module Ori
  class TestRunner
    def initialize(source, update: false)
      @source, @update = source, update
      @directory = File.join(File.dirname(source.path), "__snapshots__")
    end

    def run(ast)
      interp = Interp.new(source: @source) { |value, site| snapshot(value, site) }.load(ast)
      total = failed = 0
      ast.children.each do |node|
        test = node.type == :pub ? node[0] : node
        next unless test.type == :test_decl
        total += 1
        @test_number = total
        @assertion = 0
        begin
          interp.run_test(test)
          puts "ok #{test[0].value}"
        rescue Interp::RuntimeError => e
          failed += 1
          warn "failed #{test[0].value}"
          warn Diagnostic.new("E0900", e.message, e.loc || test.loc, @source).render
        end
      end
      puts "#{failed} of #{total} test#{total == 1 ? '' : 's'} failed"
      failed.zero? ? 0 : 1
    end

    private

    def snapshot(value, site)
      raise Interp::RuntimeError, "snapshots are only available in tests" unless @test_number
      @assertion += 1
      path = File.join(@directory, "#{File.basename(@source.path)}.#{@test_number}.#{@assertion}.snap")
      text = value.is_a?(String) ? value : Interp.show(value)
      text = "#{text}\n" unless text.end_with?("\n")
      if @update
        Dir.mkdir(@directory) unless Dir.exist?(@directory)
        raise Interp::RuntimeError, "snapshot directory is a symbolic link" if File.symlink?(@directory)
        Tempfile.create("ori", @directory) do |file|
          file.write(text)
          file.close
          File.rename(file.path, path)
        end
      elsif !File.file?(path) || File.read(path, encoding: "UTF-8") != text
        raise Interp::RuntimeError.new("snapshot mismatch: #{path}\nactual value: #{text}", site.loc)
      end
    end
  end
end
