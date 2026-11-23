import AppKit
import SwiftUI

/// The app icon the user picked in Settings → Appearance, shown in the Dock while AI Studio runs.
/// The bundle keeps the standard icon, so Finder and the Dock of a closed app still show that one.
public enum AppIconChoice {
    /// UserDefaults key holding the chosen icon's raw value.
    public static let defaultsKey = "StudioAppIcon"

    /// Icons offered in the picker; the flat ones exist for 16–32 px and are left out.
    public static let options: [HaloIcon] = HaloIcon.allCases.filter { $0 != .flat && $0 != .skyFlat }

    /// The chosen icon, or the standard one when nothing (or something unknown) is stored.
    public static func current(in defaults: UserDefaults = .standard) -> HaloIcon {
        resolve(defaults.string(forKey: defaultsKey))
    }

    public static func resolve(_ rawValue: String?) -> HaloIcon {
        guard let icon = rawValue.flatMap(HaloIcon.init(rawValue:)), options.contains(icon) else { return .standard }
        return icon
    }

    /// Shows `icon` in the Dock. The standard icon restores the bundle's own, which follows
    /// the dark, clear and tinted appearances; the others are static pictures.
    @MainActor
    public static func apply(_ icon: HaloIcon) {
        NSApplication.shared.applicationIconImage = icon == .standard ? nil : image(of: icon)
    }

    /// `icon` on the macOS app icon grid, 1024 px.
    @MainActor
    public static func image(of icon: HaloIcon, pixels: Int = 1024) -> NSImage? {
        let side = CGFloat(pixels)
        let renderer = ImageRenderer(content: AppIconCanvas(icon: icon).frame(width: side, height: side))
        renderer.scale = 1
        guard let cgImage = renderer.cgImage else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 512, height: 512))
    }
}
