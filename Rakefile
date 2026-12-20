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

task default: %i[compile test]
