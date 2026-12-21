import Foundation
import Observation
import HerdrKit

/// The file viewer: fetches a file from a machine over the connection the app
/// already has, keeps a copy in the caches folder, and says what to show.
///
/// Files get here three ways: a tapped link or path (terminal, chat), the
/// "herdr.show" label an agent sets on its terminal (the app hears it), and
/// a tapped "file is waiting" notification.
@MainActor @Observable
final class FileViewer {
    static let shared = FileViewer()

    enum State: Equatable {
        case loading(Double?)      // fraction fetched, once the size is known
        case ready(URL)
        case failed(String)
    }

    struct Item: Identifiable, Equatable {
        let id = UUID()
        /// The path as asked for; `remote` is the absolute one once known.
        var path: String
        var remote: String?
        var cwd: String?
        var line: Int?
        var machine: String
        var storeKey: ObjectIdentifier
        var state: State = .loading(nil)
        var bytes: Int = 0

        var name: String { ((remote ?? path) as NSString).lastPathComponent }
    }

    /// What is on screen; nil when the viewer is closed.
    private(set) var item: Item?
    /// Earlier files of this session, newest first, to flip back to.
    private(set) var history: [Item] = []
    /// iPad: full screen instead of the side panel.
    var expanded = false

    @ObservationIgnored private var stores: [ObjectIdentifier: AppStore] = [:]
    /// What each machine calls itself (`hostname -s`), asked once per launch.
    @ObservationIgnored private var hostNames: [ObjectIdentifier: String] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let root: URL

    static let maxBytes = 150 * 1024 * 1024
    private static let chunk = 2 * 1024 * 1024

    private init() {
        root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("viewer", isDirectory: true)
        try? FileManager.default.removeItem(at: root)      // copies never outlive a launch
    }

    /// Open `path` from `store`'s machine. `cwd` is where a relative path starts.
    /// `quiet`: for guesses (a tapped word that may be a path): only show the
    /// viewer if the file exists, and say nothing if it doesn't.
    func open(path: String, cwd: String? = nil, line: Int? = nil, on store: AppStore, quiet: Bool = false) {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        // Already showing it: don't flicker (the label plus its notification, a double tap).
        if let cur = item, cur.storeKey == store.fleetKey, cur.path == path || cur.remote == path {
            if case .failed = cur.state {} else { if let line { item?.line = line }; return }
        }
        stores[store.fleetKey] = store
        var next = Item(path: path, cwd: cwd.flatMap { $0.isEmpty ? nil : $0 }, line: line,
                        machine: store.machineTitle, storeKey: store.fleetKey)
        task?.cancel()
        if !quiet { present(next) }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.waitUntilConnected(store)
                let (remote, size) = try await self.stat(next, on: store)
                next.remote = remote
                next.bytes = size
                if quiet { self.present(next) } else { self.update(next) }
                let url = try await self.fetch(remote, size: size, id: next.id, on: store)
                next.state = .ready(url)
                self.update(next)
            } catch is CancellationError {
            } catch let e as Missing {
                if !quiet { next.state = .failed(e.message); self.update(next) }
            } catch {
                guard !Task.isCancelled else { return }
                if quiet, self.item?.id != next.id { return }
                next.state = .failed(error.localizedDescription)
                self.update(next)
            }
        }
    }

    /// A tapped "file is waiting" notification: the machine is named by its
    /// core id, and may still be connecting because the app just launched.
    func openFromPush(path: String, coreID: String, fleet: Fleet) {
        Task {
            var target: AppStore?
            for _ in 0..<60 {
                target = fleet.stores.first { $0.hello?.coreID == coreID && $0.phase == .connected }
                if target != nil { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            let store = target ?? fleet.current
            fleet.activate(store)
            open(path: path, on: store)
        }
    }

    #if DEBUG
    /// HERDR_DEBUG_VIEW=<file on this Mac>: show a local file, to look at the viewer in the simulator.
    func debugShow(_ url: URL, on store: AppStore) {
        var it = Item(path: url.path, machine: store.machineTitle, storeKey: store.fleetKey)
        it.remote = url.path
        it.state = .ready(url)
        item = it
    }
    #endif

    /// A link tapped inside the file on screen: relative paths start at that file's folder.
    func openLinked(_ link: TappedLink) {
        guard let cur = item, let store = stores[cur.storeKey] else { return }
        let base = cur.remote.map { ($0 as NSString).deletingLastPathComponent } ?? cur.cwd
        open(link, cwd: base, from: store)
    }

    func reload() {
        guard let cur = item, let store = stores[cur.storeKey] else { return }
        item = nil
        open(path: cur.remote ?? cur.path, cwd: cur.cwd, line: cur.line, on: store)
    }

    func show(_ earlier: Item) {
        guard let store = stores[earlier.storeKey] else { return }
        open(path: earlier.remote ?? earlier.path, cwd: earlier.cwd, line: earlier.line, on: store)
    }

    /// The machine a link names: by the label or address it was saved under,
    /// or by its own host name. `store` when none answers to it, since a link
    /// nearly always points at the machine it was printed on.
    func machine(named host: String, near store: AppStore) async -> AppStore {
        func short(_ s: String) -> String { String(s.lowercased().split(separator: ".").first ?? "") }
        let all = HerdrAppDelegate.fleet?.stores ?? [store]
        let want = short(host)
        let asked = host.lowercased()
        for s in all {
            let pinned = s.machines.first { $0.id == s.pinnedID }
            guard let c = pinned ?? (all.count == 1 ? s.machines.first : nil) else { continue }
            if c.host.lowercased() == asked || c.label.lowercased() == asked || short(c.label) == want { return s }
            let numeric = c.host.allSatisfy { $0.isNumber || $0 == "." || $0 == ":" }
            if !numeric, short(c.host) == want { return s }
        }
        if let known = hostNames[store.fleetKey], known == want { return store }
        for s in [store] + all.filter({ $0 !== store }) where hostNames[s.fleetKey] == nil && s.phase == .connected {
            if let r = try? await s.exec(argv: ["hostname", "-s"], cwd: nil, on: nil, timeout: 6, input: nil), r.code == 0 {
                hostNames[s.fleetKey] = short(String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if hostNames[s.fleetKey] == want { return s }
        }
        return all.first { hostNames[$0.fleetKey] == want } ?? store
    }

    func close() {
        task?.cancel()
        task = nil
        item = nil
        expanded = false
    }

    // MARK: State

    private func present(_ next: Item) {
        if let cur = item, cur.id != next.id, case .ready = cur.state { remember(cur) }
        item = next
    }

    private func update(_ next: Item) {
        guard item?.id == next.id else { return }
        item = next
    }

    private func remember(_ old: Item) {
        history.removeAll { $0.storeKey == old.storeKey && $0.remote == old.remote }
        history.insert(old, at: 0)
        if history.count > 8 { history.removeLast(history.count - 8) }
    }

    // MARK: Fetching

    private struct Missing: Error { var message: String }

    private func waitUntilConnected(_ store: AppStore) async throws {
        for _ in 0..<40 where store.phase != .connected {
            try await Task.sleep(for: .milliseconds(500))
        }
        guard store.phase == .connected else { throw Missing(message: "Not connected to \(store.machineTitle).") }
    }

    /// The file's absolute path and size, or `Missing`.
    private func stat(_ item: Item, on store: AppStore) async throws -> (String, Int) {
        let script = #"""
        p="$1"
        case "$p" in "~") p="$HOME";; "~/"*) p="$HOME/${p#\~/}";; esac
        [ -f "$p" ] || exit 3
        [ -r "$p" ] || exit 4
        d=$(dirname "$p"); b=$(basename "$p")
        cd "$d" || exit 3
        printf '%s/%s\n' "$(pwd -P)" "$b"
        wc -c < "$b"
        """#
        let r: ExecResult
        do {
            r = try await store.exec(argv: ["sh", "-c", script, "sh", item.path], cwd: item.cwd, on: nil, timeout: 15, input: nil)
        } catch {
            // A working folder that no longer exists fails the spawn: try from home.
            guard item.cwd != nil else { throw error }
            r = try await store.exec(argv: ["sh", "-c", script, "sh", item.path], cwd: nil, on: nil, timeout: 15, input: nil)
        }
        switch r.code {
        case 0: break
        case 3: throw Missing(message: "There is no file at \(item.path) on \(store.machineTitle).")
        case 4: throw Missing(message: "\(item.path) can't be read on \(store.machineTitle).")
        default: throw Missing(message: "Couldn't look at \(item.path) on \(store.machineTitle).")
        }
        let lines = String(decoding: r.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
        guard lines.count >= 2, let size = Int(lines[1].trimmingCharacters(in: .whitespaces)) else {
            throw Missing(message: "Couldn't look at \(item.path) on \(store.machineTitle).")
        }
        guard size <= Self.maxBytes else {
            throw Missing(message: "\(lines[0]) is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)), too big to view here.")
        }
        return (lines[0], size)
    }

    /// Copies the file down in pieces and returns where it landed.
    private func fetch(_ remote: String, size: Int, id: UUID, on store: AppStore) async throws -> URL {
        let dir = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent((remote as NSString).lastPathComponent)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        var got = 0
        var block = 0
        let per = Self.chunk / (1024 * 1024)
        while got < size {
            try Task.checkCancellation()
            let r = try await store.exec(argv: ["dd", "if=\(remote)", "bs=1048576", "skip=\(block)", "count=\(per)"],
                                         cwd: nil, on: nil, timeout: 60, input: nil)
            guard r.code == 0, !r.stdout.isEmpty else {
                throw Missing(message: "Reading \(remote) stopped part way.")
            }
            try out.write(contentsOf: r.stdout)
            got += r.stdout.count
            block += per
            if item?.id == id, size > Self.chunk { item?.state = .loading(min(1, Double(got) / Double(size))) }
        }
        return url
    }
}

/// Guesses whether a word is a file path, and splits off a `:line` suffix.
enum FilePathGuess {
    /// A tapped link that points at a file rather than the web. `guess` is
    /// true for inline code the chat made tappable because it reads as a path.
    static func file(from url: URL) -> (path: String, line: Int?, guess: Bool)? {
        // herdr-file://p/<path>: the path follows one slash, so relative ones stay relative.
        let guess = url.scheme == "herdr-file"
        let raw = guess ? String(url.path(percentEncoded: false).dropFirst())
            : url.isFileURL ? url.path
            : url.scheme == nil ? (url.absoluteString.removingPercentEncoding ?? url.absoluteString) : ""
        guard !raw.isEmpty else { return nil }
        if let hit = parse(raw) { return (hit.path, hit.line, guess) }
        return url.isFileURL ? (raw, nil, false) : nil
    }

    /// `src/app.py:42`, `~/notes.md`, `/tmp/plot.png`, `README.md`, `file:///x/y.pdf`.
    static func parse(_ raw: String) -> (path: String, line: Int?)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "`'\"()[]<>,;"))
        guard !s.isEmpty, s.count < 1024 else { return nil }
        if s.hasPrefix("file:") {
            guard let u = URL(string: s), !u.path.isEmpty else { return nil }
            return (u.path, nil)
        }
        if s.contains("://") || s.hasPrefix("mailto:") { return nil }
        var line: Int?
        // path:12 or path:12:5
        if let m = s.firstMatch(of: /^(.+?):(\d+)(?::\d+)?:?$/) {
            s = String(m.1)
            line = Int(m.2)
        }
        while s.hasSuffix(".") || s.hasSuffix(":") { s.removeLast() }
        guard !s.isEmpty, !s.hasSuffix("/") else { return nil }
        let name = (s as NSString).lastPathComponent
        let hasExtension = name.firstMatch(of: /.\.[A-Za-z0-9_+-]{1,12}$/) != nil
        let rooted = s.hasPrefix("/") || s.hasPrefix("~/") || s.hasPrefix("./") || s.hasPrefix("../")
        // A bare word needs an extension; a rooted or nested path is plausible without one.
        guard hasExtension || (rooted && s.contains("/") && s.count > 2) else { return nil }
        guard s.firstMatch(of: /^[\w@%+=:,.~\/ \-()\[\]{}#$&!]+$/) != nil else { return nil }
        return (s, line)
    }
}
