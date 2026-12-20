# frozen_string_literal: true

module Ori
  # A language server for the language a grammar defines, driven by the grammar's annotations:
  #   @fold                      folding ranges
  #   @highlight("type")         semantic tokens, on token rules or on every token of a rule
  #   @symbol("kind")            document symbols
  #   @scope, @def(l), @ref(l)   definition, references, highlights and rename; @def(l, "scope")
  #                              makes the name visible in all of its scope, not only after it
  #   @doc                       hover text from comments matched by a token rule
  # Missing elements with a help note become quick fixes. Positions are UTF-8 when the client
  # offers it and UTF-16 otherwise; edits reparse incrementally.
  class GrammarServer < LSP
    SYMBOL_KINDS = { "file" => 1, "module" => 2, "namespace" => 3, "class" => 5, "method" => 6, "property" => 7,
                     "field" => 8, "constructor" => 9, "enum" => 10, "interface" => 11, "function" => 12,
                     "variable" => 13, "constant" => 14, "string" => 15, "number" => 16, "struct" => 23 }.freeze

    def initialize(grammar, rule)
      super()
      @grammar = grammar
      @parser = grammar.parser(rule)
      rules = grammar.declaration[1].children.select { _1.type == :rule_decl }.to_h { [_1[2].value, _1] }
      @annotations = rules.transform_values do |r|
        r[0].children.to_h { |a| [a[0].value, a[1]&.children&.map(&:value) || []] }
      end
      @label_kinds = rules.transform_values { label_kinds(_1) }
      @legend = @annotations.values.filter_map { _1["highlight"]&.first }.uniq.sort
    end

    private

    # The rule each label of a rule's alternatives refers to, so @def(name) finds its token
    def label_kinds(rule)
      kinds = {}
      walk = lambda do |n|
        next unless n.is_a?(AST::Node)
        kinds[n[0].value] = n[1][0].value if n.type == :peg_label && n[1].type == :peg_ref
        n.children.each { walk.(_1) }
      end
      walk.(rule[5])
      kinds
    end

    def capabilities
      {
        positionEncoding: @encoding, textDocumentSync: 2, foldingRangeProvider: true,
        semanticTokensProvider: { legend: { tokenTypes: @legend, tokenModifiers: [] }, full: true },
        documentSymbolProvider: true, definitionProvider: true, referencesProvider: true,
        documentHighlightProvider: true, renameProvider: true, selectionRangeProvider: true,
        hoverProvider: true, codeActionProvider: true
      }
    end

    def handle(message)
      id, method, params = message.values_at(:id, :method, :params)
      if @state == :starting && method == "initialize"
        offered = params&.dig(:capabilities, :general, :positionEncodings) || []
        @encoding = offered.include?("utf-8") ? "utf-8" : "utf-16"
        @state = :running
        return write(id: id, result: { capabilities: capabilities })
      end
      return super if @state != :running || %w[shutdown].include?(method)

      case method
      when "textDocument/didOpen"
        doc = params.fetch(:textDocument)
        @documents[doc.fetch(:uri)] = { tree: @parser.parse_tree(doc.fetch(:text)), version: doc[:version] }
        publish(doc.fetch(:uri))
      when "textDocument/didChange"
        uri = params.dig(:textDocument, :uri)
        doc = @documents.fetch(uri)
        params.fetch(:contentChanges).each do |change|
          tree = doc[:tree]
          range = change[:range] ? offset(tree.text, change[:range][:start])...offset(tree.text, change[:range][:end]) : 0...tree.text.bytesize
          doc[:tree] = tree.edit(range, change.fetch(:text))
        end
        doc[:version] = params.dig(:textDocument, :version)
        publish(uri)
      when "textDocument/didClose" then @documents.delete(params.dig(:textDocument, :uri))
      when "textDocument/foldingRange" then write(id: id, result: folding(tree(params)))
      when "textDocument/semanticTokens/full" then write(id: id, result: { data: semantic_tokens(tree(params)) })
      when "textDocument/documentSymbol" then write(id: id, result: symbols(tree(params).root, tree(params).text))
      when "textDocument/definition"
        found = resolve(params)
        write(id: id, result: found && found[:def] && location(params, found[:def]))
      when "textDocument/references", "textDocument/documentHighlight"
        found = resolve(params)
        spans = found ? occurrences(found) : []
        result = method.end_with?("references") ? spans.map { location(params, _1) } : spans.map { { range: range_of(tree(params).text, _1) } }
        write(id: id, result: result)
      when "textDocument/rename"
        found = resolve(params)
        text = tree(params).text
        edits = found ? occurrences(found).map { { range: range_of(text, _1), newText: params.fetch(:newName) } } : []
        write(id: id, result: { changes: { params.dig(:textDocument, :uri) => edits } })
      when "textDocument/selectionRange" then write(id: id, result: params.fetch(:positions).map { selection(tree(params), _1) })
      when "textDocument/hover" then write(id: id, result: hover(params))
      when "textDocument/codeAction" then write(id: id, result: code_actions(params))
      else
        failure(id, -32601, "Method not found") if message.key?(:id)
      end
    end

    def tree(params) = @documents.fetch(params.dig(:textDocument, :uri)).fetch(:tree)

    def publish(uri)
      doc = @documents.fetch(uri)
      text = doc[:tree].text
      diagnostics = doc[:tree].diagnostics.map do |d|
        { range: range_of(text, d.loc), severity: SEVERITY.fetch(d.severity), code: d.code, source: "ori", message: d.message }
      end
      write(method: "textDocument/publishDiagnostics", params: { uri: uri, version: doc[:version], diagnostics: diagnostics }.compact)
    end

    def nodes(node, &block)
      return enum_for(:nodes, node) unless block
      yield node
      node.children.each { nodes(_1, &block) unless _1.token? }
    end

    def tokens(node) = node.token? ? [node] : node.children.flat_map { tokens(_1) }

    def folding(tree)
      nodes(tree.root).filter_map do |n|
        next unless @annotations.dig(n.kind, "fold")
        first, last = line_of(tree.text, n.span.begin), line_of(tree.text, [n.span.end - 1, n.span.begin].max)
        { startLine: first, endLine: last } if last > first
      end
    end

    def semantic_tokens(tree)
      text = tree.text
      data = []
      previous_line = previous_start = 0
      highlight(tree.root, nil).each do |token, type|
        next unless (index = @legend.index(type))
        token.text.split("\n", -1).each_with_index do |piece, i|
          start = token.span.begin + token.text.split("\n", -1).first(i).sum { _1.bytesize + 1 }
          next if piece.empty?
          pos = position_of(text, start)
          delta_line = pos[:line] - previous_line
          delta_start = delta_line.zero? ? pos[:character] - previous_start : pos[:character]
          data.push(delta_line, delta_start, units(piece), index, 0)
          previous_line, previous_start = pos[:line], pos[:character]
        end
      end
      data
    end

    # Tokens with the highlight of their token rule or, failing that, of the nearest enclosing rule
    def highlight(node, inherited)
      own = @annotations.dig(node.kind, "highlight")&.first
      return [[node, own || inherited]] if node.token?
      node.children.flat_map { highlight(_1, own || inherited) }
    end

    def symbols(node, text)
      node.children.reject(&:token?).flat_map do |child|
        kind = @annotations.dig(child.kind, "symbol")&.first
        inner = symbols(child, text)
        next inner unless kind
        name_token = defined_name(child)
        [{ name: name_token&.text || child.text.lines.first.strip, kind: SYMBOL_KINDS.fetch(kind, 13),
           range: range_of(text, child.span), selectionRange: range_of(text, (name_token || child).span), children: inner }]
      end
    end

    # The token a @def(label) or @ref(label) rule names
    def defined_name(node, annotation = "def")
      label = @annotations.dig(node.kind, annotation)&.first
      return unless label
      kind = @label_kinds.dig(node.kind, label)
      tokens(node).find { _1.kind == kind } || tokens(node).find { !%w[whitespace trivia comment].include?(_1.kind) }
    end

    # Name binding: a @def binds its name from its position to the end of the enclosing @scope;
    # a @ref resolves to the nearest binding before it.
    def bindings(tree)
      defs = []
      refs = []
      nodes(tree.root).each do |n|
        if (name = defined_name(n, "def"))
          scope = n.parent
          scope = scope.parent while scope && !@annotations.dig(scope.kind, "scope")
          hoisted = @annotations.dig(n.kind, "def")[1] == "scope"
          defs << { name: name.text, token: name, scope: scope || tree.root, hoisted: hoisted }
        end
        if (name = defined_name(n, "ref"))
          refs << name
        end
      end
      targets = refs.to_h do |ref|
        candidates = defs.select do |d|
          d[:name] == ref.text && (d[:hoisted] || d[:token].span.begin <= ref.span.begin) && d[:scope].span.cover?(ref.span.begin)
        end
        # The innermost scope wins; within it, the nearest definition before the reference.
        [ref, candidates.max_by { [_1[:scope].span.begin, _1[:token].span.begin <= ref.span.begin ? _1[:token].span.begin : -1] }]
      end
      [defs, targets]
    end

    def resolve(params)
      tree = tree(params)
      at = offset(tree.text, params.fetch(:position))
      defs, targets = bindings(tree)
      if (d = defs.find { _1[:token].span.cover?(at) || _1[:token].span.end == at })
        return { def: d[:token].span, defs: defs, targets: targets, binding: d }
      end
      ref = targets.keys.find { _1.span.cover?(at) || _1.span.end == at }
      return unless ref
      binding = targets[ref]
      { def: binding && binding[:token].span, defs: defs, targets: targets, binding: binding, ref: ref }
    end

    def occurrences(found)
      return [found[:ref].span] unless found[:binding]
      [found[:binding][:token].span] + found[:targets].select { |_, b| b.equal?(found[:binding]) }.keys.map(&:span)
    end

    def selection(tree, position)
      at = offset(tree.text, position)
      chain = []
      node = tree.root.token_at(at)
      while node
        chain << node.span
        node = node.parent
      end
      chain.uniq.reverse.inject(nil) { |parent, span| { range: range_of(tree.text, span), parent: parent }.compact }
    end

    def hover(params)
      found = resolve(params)
      return unless found && found[:binding]
      def_node = found[:binding][:token].parent
      def_node = def_node.parent while def_node && !@annotations.dig(def_node.kind, "def")
      return unless def_node
      docs = preceding_docs(def_node)
      return if docs.empty?
      { contents: { kind: "markdown", value: docs.join("\n") } }
    end

    # The @doc comments right before a node: as leading trivia of the node or of its first token
    def preceding_docs(node)
      docs = []
      tokens(node).each do |t|
        break unless t.token? && (@annotations.dig(t.kind, "doc") || %w[whitespace].include?(t.kind))
        docs << t.text.sub(%r{\A(///?|#+|--)\s?}, "").strip if @annotations.dig(t.kind, "doc")
      end
      docs
    end

    def code_actions(params)
      tree = tree(params)
      uri = params.dig(:textDocument, :uri)
      tree.diagnostics.filter_map do |d|
        insert = d.notes.find { _1.start_with?("help: insert `") }&.then { _1[/`(.*)`/, 1] }
        next unless insert
        edit = { range: range_of(tree.text, d.loc.begin...d.loc.begin), newText: insert }
        { title: "Insert `#{insert}`", kind: "quickfix", edit: { changes: { uri => [edit] } } }
      end
    end

    def location(params, span) = { uri: params.dig(:textDocument, :uri), range: range_of(tree(params).text, span) }

    def units(text) = @encoding == "utf-8" ? text.bytesize : text.encode("UTF-16LE").bytesize / 2

    def line_of(text, at) = text.byteslice(0, at).count("\n")

    def position_of(text, at)
      start = at.zero? ? 0 : (text.byterindex("\n", at - 1) || -1) + 1
      { line: line_of(text, at), character: units(text.byteslice(start...at)) }
    end

    def range_of(text, span) = { start: position_of(text, span.begin), end: position_of(text, span.end) }

    def offset(text, position)
      return byte_offset(text, position) unless @encoding == "utf-8"
      start = 0
      position.fetch(:line).times { start = (text.byteindex("\n", start) || raise(ArgumentError, "Invalid line")) + 1 }
      line_end = text.byteindex("\n", start) || text.bytesize
      [start + position.fetch(:character), line_end].min
    end
  end
end
