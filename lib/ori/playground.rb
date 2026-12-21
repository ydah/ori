# frozen_string_literal: true

require "json"
require "socket"

module Ori
  # A page for trying grammars in the browser: write Ori code with a grammar, the rule to start
  # from and an input, and see the syntax tree, the diagnostics and the trace of the parse.
  # `ori playground` serves it on localhost.
  module Playground
    module_function

    # {"source", "rule", "input"} => {"tree", "diagnostics", "trace"}
    def run(params)
      source, rule, input = params.values_at("source", "rule", "input").map(&:to_s)
      result = Ori.check(source, path: "playground.ori")
      return { "diagnostics" => result.diagnostics.map { diagnostic(_1) } } unless result.success?
      grammar = grammar_with(result, rule)
      return { "diagnostics" => [{ "message" => "no grammar has a public rule named `#{rule}`" }] } unless grammar
      parser = grammar.parser(rule)
      tree = parser.parse_tree(input)
      { "tree" => node(tree.root), "diagnostics" => tree.diagnostics.map { diagnostic(_1) },
        "trace" => parser.trace_events(input) }
    rescue Interp::RuntimeError, Ori::Error => e
      { "diagnostics" => [{ "message" => e.message }] }
    end

    def grammar_with(result, rule)
      interp = Interp.new(source: result.source).load(result.ast)
      result.ast.children.each do |node|
        decl = node.decl
        next unless decl.type == :grammar_decl && decl[1].children.any? { _1.type == :rule_decl && _1[1] && _1[2].value == rule }
        return PEG::Grammar.new(decl, result.source, interp, attributes: node.attributes)
      end
      nil
    end

    def node(n)
      out = { "kind" => n.kind, "start" => n.span.begin, "end" => n.span.end }
      n.token? ? out.merge("text" => n.text) : out.merge("children" => n.children.map { node(_1) })
    end

    def diagnostic(d)
      loc = d.loc
      range = loc.respond_to?(:begin) ? loc : loc.range
      { "code" => d.code, "start" => range.begin, "end" => range.end, "message" => d.message }
    end

    def serve(port)
      server = TCPServer.new("127.0.0.1", port)
      warn "ori playground: http://127.0.0.1:#{server.addr[1]}/"
      loop do
        client = server.accept
        handle(client)
      rescue StandardError => e
        warn "ori playground: #{e.message}"
      ensure
        client&.close
      end
    end

    def handle(client)
      method, path = client.gets.to_s.split
      headers = {}
      while (line = client.gets) && line != "\r\n"
        key, value = line.split(":", 2)
        headers[key.downcase] = value.strip
      end
      if method == "POST" && path == "/parse"
        body = client.read(headers.fetch("content-length", "0").to_i)
        respond(client, "application/json", JSON.generate(run(JSON.parse(body))))
      elsif method == "GET" && path == "/"
        respond(client, "text/html; charset=utf-8", File.read(File.join(__dir__, "playground.html")))
      else
        client.write "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      end
    end

    def respond(client, type, body)
      client.write "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n"
      client.write body
    end
  end
end
