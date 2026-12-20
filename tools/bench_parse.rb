# frozen_string_literal: true

# Parse throughput of the reference languages on the C machine and the Ruby reference machine.
#   ruby -Ilib tools/bench_parse.rb [--json PATH]
require "json"
require "ori"

ROOT = File.expand_path("..", __dir__)
SAMPLES = 5
INPUTS = {
  "json" => ["test/fixtures/ok/json.ori", "document", "[" + Array.new(300) { %({"id": #{_1}, "tags": ["a", "b"], "ok": true}) }.join(",\n") + "]"],
  "toml" => ["test/fixtures/lang/toml.ori", "document", Array.new(200) { "[t#{_1}]\nname = 'n#{_1}'\nports = [1, 2, 3]\n" }.join],
  "indent" => ["test/fixtures/lang/indent.ori", "file", Array.new(200) { "a:\n  b\n  c:\n    d\n" }.join],
  "mini" => ["test/fixtures/lang/mini.ori", "block", "{ " + Array.new(200) { "let x = (1 + 2) * 3 - x; { x; } " }.join + "}"]
}.freeze

def load_grammar(path)
  r = Ori.check(File.read(path), path: path)
  abort r.diagnostics.map(&:render).join unless r.success?
  Ori::Interp.new(source: r.source).load(r.ast).instance_variable_get(:@globals).values.find { _1.is_a?(Ori::PEG::Grammar) }
end

def median_ms
  times = Array.new(SAMPLES) do
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
  end
  times.sort[SAMPLES / 2].round(2)
end

results = INPUTS.to_h do |name, (path, rule, text)|
  parser = load_grammar(File.join(ROOT, path)).parser(rule)
  session = parser.session(Ori::Source.new(text))
  abort "#{name}: the benchmark input does not parse" unless session.parse(rule) && session.diagnostics.empty?
  row = { bytes: text.bytesize, steps: session.steps }
  { "c" => parser, "ruby" => parser.configure(reference: true) }.each do |machine, p|
    row[:"#{machine}_ms"] = median_ms { p.parse(text) }
    row[:"#{machine}_tree_ms"] = median_ms { p.parse_tree(text) }
  end
  [name, row]
end

puts format("%-7s %7s %8s %8s %8s %8s %8s", "grammar", "bytes", "steps", "c", "c tree", "ruby", "rb tree")
results.each do |name, r|
  puts format("%-7s %7d %8d %8.1f %8.1f %8.1f %8.1f", name, r[:bytes], r[:steps], r[:c_ms], r[:c_tree_ms], r[:ruby_ms], r[:ruby_tree_ms])
end
if (i = ARGV.index("--json"))
  File.write(ARGV.fetch(i + 1), JSON.pretty_generate({ ruby: RUBY_VERSION, platform: RUBY_PLATFORM, unit: "ms (median of #{SAMPLES})", results: results }) + "\n")
end
