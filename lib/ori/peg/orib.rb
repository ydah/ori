# frozen_string_literal: true

require "digest"

module Ori
  module PEG
    # Writes a grammar's PEG programs as an .orib file, which the C runtime (ext/ori/runtime.c)
    # loads. The file starts with "ORIB", the ABI version and a hash of its sections; each section
    # has a type and a length, and a reader skips the types it does not know. Numbers are
    # little-endian.
    module Orib
      ABI = [0, 1].freeze
      STRINGS, PROGRAMS, CALLS, RULES, META = 1, 2, 3, 4, 5
      KINDS = %w[whitespace trivia regex char skipped ERROR MISSING].freeze
      # Labels of failures that are not literals, in the order runtime.c expects them after KINDS
      LABELS = ["end of input", "any character"].freeze
      NONE = 0xFFFFFFFF
      PARAM_PASS, PARAM_EMPTY, PARAM_CALLER = 0, -1, -2

      class Error < Ori::Error; end

      module_function

      def dump(ir) = Writer.new(ir).bytes

      class Writer
        def initialize(ir)
          @ir = ir
          @strings = {}
          @programs = []
          @calls = []
          @rule_index = ir.rules.keys.each_with_index.to_h
        end

        def bytes
          rules = @ir.rules.map do |name, rule|
            raise Error, "the C runtime does not run @backend(gll) rules such as `#{name}`" if rule.gll
            program = program(rule.body, rule.params)
            flags = (rule.token ? 1 : 0) | (rule.memo ? 2 : 0) | (rule.recursive ? 4 : 0)
            [string(name), program, rule.params.size].pack("V3") + [flags].pack("C")
          end
          skip = @ir.skip ? program(@ir.skip, []) : NONE
          word = @ir.word ? string(@ir.word.source) : NONE
          kinds = (KINDS + LABELS).map { string(_1) }
          @strings.keys.each { string(_1.sub(/__\w+\z/, "")) }
          stripped = @strings.keys.map { @strings.fetch(_1.sub(/__\w+\z/, "")) }
          sections = [
            section(STRINGS, [@strings.size].pack("V") + @strings.keys.map { [_1.bytesize].pack("V") + _1.b }.join),
            section(PROGRAMS, [@programs.size].pack("V") + @programs.join),
            section(CALLS, [@calls.size].pack("V") + @calls.join),
            section(RULES, [rules.size].pack("V") + rules.join),
            section(META, [skip, word, *kinds, *stripped].pack("V*"))
          ].join
          "ORIB".b + ABI.pack("V2") + Digest::SHA256.digest(sections)[0, 8] + sections
        end

        private

        def section(type, body) = [type, body.bytesize].pack("V2") + body

        def string(text) = @strings[text.b.force_encoding(Encoding::UTF_8).freeze] ||= @strings.size

        # Programs are numbered before their bodies are written, so nested programs follow.
        def program(prog, params)
          index = @programs.size
          @programs << nil
          code = prog.code.each_char.with_index.map do |op, i|
            a, b, c = operands(op, prog.operands[i], params)
            [op.ord, a || 0, b || 0, c || 0].pack("CV3")
          end
          @programs[index] = [code.size].pack("V") + code.join
          index
        end

        def operands(op, arg, params)
          case op
          when "|" then [arg]
          when "L", "K" then [string(arg), string(arg.inspect)]
          when "R" then [string(arg.source), string(arg.source)]
          when "-" then [arg.begin.ord, arg.end.ord, string(arg.inspect)]
          when "C" then [call(arg, params)]
          when "(", "?", "*", "+" then [program(arg, params)]
          when "&" then [program(arg, params), string("positive lookahead to match")]
          when "!" then [program(arg, params), string("negative lookahead to succeed")]
          when "H" then [program(arg[0], params)]
          when "W" then [program(arg[0], params), arg[1] ? 1 : 0, string("repetition")]
          when "E" then recover(arg, params)
          when "s", "S", "=", "^", "U", "V", "A", "T", "." then []
          else raise Error, "the C runtime has no instruction `#{op}`"
          end
        end

        # E: the body, and the message when a labeled failure reports it
        def recover(arg, params)
          body, _label, args = arg
          message = args.size == 1 ? args.first : args[1]
          text = message.type == :string ? message.value : "error"
          [program(body, params), string(text), args.size == 1 ? 0 : 1]
        end

        def call(arg, params)
          name, args = arg
          kind, index =
            if params.include?(name) then [1, params.index(name)]
            elsif name == "any" then [2, 0]
            elsif name == "eof" then [3, 0]
            elsif Analysis::LAYOUT.include?(name) then raise Error, "the C runtime does not run `#{name}[...]` layouts yet"
            else [0, @rule_index.fetch(name)]
            end
          encoded = args.map do |key, body|
            mode = if key.nil? then PARAM_CALLER
                   elsif params.include?(key) then params.index(key)
                   else PARAM_EMPTY
                   end
            [mode, program(body, params)].pack("l<V")
          end
          @calls << [kind, index, args.size].pack("CV2") + encoded.join
          @calls.size - 1
        end
      end
    end
  end
end
