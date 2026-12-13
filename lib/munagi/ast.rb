module MunagiExt
  ffi_func :munagi_parse_schemafile, [:str], :str
end

module Munagi
  class Error < StandardError; end

  # One node of the Schemafile AST.
  #
  # kind is one of call, block, str, sym, int, float, kw, array, hash,
  # lambda, lvar or error. For a call, text is the method name, recv the
  # receiver, children the arguments and body the block, and start and
  # length its bytes in the source. For a hash, children holds keys and
  # values alternately.
  class Node
    attr_reader :kind, :text, :line, :children
    attr_accessor :recv, :body, :start, :length

    def initialize(kind, text, line, children)
      @kind = kind
      @text = text
      @line = line
      @children = children
      @recv = nil
      @body = nil
      @start = 0
      @length = 0
    end

    def literal?
      @kind == "str" || @kind == "sym"
    end

    def describe
      case @kind
      when "call" then "`#{@text}`"
      when "error" then @text.sub(/\APM_/, "").sub(/_NODE\z/, "").downcase.tr("_", " ")
      else @kind
      end
    end
  end

  class ASTReader
    def initialize(text)
      @lines = text.split("\n", -1)
      @pos = 0
      @line = 0
    end

    def read
      l = @lines[@pos] || ""
      @pos += 1
      tag = l[0] || ""
      rest = l.length > 2 ? l[2..] : ""

      case tag
      when "C"
        f = rest.split
        @line = f[1].to_i
        node = Node.new("call", f[0], @line, [])
        node.start = f[5].to_i
        node.length = f[6].to_i
        node.recv = read if f[2] == "1"
        f[3].to_i.times { node.children << read }
        node.body = read if f[4] == "1"
        node
      when "B"
        node = Node.new("block", "", @line, [])
        rest.to_i.times { node.children << read }
        node
      when "S" then Node.new("str", unescape(rest), @line, [])
      when "Y" then Node.new("sym", unescape(rest), @line, [])
      when "I" then Node.new("int", rest, @line, [])
      when "F" then Node.new("float", rest, @line, [])
      when "K" then Node.new("kw", rest, @line, [])
      when "A"
        node = Node.new("array", "", @line, [])
        rest.to_i.times { node.children << read }
        node
      when "H"
        node = Node.new("hash", "", @line, [])
        (rest.to_i * 2).times { node.children << read }
        node
      when "L"
        Node.new("lambda", "", @line, [read])
      when "V" then Node.new("lvar", rest, @line, [])
      when "X"
        f = rest.split(" ", 2)
        raise Error, "line #{f[0]}: syntax error: #{f[1]}"
      else
        f = rest.split
        Node.new("error", f[0] || "unknown", (f[1] || "0").to_i, [])
      end
    end

    def unescape(s)
      return s unless s.include?("\\")

      out = +""
      i = 0
      while i < s.length
        c = s[i]
        if c == "\\" && i + 1 < s.length
          out << (s[i + 1] == "n" ? "\n" : s[i + 1])
          i += 2
        else
          out << c
          i += 1
        end
      end
      out
    end
  end

  module AST
    def self.parse(src)
      ASTReader.new(MunagiExt.munagi_parse_schemafile(src)).read
    end
  end
end
