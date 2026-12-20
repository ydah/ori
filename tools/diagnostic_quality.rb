# frozen_string_literal: true

# Measure parse diagnostics on inputs with one mistake each: a valid sample with one character
# deleted, inserted or replaced. For each reference language it reports
#   first:    share of inputs whose first diagnostic is within 2 bytes of the mistake
#   count:    mean number of diagnostics
#   kept:     share of tokens outside the mistake that keep their kind, text and place in the tree
#   repaired: share of inputs for which recovery still produced a value
#   ruby -Ilib tools/diagnostic_quality.rb [--json PATH]
require "json"
require "ori"

ROOT = File.expand_path("..", __dir__)
SAMPLES = {
  "test/fixtures/ok/json.ori" => ["document", %({"name": "ori", "tags": ["peg", "lr"], "size": [1, 2.5, -3e2], "ok": true, "none": null}\n)],
  "test/fixtures/lang/toml.ori" => ["document", "# config\ntitle = \"TOML\"\n\n[owner]\nname = 'Tom'\nports = [8000, 8001]\nmeta = { a = 1, b = false }\n"],
  "test/fixtures/lang/indent.ori" => ["file", "main:\n  load\n  check:\n    run\n  save\nexit\n"],
  "test/fixtures/lang/mini.ori" => ["block", "{ let x = (1 + 2) * 3; { let y = x - 1; y; } x; }"]
}.freeze
PIECES = "{}[]()=,;:.\"' \nax1".chars.freeze

def load_grammar(path)
  r = Ori.check(File.read(path), path: path)
  abort r.diagnostics.map(&:render).join unless r.success?
  Ori::Interp.new(source: r.source).load(r.ast).instance_variable_get(:@globals).values.find { _1.is_a?(Ori::PEG::Grammar) }
end

def tokens(node, out = [])
  node.token? ? out << [node.kind, node.text, node.offset] : node.children.each { tokens(_1, out) }
  out
end

def mutations(text)
  random = Random.new(1)
  (0...text.size).flat_map do |i|
    [[i, 1, ""], [i, 0, PIECES.sample(random: random)], [i, 1, PIECES.sample(random: random)]]
  end.reject { |i, n, s| text[i, n] == s }
end

results = SAMPLES.to_h do |path, (rule, text)|
  parser = load_grammar(File.join(ROOT, path)).parser(rule)
  original = tokens(parser.parse_tree(text).root)
  cases = mutations(text).map do |i, n, s|
    mutated = text[0, i] + s + text[(i + n)..]
    tree = parser.parse_tree(mutated)
    shift = s.bytesize - n
    at = text[0, i].bytesize
    outside = original.reject { |_, t, o| o + t.bytesize > at - 1 && o <= at + n }
    moved = outside.map { |k, t, o| [k, t, o >= at ? o + shift : o] }
    {
      first: tree.diagnostics.first && (tree.diagnostics.first.loc.begin - at).abs <= 2,
      count: tree.diagnostics.size,
      kept: outside.empty? ? 1.0 : (moved & tokens(tree.root)).size.fdiv(outside.size),
      repaired: tree.value.name == "Some",
      rejected: !tree.diagnostics.empty?
    }
  end
  failing = cases.select { _1[:rejected] }
  summary = {
    inputs: cases.size,
    rejected: failing.size,
    first: failing.count { _1[:first] }.fdiv(failing.size).round(3),
    count: failing.sum { _1[:count] }.fdiv(failing.size).round(2),
    kept: failing.sum { _1[:kept] }.fdiv(failing.size).round(3),
    repaired: failing.count { _1[:repaired] }.fdiv(failing.size).round(3)
  }
  [File.basename(path, ".ori"), summary]
end

puts format("%-8s %7s %9s %6s %6s %6s %9s", "language", "inputs", "rejected", "first", "count", "kept", "repaired")
results.each do |name, r|
  puts format("%-8s %7d %9d %6.3f %6.2f %6.3f %9.3f", name, r[:inputs], r[:rejected], r[:first], r[:count], r[:kept], r[:repaired])
end
if (i = ARGV.index("--json"))
  File.write(ARGV.fetch(i + 1), JSON.pretty_generate({ backend: "peg", ruby: RUBY_VERSION, results: results }) + "\n")
end
