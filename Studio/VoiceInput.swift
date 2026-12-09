import AppKit
import AVFoundation
import Observation
import Speech

/// Dictation into the chat: listens to the microphone and turns speech into text, on this Mac when the
/// language allows. Toggled by the microphone button or the Fn key.
///
/// The audio and the recognizer live in `SpeechCapture`, on a queue of their own: their callbacks come on
/// audio and Speech threads, and only plain text crosses to the main thread.
@MainActor
@Observable
final class VoiceInput {
    private(set) var isListening = false
    /// What was heard since listening started.
    private(set) var text = ""
    private(set) var errorMessage: String?

    @ObservationIgnored private let capture = SpeechCapture()
    @ObservationIgnored private var fnMonitor: Any?
    /// Bumped at each start, so a late word from an earlier session is dropped.
    @ObservationIgnored private var session = 0

    func toggle() {
        if isListening { stop() } else { start() }
    }

    func start() {
        guard !isListening else { return }
        errorMessage = nil
        text = ""
        isListening = true
        session += 1
        let current = session
        capture.start(locale: Self.locale) { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.session == current else { return }
                    switch event {
                    case .heard(let transcript):
                        self.text = transcript
                    case .finished:
                        self.isListening = false
                    case .failed(let message):
                        self.errorMessage = message
                        self.isListening = false
                    }
                }
            }
        }
    }

    func stop() {
        guard isListening else { return }
        isListening = false
        capture.stop()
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
}

/// The microphone and the recognizer, owned by one serial queue: started and stopped there, fed from the audio
/// thread, answered on a queue of its own. No Swift concurrency inside — only callbacks and queues.
final class SpeechCapture: @unchecked Sendable {
    enum Event: Sendable {
        case heard(String)
        case finished
        case failed(String)
    }

    private let queue = DispatchQueue(label: "tech.ai-da.studio.speech")
    private let results = OperationQueue()
    // Touched only on `queue`.
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var report: (@Sendable (Event) -> Void)?

    init() {
        results.maxConcurrentOperationCount = 1
        results.name = "tech.ai-da.studio.speech.results"
    }

    func start(locale: Locale, report: @escaping @Sendable (Event) -> Void) {
        Self.authorize { granted in
            self.queue.async {
                guard granted else {
                    report(.failed(String(localized: "Allow AI Studio to use the microphone and speech recognition in System Settings → Privacy & Security.")))
                    return
                }
                self.begin(locale: locale, report: report)
            }
        }
    }

    func stop() {
        queue.async { self.finish(reportingDone: true) }
    }

    /// On `queue`.
    private func begin(locale: Locale, report: @escaping @Sendable (Event) -> Void) {
        finish(reportingDone: false)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            report(.failed(String(localized: "Speech recognition isn’t available for this language right now.")))
            return
        }
        recognizer.queue = results
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            report(.failed(String(localized: "No microphone is available.")))
            return
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            report(.failed(error.localizedDescription))
            return
        }
        self.engine = engine
        self.request = request
        self.report = report
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            if let transcript = result?.bestTranscription.formattedString { report(.heard(transcript)) }
            if error != nil || result?.isFinal == true, let capture = self {
                capture.queue.async { capture.finish(reportingDone: true) }
            }
        }
    }

    /// On `queue`: stops the audio and the recognition, once.
    private func finish(reportingDone: Bool) {
        guard let engine else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.finish()
        let report = report
        self.engine = nil
        self.request = nil
        self.task = nil
        self.report = nil
        if reportingDone { report?(.finished) }
    }

    /// Speech recognition, then the microphone; the answer comes on any thread.
    private static func authorize(_ done: @escaping @Sendable (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else { return done(false) }
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: done(true)
            case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { done($0) }
            default: done(false)
            }
        }
    }
}
