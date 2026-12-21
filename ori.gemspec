# frozen_string_literal: true

require_relative "lib/ori/version"

Gem::Specification.new do |spec|
  spec.name = "ori"
  spec.version = Ori::VERSION
  spec.authors = ["ydah"]
  spec.summary = "A language for writing parsers"
  spec.required_ruby_version = ">= 3.3.0"

  # Ship parser.c and parser.h so users can install the gem without Lrama.
  # A newer timestamp on parser.y after extraction could trigger make's implicit Bison rule.
  spec.files = Dir["lib/**/*.{rb,html}", "grammar/*.ori", "exe/*", "ext/ori/*.{c,h,def,rb}", "README.md"]
  spec.bindir = "exe"
  spec.executables = ["ori"]
  spec.require_paths = ["lib"]
  spec.extensions = ["ext/ori/extconf.rb"]

  # `ori grammar check` runs Lrama to check grammars read as CFGs.
  spec.add_dependency "lrama", ">= 0.8.0"
end
