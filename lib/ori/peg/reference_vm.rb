# frozen_string_literal: true

module Ori
  module PEG
    # The PEG machine in Ruby, instruction for instruction the same as ext/ori/peg_vm.c. Tests run
    # both on the same grammars and inputs and compare values, events and step counts.
    module ReferenceVM
      module_function

      def peg_run(run, program, start, outer)
        steps = [0]
        result = exec(run, program, start, outer, steps)
        run.charge(steps[0], result ? result[1] : start)
        result
      end

      def exec(run, program, start, outer, steps)
        code = program.code
        operands = program.operands
        text = run.text
        diagnostics = run.diagnostics
        raise ArgumentError, "invalid PEG program" unless code.frozen? && operands.frozen? && code.bytesize == operands.size
        events = run.events
        entry = emark = events&.size || 0
        frame = outer
        pos = start
        value = nil
        skip = outer.skip
        nxt = -1
        mark = 0
        pc = 0
        while pc < code.bytesize
          op = code.getbyte(pc).chr
          arg = operands[pc]
          steps[0] += 1
          match = nil
          failed = false
          case op
          when "|"
            nxt = arg
            frame = outer.branch
            mark = diagnostics.size
            emark = events&.size || 0
            pos = start
            value = nil
            pc += 1
            next
          when "s"
            pos = run.skip_trivia(pos) if skip
            pc += 1
            next
          when "S"
            if skip
              at = run.skip(pos)
              if at.nil?
                failed = true
              else
                pos = at
              end
            end
            unless failed
              pc += 1
              next
            end
          when "L"
            run.examine(pos, pos + arg.bytesize + 1)
            if text.byteslice(pos, arg.bytesize) == arg
              events&.push([:token, arg, arg.bytesize])
              value = arg
              pos += arg.bytesize
              pc += 1
              next
            end
            run.expected(pos, arg.inspect)
            failed = true
          when "R" then match = run.scan(arg, pos)
          when "K" then match = run.keyword(arg, pos)
          when "-" then match = run.character(arg, pos)
          when "C" then match = run.reference(arg, pos, frame)
          when "(" then match = peg_run(run, arg, pos, frame)
          when "="
            frame.labels[arg] = value
            pc += 1
            next
          when "&", "!" then match = run.lookahead(arg, pos, frame, op == "&")
          when "?" then match = run.optional(peg_run(run, arg, pos, frame), pos)
          when "*", "+"
            values = []
            loop do
              before = events&.size || 0
              at = skip ? run.skip(pos) : pos
              if at.nil?
                events&.slice!(before..)
                break
              end
              match = peg_run(run, arg, at, frame)
              unless match
                events&.slice!(before..)
                break
              end
              pos = match[1]
              run.error(at, "repetition consumed no input") if pos <= at
              values << match[0]
            end
            if op == "+" && values.empty?
              match = nil
            else
              value = values
              pc += 1
              next
            end
          when "^"
            frame.cut = true
            value = nil
            pc += 1
            next
          when "U"
            value = nil
            pc += 1
            next
          when "V"
            run.cover(arg)
            pc += 1
            next
          when "W" then match = run.repeat(arg, pos, frame)
          when "E" then match = run.recover(arg, pos, frame)
          when "H" then match = run.auto_recover(arg, pos, frame, start)
          when "A"
            value = run.action(arg, frame, start, pos)
            pc += 1
            next
          when "T"
            value = text.byteslice(start...pos)
            pc += 1
            next
          when "." then return [value, pos]
          else raise ArgumentError, "invalid PEG opcode at #{pc}"
          end
          if match
            value, pos = match
            pc += 1
            next
          end
          if nxt.negative?
            events&.slice!(entry..)
            return nil
          end
          throw :abort if frame.cut
          diagnostics.slice!(mark..)
          events&.slice!(emark..)
          return nil if nxt == code.bytesize
          pc = nxt
        end
        raise ArgumentError, "unterminated PEG program"
      end
    end
  end
end
