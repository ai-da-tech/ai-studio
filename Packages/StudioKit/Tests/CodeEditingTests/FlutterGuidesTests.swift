import CodeEditing
import Testing

struct FlutterGuidesTests {
    @Test func nestedCalls() {
        let source = """
        return Column(
          children: [
            Text(') Fake('), // )
            Padding(
              child: build(/* ) */ value),
            ),
          ],
        );
        """
        let spans = FlutterGuides.spans(in: source)
        #expect(spans.map(\.start) == [3, 0])
        #expect(spans.map(\.end) == [5, 7])
        #expect(FlutterGuides.spans(in: "Widget(\nchild: Text('hi')").isEmpty)
    }
}
