@preconcurrency import AVFoundation
import Foundation
import Speech
import Synchronization

/// Who said it: the user, at this Mac's microphone, or the others, in what the Mac plays.
public enum Speaker: String, Sendable, Codable, CaseIterable {
    case me, others
}

/// A stretch of speech as the transcriber hears it: replaced while it is volatile, kept once final.
public struct HeardText: Sendable, Equatable {
    public let speaker: Speaker
    public let text: String
    /// Seconds from the start of the stream.
    public let start: TimeInterval
    public let end: TimeInterval
    public let isFinal: Bool
}

public struct TranscriptionError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// One audio stream turned into text on this Mac with Speech's analyzer: SpeechTranscriber where the language
/// has it (long-form speech), DictationTranscriber otherwise (Russian, Ukrainian, Polish…). The language's model
/// is downloaded the first time. Buffers come from any thread, in any format; they are converted to the one the
/// analyzer takes.
public final class StreamTranscriber: Sendable {
    public let speaker: Speaker
    public let locale: Locale
    /// What was heard, as it is heard.
    public let heard: AsyncStream<HeardText>

    private let analyzer: SpeechAnalyzer
    private let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let output: AsyncStream<HeardText>.Continuation
    private let converter = Mutex<AVAudioConverter?>(nil)
    private let results: Task<Void, Never>

    /// Prepares the analyzer for `locale`, downloading its model when it isn't on this Mac yet.
    /// `terms` — the glossary's — are heard more readily.
    public static func make(speaker: Speaker, locale: Locale, terms: [String] = []) async throws -> StreamTranscriber {
        let module: any SpeechModule
        let found: Locale
        if let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            module = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
            found = supported
        } else if let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            module = DictationTranscriber(locale: supported, contentHints: [], transcriptionOptions: [.punctuation],
                                          reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [.audioTimeRange])
            found = supported
        } else {
            throw TranscriptionError("Speech recognition on this Mac doesn’t know \(locale.identifier).")
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw TranscriptionError("Speech recognition has no audio format for \(found.identifier).")
        }
        return try await StreamTranscriber(speaker: speaker, locale: found, module: module, format: format, terms: terms)
    }

    private init(speaker: Speaker, locale: Locale, module: any SpeechModule, format: AVAudioFormat, terms: [String]) async throws {
        self.speaker = speaker
        self.locale = locale
        self.format = format
        let (inputs, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let (heard, output) = AsyncStream.makeStream(of: HeardText.self)
        self.input = input
        self.output = output
        self.heard = heard
        analyzer = SpeechAnalyzer(modules: [module])
        if !terms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = terms
            try await analyzer.setContext(context)
        }
        try await analyzer.prepareToAnalyze(in: format)
        try await analyzer.start(inputSequence: inputs)
        results = Task {
            do {
                switch module {
                case let transcriber as SpeechTranscriber:
                    for try await result in transcriber.results {
                        output.yield(Self.heard(String(result.text.characters), range: result.range, final: result.isFinal, speaker: speaker))
                    }
                case let transcriber as DictationTranscriber:
                    for try await result in transcriber.results {
                        output.yield(Self.heard(String(result.text.characters), range: result.range, final: result.isFinal, speaker: speaker))
                    }
                default:
                    break
                }
            } catch {}
            output.finish()
        }
    }

    private static func heard(_ text: String, range: CMTimeRange, final: Bool, speaker: Speaker) -> HeardText {
        let start = range.start.isNumeric ? range.start.seconds : 0
        let end = range.end.isNumeric ? range.end.seconds : start
        return HeardText(speaker: speaker, text: text.trimmingCharacters(in: .whitespacesAndNewlines), start: start, end: end, isFinal: final)
    }

    /// Feeds audio, as a microphone tap or a capture stream delivers it.
    public func append(_ buffer: AVAudioPCMBuffer) {
        guard let converted = convert(buffer) else { return }
        input.yield(AnalyzerInput(buffer: converted))
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        return converter.withLock { converter in
            if converter == nil || converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: format)
            }
            guard let converter else { return nil }
            let ratio = format.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
            nonisolated(unsafe) var consumed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            return error == nil && out.frameLength > 0 ? out : nil
        }
    }

    /// Ends the stream: what is still being heard is finalized, then `heard` ends.
    public func finish() async {
        input.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await results.value
    }
}
