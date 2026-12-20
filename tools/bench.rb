# frozen_string_literal: true

# ruby tools/bench.rb BEFORE AFTER  (build both versions first)
# ruby -IBEFORE/lib tools/bench.rb --warm sum  (run sum, mixed, or json separately)
require "open3"
require "stringio"
require "tmpdir"

SAMPLES = 7
SUM = <<~ORI
  fn main() {
    var total = 0
    for i in 1..=50000 { total += i }
    print(total)
  }
ORI
MIXED = <<~ORI
  fn main() {
    var value = 0
    for i in 1..=20000 {
      value = (value * 31 + i) % 1000000007
      if value > 500000003 { value -= 500000003 }
    }
    print(value)
  }
ORI

grammar = File.read(File.expand_path("../test/fixtures/ok/json.ori", __dir__)).partition(/^fn main/).first
input = "[" + Array.new(100, '{"a":[1,2,null]}').join(",") + "]"
item = 'Object([("a", Array([Number(1.0), Number(2.0), Null]))])'
WORKLOADS = {
  "sum" => [SUM, "1250025000\n"],
  "mixed" => [MIXED, "213821403\n"],
  "json" => [grammar + "fn main() { print(JsonGrammar.document.parse(#{input.dump}).unwrap()) }\n",
             "Array([#{Array.new(100, item).join(', ')}])\n"]
}.freeze

def elapsed_ms
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  yield
  (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
end

if ARGV.first == "--warm"
  require "ori"
  source, expected = WORKLOADS.fetch(ARGV.fetch(1))
  result = Ori.check(source)
  abort result.diagnostics.inspect unless result.success?

  out = StringIO.new
  runtime = Ori::Interp.new(out: out, source: result.source).load(result.ast)
  empty = result.ast.with(children: [])
  2.times do |i|
    out.string = +""
    ms = elapsed_ms { runtime.run(empty) }
    abort "incorrect output for #{ARGV[1]}" unless out.string == expected
    puts ms if i == 1
  end
  exit
end

def sample(dir, name, path, mode, expected)
  args = mode == :warm ? ["-Ilib", File.expand_path(__FILE__), "--warm", name] : ["exe/ori", "run", path]
  output = err = status = nil
  ms = elapsed_ms { output, err, status = Open3.capture3(RbConfig.ruby, *args, chdir: dir) }
  abort "#{dir} #{name} #{mode} (#{status}): #{err}" unless status.success?
  return Float(output) if mode == :warm
  abort "#{dir}: incorrect output for #{name}" unless output == expected
  ms
end

abort "usage: ruby tools/bench.rb BEFORE AFTER" unless ARGV.size == 2
puts "#{RUBY_DESCRIPTION}\nbefore=#{ARGV[0]} after=#{ARGV[1]}"
puts "sum: 50,000 iterations; mixed: 20,000 iterations; json: 100 objects; #{SAMPLES} samples each (ms/run)"
Dir.mktmpdir("bench-", File.expand_path("..", __dir__)) do |tmp|
  WORKLOADS.each do |name, (source, expected)|
    path = File.join(tmp, "#{name}.ori")
    File.write(path, source)
    [:warm, :cli].each do |mode|
      times = [[], []]
      SAMPLES.times do |i|
        [0, 1].rotate(i).each do |side|
          times[side] << sample(ARGV[side], name, path, mode, expected)
        end
      end
      times.each_with_index do |values, side|
        printf "%-4s %-4s %-6s median=%8.3f min=%8.3f max=%8.3f\n",
               name, mode, %w[before after][side], values.sort[SAMPLES / 2], values.min, values.max
      end
    end
  end
end
