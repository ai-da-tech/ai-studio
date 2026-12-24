import AgentClients
import ImageIO
import AgentKit
import Orchestration
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// A file going with the next message: its thumbnail or icon and name, and a button to take it off.
struct AttachmentChip: View {
    let file: URL
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            FileThumbnail(file: file, side: 22)
            Text(verbatim: file.lastPathComponent).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180, alignment: .leading)
            Button(action: remove) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.borderless)
                .help("Remove")
        }
        .font(.caption)
        .padding(.leading, 4)
        .padding(.trailing, 6)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// A picture's thumbnail, or the file's icon. The picture is shrunk once, off the main thread, and kept: a
/// screenshot decoded whole on every redraw of a streaming answer stopped the window.
struct FileThumbnail: View {
    let file: URL
    var side: CGFloat = 22
    @State private var image: NSImage?

    var body: some View {
        Image(nsImage: image ?? NSWorkspace.shared.icon(forFile: file.path(percentEncoded: false)))
            .resizable()
            .aspectRatio(contentMode: image == nil ? .fit : .fill)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .task(id: file) {
                guard MessageAttachments.isImage(file) else { return }
                let pixels = Int(side * 3)
                if let cached = Thumbnails.cache.object(forKey: "\(pixels) \(file.path)" as NSString) {
                    image = cached
                    return
                }
                let file = file
                let made = await Task.detached(priority: .userInitiated) { Thumbnails.make(file, pixels: pixels) }.value
                guard let made else { return }
                // Cached even when the cell scrolled away meanwhile: it comes back without decoding again.
                Thumbnails.cache.setObject(made, forKey: "\(pixels) \(file.path)" as NSString, cost: pixels * pixels * 4)
                if !Task.isCancelled { image = made }
            }
    }
}

/// Small pictures of attached images, made with ImageIO without decoding the whole picture.
enum Thumbnails {
    nonisolated(unsafe) static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    nonisolated static func make(_ file: URL, pixels: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// What answered a turn and what it took: the engine, then the tokens read and written — tokens, never money.
/// What answered a turn and the tokens it took, in its header — a kept turn's too.
struct TurnEngineLabel: View {
    let engine: String?
    let usage: TokenUsage
    var estimated = false
    var input = RequestEstimate()
    @State private var showsEstimate = false

    var body: some View {
        HStack(spacing: 6) {
            if let engine, !engine.isEmpty {
                Text(verbatim: engine)
            }
            if input.total > 0 {
                Button { showsEstimate.toggle() } label: {
                    Image(systemName: "chart.bar").frame(width: 24, height: 24).contentShape(Rectangle())
                }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Estimated input tokens")
                    .accessibilityValue(Text(verbatim: input.total.formatted()))
                    .popover(isPresented: $showsEstimate) {
                        VStack(alignment: .leading, spacing: 8) {
                            LabeledContent("Estimated input tokens", value: input.total.formatted()).font(.headline)
                            Divider()
                            LabeledContent("Instructions", value: input.system.formatted())
                            LabeledContent("Tools", value: input.tools.formatted())
                            LabeledContent("History", value: input.history.formatted())
                            LabeledContent("Tool results", value: input.results.formatted())
                            ForEach(input.topTools(), id: \.name) { tool in
                                LabeledContent {
                                    Text(tool.tokens.formatted())
                                } label: {
                                    Text(verbatim: tool.name).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                                }.padding(.leading, 12).foregroundStyle(.secondary)
                            }
                            Divider()
                            Text("Already included in the total").font(.caption).foregroundStyle(.secondary)
                            LabeledContent("Subagents", value: input.delegated.formatted())
                            LabeledContent("Retries", value: input.retries.formatted())
                            LabeledContent("Summaries", value: input.summaries.formatted())
                        }.font(.body).foregroundStyle(.primary).frame(width: 280).padding(16)
                    }
                    .help(Text("Estimated input tokens · Instructions \(input.system) · Tools \(input.tools) · History \(input.history) · Results \(input.results)\nIncluded above · Subagents \(input.delegated) · Retries \(input.retries) · Summaries \(input.summaries)"))
            }
            if engine?.isEmpty == false, usage.input + usage.output > 0 {
                Text(verbatim: "·")
            }
            if estimated, usage.input + usage.output > 0 {
                Text(verbatim: "≈")
                    .help(Text("Guessed from what the agent said and its tools returned: it doesn’t tell its tokens while it works."))
            }
            if usage.input + usage.output > 0 {
                if usage.cached > 0 {
                    // Most of a long run's reading is the cache: shown apart, as it costs about a tenth.
                    Text("\(usage.input - usage.cached, format: .number.notation(.compactName)) in + \(usage.cached, format: .number.notation(.compactName)) cached · \(usage.output, format: .number.notation(.compactName)) out")
                        .monospacedDigit()
                        .help(Text("Tokens the turn read and wrote, its teammates’ and subagents’ included: \(usage.input - usage.cached) read anew (\(usage.cacheWrite) of them written to the prompt cache, at a quarter above the price), \(usage.cached) read back from the cache at about a tenth of the price, \(usage.output) written"))
                } else {
                    Text("\(usage.input, format: .number.notation(.compactName)) in · \(usage.output, format: .number.notation(.compactName)) out")
                        .monospacedDigit()
                        .help(Text("Tokens the turn read and wrote, its teammates’ and subagents’ included: \(usage.input) in, \(usage.output) out"))
                }
            }
        }
        .font(.caption)
        // Secondary, not tertiary: it was hard to read on the dark backdrop (an audit, 2026-12-16).
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}
