# frozen_string_literal: true

module Ori
  class Interp
    private

    def match_arms(arms, env, value)
      arms.each do |pattern, guard, body|
        bindings = match(pattern, value)
        next unless bindings
        local = env.child(bindings)
        next if guard && !execute(guard, local)
        return execute(body, local)
      end
      raise RuntimeError, "no pattern matches #{Interp.show(value)}"
    end

    def bind(pattern, value)
      match(pattern, value) || raise(RuntimeError.new("pattern did not match", pattern.loc))
    end

    def match(p, v)
      case p.type
      when :pat_wild then {}
      when :pat_bind then { p[0].value => v }
      when :pat_lit then {} if p[0].value == v
      when :pat_range then {} if (p[0].value..p[1].value).cover?(v)
      when :pat_or
        p.children.each do |alt|
          bindings = match(alt, v)
          return bindings if bindings
        end
        nil
      when :pat_as then match(p[0], v)&.merge(p[1].value => v)
      when :pat_tuple
        return {} if p.children.empty? && v.nil?
        match_fields(p.children, v) if v.is_a?(Tuple)
      when :pat_list
        return unless v.instance_of?(Array)
        rest = p.children.index { _1.type == :pat_rest }
        return match_fields(p.children, v) unless rest
        size = v.size - p.children.size + 1
        return if size.negative?
        values = v.take(rest) + [v.slice(rest, size)] + v.drop(rest + size)
        match_fields(p.children, values)
      when :pat_rest then p[0] ? { p[0].value => v } : {}
      when :quote_rule, :pat_quote then match_quote(p, v)
      when :pat_ctor
        return unless v.is_a?(Variant)
        path = p[0].children
        if path.size == 1
          return unless v.name == path.last.value
        else
          return unless @owners[v.name] == path[-2].value && v.name.split("::").last == path.last.value.split("::").last
        end
        patterns = p[1] ? p[1].children : []
        return match_fields(patterns, v.fields) unless patterns.any? { %i[pat_field pat_rest].include?(_1.type) }

        fields = Array.new(v.fields.length)
        patterns.each do |pat|
          next if pat.type == :pat_rest
          if pat.type == :pat_field
            i = @fields[v.name].index(pat[0].value)
            return unless i
            pat = pat[1]
          else
            i = fields.index(nil)
            return unless i
          end
          fields[i] = pat
        end
        match_fields(fields, v.fields)
      end
    end

    def match_fields(patterns, values)
      return unless patterns.size == values.size
      patterns.each_with_index.with_object({}) do |(pat, i), acc|
        next unless pat
        bindings = match(pat, values[i])
        return unless bindings
        acc.merge!(bindings)
      end
    end
  end
end
