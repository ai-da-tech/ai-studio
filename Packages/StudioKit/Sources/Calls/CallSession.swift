@preconcurrency import AVFoundation
import Foundation
@preconcurrency import ScreenCaptureKit
import Synchronization

/// A call being listened to: this Mac's microphone as the user, what the Mac plays (the call app, a browser
/// tab) as the others, each transcribed on the Mac as it is said. AI Studio's own sound is left out.
public final class CallSession: Sendable {
    public enum Source: Sendable, Equatable {
        /// Only the microphone: an in-person meeting, or no permission to record the screen's sound.
        case microphone
        /// The microphone and what the Mac plays.
        case microphoneAndSystem
    }

    /// Everything heard on both sides, as it is heard.
    public let heard: AsyncStream<HeardText>
    public let locale: Locale

    private let me: StreamTranscriber
    private let others: StreamTranscriber?
    private let engine: AVAudioEngine
    private let stream: SCStream?
    private let output: SystemAudioOutput?
    private let merge: Task<Void, Never>

    /// Asks for the microphone (and, with the system's sound, for recording the screen) the first time.
    /// The glossary's terms are heard more readily.
    /// With `recordings`, each side's sound is kept there too, as `me.m4a` and `others.m4a`.
    public static func start(locale: Locale, source: Source, glossary: Glossary = Glossary(""), recordings: URL? = nil) async throws -> CallSession {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw TranscriptionError("Allow AI Studio to use the microphone in System Settings → Privacy & Security.")
        }
        let me = try await StreamTranscriber.make(speaker: .me, locale: locale, terms: glossary.terms,
                                                   recording: recordings?.appending(path: "me.m4a"))
        let others = source == .microphoneAndSystem ? try await StreamTranscriber.make(speaker: .others, locale: locale, terms: glossary.terms,
                                                                                                  recording: recordings?.appending(path: "others.m4a")) : nil
        return try await CallSession(me: me, others: others)
    }

    private init(me: StreamTranscriber, others: StreamTranscriber?) async throws {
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
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw TranscriptionError("No microphone is available.") }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in me.append(buffer) }
        engine.prepare()
        try engine.start()

        if let others {
            let content: SCShareableContent
            do {
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            } catch {
                engine.stop()
                input.removeTap(onBus: 0)
                throw TranscriptionError("Allow AI Studio to record the screen’s sound in System Settings → Privacy & Security → Screen & System Audio Recording, or listen with the microphone only.")
            }
            guard let display = content.displays.first else { throw TranscriptionError("There is no display to take the sound from.") }
            let configuration = SCStreamConfiguration()
            configuration.capturesAudio = true
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = 48_000
            configuration.channelCount = 1
            // Sound only: the smallest picture, as rarely as the stream allows.
            configuration.width = 2
            configuration.height = 2
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let stream = SCStream(filter: SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []), configuration: configuration, delegate: nil)
            let output = SystemAudioOutput(transcriber: others)
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
            self.stream = stream
            self.output = output
        } else {
            stream = nil
            output = nil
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
private final class SystemAudioOutput: NSObject, SCStreamOutput, Sendable {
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
