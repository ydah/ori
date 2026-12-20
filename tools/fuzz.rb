# frozen_string_literal: true

# Fuzz the parser by mutating existing .ori files.
# Only crashes and sanitizer reports count as failures. Syntax errors are expected.
#   make asan && N=1000 SEED=1 ruby tools/fuzz.rb
require "open3"
require "fileutils"

binary = ENV.fetch("BIN", "build/ori_parse_asan")
iterations = Integer(ENV.fetch("N", "1000"))
srand(Integer(ENV.fetch("SEED", "1")))

seeds = Dir["test/fixtures/**/*.ori"].map { File.binread(_1) }
pieces = "(){}[]\"'\\$@|&!?.,:;=<>+-*/%^_ \n\tabcXYZ019".chars +
         ["${", "=>", "->", "..", "grammar G {", "rule r =", "re\"", "/*", "*/", "//"]
FileUtils.mkdir_p("tmp/fuzz")
input = "tmp/fuzz/input.ori"
failures = 0

iterations.times do
  s = seeds.sample.dup
  rand(1..8).times do
    pos = rand(0..s.size)
    case rand(3)
    when 0 then s.insert(pos, pieces.sample)                                  # Insert
    when 1 then s[pos, rand(1..5)] = "" if pos < s.size                     # Delete
    when 2 then s.insert(pos, s[rand(0...s.size), rand(1..20)].to_s)          # Duplicate
    end
  end
  File.binwrite(input, s)
  _out, err, status = Open3.capture3(binary, "-q", input)
  next unless status.signaled? || status.exitstatus > 1 ||
              err.include?("Sanitizer") || err.include?("runtime error")

  failures += 1
  File.binwrite("tmp/fuzz/failure_#{failures}.ori", s)
  warn err.lines.grep(/ERROR|runtime error|SUMMARY/).first(3).join
end

puts "iterations=#{iterations} failures=#{failures}"
exit(failures.zero? ? 0 : 1)
