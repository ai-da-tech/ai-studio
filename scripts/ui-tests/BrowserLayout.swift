import SwiftUI
import WebKit

/// Run in a macOS GUI session. Uses local HTML only.
@main
struct BrowserLayout {
    @MainActor static func main() {
        _ = NSApplication.shared
        for fixed in [false, true] {
            let config = WKWebViewConfiguration()
            config.enableInspectorIfAvailable()
            config.websiteDataStore = .nonPersistent()
            let size = CGSize(width: 900, height: 700)
            let view = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
            view.isInspectable = true
            let surface = BrowserSurface(view, fixedViewport: fixed)
            let windows = [0, 1].map { _ in
                NSWindow(contentRect: surface.bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            }
            defer {
                surface.inspect("close")
                windows.forEach { $0.orderOut(nil) }
            }
            view.loadHTMLString("<title>Transfer</title><input id='field'>", baseURL: nil)
            for (step, index) in [0, 1, 0].enumerated() {
                let window = windows[index]
                window.contentView = NSHostingView(rootView: BrowserHost(surface: surface).frame(width: size.width, height: size.height))
                window.orderFrontRegardless()
                let getter = NSSelectorFromString("_inspector")
                precondition(view.responds(to: getter))
                let inspector = view.perform(getter)!.takeUnretainedValue() as! NSObject
                for _ in 0..<100 {
                    if view.window === window, view.title == "Transfer", inspector.value(forKey: "visible") as? Bool == true { break }
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                }
                precondition(view.window === window, "Lost web view at step \(step)")
                precondition(inspector.value(forKey: "visible") as? Bool == true, "Inspector hidden at step \(step), fixed=\(fixed)")
                if step == 0 {
                    view.evaluateJavaScript("document.querySelector('input').value = 'kept'")
                    surface.inspect("attach")
                }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
                var value: String?
                view.evaluateJavaScript("document.querySelector('input').value") { result, _ in value = result as? String }
                for _ in 0..<50 where value == nil { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
                precondition(value == "kept")
                precondition(surface.bounds.size == size && surface.bounds.contains(view.frame) && !view.frame.isEmpty)
                if fixed { precondition(view.frame.size == size) }
                window.contentView = nil
            }
        }
        print("6 browser layout checks passed")
    }
}
