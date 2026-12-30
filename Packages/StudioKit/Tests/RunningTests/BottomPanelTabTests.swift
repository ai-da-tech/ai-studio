import Running
import Testing

struct BottomPanelTabTests {
    @Test func opening() {
        for previous: BottomPanelTab? in [nil, .terminal, .run, .debug] {
            #expect(BottomPanelTab.opening(previous: previous, running: false, debugging: false) == .terminal)
            #expect(BottomPanelTab.opening(previous: previous, running: true, debugging: false) == .run)
            #expect(BottomPanelTab.opening(previous: previous, running: false, debugging: true) == .debug)
            #expect(BottomPanelTab.opening(previous: previous, running: true, debugging: true) == (previous == .run ? .run : .debug))
        }
    }

    @Test func independentSessions() {
        #expect(BottomPanelTab.active(selected: "api", live: ["api", "worker"]) == "api")
        #expect(BottomPanelTab.active(selected: "api", live: ["worker"]) == "worker")
        #expect(BottomPanelTab.active(selected: nil, live: ["api", "worker"]) == "worker")
        #expect(BottomPanelTab.active(selected: "worker", live: []) == nil)
    }
}
