import SwiftUI
import HerdrKit

/// Settings → File viewer: installs `herdr-show` on the machines, the command
/// an agent runs to put a file on this screen.
struct ViewerSection: View {
    @Environment(AppStore.self) private var store
    @Environment(Fleet.self) private var fleet
    @AppStorage("viewerTellClaude") private var tellClaude = true
    @State private var installed: [ObjectIdentifier: Bool] = [:]
    @State private var busy = false
    @State private var error: String?

    private var connected: [AppStore] { fleet.stores.filter { $0.phase == .connected } }
    private var phases: String { fleet.stores.map { "\($0.phase)" }.joined(separator: "|") }

    var body: some View {
        Section {
            ForEach(fleet.stores, id: \.fleetKey) { m in
                HStack {
                    Text(m.machineTitle).font(HF.ui(15.5)).foregroundStyle(HC.fg)
                    Spacer()
                    Text(text(for: m)).font(HF.ui(14)).foregroundStyle(installed[m.fleetKey] == true ? HC.done : HC.muted)
                }
            }
            Toggle("Tell Claude Code about it", isOn: $tellClaude)
            Button { install() } label: {
                HStack {
                    Text(installed.values.contains(true) ? "Install or update herdr-show" : "Install herdr-show")
                    if busy { Spacer(); ProgressView() }
                }
            }
            .disabled(busy || connected.isEmpty)
            .task(id: phases) { await refresh() }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(HC.blocked).font(HF.ui(13.5))
            }
        } header: {
            Text("File viewer")
        } footer: {
            Text("Tap a file path in a terminal or chat to view the file here. herdr-show is a small command for the machines: an agent runs \"herdr-show plot.png\" and the file opens on this screen. \"Tell Claude Code\" adds a short note about the command to ~/.claude/CLAUDE.md on each machine, and updating removes it again if you turn this off.")
        }
    }

    private func text(for m: AppStore) -> String {
        guard m.phase == .connected else { return "Not connected" }
        switch installed[m.fleetKey] {
        case true?: return "herdr-show installed"
        case false?: return "Not installed"
        case nil: return "Checking…"
        }
    }

    private func refresh() async {
        for m in fleet.stores {
            guard m.phase == .connected else { installed[m.fleetKey] = nil; continue }
            let r = try? await m.exec(argv: ["sh", "-c", #"[ -x "$HOME/.config/herdr-ios/herdr-show" ]"#], cwd: nil, on: nil, timeout: 10, input: nil)
            if let r { installed[m.fleetKey] = r.code == 0 }
        }
    }

    /// The note for Claude Code, kept between markers so it can be replaced or removed.
    private static let note = """
    <!-- herdr-show:start -->
    ## Showing files to the user (Herdr)
    The user often works from the Herdr app on a phone or tablet. To put a file in front of them, run `~/.local/bin/herdr-show <path>`: it opens that file in the app's viewer (images, PDFs, Markdown, HTML, text and code). Use it for figures and reports you produce and when they ask to see a file, not for every file you touch. One file per call.
    <!-- herdr-show:end -->
    """

    private func install() {
        guard let show = Bundle.main.url(forResource: "herdr-show", withExtension: "sh").flatMap({ try? Data(contentsOf: $0) }),
              let notifier = Bundle.main.url(forResource: "herdr-notify", withExtension: "py").flatMap({ try? Data(contentsOf: $0) }) else {
            error = "herdr-show is missing from the app."; return
        }
        busy = true
        error = nil
        let targets = connected
        let tell = tellClaude
        Task {
            var failed: [String] = []
            for m in targets {
                do {
                    try await sh(#"d="$HOME/.config/herdr-ios"; mkdir -p "$d" "$HOME/.local/bin" && chmod 700 "$d" && cat > "$d/herdr-show" && chmod 755 "$d/herdr-show" && ln -sf "$d/herdr-show" "$HOME/.local/bin/herdr-show""#, input: show, on: m)
                    // The notifier sends the "file is waiting" push; a newer copy is harmless where it isn't set up.
                    try await sh(#"d="$HOME/.config/herdr-ios"; cat > "$d/herdr-notify.py.new" && chmod 755 "$d/herdr-notify.py.new" && mv "$d/herdr-notify.py.new" "$d/herdr-notify.py""#, input: notifier, on: m)
                    // Replace the note between its markers, or drop it.
                    let py = #"""
                    import os, re, sys
                    p = os.path.expanduser("~/.claude/CLAUDE.md")
                    note = sys.stdin.read().strip()
                    old = open(p).read() if os.path.exists(p) else ""
                    new = re.sub(r"\n*<!-- herdr-show:start -->.*?<!-- herdr-show:end -->\n*", "\n", old, flags=re.S).strip("\n")
                    if sys.argv[1] == "add":
                        new = (new + "\n\n" if new else "") + note
                    if new != old.strip("\n"):
                        os.makedirs(os.path.dirname(p), exist_ok=True)
                        open(p, "w").write(new + "\n" if new else "")
                    """#
                    let r = try await m.exec(argv: ["python3", "-c", py, tell ? "add" : "remove"], cwd: nil, on: nil, timeout: 20, input: Data(Self.note.utf8))
                    if r.code != 0 {
                        failed.append("\(m.machineTitle): herdr-show is installed, but the note for Claude Code couldn't be written (\(String(decoding: r.stderr, as: UTF8.self).suffix(160)))")
                    }
                } catch {
                    failed.append("\(m.machineTitle): \(error.localizedDescription)")
                }
            }
            busy = false
            await refresh()
            if failed.isEmpty {
                store.toast("herdr-show is installed", body: "On \(targets.map(\.machineTitle).joined(separator: ", ")). New agent sessions will know about it.", level: "success")
            } else {
                error = failed.joined(separator: "\n")
            }
        }
    }

    private func sh(_ script: String, input: Data? = nil, on m: AppStore) async throws {
        let r = try await m.exec(argv: ["sh", "-c", script], cwd: nil, on: nil, timeout: 30, input: input)
        guard r.code == 0 else {
            let msg = String(decoding: r.stderr + r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw HerdrError(message: msg.isEmpty ? "exit \(r.code.map(String.init) ?? "signal")" : String(msg.suffix(300)))
        }
    }
}
