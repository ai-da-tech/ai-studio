@preconcurrency import AVFoundation
import AppKit
import Dictation
import Foundation
@preconcurrency import ScreenCaptureKit

/// Where the others' side of a call is heard.
public enum CallSource: Sendable, Hashable, Identifiable, Codable {
    /// No one but the microphone: an in-person meeting, or no permission to record the screen's sound.
    case microphoneOnly
    /// One app's sound — Zoom, Teams, a browser with Meet — and nothing else the Mac plays.
    case app(bundleID: String, name: String)
    /// Everything the Mac plays, AI Studio's own sound left out.
    case wholeMac

    public var id: String {
        switch self {
        case .microphoneOnly: "microphone"
        case .app(let bundleID, _): bundleID
        case .wholeMac: "system"
        }
    }

    /// Whether the others are heard at all.
    public var hearsOthers: Bool { self != .microphoneOnly }

    public var isApp: Bool {
        if case .app = self { true } else { false }
    }
}

/// A call being listened to: this Mac's microphone as the user, the call's sound — one app's, or the whole Mac's — as
/// the others, each transcribed on the Mac as it is said (ported from nimb's Call Assistant). No sound is kept unless
/// `recordings` is given; nothing leaves the Mac.
public final class CallSession: Sendable {
    /// Everything heard on both sides, as it is heard.
    public let heard: AsyncStream<HeardText>
    public let locale: Locale

    private let me: StreamTranscriber
    private let others: StreamTranscriber?
    private let engine: AVAudioEngine
    private let stream: SCStream?
    private let output: CallAudioOutput?
    private let merge: Task<Void, Never>

    /// Desktop apps people take calls in, by bundle identifier: one running is almost always the call.
    public static let meetingApps: Set<String> = [
        "com.microsoft.teams2", "com.microsoft.teams", "us.zoom.xos", "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "ru.keepcoder.Telegram", "org.telegram.desktop", "com.apple.FaceTime",
        "com.skype.skype", "net.whatsapp.WhatsApp", "desktop.WhatsApp", "ru.yandex.desktop.telemost", "ru.yandex.telemost", "com.vk.calls",
    ]

    /// The apps with windows running now, for the source picker, by name; empty without the permission to record the
    /// screen, which ScreenCaptureKit needs to list them.
    public static func runningApps() async -> [CallSource] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return [] }
        let own = Bundle.main.bundleIdentifier
        let apps = content.applications.filter { !$0.bundleIdentifier.isEmpty && $0.bundleIdentifier != own && !$0.applicationName.isEmpty }
        let shown = await MainActor.run {
            apps.filter { NSRunningApplication(processIdentifier: $0.processID)?.activationPolicy == .regular }
                .map { CallSource.app(bundleID: $0.bundleIdentifier, name: $0.applicationName) }
        }
        return Array(Set(shown)).sorted { name(of: $0).localizedStandardCompare(name(of: $1)) == .orderedAscending }
    }

    /// The source to start with: the microphone alone or the whole Mac when chosen; an app chosen that still runs; else
    /// a meeting app that runs, else the whole Mac.
    public static func pick(chosen: CallSource?, running: [CallSource]) -> CallSource {
        if let chosen, !chosen.isApp || running.contains(where: { $0.id == chosen.id }) { return chosen }
        return running.first { meetingApps.contains($0.id) } ?? .wholeMac
    }

    static func name(of source: CallSource) -> String {
        if case .app(_, let name) = source { name } else { source.id }
    }

    /// Asks for the microphone (and, for the others, for recording the screen's sound) the first time. The glossary's
    /// terms are heard more readily. With `recordings`, each side's sound is kept there too, as `me.m4a` and `others.m4a`.
    public static func start(locale: Locale, source: CallSource, glossary: Glossary = Glossary(""), recordings: URL? = nil) async throws -> CallSession {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw TranscriptionError("Allow AI Studio to use the microphone in System Settings → Privacy & Security.")
        }
        let me = try await StreamTranscriber.make(speaker: .me, locale: locale, terms: glossary.terms, recording: recordings?.appending(path: "me.m4a"))
        let others = source.hearsOthers
            ? try await StreamTranscriber.make(speaker: .others, locale: locale, terms: glossary.terms, recording: recordings?.appending(path: "others.m4a"))
            : nil
        return try await CallSession(me: me, others: others, source: source)
    }

    private init(me: StreamTranscriber, others: StreamTranscriber?, source: CallSource) async throws {
        self.me = me
        self.others = others
        locale = me.locale
        let (heard, sink) = AsyncStream.makeStream(of: HeardText.self)
        self.heard = heard
        merge = Task {
            await withTaskGroup(of: Void.self) { group in
                for transcriber in [me, others].compactMap({ $0 }) {
                    group.addTask { for await text in transcriber.heard { sink.yield(text) } }
                }
            }
            sink.finish()
        }

        engine = AVAudioEngine()
        let input = engine.inputNode
        var tapped = false
        do {
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw TranscriptionError("No microphone is available.") }
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in me.append(buffer) }
            tapped = true
            engine.prepare()
            try engine.start()

            guard let others else {
                stream = nil
                output = nil
                return
            }
            let filter = try await Self.filter(for: source)
            let configuration = SCStreamConfiguration()
            configuration.capturesAudio = true
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = 48_000
            configuration.channelCount = 1
            // Sound only: the smallest picture, as rarely as the stream allows.
            configuration.width = 2
            configuration.height = 2
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            configuration.showsCursor = false
            let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
            let output = CallAudioOutput(transcriber: others)
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
            self.stream = stream
            self.output = output
        } catch {
            // Nothing is left listening: the microphone let go, both transcribers finished, the stream of what is
            // heard ended.
            engine.stop()
            if tapped { input.removeTap(onBus: 0) }
            await me.finish()
            await others?.finish()
            await merge.value
            throw error
        }
    }

    /// What is heard of the others: the app's sound, or everything but AI Studio.
    private static func filter(for source: CallSource) async throws -> SCContentFilter {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw TranscriptionError("Allow AI Studio to record the screen’s sound in System Settings → Privacy & Security → Screen & System Audio Recording, or listen with the microphone only.")
        }
        guard let display = content.displays.first else { throw TranscriptionError("There is no display to take the sound from.") }
        switch source {
        case .app(let bundleID, let name):
            let apps = content.applications.filter { $0.bundleIdentifier == bundleID }
            guard !apps.isEmpty else { throw TranscriptionError("\(name) isn’t running: pick the app the call is in, or the whole Mac.") }
            return SCContentFilter(display: display, including: apps, exceptingWindows: [])
        case .wholeMac, .microphoneOnly:
            let own = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            return SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        }
    }

    /// Stops listening; what was still being heard is finished, then `heard` ends.
    public func stop() async {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        try? await stream?.stopCapture()
        await me.finish()
        await others?.finish()
        await merge.value
    }
}

/// The screen stream's sound, handed to the transcriber of the others.
private final class CallAudioOutput: NSObject, SCStreamOutput, Sendable {
    let queue = DispatchQueue(label: "tech.ai-da.studio.call-audio")
    private let transcriber: StreamTranscriber

    init(transcriber: StreamTranscriber) {
        self.transcriber = transcriber
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, let buffer = Self.pcm(sampleBuffer) else { return }
        transcriber.append(buffer)
    }

    /// A sample buffer's audio as a PCM buffer, copied out.
    static func pcm(_ sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = sampleBuffer.formatDescription,
              var stream = description.audioStreamBasicDescription,
              let format = AVAudioFormat(streamDescription: &stream) else { return nil }
        let frames = AVAudioFrameCount(sampleBuffer.numSamples)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }
}
