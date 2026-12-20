# frozen_string_literal: true

module Ori
  class Interp
    # A hole of a quasi-quote inside the tree its text parsed to
    Hole = Data.define(:index)
    Rewriter = Data.define(:type, :arms)

    HOLE_OPEN = "\u{E000}"
    HOLE_CLOSE = "\u{E001}"
    REWRITE_LIMIT = 1_000_000

    private

    # The quoted text parsed once, with a marker for each hole that any rule call accepts
    def quote_template(lit, rule_node)
      @quote_templates[lit] ||= begin
        text = lit.children.each_with_index.map { |part, i| i.odd? ? "#{HOLE_OPEN}#{i / 2}#{HOLE_CLOSE}" : part.value }.join
        quote_parser(lit, rule_node).parse_quote(text)
      end
    end

    def quote_parser(lit, rule_node)
      if rule_node
        grammar = rule_node[0].type == :ctor_path ? rule_node[0][0] : rule_node[0]
        return @globals.fetch(grammar.value).quote_parser(rule_node[1].value)
      end
      type = @quote_types.fetch(lit)
      @globals.each_value do |g|
        next unless g.is_a?(PEG::Grammar)
        rule = g.declaration[1].children.find { |r| r.type == :rule_decl && !r[3] && r[4]&.type == :type_name && r[4][0].value == type }
        return g.quote_parser(rule[2].value) if rule
      end
      raise RuntimeError, "no grammar rule produces #{type}"
    end

    def quote_value(node, values)
      rule_node, lit = node.type == :quote_rule ? [node[0], node[1]] : [nil, node]
      fill(quote_template(lit, rule_node), values)
    end

    def fill(template, values)
      case template
      when Hole then values.fetch(template.index)
      when Variant then template.fields.empty? ? template : node_of(template.name, template.fields.map { fill(_1, values) })
      when Tuple then Tuple.new(template.map { fill(_1, values) })
      when Array then template.map { fill(_1, values) }
      else template
      end
    end

    def node_of(name, fields) = @track_parents ? linked(name, fields) : Variant.new(name, fields)

    def match_quote(p, v)
      rule_node, lit = p.type == :quote_rule ? [p[0], p[1]] : [nil, p]
      holes = lit.children.select.with_index { |_, i| i.odd? }
      match_template(quote_template(lit, rule_node), v, holes, {})
    end

    # A hole used twice must match equal values.
    def match_template(t, v, holes, acc)
      case t
      when Hole
        bindings = match(holes.fetch(t.index), v) or return
        bindings.each { |name, value| return nil if acc.key?(name) && acc[name] != value }
        acc.merge(bindings)
      when Variant
        return unless v.is_a?(Variant) && v.name == t.name && v.fields.size == t.fields.size
        t.fields.zip(v.fields).reduce(acc) { |a, (x, y)| match_template(x, y, holes, a) or return }
      when Array
        return unless v.is_a?(Array) && v.size == t.size && v.class == t.class
        t.zip(v).reduce(acc) { |a, (x, y)| match_template(x, y, holes, a) or return }
      else
        acc if t == v
      end
    end

    def declare_rewrite(d)
      type = (d[1].type == :type_app ? d[1][0] : d[1])[0].value
      each_quote(d[2]) { @quote_types[_1] = type }
      arms = d[2].children.map { |a| [a[0], a[1] && Compiler.new.compile(a[1]), Compiler.new.compile(a[2])] }
      @globals[d[0].value] = Rewriter.new(type, arms)
    end

    def each_quote(node, &block)
      return unless node.is_a?(AST::Node)
      return if node.type == :quote_rule
      return yield node if %i[quote_lit pat_quote].include?(node.type)
      node.children.each { each_quote(_1, &block) }
    end

    # Stratego-style strategies over the nodes of the rewrite's type (design 10.4)
    def rewrite(rw, value, strategy)
      steps = 0
      step = lambda do |node|
        return unless type_name(node) == rw.type
        rw.arms.each do |pattern, guard, body|
          bindings = match(pattern, node) or next
          env = @root.child(bindings)
          next if guard && !execute(guard, env)
          steps += 1
          raise RuntimeError, "the rewrite applied its rules more than #{@rewrite_limit} times" if steps > @rewrite_limit
          return execute(body, env)
        end
        nil
      end
      done = false
      case strategy.name.split("::").last
      when "BottomUp"
        walk = ->(n) { m = map_children(n, rw.type, &walk); step.(m) || m }
      when "TopDown"
        walk = ->(n) { map_children(step.(n) || n, rw.type, &walk) }
      when "Innermost"
        walk = lambda do |n|
          loop do
            m = map_children(n, rw.type, &walk)
            n = step.(m) or return m
          end
        end
      else
        walk = lambda do |n|
          return n if done
          if (r = step.(n))
            done = true
            return r
          end
          map_children(n, rw.type, &walk)
        end
      end
      walk.(value)
    rescue SystemStackError
      raise RuntimeError, "the rewrite nested too deeply; its rules may build ever larger trees"
    end

    # The node with each nearest descendant of the type replaced by the block's result
    def map_children(node, type, &f)
      descend = lambda do |x|
        case x
        when Variant
          next f.(x) if type_name(x) == type
          x.fields.empty? ? x : node_of(x.name, x.fields.map(&descend))
        when Tuple then Tuple.new(x.map(&descend))
        when Array then x.map(&descend)
        else x
        end
      end
      return node unless node.is_a?(Variant) && !node.fields.empty?
      node_of(node.name, node.fields.map(&descend))
    end
  end
end
