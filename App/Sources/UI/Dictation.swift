import AVFoundation
import Observation
import Speech

/// Speech to text for the compose boxes. `text` is the transcript of the
/// current recording and keeps updating until the engine finishes.
///
/// Three engines, chosen in Settings → Terminal input → Dictation:
/// - "whisper": OpenAI's Whisper model run on the device (the default). The
///   text is rewritten every moment while you talk and settles when you stop.
/// - "modern": iOS 26's on-device `SpeechTranscriber`,
/// - "classic": the older `SFSpeechRecognizer`, also the fallback when the
///   modern one does not support the phone's language.
@MainActor @Observable
final class Dictation {
    private(set) var recording = false
    private(set) var text = ""
    private(set) var error: String?
    /// Whisper is still turning the recording into text (it finishes after you stop).
    private(set) var transcribing = false
    var busy: Bool { recording || transcribing }
    /// A line for the compose box while there is something to wait for.
    var status: String? {
        guard transcribing else { return nil }
        return WhisperModel.shared.note ?? (recording ? nil : "Transcribing…")
    }

    @ObservationIgnored private let engine = AVAudioEngine()
    /// Bumped on every start/cancel so a late result from an old recording is dropped.
    @ObservationIgnored private var generation = 0

    // Classic engine
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?

    // Modern engine
    @ObservationIgnored private var analyzer: SpeechAnalyzer?
    @ObservationIgnored private var input: AsyncStream<AnalyzerInput>.Continuation?
    @ObservationIgnored private var results: Task<Void, Never>?
    /// Text the modern engine has settled on; the rest of `text` may still change.
    @ObservationIgnored private var settled = ""

    // Whisper engine
    @ObservationIgnored private let samples = SampleBox()
    @ObservationIgnored private var whisper: Task<Void, Never>?

    private var choice: String { UserDefaults.standard.string(forKey: "speechEngine") ?? "whisper" }

    func start() {
        guard !busy else { return }
        generation += 1
        let gen = generation
        error = nil
        text = ""
        settled = ""
        recording = true
        let choice = choice
        Task {
            if choice == "whisper" {
                guard await Self.authorized(speech: false) else {
                    if gen == generation { fail("Allow the Microphone for Herdr in the Settings app.") }
                    return
                }
                guard gen == generation, recording else { return }
                do { try beginWhisper(gen) } catch {
                    if gen == generation { fail("Dictation could not start: \(error.localizedDescription)") }
                }
                return
            }
            var modern = choice != "classic"
            guard await Self.authorized(speech: !modern) else {
                if gen == generation { fail("Allow Microphone and Speech Recognition for Herdr in the Settings app.") }
                return
            }
            guard gen == generation, recording else { return }
            do {
                if modern {
                    // An unsupported language is not an error: use the classic engine.
                    if try await !beginModern(gen) { modern = false }
                }
                if !modern {
                    guard await Self.authorized(speech: true) else {
                        if gen == generation { fail("Allow Speech Recognition for Herdr in the Settings app.") }
                        return
                    }
                    guard gen == generation, recording else { return }
                    try beginClassic(gen)
                }
            } catch {
                if gen == generation { fail("Dictation could not start: \(error.localizedDescription)") }
            }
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
        input?.finish()
        input = nil
        if let analyzer {
            Task { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
        }
        Self.releaseAudio()
    }

    /// Stop and wait for the last words, so they can be sent.
    func finish() async {
        stop()
        await whisper?.value
    }

    /// Stop and ignore anything the engine says from here on.
    func cancel() {
        generation += 1
        // Go by the microphone itself, not only the flag, so nothing can leave it open.
        let wasRecording = recording || engine.isRunning
        recording = false
        if wasRecording {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            Self.releaseAudio()
        }
        request?.endAudio(); request = nil
        task?.cancel(); task = nil
        input?.finish(); input = nil
        results?.cancel(); results = nil
        whisper?.cancel(); whisper = nil
        transcribing = false
        samples.reset()
        if let analyzer {
            self.analyzer = nil
            Task { await analyzer.cancelAndFinishNow() }
        }
        text = ""
        settled = ""
    }

    private func fail(_ message: String) {
        cancel()
        error = message
    }

    // MARK: Whisper engine

    private func beginWhisper(_ gen: Int) throws {
        samples.reset()
        try Self.claimAudio(measuring: false)
        try Self.tap(engine.inputNode, into: samples)
        engine.prepare()
        try engine.start()
        transcribing = true
        whisper = Task { [weak self] in await self?.runWhisper(gen) }
        // Start fetching or loading the model right away, not at the first pass.
        Task { try? await WhisperModel.shared.load() }
    }

    /// Whisper has no streaming mode, so the recording so far is transcribed
    /// again and again while you talk. Once it passes 25 seconds, everything
    /// up to a pause is settled and dropped, which keeps each pass short.
    private func runWhisper(_ gen: Int) async {
        let rate = 16_000
        var covered = -1
        while gen == generation {
            let live = recording
            let all = samples.snapshot()
            do {
                if live, all.count > 25 * rate {
                    let cut = Self.quietest(in: all, from: 12 * rate, to: 22 * rate)
                    let head = try await WhisperModel.shared.transcribe(Array(all[..<cut]))
                    guard gen == generation else { return }
                    settled = Self.join(settled, head)
                    text = settled
                    samples.drop(cut)
                    covered = -1
                    continue
                }
                if all.count != covered, !live || all.count - max(covered, 0) >= rate / 2 {
                    let tail = Self.silent(all) ? "" : try await WhisperModel.shared.transcribe(all)
                    guard gen == generation else { return }
                    text = Self.join(settled, tail)
                    covered = all.count
                }
            } catch {
                if gen == generation, !(error is CancellationError) {
                    fail("Dictation failed: \(error.localizedDescription)")
                }
                return
            }
            if !live { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard gen == generation else { return }
        transcribing = false
        samples.reset()
    }

    private nonisolated static func join(_ a: String, _ b: String) -> String {
        a.isEmpty ? b : (b.isEmpty ? a : a + " " + b)
    }

    /// Whisper invents words for silence, so near-silent audio is not sent to it.
    private nonisolated static func silent(_ samples: [Float]) -> Bool {
        guard samples.count > 1600 else { return true }
        let energy = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        return energy.squareRoot() < 0.002
    }

    /// Start of the quietest 0.3 s in a range: the best place to cut between words.
    private nonisolated static func quietest(in samples: [Float], from: Int, to: Int) -> Int {
        let window = 4800, step = 1600
        var best = to, lowest = Float.greatestFiniteMagnitude
        var at = from
        while at + window <= min(to, samples.count) {
            var energy: Float = 0
            for i in at..<(at + window) { energy += samples[i] * samples[i] }
            if energy < lowest { lowest = energy; best = at + window / 2 }
            at += step
        }
        return min(best, samples.count)
    }

    // MARK: Modern engine

    /// False when the phone's language is not supported by `SpeechTranscriber`.
    private func beginModern(_ gen: Int) async throws -> Bool {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else { return false }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        // First use in a language downloads its model (system-managed, shared with other apps).
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await install.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { return false }
        guard gen == generation, recording else { return true }

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.start(inputSequence: stream)
        guard gen == generation, recording else {
            continuation.finish()
            await analyzer.cancelAndFinishNow()
            return true
        }
        self.analyzer = analyzer
        input = continuation
        results = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self, gen == self.generation else { return }
                    let piece = String(result.text.characters)
                    if result.isFinal {
                        self.settled += piece
                        self.text = self.settled.trimmingCharacters(in: .whitespaces)
                    } else {
                        self.text = (self.settled + piece).trimmingCharacters(in: .whitespaces)
                    }
                }
            } catch {
                guard let self, gen == self.generation else { return }
                if self.recording { self.fail("Dictation stopped: \(error.localizedDescription)") }
            }
            guard let self, gen == self.generation else { return }
            self.analyzer = nil
        }

        try Self.claimAudio()
        try Self.tap(engine.inputNode, converting: format, into: continuation)
        engine.prepare()
        try engine.start()
        return true
    }

    // MARK: Classic engine

    private func beginClassic(_ gen: Int) throws {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            throw Problem("Speech recognition is not available right now.")
        }
        try Self.claimAudio()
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

    struct Problem: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    // The callbacks below run on audio and recognizer threads, so they are
    // built outside the main actor and hop back explicitly.

    private nonisolated static func authorized(speech: Bool) async -> Bool {
        if speech {
            let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
            }
            guard ok else { return false }
        }
        return await AVAudioApplication.requestRecordPermission()
    }

    /// `measuring` turns off the system's gain control and noise handling,
    /// which Apple's recognizers expect; Whisper does better with them on.
    private nonisolated static func claimAudio(measuring: Bool = true) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: measuring ? .measurement : .default, options: [.duckOthers])
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private nonisolated static func releaseAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(.ambient, options: [.mixWithOthers])
    }

    private nonisolated static func tap(_ node: AVAudioInputNode, into request: SFSpeechAudioBufferRecognitionRequest) {
        node.removeTap(onBus: 0)
        node.installTap(onBus: 0, bufferSize: 1024, format: node.outputFormat(forBus: 0)) { buffer, _ in
            request.append(buffer)
        }
    }

    /// Collects the microphone as 16 kHz mono samples, the form Whisper takes.
    private nonisolated static func tap(_ node: AVAudioInputNode, into box: SampleBox) throws {
        let source = node.outputFormat(forBus: 0)
        guard source.sampleRate > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target) else {
            throw Problem("The microphone is not available.")
        }
        node.removeTap(onBus: 0)
        node.installTap(onBus: 0, bufferSize: 4096, format: source) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / source.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var fed = false
            var failure: NSError?
            converter.convert(to: out, error: &failure) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if failure == nil, out.frameLength > 0, let data = out.floatChannelData {
                box.append(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
            }
        }
    }

    /// Feeds the microphone to the analyzer, converted to the format its model wants.
    private nonisolated static func tap(_ node: AVAudioInputNode, converting target: AVAudioFormat,
                                        into continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        let source = node.outputFormat(forBus: 0)
        guard source.sampleRate > 0, let converter = AVAudioConverter(from: source, to: target) else {
            throw Problem("The microphone is not available.")
        }
        node.removeTap(onBus: 0)
        node.installTap(onBus: 0, bufferSize: 4096, format: source) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / source.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var fed = false
            var failure: NSError?
            converter.convert(to: out, error: &failure) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if failure == nil, out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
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
}
