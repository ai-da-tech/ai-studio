@testable import CodeEditing
import Foundation
import Testing

@Suite struct UserSnippetTests {
    @Test func storageScopeAndConflicts() throws {
        let snippet = UserSnippet(trigger: "log", title: "Debug", extensions: ".JS, ts  TS", body: "console.log($1)$0")
        #expect(UserSnippet.read(try JSONEncoder().encode([snippet])) == [snippet])
        #expect(snippet.matches(fileName: "index.TS"))
        #expect(!snippet.matches(fileName: "app.swift"))
        #expect(!snippet.conflicts(with: snippet))
        #expect(snippet.conflicts(with: UserSnippet(trigger: "log")))
        #expect(snippet.conflicts(with: UserSnippet(trigger: "log", extensions: "js, jsx")))
        #expect(!snippet.conflicts(with: UserSnippet(trigger: "log", extensions: "swift")))
        #expect(UserSnippet(trigger: "тест_1").validTrigger)
        #expect(!UserSnippet(trigger: "1abc").validTrigger)
        #expect(!UserSnippet(trigger: "a b").validTrigger)
    }

    @Test func expansionKeepsLanguageVariablesAndIndentation() {
        let template = UserSnippet(body: "if (${1:ok}) {\n  log($user, ${env}, ${2:🚀});\n}\n$0")
        let result = template.expansion(indent: "\t")
        #expect(result.text == "if (ok) {\n\t  log($user, ${env}, 🚀);\n\t}\n\t")
        let ns = result.text as NSString
        #expect(result.stops == [ns.range(of: "ok"), ns.range(of: "🚀"), NSRange(location: ns.length, length: 0)])
        let code = #"print("\n $0 ${1:literal} \$1")"#
        #expect(UserSnippet(body: UserSnippet.literal(code)).expansion().text == code)
        #expect(UserSnippet.literal("    func test() {\n      run()\n    }") == "func test() {\n  run()\n}")
    }

    @Test func exactMatchesBeatRecentPrefixesAndKeepOverloads() {
        func item(_ name: String, _ detail: String? = nil) -> EditorCompletion {
            EditorCompletion(label: name, detail: detail, documentation: nil, insert: name, kind: 3)
        }
        let custom = UserSnippet(trigger: "log", body: "print($1)").completion()
        var old = item("logOld")
        old.deprecated = true
        var one = item("log", "Int")
        one.resolve = { nil }
        let two = item("log", "String")
        let result = EditorLanguage.ranked([old, item("logger"), one, one, two, custom], typed: "log", recent: ["logger", "logOld"])
        #expect(result.map(\.label) == ["log", "log", "log", "logger", "logOld"])
        #expect(result.first?.origin == .user)
        #expect(result[1].detail == "Int" && result[2].detail == "String")
        #expect(EditorLanguage.ranked([item("dialog"), custom], typed: "l").map(\.label) == ["log"])
    }

    @Test func wordsPreferNearbyNamesAndExcludeTheCurrentToken() {
        let text = "farField nearbyValue farField nearbyValue neTail neverSeen nearbyValue" as NSString
        let word = text.range(of: "neTail")
        let items = LocalCompletions.words(in: text, start: word.location, end: word.location + 2, excluding: ["farField"])
        #expect(items.map(\.label) == ["nearbyValue", "neverSeen"])
        #expect(EditorLanguage.ranked(items, typed: "n").isEmpty)
        #expect(EditorLanguage.ranked(items, typed: "ne").count == 2)
    }
}

extension UserSnippetTests {
    @Test func linkedPlacesAndVariables() {
        let snippet = UserSnippet(body: "${1:🚀}: $1 ${2:ok} $TM_FILENAME ${TM_SELECTED_TEXT} $0")
        let result = snippet.linked(indent: "", file: "a.swift", selection: "$1")
        #expect(result.text == "🚀: 🚀 ok a.swift $1 ")
        #expect(result.groups[0] == [NSRange(location: 0, length: 2), NSRange(location: 4, length: 2)])
        #expect(result.groups[1] == [NSRange(location: 7, length: 2)])
        #expect(result.groups[2][0].location == result.text.utf16.count)
        #expect(UserSnippet(body: #"\$TM_FILENAME"#).linked(indent: "", file: "test").text == "$TM_FILENAME")
    }

    @Test func codeSnippetsRoundTrip() throws {
        let json = #"""
        { // examples
            "trace": {"prefix":["log","dbg"],"body":["log($1)","$0"],"scope":"javascript,typescript",},
        }
        """#
        let items = try UserSnippet.importVSCode(Data(json.utf8))
        #expect(items.map(\.trigger) == ["log", "dbg"])
        #expect(items.allSatisfy { $0.matches(fileName: "main.ts") && !$0.matches(fileName: "file.py") })
        let exported = try UserSnippet.exportVSCode(items)
        let again = try UserSnippet.importVSCode(exported)
        #expect(again.count == 2)
        #expect(again.allSatisfy { $0.body == "log($1)\n$0" && $0.suffixes == ["js", "ts"] })
    }

    @Test func scopedHotkeys() {
        var a = UserSnippet(trigger: "abc"), b = UserSnippet(trigger: "def")
        a.hotkey = 1
        b.hotkey = 1
        #expect(a.conflicts(with: b))
        a.project = "project1"
        b.project = "project2"
        #expect(!a.conflicts(with: b))
    }

    @Test func replacingWordPreservesPunctuation() {
        let text = "🚀 someИмя_2.foo" as NSString
        #expect(EditorLanguage.wordEnd(in: text, from: 6) == text.range(of: ".").location)
        #expect(EditorLanguage.wordEnd(in: text, from: text.length) == text.length)
    }
}

extension UserSnippetTests {
    @Test func transformsAndChoices() {
        let snippet = UserSnippet(body: #"${TM_FILENAME_BASE/(.*)/${1:/pascalcase}/} ${1:word} ${1/(.*)/${1:/upcase}/} ${2|one,two\,three,four|}"#)
        let result = snippet.linked(indent: "", file: "my-file.swift")
        #expect(result.text == "MyFile word WORD one")
        #expect(result.transforms.first?.apply("other") == "OTHER")
        #expect(result.choices[1] == ["one", "two,three", "four"])
        #expect(UserSnippet(body: "${TM_SELECTED_TEXT:default}").expansion().text == "default")
    }
}
