import AppKit
import SwiftUI

/// A ring that grows and fades, again and again, around a dot: an agent at work. Core Animation runs it in the
/// render server; SwiftUI's `phaseAnimator` redrew the whole window at every frame for as long as an agent worked,
/// and AI Studio took 80% of a core (the user, 2026-12-14).
struct PulseRing: NSViewRepresentable {
    let color: Color
    var lineWidth: CGFloat = 1.5
    var scale: CGFloat = 2.6

    func makeNSView(context: Context) -> LayerPulseView { LayerPulseView() }

    func updateNSView(_ view: LayerPulseView, context: Context) {
        view.configure(.ring(scale: scale), color: NSColor(color), lineWidth: lineWidth)
    }
}

/// An outline that brightens and dims, again and again: a task card while an agent works on it. As `PulseRing`, in
/// the render server.
struct PulseBorder: NSViewRepresentable {
    let color: Color
    var cornerRadius: CGFloat = 8
    var lineWidth: CGFloat = 1.5

    func makeNSView(context: Context) -> LayerPulseView { LayerPulseView() }

    func updateNSView(_ view: LayerPulseView, context: Context) {
        view.configure(.border(cornerRadius: cornerRadius), color: NSColor(color), lineWidth: lineWidth)
    }
}

final class LayerPulseView: NSView {
    enum Kind: Equatable {
        case ring(scale: CGFloat)
        case border(cornerRadius: CGFloat)
    }

    private let shape = CAShapeLayer()
    private var kind: Kind?
    private var color = NSColor.controlAccentColor
    private var lineWidth: CGFloat = 1.5

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        shape.fillColor = nil
        layer?.addSublayer(shape)
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ kind: Kind, color: NSColor, lineWidth: CGFloat) {
        let changed = kind != self.kind || lineWidth != self.lineWidth
        self.color = color
        self.lineWidth = lineWidth
        shape.lineWidth = lineWidth
        resolveColor()
        if changed {
            self.kind = kind
            needsLayout = true
            restart()
        }
    }

    // It only shows: clicks go to what is under it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        let inset = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        switch kind {
        case .ring: shape.path = CGPath(ellipseIn: inset, transform: nil)
        case .border(let radius):
            let corner = max(min(radius - lineWidth / 2, inset.width / 2, inset.height / 2), 0)
            shape.path = CGPath(roundedRect: inset, cornerWidth: corner, cornerHeight: corner, transform: nil)
        case nil: shape.path = nil
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        restart()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        resolveColor()
    }

    private func resolveColor() {
        var resolved = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { resolved = self.color.cgColor }
        shape.strokeColor = resolved
    }

    /// The animation again: Core Animation drops it when the view leaves its window. Reduce Motion keeps the shape
    /// still.
    private func restart() {
        shape.removeAllAnimations()
        guard window != nil, let kind else { return }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        switch kind {
        case .ring(let scale):
            guard !still else { shape.opacity = 0.9; return }
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 1
            grow.toValue = scale
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.9
            fade.toValue = 0
            let pulse = CAAnimationGroup()
            pulse.animations = [grow, fade]
            pulse.duration = 1.3
            pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pulse.repeatCount = .infinity
            shape.opacity = 0
            shape.add(pulse, forKey: "pulse")
        case .border:
            guard !still else { shape.opacity = 1; return }
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 0.3
            breathe.toValue = 1
            breathe.duration = 0.9
            breathe.autoreverses = true
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            breathe.repeatCount = .infinity
            shape.opacity = 1
            shape.add(breathe, forKey: "pulse")
        }
    }
}
