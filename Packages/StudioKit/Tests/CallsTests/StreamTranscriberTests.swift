@preconcurrency import AVFoundation
@testable import Calls
import Foundation
import Testing

/// Speech that `say` makes, read back through the transcriber in chunks as a microphone gives them.
private func transcribe(_ text: String, voice: String, locale: String, terms: [String] = [], recording: URL? = nil) async throws -> String {
    let file = FileManager.default.temporaryDirectory.appending(path: "speech-\(UUID().uuidString).aiff")
    defer { try? FileManager.default.removeItem(at: file) }
    let say = Process()
    say.executableURL = URL(filePath: "/usr/bin/say")
    say.arguments = ["-v", voice, "-o", file.path(percentEncoded: false), text]
    try say.run()
    say.waitUntilExit()

    let transcriber = try await StreamTranscriber.make(speaker: .others, locale: Locale(identifier: locale), terms: terms, recording: recording)
    let collected = Task {
        var final: [String] = []
        for await heard in transcriber.heard where heard.isFinal && !heard.text.isEmpty { final.append(heard.text) }
        return final.joined(separator: " ")
    }
    let audio = try AVAudioFile(forReading: file)
    while audio.framePosition < audio.length {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096) else { break }
        try audio.read(into: buffer)
        if buffer.frameLength == 0 { break }
        transcriber.append(buffer)
    }
    await transcriber.finish()
    return await collected.value
}

private func words(_ text: String) -> Set<String> {
    Set(text.lowercased().split { !$0.isLetter }.map(String.init))
}

@Suite(.serialized, .disabled(if: ProcessInfo.processInfo.environment["STUDIO_CI"] != nil, "Needs this Mac's toolchains and speech models")) struct StreamTranscriberTests {
    @Test(.timeLimit(.minutes(5)))
    func englishSpeechBecomesText() async throws {
        let text = try await transcribe("The release is ready. Please review the pull request before Friday.", voice: "Samantha", locale: "en-US")
        #expect(words(text).isSuperset(of: ["release", "ready", "review", "request", "friday"]), "\(text)")
    }

    @Test(.timeLimit(.minutes(5)))
    func russianSpeechBecomesText() async throws {
        let text = try await transcribe("Релиз готов. Проверьте, пожалуйста, изменения до пятницы.", voice: "Milena", locale: "ru-RU")
        #expect(words(text).isSuperset(of: ["релиз", "готов", "пятницы"]), "\(text)")
    }

    /// The glossary's terms go to the analyzer, which still hears the rest.
    @Test(.timeLimit(.minutes(5)))
    func aGlossaryIsTaken() async throws {
        let text = try await transcribe("Релиз готов. Проверьте, пожалуйста, изменения до пятницы.", voice: "Milena", locale: "ru-RU", terms: ["Kubernetes", "ai-da"])
        #expect(words(text).isSuperset(of: ["релиз", "готов"]), "\(text)")
    }
}

extension StreamTranscriberTests {
    /// What is heard is kept as AAC beside the transcript, as long as the speech.
    @Test(.timeLimit(.minutes(5)))
    func theAudioIsKept() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "kept-\(UUID().uuidString.prefix(6))/others.m4a")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try await transcribe("The release is ready.", voice: "Samantha", locale: "en-US", recording: file)
        #expect(words(text).contains("release"), "\(text)")
        let kept = try AVAudioFile(forReading: file)
        let seconds = Double(kept.length) / kept.fileFormat.sampleRate
        #expect(seconds > 0.8 && seconds < 5, "\(seconds)")
    }
}

@Suite struct GlossaryTests {
    @Test func termsAndCorrections() {
        let glossary = Glossary("""
            # products
            Kubernetes: кубер нетис, кубернетис
            AI Studio
            Kubernetes
            ai-da: айда, ай да

            """)
        #expect(glossary.terms == ["Kubernetes", "AI Studio", "ai-da"])
        #expect(glossary.apply(to: "Разверни в Кубер Нетис, айда!") == "Разверни в Kubernetes, ai-da!")
        // Whole words only: a correction inside a word is left alone.
        #expect(glossary.apply(to: "найдаля") == "найдаля")
        #expect(glossary.apply(to: "ай да молодец") == "ai-da молодец")
        #expect(Glossary("").isEmpty && Glossary("\n# only a comment").isEmpty)
    }
}

@Suite struct CallDetectorTests {
    @Test func theCallAppIsNamed() {
        #expect(CallDetector.callApp(amongTakingInput: ["com.google.Chrome.helper", "us.zoom.xos"]) == "Zoom")
        #expect(CallDetector.callApp(amongTakingInput: ["com.google.Chrome.helper"]) == "Google Chrome")
        #expect(CallDetector.callApp(amongTakingInput: ["com.apple.VoiceMemos"]) == nil)
        #expect(CallDetector.callApp(amongTakingInput: []) == nil)
    }

    /// Asking Core Audio works on this Mac; nothing here takes the microphone, so nothing of ours is listed.
    @Test func coreAudioAnswers() {
        let taking = CallDetector.takingInput()
        #expect(!taking.contains { $0.hasPrefix("tech.ai-da") })
    }
}
