import AVFoundation
import Observation
import Speech

/// Speech to text for the compose box, using Apple's recognizer (on the
/// device where the language supports it). `text` is the transcript of the
/// current recording and keeps updating until the recognizer finishes.
@MainActor @Observable
final class Dictation {
    private(set) var recording = false
    private(set) var text = ""
    private(set) var error: String?

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    /// Bumped on every start/cancel so a late result from an old recording is dropped.
    @ObservationIgnored private var generation = 0

    func start() {
        guard !recording else { return }
        generation += 1
        let gen = generation
        error = nil
        text = ""
        recording = true
        Task {
            guard await Self.authorized() else {
                if gen == generation { fail("Allow Microphone and Speech Recognition for Herdr in the Settings app.") }
                return
            }
            guard gen == generation, recording else { return }
            do { try begin(gen) } catch { fail("Dictation could not start: \(error.localizedDescription)") }
        }
    }

    /// Stop listening; the transcript may still get its final update.
    func stop() {
        guard recording else { return }
        recording = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        request = nil
        Self.releaseAudio()
    }

    /// Stop and ignore anything the recognizer says from here on.
    func cancel() {
        generation += 1
        stop()
        task?.cancel()
        task = nil
        text = ""
    }

    private func fail(_ message: String) {
        error = message
        cancel()
    }

    private func begin(_ gen: Int) throws {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            throw NSError(domain: "Dictation", code: 1, userInfo: [NSLocalizedDescriptionKey: "Speech recognition is not available right now."])
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        Self.tap(engine.inputNode, into: req)
        engine.prepare()
        try engine.start()
        request = req
        task = Self.recognize(recognizer, req) { [weak self] transcript, finished in
            guard let self, gen == self.generation else { return }
            if let transcript { self.text = transcript }
            if finished { self.stop(); self.task = nil }
        }
    }

    // The callbacks below run on audio and recognizer threads, so they are
    // built outside the main actor and hop back explicitly.

    private nonisolated static func authorized() async -> Bool {
        let speech = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    private nonisolated static func tap(_ input: AVAudioInputNode, into request: SFSpeechAudioBufferRecognitionRequest) {
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
            request.append(buffer)
        }
    }

    private nonisolated static func recognize(_ recognizer: SFSpeechRecognizer, _ request: SFSpeechAudioBufferRecognitionRequest,
                                              _ update: @escaping @MainActor (String?, Bool) -> Void) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let transcript = result?.bestTranscription.formattedString
            let finished = error != nil || (result?.isFinal ?? false)
            Task { @MainActor in update(transcript, finished) }
        }
    }

    private nonisolated static func releaseAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(.ambient, options: [.mixWithOthers])
    }
}
