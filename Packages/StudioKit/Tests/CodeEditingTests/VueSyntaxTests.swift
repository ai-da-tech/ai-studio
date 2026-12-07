@testable import CodeEditing
import Foundation
import Testing

@Suite struct VueSyntaxTests {
    @Test func aComponentIsColouredByPart() {
        let text = "<template>\n  <div v-if=\"shown\" class=\"box\">{{ count + 1 }}</div>\n</template>\n\n<script setup lang=\"ts\">\nconst count: number = 1\n</script>\n\n<style>\n.box { color: red; }\n</style>\n"
        let source = text as NSString
        let found = VueSyntax.highlights(in: text).map { (source.substring(with: $0.range), $0.capture) }
        func has(_ text: String, _ capture: String) -> Bool { found.contains { $0.0 == text && $0.1 == capture } }
        #expect(has("div", "tag"), "\(found)")
        #expect(has("class", "property"), "\(found)")
        #expect(has("v-if", "keyword"), "\(found)")
        // The script as TypeScript, the interpolation's numbers too.
        #expect(has("const", "keyword"), "\(found)")
        #expect(found.contains { $0.0 == "number" && $0.1.hasPrefix("type") }, "\(found)")
        #expect(found.contains { $0.0 == "1" && $0.1 == "number" }, "\(found)")
        // Lines of a diff of it are coloured the same way.
        let lines = SyntaxHighlighter.lines(of: text, url: URL(filePath: "/p/App.vue"))
        #expect(!lines[5].isEmpty)
    }
}
