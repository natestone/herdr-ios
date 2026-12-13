import Foundation
import Observation
import WhisperKit

/// The on-device Whisper speech model: downloaded once (about 630 MB), kept
/// in Application Support and loaded on first use. Audio never leaves the
/// device.
@MainActor @Observable
final class WhisperModel {
    static let shared = WhisperModel()

    enum State: Equatable {
        case missing, downloading(Double), onDisk, preparing, ready, failed(String)
    }
    private(set) var state: State

    @ObservationIgnored private var kit: WhisperKit?
    @ObservationIgnored private var loading: Task<WhisperKit, Error>?

    private static let folderKey = "whisper.folder"
    /// The best model that runs well on recent phones; older ones get WhisperKit's pick.
    private static let preferred = "openai_whisper-large-v3-v20240930_626MB"

    private static var base: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("whisper", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var noBackup = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? noBackup.setResourceValues(values)
        return dir
    }

    /// The downloaded model, stored relative to `base` because the app's
    /// container path can change between installs.
    private static var folder: URL? {
        guard let rel = UserDefaults.standard.string(forKey: folderKey) else { return nil }
        let url = base.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private init() { state = Self.folder == nil ? .missing : .onDisk }

    /// What the compose box shows while the model isn't ready yet.
    var note: String? {
        switch state {
        case .downloading(let p): "Downloading the speech model, \(Int(p * 100))%. Keep talking."
        case .preparing: "Getting the speech model ready…"
        default: nil
        }
    }

    /// Downloads (first time) and loads the model. Safe to call repeatedly.
    @discardableResult
    func load() async throws -> WhisperKit {
        if let kit { return kit }
        if let loading { return try await loading.value }
        let task = Task { () throws -> WhisperKit in
            var folder = Self.folder
            if folder == nil {
                state = .downloading(0)
                let support = await WhisperKit.recommendedRemoteModels(downloadBase: Self.base)
                let name = support.supported.contains(Self.preferred) && !support.disabled.contains(Self.preferred)
                    ? Self.preferred : support.default
                let url = try await WhisperKit.download(variant: name, downloadBase: Self.base) { progress in
                    let done = progress.fractionCompleted
                    Task { @MainActor in WhisperModel.shared.downloaded(done) }
                }
                let basePath = Self.base.standardizedFileURL.path, path = url.standardizedFileURL.path
                if path.hasPrefix(basePath) {
                    UserDefaults.standard.set(String(path.dropFirst(basePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                                              forKey: Self.folderKey)
                }
                folder = url
            }
            state = .preparing
            let config = WhisperKitConfig(downloadBase: Self.base, modelFolder: folder!.path, tokenizerFolder: Self.base,
                                          verbose: false, load: true, download: false)
            return try await WhisperKit(config)
        }
        loading = task
        do {
            let ready = try await task.value
            kit = ready
            loading = nil
            state = .ready
            return ready
        } catch {
            loading = nil
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    private func downloaded(_ fraction: Double) {
        if case .downloading(let now) = state, fraction > now { state = .downloading(fraction) }
    }

    /// 16 kHz mono samples in, text out.
    func transcribe(_ samples: [Float]) async throws -> String {
        let kit = try await load()
        let options = DecodingOptions(language: Locale.current.language.languageCode?.identifier ?? "en",
                                      skipSpecialTokens: true, withoutTimestamps: true)
        let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
        let text = results.map(\.text).joined(separator: " ")
        // Whisper writes sounds it can't transcribe as [BLANK_AUDIO], (music) and the like.
        return text.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Frees the model's memory and removes it from the device.
    func remove() {
        kit = nil
        loading?.cancel(); loading = nil
        if let folder = Self.folder { try? FileManager.default.removeItem(at: folder) }
        UserDefaults.standard.removeObject(forKey: Self.folderKey)
        state = .missing
    }
}

/// Microphone samples, filled on the audio thread and read on the main one.
final class SampleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func append(_ more: UnsafeBufferPointer<Float>) { lock.lock(); samples.append(contentsOf: more); lock.unlock() }
    func snapshot() -> [Float] { lock.lock(); defer { lock.unlock() }; return samples }
    func drop(_ count: Int) { lock.lock(); samples.removeFirst(min(count, samples.count)); lock.unlock() }
    func reset() { lock.lock(); samples.removeAll(); lock.unlock() }
}
