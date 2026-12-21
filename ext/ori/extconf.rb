# frozen_string_literal: true

require "mkmf"

# Run `rake parser` to generate the parser with Lrama. The gem includes the generated files.
unless File.exist?(File.join(__dir__, "parser.c"))
  abort "ext/ori/parser.c is missing. Run `bundle exec rake parser` first."
end

append_cflags("-std=c11")
append_cflags("-fvisibility=hidden")
append_cflags("-Wall")

$srcs = %w[ast.c lexer.c ori_ext.c parser.c peg_vm.c regex.c regex_rb.c runtime.c runtime_rb.c vm.c]
create_makefile("ori/ori_ext")

# Disable GNU make's implicit rule for generating .c files from .y files.
File.open("Makefile", "a") { |f| f.puts "", "%.c: %.y", "" }
