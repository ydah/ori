# frozen_string_literal: true

require "tempfile"

module Ori
  class TestRunner
    def initialize(source, update: false, coverage: false)
      @source, @update, @coverage = source, update, coverage
      @directory = File.join(File.dirname(source.path), "__snapshots__")
    end

    def run(ast)
      PEG.coverage = {} if @coverage
      interp = Interp.new(source: @source) { |value, site| snapshot(value, site) }.load(ast)
      total = failed = 0
      seed = Integer(ENV.fetch("ORI_SEED", Random.new_seed % 1_000_000))
      ast.children.each do |node|
        test = node.decl
        if test.type == :prop_decl
          total += 1
          failed += 1 unless run_prop(interp, test, seed)
          next
        end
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
      report_coverage if @coverage
      failed.zero? ? 0 : 1
    ensure
      PEG.coverage = nil
    end

    PROP_CASES = 100

    def run_prop(interp, prop, seed)
      interp.run_prop(prop, Random.new(seed), Integer(ENV.fetch("ORI_PROP_CASES", PROP_CASES)))
      puts "ok #{prop[0].value}"
      true
    rescue Interp::RuntimeError => e
      warn "failed #{prop[0].value} (ORI_SEED=#{seed})"
      warn Diagnostic.new("E0900", e.message, e.loc || prop.loc, @source).render
      false
    end

    # Alternatives that no test matched need a test, or can never be chosen.
    def report_coverage
      sites = PEG.coverage.select { |(rule, _), _| !rule.loc.is_a?(Source::Location) && !rule[2].value.include?("__") }
      missed = sites.reject { _2 }.keys
      puts "grammar coverage: #{sites.size - missed.size} of #{sites.size} alternatives matched"
      missed.each do |rule, index|
        alt = rule[5].children[index]
        line, col = @source.line_col(alt.loc.begin)
        puts "#{@source.path}:#{line}:#{col}: rule `#{rule[2].value}` alternative #{index + 1} never matched"
      end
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
