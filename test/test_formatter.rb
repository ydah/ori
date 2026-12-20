# frozen_string_literal: true

require_relative "test_helper"
require "ori/formatter"

class TestFormatter < Minitest::Test
  def assert_format(expected, input)
    formatted = Ori::Formatter.format(input)
    assert_equal expected, formatted
    assert_equal formatted, Ori::Formatter.format(formatted)
  end

  def test_spacing_and_indentation
    assert_format(<<~ORI, "  fn  main ( ) {\r\nlet n=- 2*3\t\r\n if n<0 {\nprint( n ,n-1 )\n}\n}")
      fn main() {
        let n = -2 * 3
        if n < 0 {
          print(n, n - 1)
        }
      }
    ORI
  end

  def test_comments_and_interpolation
    assert_format(<<~'ORI', <<~'ORI')
      // example
      fn main() {
        /* a /* nested */ {
      } */ let x = 2 // }
        print("日  本 // ${x + 1} /* ${x} */")
      }
    ORI
       // example
      fn main(){
      /* a /* nested */ {
      } */let x=2// }
       print( "日  本 // ${ x+1 } /* ${x} */" )
      }
    ORI
  end

  def test_nested_blocks_starting_on_the_same_line
    assert_format(<<~ORI, "fn main(){if true {\nprint(1)\n}\n}")
      fn main() { if true {
          print(1)
        }
      }
    ORI
  end

  def test_peg_and_import
    assert_format(<<~'ORI', <<~'ORI')
      import calc/ast.{Num, Add}
      grammar G {
        pub rule n: Int = x:re"[0-9]  +" => x.to_int() + 2
        token many = !eof ('a'..'z' | "あ")+
      }
    ORI
      import calc / ast . { Num,Add }
      grammar G{
      pub rule n:Int=x: re"[0-9]  +"=>x.to_int( )+2
      token many= ! eof ( 'a' .. 'z' | "あ" ) +
      }
    ORI
  end

  def test_continuations_and_peg_postfixes
    assert_format(<<~'ORI', <<~'ORI')
      grammar G {
        skip = " "*
        pub rule r = any+
      }
      fn main() {
        let sum = (1 +
          2)
        if true
          && false {
          print("x")
        }
      }
    ORI
      grammar G{
      skip=" "*
      pub rule r=any+
      }
      fn main(){
      let sum=(1+
      2)
      if true
      &&false{
      print("x")
      }
      }
    ORI
  end

  def test_binary_utf8_and_trailing_comments
    assert_format("let 数 = 3\n\n// UTF-8 ✓\n", "let 数=3\n\n\n// UTF-8 ✓  ".b)
    assert_format("", "  \n")
  end

  def test_refuses_invalid_sources
    ["fn f() {", "/*", "\xff"].each do |text|
      error = assert_raises(Ori::Error) { Ori::Formatter.format(text, path: "invalid.ori") }
      assert_includes error.message, "invalid.ori:"
    end
  end

  def test_examples
    Dir["#{__dir__}/fixtures/{newlines.ori,ok/**/*.ori,types/**/*.ori}"].each do |path|
      text = File.read(path)
      formatted = Ori::Formatter.format(text, path: path)
      assert_equal Ori::Parser.parse(text).ast.to_sexp, Ori::Parser.parse(formatted).ast.to_sexp, path
      assert_equal formatted, Ori::Formatter.format(formatted), path
    end
  end
end
