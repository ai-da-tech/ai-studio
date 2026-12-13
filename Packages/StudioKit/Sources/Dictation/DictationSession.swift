@preconcurrency import AVFoundation
import Foundation

/// Dictation: this Mac's microphone transcribed on the Mac as it is said. Nothing leaves the Mac.
public final class DictationSession: Sendable {
    /// What is heard, as it is heard.
    public let heard: AsyncStream<HeardText>
    public let locale: Locale

    private let transcriber: StreamTranscriber
    private let engine: AVAudioEngine

    /// Asks for the microphone the first time. The glossary's terms are heard more readily.
    public static func start(locale: Locale, glossary: Glossary = Glossary("")) async throws -> DictationSession {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw TranscriptionError("Allow AI Studio to use the microphone in System Settings → Privacy & Security.")
        }
        let transcriber = try await StreamTranscriber.make(speaker: .me, locale: locale, terms: glossary.terms)
        return try DictationSession(transcriber: transcriber)
    }

    private init(transcriber: StreamTranscriber) throws {
        self.transcriber = transcriber
        locale = transcriber.locale
        heard = transcriber.heard
        engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw TranscriptionError("No microphone is available.") }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in transcriber.append(buffer) }
        engine.prepare()
        try engine.start()
    }

    /// Stops listening; what was still being heard is finished, then `heard` ends.
    public func stop() async {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        await transcriber.finish()
    }
}
