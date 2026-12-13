import CodeEditLanguages
import CodeEditing
import Foundation
import SwiftTreeSitter
import Testing

/// A small file in each language the editor should colour. Perl is left out: CodeEdit's languages have its
/// grammar but no highlights for it.
let samples: [(file: String, code: String)] = [
    ("main.go", "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tx := 1\n\tfmt.Println(\"hi\", x)\n}\n"),
    ("go.mod", "module example.com/x\n\ngo 1.22\n\nrequire github.com/a/b v1.0.0\n"),
    ("lib.rs", "fn main() {\n    let x: i32 = 1;\n    println!(\"{}\", x);\n}\n"),
    ("app.py", "def total(prices):\n    return sum(prices)  # sum\n\nprint(\"x\", total([1]))\n"),
    ("app.ts", "export function add(a: number, b: number): number {\n  return a + b // add\n}\nconst s = \"x\";\n"),
    ("App.tsx", "export const App = () => <div className=\"a\">{1}</div>;\n"),
    ("index.js", "import x from 'x';\nfunction f(a) { return a + 1; }\nconst s = `t`;\n"),
    ("View.jsx", "export default function View() { return <p>hi</p>; }\n"),
    ("util.c", "#include <stdio.h>\nint main(void) { printf(\"hi\"); return 0; }\n"),
    ("engine.cpp", "#include <vector>\nclass A { public: int f() const { return 1; } };\n"),
    ("Program.cs", "using System;\nclass P { static void Main() { Console.WriteLine(\"hi\"); } }\n"),
    ("main.dart", "void main() {\n  final x = 1;\n  print('hi $x');\n}\n"),
    ("ci.yaml", "name: ci\non: [push]\njobs:\n  build:\n    runs-on: ubuntu-latest # os\n"),
    ("Dockerfile", "FROM golang:1.22 AS build\nRUN go build -o /app .\nCMD [\"/app\"]\n"),
    ("Makefile", "build:\n\tgo build ./... # build\n"),
    ("build.sh", "#!/bin/bash\nif [ -n \"$X\" ]; then echo hi; fi\n"),
    ("tsconfig.json", "{\n  \"compilerOptions\": { \"strict\": true, \"target\": 1 }\n}\n"),
    ("Cargo.toml", "[package]\nname = \"x\"\nversion = \"0.1.0\"\n"),
    ("App.swift", "import SwiftUI\nstruct A: View { var body: some View { Text(\"hi\") } }\n"),
    ("Main.kt", "fun main() { val x = 1; println(\"hi $x\") }\n"),
    ("Main.java", "public class Main { public static void main(String[] a) { System.out.println(\"hi\"); } }\n"),
    ("query.sql", "SELECT id, name FROM users WHERE id = 1;\n"),
    ("README.md", "# Title\n\nSome *text* and `code`.\n"),
    ("index.html", "<!doctype html>\n<html><body class=\"a\">hi</body></html>\n"),
    ("site.css", ".a { color: red; margin: 0 }\n"),
    ("app.rb", "def hi(name)\n  puts \"hi #{name}\"\nend\n"),
    ("index.php", "<?php\nfunction hi($n) { echo \"hi\"; }\n"),
    ("init.lua", "local function hi(n)\n  print('hi', n)\nend\n"),
    ("main.zig", "const std = @import(\"std\");\npub fn main() void {}\n"),
    ("Main.scala", "object Main { def main(args: Array[String]): Unit = println(\"hi\") }\n"),
    ("app.ex", "defmodule A do\n  def hi, do: IO.puts(\"hi\")\nend\n"),
    ("Main.hs", "main :: IO ()\nmain = putStrLn \"hi\"\n"),
    ("main.ml", "let () = print_endline \"hi\"\n"),
    ("ViewController.m", "#import <Foundation/Foundation.h>\n@interface A : NSObject\n@end\n"),
    ("receipt.xml", "<?xml version=\"1.0\"?>\n<!-- sale -->\n<receipt id=\"20\"><digift code=\"1\"/></receipt>\n"),
]

/// The highlight captures a sample gets: what the editor colours.
func captures(_ file: String, _ code: String) throws -> (language: String, names: Set<String>) {
    let language = EditorLanguages.detect(url: URL(filePath: "/repo/" + file), text: code)
    guard let grammar = language.language, let query = TreeSitterModel.shared.query(for: language.id) else {
        return (language.tsName, [])
    }
    let parser = Parser()
    try parser.setLanguage(grammar)
    guard let tree = parser.parse(code), let root = tree.rootNode else { return (language.tsName, []) }
    var names: Set<String> = []
    for match in query.execute(node: root, in: tree) {
        for capture in match.captures { if let name = capture.name { names.insert(name) } }
    }
    return (language.tsName, names)
}

@Test func everySampleIsColoured() throws {
    var report: [String] = []
    var bare: [String] = []
    for sample in samples {
        let (language, names) = try captures(sample.file, sample.code)
        report.append("\(sample.file.padding(toLength: 18, withPad: " ", startingAt: 0)) \(language.padding(toLength: 12, withPad: " ", startingAt: 0)) \(names.sorted().prefix(8).joined(separator: " "))")
        if names.isEmpty { bare.append(sample.file) }
    }
    print(report.joined(separator: "\n"))
    #expect(bare.isEmpty, "not coloured: \(bare)")
}
