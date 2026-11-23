import AppKit
import AVFoundation
import Observation
import Speech

/// Dictation into the chat: listens to the microphone and turns speech into text, on this Mac when the
/// language allows. Toggled by the microphone button or the Fn key.
@MainActor
@Observable
final class VoiceInput {
    private(set) var isListening = false
    /// What was heard since listening started.
    private(set) var text = ""
    private(set) var errorMessage: String?

    private let engine = AVAudioEngine()
    private var task: SFSpeechRecognitionTask?
    private var request: RequestBox?
    private var fnMonitor: Any?

    func toggle() {
        if isListening { stop() } else { Task { await start() } }
    }

    func start() async {
        guard !isListening else { return }
        errorMessage = nil
        guard await Self.authorize() else {
            errorMessage = String(localized: "Allow AI Studio to use the microphone and speech recognition in System Settings → Privacy & Security.")
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: Self.locale), recognizer.isAvailable else {
            errorMessage = String(localized: "Speech recognition isn’t available for this language right now.")
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        let box = RequestBox(request: request)
        let input = engine.inputNode
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0), block: Self.tap(appendingTo: box))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            errorMessage = error.localizedDescription
            return
        }
        self.request = box
        text = ""
        isListening = true
        task = Self.recognize(with: recognizer, request: request) { [weak self] transcript, isDone in
            guard let self else { return }
            if let transcript { text = transcript }
            if isDone { finishAudio() }
        }
    }

    func stop() {
        request?.request.endAudio()
        finishAudio()
    }

    /// Toggles listening when Fn is pressed while AI Studio is in front.
    func watchFnKey() {
        guard fnMonitor == nil else { return }
        fnMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            // keyCode 63 is Fn (🌐); react to it going down, not up.
            if event.keyCode == 63, event.modifierFlags.contains(.function) {
                MainActor.assumeIsolated { self?.toggle() }
            }
            return event
        }
    }

    func stopWatchingFnKey() {
        if let fnMonitor { NSEvent.removeMonitor(fnMonitor) }
        fnMonitor = nil
    }

    private func finishAudio() {
        guard isListening else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        task?.finish()
        task = nil
        request = nil
        isListening = false
    }

    // MARK: Off the main actor

    /// The recognition request, handed to the audio thread that feeds it.
    private final class RequestBox: @unchecked Sendable {
        let request: SFSpeechAudioBufferRecognitionRequest
        init(request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }
    }

    /// The first of the user's languages that speech recognition knows, else the current locale.
    private static var locale: Locale {
        let supported = SFSpeechRecognizer.supportedLocales()
        for identifier in Locale.preferredLanguages {
            let language = Locale(identifier: identifier).language.languageCode?.identifier
            if let match = supported.first(where: { $0.identifier == identifier })
                ?? supported.first(where: { $0.language.languageCode?.identifier == language && $0.region == Locale.current.region })
                ?? supported.first(where: { $0.language.languageCode?.identifier == language }) {
                return match
            }
        }
        return .current
    }

    /// Built outside the main actor: the audio engine calls it on its own thread.
    private nonisolated static func tap(appendingTo box: RequestBox) -> AVAudioNodeTapBlock {
        { buffer, _ in box.request.append(buffer) }
    }

    private nonisolated static func recognize(
        with recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        update: @escaping @MainActor (String?, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let transcript = result?.bestTranscription.formattedString
            let isDone = error != nil || (result?.isFinal ?? false)
            Task { @MainActor in update(transcript, isDone) }
        }
    }

    private nonisolated static func authorize() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }
}
