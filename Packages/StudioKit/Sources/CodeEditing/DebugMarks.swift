import AppKit
import CodeEditSourceEditor
import CodeEditTextView

/// Breakpoints and the line where the program stopped, in the editor: dots in the line-number gutter (a click
/// sets or clears one), an arrow and a highlighted line for the stop. Drawn by a layer of our own over
/// CodeEdit's gutter, since the editor has no breakpoint API.
@MainActor
public final class DebugMarks {
    /// One-based lines with a breakpoint.
    public var breakpoints: Set<Int> = [] {
        didSet { if breakpoints != oldValue { overlay?.needsDisplay = true } }
    }

    /// How a breakpoint differs from a plain one, drawn so.
    public enum Kind: Sendable {
        /// Stops only when its condition or hit count holds: a dot with a bar.
        case conditional
        /// Logs instead of stopping: a diamond.
        case log
        /// Kept but off: a ring.
        case disabled
    }

    public var kinds: [Int: Kind] = [:] {
        didSet { if kinds != oldValue { overlay?.needsDisplay = true } }
    }

    /// Lines with a problem: the worst one's severity and every message, marked at the gutter's right edge and
    /// told when the pointer rests there.
    public var problems: [Int: (EditorProblem.Severity, String)] = [:] {
        didSet { overlay?.needsDisplay = true }
    }
    static let errorColor = NSColor(srgbRed: 0.93, green: 0.33, blue: 0.33, alpha: 1)
    static let warningColor = NSColor(srgbRed: 0.90, green: 0.66, blue: 0.20, alpha: 1)

    /// The menu for a breakpoint's dot, on a right click or Control-click.
    public var breakpointMenu: (Int) -> NSMenu? = { _ in nil }
    /// The one-based line where the program stopped in this file.
    public var executionLine: Int? {
        didSet { if executionLine != oldValue { showExecution(scroll: true) } }
    }
    /// Called with a one-based line when the gutter is clicked.
    public var toggle: (Int) -> Void = { _ in }
    public var moved: (Int, Int) -> Void = { _, _ in }
    public var showFlutterColors = false
    public var navigationItems: ((Int, Int) -> [NSMenuItem])?
    public var contextItems: ((Int) -> [NSMenuItem])?
    public var runEditorAction: ((EditorAction) -> Void)?
    public var selection: NSRange? { controller?.cursorPositions.first?.range }
    public func replace(_ range: NSRange, with replacement: String, expected: String) -> Bool {
        guard let controller, let view = controller.textView, view.isEditable,
              controller.text.utf8.elementsEqual(expected.utf8), range.upperBound <= view.textStorage.length else { return false }
        view.undoManager?.beginUndoGrouping()
        view.replaceCharacters(in: range, with: replacement)
        view.undoManager?.endUndoGrouping()
        controller.setCursorPositions([CursorPosition(range: NSRange(location: range.location, length: replacement.utf16.count))], scrollToVisible: true)
        return true
    }
    /// One-based lines that can be run by themselves, marked with a green triangle; a click there asks
    /// `entryMenu` for the menu to show.
    public var entryLines: Set<Int> = [] {
        didSet { if entryLines != oldValue { overlay?.needsDisplay = true } }
    }
    public var entryMenu: (Int) -> NSMenu? = { _ in nil }

    weak var controller: TextViewController?
    fileprivate var overlay: BreakpointOverlay?
    fileprivate var guides: EditorGuides?
    public struct Lens {
        public let title: String
        public let open: @MainActor () -> Void
        public init(_ title: String, open: @escaping @MainActor () -> Void) {
            self.title = title
            self.open = open
        }
    }
    public var lenses: [Int: [Lens]] = [:] { didSet { guides?.refresh() } }
    public var visibleLines: ClosedRange<Int>? { guides?.visibleLines }
    public var selectionChanged: ((NSRange?) -> Void)?
    public var highlights: [Int: [NSRange]]? { didSet { guides?.needsDisplay = true } }
    public var widgetSpans: [FlutterGuides.Span] = [] { didSet { guides?.needsDisplay = true } }
    public var scrolled: ((ClosedRange<Int>) -> Void)?
    public var hints: [Int: String] = [:] { didSet { guides?.refresh() } }
    public var authors: [Int: String] = [:] { didSet { guides?.refresh() } }
    public var changes: [Int: Bool] = [:] { didSet { overlay?.needsDisplay = true } }
    public var bookmarks: Set<Int> = [] { didSet { overlay?.needsDisplay = true } }
    public var revertLine: ((Int) -> Void)?
    static let emphasisID = "ai-studio.execution"

    public init() {}

    /// A one-based line to put the cursor on and bring into view, as for a definition; kept until the editor is there.
    private var pendingReveal: (line: Int, character: Int)?

    /// The cursor's 0-based line and UTF-16 column in the file's editor, any file, with a language server or not.
    public var cursor: (line: Int, character: Int)? {
        guard let controller, let offset = controller.cursorPositions.first?.range.location else { return nil }
        return EditorLanguage.lineAndCharacter(of: offset, in: controller.text as NSString)
    }

    /// `character` is the 0-based UTF-16 column on the line, where a symbol starts.
    public func reveal(line: Int, character: Int = 0) {
        guard let controller, let position = controller.textView.layoutManager.textLineForIndex(line - 1) else {
            pendingReveal = (line, character)
            return
        }
        pendingReveal = nil
        let range = NSRange(location: position.range.location + min(max(character, 0), max(position.range.length - 1, 0)), length: 0)
        let lineStart = NSRange(location: position.range.location, length: 0)
        // Scrolled there first, the cursor after. CodeEdit's bracket emphasis looks for a bracket's pair up to 4096
        // characters past the visible text; a cursor set right after `[` far below what is shown made its search
        // range negative, and NSString threw — inside a Swift task, as Go to Definition's, that broke the main
        // actor and the app crashed on its next check. Until the line is in view the cursor waits at its start,
        // where no bracket comes before it.
        controller.textView.scrollToRange(range, center: true)
        controller.setCursorPositions([CursorPosition(range: isVisible(range, in: controller) ? range : lineStart)], scrollToVisible: true)
        // A file opened at a line scrolls before it is first shown: its gutter kept showing the first lines beside
        // the line's text, and once the scroll view caught up the line sat at the top. Once more after that pass.
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated {
            guard let self, let controller = self.controller, let scrollView = controller.scrollView else { return }
            scrollView.reflectScrolledClipView(scrollView.contentView)
            controller.textView.scrollToRange(range, center: true)
            if controller.cursorPositions.first?.range == lineStart, range != lineStart, self.isVisible(range, in: controller) {
                controller.setCursorPositions([CursorPosition(range: range)], scrollToVisible: false)
            }
            self.gutter?.needsDisplay = true
            self.overlay?.needsDisplay = true
        } }
    }

    /// Whether a place is in the text shown, where bracket emphasis can look around it safely.
    private func isVisible(_ range: NSRange, in controller: TextViewController) -> Bool {
        guard let visible = controller.textView.visibleTextRange else { return false }
        return range.location >= visible.location && range.location <= NSMaxRange(visible)
    }

    fileprivate func install(in controller: TextViewController) {
        // The marks outlive an editor: a file's tab reopened, or shown again, gets a new one. The overlay of the
        // old editor goes, or the new one would never get its own — no breakpoints, no Run marks.
        if self.controller !== controller || (overlay != nil && overlay?.window == nil) { remove() }
        self.controller = controller
        guard overlay == nil, let gutter = Self.gutter(in: controller.view), let scrollView = controller.scrollView else { return }
        // A sibling of the gutter over it, moving with it: views added inside CodeEdit's gutter stop it drawing.
        let overlay = BreakpointOverlay(frame: .zero)
        overlay.marks = self
        scrollView.addFloatingSubview(overlay, for: .horizontal)
        self.overlay = overlay
        let guides = EditorGuides()
        guides.marks = self
        guides.attach(controller)
        self.guides = guides
        self.gutter = gutter
        gutter.postsFrameChangedNotifications = true
        frameObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: gutter, queue: .main) { [weak self] _ in
            // After the layout pass that moved the gutter: setting a frame inside it asks for another pass, and
            // AppKit stops the window when the passes outnumber its views.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.followGutter() } }
        }
        followGutter()
        showExecution(scroll: true)
        if let pending = pendingReveal {
            Task { @MainActor [weak self] in self?.reveal(line: pending.line, character: pending.character) }
        }
    }

    private weak var gutter: GutterView?
    private var frameObserver: (any NSObjectProtocol)?

    /// Over the line numbers, leaving the folding ribbon on the right its clicks.
    private func followGutter() {
        guard let gutter, let overlay else { return }
        var frame = gutter.frame
        frame.size.width = max(frame.width - 22, 10)
        if overlay.frame != frame { overlay.frame = frame }
        overlay.needsDisplay = true
    }

    fileprivate func textChanged() {
        if overlay == nil || overlay?.window == nil, let controller { install(in: controller) }
        followGutter()
        showExecution(scroll: false)
    }

    /// Takes the overlay away when `controller`, the editor going away, is the one it belongs to: an editor that
    /// replaced it may already have its own.
    fileprivate func remove(leaving controller: TextViewController) {
        guard self.controller == nil || self.controller === controller else { return }
        remove()
    }

    fileprivate func remove() {
        if let guides { NotificationCenter.default.removeObserver(guides); guides.removeFromSuperview() }
        guides = nil
        overlay?.removeFromSuperview()
        overlay = nil
        if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
        frameObserver = nil
    }

    private func showExecution(scroll: Bool) {
        overlay?.needsDisplay = true
        guard let textView = controller?.textView, let emphasis = textView.emphasisManager else { return }
        guard let line = executionLine, let position = textView.layoutManager.textLineForIndex(line - 1) else {
            emphasis.removeEmphases(for: Self.emphasisID)
            return
        }
        // The line without its line break.
        var range = position.range
        let text = textView.string as NSString
        while range.length > 0, let scalar = UnicodeScalar(text.character(at: range.location + range.length - 1)),
              CharacterSet.newlines.contains(scalar) {
            range.length -= 1
        }
        emphasis.replaceEmphases([Emphasis(range: range, style: .outline(color: Self.executionColor.withAlphaComponent(0.6), fill: true))], for: Self.emphasisID)
        if scroll { textView.scrollToRange(range, center: true) }
    }

    /// CodeEdit's gutter view, found among the editor's views.
    private static func gutter(in view: NSView) -> GutterView? {
        if let gutter = view as? GutterView { return gutter }
        for subview in view.subviews {
            if let gutter = gutter(in: subview) { return gutter }
        }
        return nil
    }

    static let runColor = NSColor(srgbRed: 0.37, green: 0.72, blue: 0.40, alpha: 1)
    static let breakpointColor = NSColor(srgbRed: 0.90, green: 0.34, blue: 0.40, alpha: 1)
    static let executionColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.95, green: 0.77, blue: 0.36, alpha: 0.35)
            : NSColor(srgbRed: 0.98, green: 0.84, blue: 0.40, alpha: 0.45)
    }
}

/// Connects `DebugMarks` to the editor's controller.
@MainActor
final class DebugMarksCoordinator: @preconcurrency TextViewCoordinator {
    let marks: DebugMarks
    /// The editor this coordinator serves, so it takes away only its own overlay.
    private weak var controller: TextViewController?

    init(marks: DebugMarks) {
        self.marks = marks
    }

    /// Called while the editor builds its views; the gutter is added when they are there.
    func prepareCoordinator(controller: TextViewController) {
        self.controller = controller
        marks.controller = controller
        let marks = marks
        Task { @MainActor [weak controller] in
            if let controller { marks.install(in: controller) }
        }
    }

    func controllerDidAppear(controller: TextViewController) {
        marks.install(in: controller)
    }

    func textViewDidChangeText(controller: TextViewController) {
        marks.textChanged()
        marks.guides?.refresh()
    }

    func textViewDidChangeSelection(controller: TextViewController, newPositions: [CursorPosition]) {
        marks.selectionChanged?(newPositions.first?.range)
        marks.guides?.needsDisplay = true
    }

    func destroy() {
        if let controller { marks.remove(leaving: controller) } else { marks.remove() }
    }
}

/// The dots, the arrow and the clicks, in the gutter's own coordinates (top-down, like the text's).
final class BreakpointOverlay: NSView {
    weak var marks: DebugMarks?
    private var hoverLine: Int?

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let line = line(at: event)
        if line != hoverLine {
            hoverLine = line
            needsDisplay = true
            // A problem's messages, where its mark is.
            toolTip = line.flatMap { marks?.problems[$0]?.1 }
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoverLine = nil
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let marks, let line = line(at: event), let menu = marks.breakpointMenu(line) else { return super.rightMouseDown(with: event) }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func mouseDown(with event: NSEvent) {
        guard let marks, let line = line(at: event) else { return }
        if convert(event.locationInWindow, from: nil).x > bounds.width - 8, marks.changes[line - 1] != nil {
            marks.revertLine?(line - 1)
            return
        }
        if event.modifierFlags.contains(.control), let menu = marks.breakpointMenu(line) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        // The green triangle at the left opens its menu; the rest of the gutter sets breakpoints.
        if marks.entryLines.contains(line), convert(event.locationInWindow, from: nil).x < 19, let menu = marks.entryMenu(line) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        marks.toggle(line)
    }

    private func line(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        guard let textView = marks?.controller?.textView, let position = textView.layoutManager.textLineForPosition(point.y) else { return nil }
        return position.index + 1
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let marks, let textView = marks.controller?.textView else { return }
        let layout = textView.layoutManager
        func rect(for line: Int) -> NSRect? {
            guard let position = layout?.textLineForIndex(line - 1) else { return nil }
            let size: CGFloat = 11
            return NSRect(x: 4, y: position.yPos + (position.height - size) / 2, width: size, height: size)
        }
        if let first = layout?.textLineForPosition(dirtyRect.minY)?.index {
            for index in first..<(first + 400) {
                guard let dot = rect(for: index + 1), dot.minY < dirtyRect.maxY else { break }
                if let added = marks.changes[index] {
                    (added ? NSColor.systemGreen : NSColor.systemBlue).setFill()
                    NSRect(x: bounds.width - 4, y: dot.minY - 2, width: 3, height: dot.height + 4).fill()
                }
                if marks.bookmarks.contains(index) {
                    NSColor.systemOrange.setFill()
                    NSRect(x: 0, y: dot.minY, width: 3, height: dot.height).fill()
                }
            }
        }
        for line in marks.entryLines where !marks.breakpoints.contains(line) {
            guard let dot = rect(for: line), dot.intersects(dirtyRect) else { continue }
            let triangle = NSBezierPath()
            triangle.move(to: NSPoint(x: dot.minX + 1, y: dot.minY))
            triangle.line(to: NSPoint(x: dot.maxX + 1, y: dot.midY))
            triangle.line(to: NSPoint(x: dot.minX + 1, y: dot.maxY))
            triangle.close()
            DebugMarks.runColor.setFill()
            triangle.fill()
        }
        if let hoverLine, !marks.breakpoints.contains(hoverLine), !marks.entryLines.contains(hoverLine), let dot = rect(for: hoverLine), dot.intersects(dirtyRect) {
            DebugMarks.breakpointColor.withAlphaComponent(0.3).setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
        for line in marks.breakpoints {
            guard let dot = rect(for: line), dot.intersects(dirtyRect) else { continue }
            switch marks.kinds[line] {
            case .disabled?:
                DebugMarks.breakpointColor.setStroke()
                let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 1, dy: 1))
                ring.lineWidth = 1.5
                ring.stroke()
            case .log?:
                DebugMarks.breakpointColor.setFill()
                let diamond = NSBezierPath()
                diamond.move(to: NSPoint(x: dot.midX, y: dot.minY))
                diamond.line(to: NSPoint(x: dot.maxX, y: dot.midY))
                diamond.line(to: NSPoint(x: dot.midX, y: dot.maxY))
                diamond.line(to: NSPoint(x: dot.minX, y: dot.midY))
                diamond.close()
                diamond.fill()
            case .conditional?:
                DebugMarks.breakpointColor.setFill()
                NSBezierPath(ovalIn: dot).fill()
                NSColor.white.setFill()
                NSBezierPath(rect: NSRect(x: dot.minX + 3, y: dot.midY - 0.75, width: dot.width - 6, height: 1.5)).fill()
            case nil:
                DebugMarks.breakpointColor.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
        }
        // Problems: a short bar at the gutter's right edge, red for errors, amber for warnings.
        for (line, problem) in marks.problems {
            guard let dot = rect(for: line) else { continue }
            let bar = NSRect(x: 0, y: dot.minY - 1, width: 2.5, height: dot.height + 2)
            guard bar.intersects(dirtyRect) else { continue }
            (problem.0 == .error ? DebugMarks.errorColor : DebugMarks.warningColor).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
        }
        if let line = marks.executionLine, let dot = rect(for: line) {
            // An arrow pointing at the line, over the dot if there is one.
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: dot.minX - 2, y: dot.minY + 1))
            arrow.line(to: NSPoint(x: dot.minX + 6, y: dot.minY + 1))
            arrow.line(to: NSPoint(x: dot.maxX + 3, y: dot.midY))
            arrow.line(to: NSPoint(x: dot.minX + 6, y: dot.maxY - 1))
            arrow.line(to: NSPoint(x: dot.minX - 2, y: dot.maxY - 1))
            arrow.close()
            NSColor(srgbRed: 0.95, green: 0.70, blue: 0.20, alpha: 1).setFill()
            arrow.fill()
        }
    }
}
