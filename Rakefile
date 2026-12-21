# frozen_string_literal: true

require "bundler/gem_tasks"
require "minitest/test_task"
require "rake/extensiontask"

EXT_DIR = "ext/ori"
PARSER_C = "#{EXT_DIR}/parser.c"

# ---- Generate the parser with Lrama ----
file PARSER_C => "#{EXT_DIR}/parser.y" do
  mkdir_p "tmp"
  # Run in the grammar directory so the generated parser includes "parser.h" directly.
  Dir.chdir(EXT_DIR) do
    sh({ "LANG" => "C.UTF-8" }, "lrama", "-W", "-e", "--header=parser.h", "-o", "parser.c",
       "--report=states,lookaheads,solved,cex", "--report-file=../../tmp/parser.output", "parser.y")
  end
end

desc "Generate ext/ori/parser.c with Lrama"
task parser: PARSER_C

desc "Write HTML railroad diagrams to tmp/grammar.html"
task :diagram do
  mkdir_p "tmp"
  sh({ "LANG" => "C.UTF-8" }, "lrama", "--diagram=tmp/grammar.html", "-o", File::NULL, "#{EXT_DIR}/parser.y")
  abort "Lrama generated an empty railroad diagram" unless File.size?("tmp/grammar.html")
end

GEMSPEC = Gem::Specification.load("ori.gemspec")
Rake::ExtensionTask.new("ori_ext", GEMSPEC) do |ext|
  ext.ext_dir = EXT_DIR
  ext.lib_dir = "lib/ori"
end

# Generate the parser before rake-compiler builds the extension.
Rake::Task["compile"].prerequisites.unshift("parser")
task build: :compile

Minitest::TestTask.create

RUNTIME_SOURCES = %W[#{EXT_DIR}/runtime.c #{EXT_DIR}/regex.c wasm/ori_json.c].freeze

desc "Build the C runtime to WebAssembly as wasm/build/ori_runtime.mjs (needs Emscripten)"
task :wasm do
  mkdir_p "wasm/build"
  exports = %w[_ori_load _ori_load_error _ori_parse_json _ori_grammar_free _malloc _free].join(",")
  sh "emcc", "-O2", "-std=c11", *RUNTIME_SOURCES, "-o", "wasm/build/ori_runtime.mjs",
     "-sMODULARIZE=1", "-sEXPORT_ES6=1", "-sALLOW_MEMORY_GROWTH=1", "-sSTACK_SIZE=1MB", "-sENVIRONMENT=web,node",
     "-sEXPORTED_FUNCTIONS=#{exports}", "-sEXPORTED_RUNTIME_METHODS=UTF8ToString,stringToNewUTF8,HEAPU8"
end

task default: %i[compile test]
