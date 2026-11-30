import SwiftUI

/// What a file looks like in the tree, its tab and the changes list, as JetBrains IDEs show files: a language's
/// coloured badge with its letters, or a coloured symbol for configs, images, docs and tools' files.
public enum FileLook: Equatable, Sendable {
    /// Letters on a rounded badge of `color`; `darkText` where white letters would not read (JavaScript's yellow).
    case badge(String, color: UInt32, darkText: Bool = false)
    /// An SF Symbol in `color`; nil colour is the secondary text colour.
    case symbol(String, color: UInt32?)

    /// Monochrome: the secondary text colour, following the theme.
    public static let folder = FileLook.symbol("folder.fill", color: nil)

    /// By the file's whole name first — `Makefile`, `Dockerfile`, `go.mod` — then by its extension.
    public static func of(_ fileName: String) -> FileLook {
        let lower = fileName.lowercased()
        if let look = names[lower] { return look }
        if lower.hasPrefix("dockerfile") || lower.hasSuffix(".dockerfile") || lower.hasPrefix("docker-compose") || lower.hasPrefix("compose.") {
            return docker
        }
        if lower.hasPrefix("readme") { return .symbol("book.closed.fill", color: 0x4A8FE0) }
        if lower.hasPrefix("license") || lower.hasPrefix("licence") { return .symbol("checkmark.seal", color: 0x8C9199) }
        if lower == ".env" || lower.hasPrefix(".env.") { return .symbol("key.fill", color: 0xD9A33E) }
        if lower.hasSuffix(".lock") || lower.hasSuffix("-lock.json") || lower.hasSuffix("-lock.yaml") { return .symbol("lock.fill", color: 0x8C9199) }
        if lower.hasSuffix(".d.ts") { return .badge("TS", color: 0x3178C6) }
        let ext = (lower as NSString).pathExtension
        return extensions[ext] ?? .symbol("doc", color: nil)
    }

    private static let docker = FileLook.symbol("shippingbox.fill", color: 0x2496ED)
    private static let make = FileLook.symbol("hammer.fill", color: 0x6F8FAF)
    private static let git = FileLook.symbol("arrow.triangle.branch", color: 0xF05033)
    private static let config = FileLook.symbol("gearshape.fill", color: 0x8C9199)
    private static let image = FileLook.symbol("photo.fill", color: 0x45A86B)
    private static let shell = FileLook.symbol("terminal.fill", color: 0x5FB865)
    private static let archive = FileLook.symbol("archivebox.fill", color: 0xB0884F)
    private static let markup = FileLook.symbol("chevron.left.forwardslash.chevron.right", color: 0xE37933)

    private static let names: [String: FileLook] = [
        "makefile": make, "gnumakefile": make, "cmakelists.txt": .badge("CM", color: 0x064F8C),
        ".gitignore": git, ".gitattributes": git, ".gitmodules": git, ".gitkeep": git,
        ".dockerignore": docker,
        "go.mod": .badge("GO", color: 0x7B8794), "go.sum": .badge("GO", color: 0x7B8794), "go.work": .badge("GO", color: 0x7B8794),
        "cargo.toml": .badge("RS", color: 0x7B8794), "cargo.lock": .symbol("lock.fill", color: 0x8C9199),
        "package.json": .badge("NPM", color: 0xCB3837), "tsconfig.json": .badge("TS", color: 0x7B8794),
        "package.swift": .symbol("swift", color: 0xF05138),
        "pubspec.yaml": .badge("DT", color: 0x7B8794),
        "pyproject.toml": .badge("PY", color: 0x7B8794), "requirements.txt": .badge("PY", color: 0x7B8794),
        "gemfile": .badge("RB", color: 0x7B8794),
        ".editorconfig": config, ".prettierrc": config, ".eslintrc": config,
        "jenkinsfile": .symbol("gearshape.2.fill", color: 0xD24939),
    ]

    private static let extensions: [String: FileLook] = [
        // Languages: their letters on their colour.
        "go": .badge("GO", color: 0x00ADD8),
        "swift": .symbol("swift", color: 0xF05138),
        "rs": .badge("RS", color: 0xCE6A3B),
        "py": .badge("PY", color: 0x3572A5), "pyi": .badge("PY", color: 0x3572A5), "ipynb": .badge("NB", color: 0xF37626),
        "js": .badge("JS", color: 0xF0DB4F, darkText: true), "mjs": .badge("JS", color: 0xF0DB4F, darkText: true), "cjs": .badge("JS", color: 0xF0DB4F, darkText: true),
        "ts": .badge("TS", color: 0x3178C6), "mts": .badge("TS", color: 0x3178C6), "cts": .badge("TS", color: 0x3178C6),
        "jsx": .symbol("atom", color: 0x3BA9C9), "tsx": .symbol("atom", color: 0x3178C6),
        "vue": .badge("V", color: 0x41B883), "svelte": .badge("S", color: 0xFF3E00),
        "java": .badge("J", color: 0xE76F00), "kt": .badge("K", color: 0x7F52FF), "kts": .badge("K", color: 0x7F52FF),
        "scala": .badge("SC", color: 0xDC322F), "groovy": .badge("GR", color: 0x4298B8), "gradle": .badge("GR", color: 0x02303A),
        "c": .badge("C", color: 0x5C8DBC), "h": .badge("H", color: 0x9B6FBF),
        "cc": .badge("C++", color: 0x00599C), "cpp": .badge("C++", color: 0x00599C), "cxx": .badge("C++", color: 0x00599C),
        "hpp": .badge("H", color: 0x9B6FBF), "hh": .badge("H", color: 0x9B6FBF),
        "m": .badge("M", color: 0x438EFF), "mm": .badge("MM", color: 0x438EFF),
        "cs": .badge("C#", color: 0x68217A), "fs": .badge("F#", color: 0x378BBA),
        "dart": .badge("DT", color: 0x0175C2),
        "php": .badge("PHP", color: 0x777BB4), "rb": .badge("RB", color: 0xCC342D),
        "lua": .badge("LUA", color: 0x2C2D72), "pl": .badge("PL", color: 0x39457E),
        "ex": .badge("EX", color: 0x6E4A7E), "exs": .badge("EX", color: 0x6E4A7E), "erl": .badge("ER", color: 0xA90533),
        "hs": .badge("HS", color: 0x5E5086), "clj": .badge("CLJ", color: 0x5881D8), "zig": .badge("Z", color: 0xF7A41D, darkText: true),
        "r": .badge("R", color: 0x276DC3), "jl": .badge("JL", color: 0x9558B2),
        "sql": .symbol("cylinder.split.1x2.fill", color: 0xE38C00),
        "proto": .badge("PB", color: 0x4285F4), "graphql": .badge("GQ", color: 0xE10098), "gql": .badge("GQ", color: 0xE10098),
        "sh": shell, "bash": shell, "zsh": shell, "fish": shell, "ps1": shell, "bat": shell, "cmd": shell,
        "mk": make,
        // Markup and styles.
        "html": markup, "htm": markup, "xml": .symbol("chevron.left.forwardslash.chevron.right", color: 0x8C9199),
        "css": .badge("#", color: 0x663399), "scss": .badge("#", color: 0xCD6799), "sass": .badge("#", color: 0xCD6799), "less": .badge("#", color: 0x1D365D),
        "md": .badge("M↓", color: 0x4A8FE0), "mdx": .badge("M↓", color: 0x4A8FE0),
        "txt": .symbol("doc.text", color: nil), "rtf": .symbol("doc.richtext", color: nil), "log": .symbol("doc.text.magnifyingglass", color: nil),
        "pdf": .symbol("doc.richtext.fill", color: 0xD9453B),
        // Data and configs.
        "json": .symbol("curlybraces", color: 0xCBA22D), "jsonc": .symbol("curlybraces", color: 0xCBA22D), "json5": .symbol("curlybraces", color: 0xCBA22D),
        "xcstrings": .symbol("globe", color: 0x4A8FE0), "strings": .symbol("globe", color: 0x4A8FE0),
        "yaml": .badge("Y", color: 0xCB4B3F), "yml": .badge("Y", color: 0xCB4B3F),
        "toml": .badge("T", color: 0x9C4221), "ini": config, "cfg": config, "conf": config, "properties": config,
        "plist": config, "xcconfig": config, "entitlements": config,
        "csv": .symbol("tablecells", color: 0x45A86B), "tsv": .symbol("tablecells", color: 0x45A86B), "xlsx": .symbol("tablecells", color: 0x45A86B),
        "env": .symbol("key.fill", color: 0xD9A33E), "pem": .symbol("key.fill", color: 0xD9A33E), "key": .symbol("key.fill", color: 0xD9A33E),
        // Media and archives.
        "png": image, "jpg": image, "jpeg": image, "gif": image, "heic": image, "webp": image, "bmp": image, "tiff": image, "ico": image, "icns": image,
        "svg": .symbol("photo.fill", color: 0xFFB13B),
        "mp3": .symbol("waveform", color: 0xC66BFF), "wav": .symbol("waveform", color: 0xC66BFF), "m4a": .symbol("waveform", color: 0xC66BFF),
        "mp4": .symbol("film.fill", color: 0xC66BFF), "mov": .symbol("film.fill", color: 0xC66BFF),
        "zip": archive, "tar": archive, "gz": archive, "tgz": archive, "xz": archive, "7z": archive, "rar": archive, "jar": archive,
        "ttf": .symbol("textformat", color: 0x8C9199), "otf": .symbol("textformat", color: 0x8C9199), "woff": .symbol("textformat", color: 0x8C9199), "woff2": .symbol("textformat", color: 0x8C9199),
        "xcodeproj": .symbol("hammer.fill", color: 0x1575F9), "xcworkspace": .symbol("hammer.fill", color: 0x1575F9),
        "storyboard": .symbol("rectangle.3.group", color: 0xE37933), "xib": .symbol("rectangle.3.group", color: 0xE37933),
    ]
}

/// A file's icon at `size` points: its language's badge or its kind's symbol, as FileLook says.
public struct FileIcon: View {
    let look: FileLook
    let size: CGFloat

    public init(fileName: String, isFolder: Bool = false, size: CGFloat = 16) {
        self.look = isFolder ? .folder : FileLook.of(fileName)
        self.size = size
    }

    public var body: some View {
        switch look {
        case let .badge(letters, color, darkText):
            RoundedRectangle(cornerRadius: size * 0.2, style: .continuous)
                .fill(Color(rgb: color))
                .frame(width: size * 0.88, height: size * 0.88)
                .overlay {
                    Text(verbatim: letters)
                        .font(.system(size: size * (letters.count > 2 ? 0.36 : 0.46), weight: .heavy).width(.condensed))
                        .foregroundStyle(darkText ? Color(rgb: 0x1E1F22) : .white)
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .padding(.horizontal, 1)
                }
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        case let .symbol(name, color):
            Image(systemName: name)
                .font(.system(size: size * 0.78))
                .foregroundStyle(color.map { AnyShapeStyle(Color(rgb: $0)) } ?? AnyShapeStyle(.secondary))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }
}
