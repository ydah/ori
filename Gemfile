# frozen_string_literal: true

source "https://rubygems.org"

gemspec

gem "rake", "~> 13.0"
gem "rake-compiler", "~> 1.2"
gem "minitest", "~> 6.1"
# Ori uses Lrama features that are not released yet, so it pins a commit; CI also tries master (LRAMA_REF=master).
gem "lrama", git: "https://github.com/ruby/lrama.git", ref: ENV.fetch("LRAMA_REF", "e537f7ba949cb892ff01ae7cc0bbb60712577757")
gem "railroad_diagrams", require: false  # Required by lrama --diagram
gem "racc", require: false
