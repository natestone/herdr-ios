import SwiftUI
import HerdrKit

/// The note that tells agents how to write links the person can open. It is
/// kept between markers in each agent's standing instructions, so it can be
/// replaced when the wording changes, and it carries a version so a machine
/// still holding an older wording can be told apart.
enum AgentNote {
    /// Raise this whenever `text` changes: machines with a lower number show as out of date.
    static let version = 2

    enum State: Equatable { case current, old, missing }

    static let text = """
    <!-- herdr-show:start v\(version) -->
    ## Links the user can open (Herdr)
    The user reads your output in Herdr, on a Mac and on an iPhone or iPad. They can't browse this machine's files from there, but Herdr turns two kinds of text into links, which they open with a tap (Cmd-click on the Mac) when they want to:

    - A web page: its full address, starting with `https://` or `http://`.

          https://example.com/docs/page

    - A file on this machine: the machine's short host name, a colon, and the file's absolute path. Herdr fetches the file from that machine and shows it in its viewer (images, PDF, Markdown, HTML, text, code).

          my-mac:/Users/me/project/out/screenshot_2.png

      This prints one: `echo "$(hostname -s):$(realpath FILE)"`

    Rules:
    - Whenever you make or mention a file they may want to look at (a screenshot, figure, PDF, report, Markdown or HTML file, a log), give it as a file link. A bare file name, a relative path or `~/...` is not a link.
    - Put each link on a line of its own, with nothing after it. No quotes or brackets around it and no full stop at the end. Several files are several lines.
    - A link ends at the first space. For a file with spaces in its name, link to a copy without them.
    - For a page served from this machine, give an address another device can reach (this machine's host name or IP address), not `localhost` or `127.0.0.1`.
    - Don't open files or pages for them (no `open`, no browser launch) unless they ask. They read first and open what they choose.
    <!-- herdr-show:end -->
    """

    /// What `machine` has now, or nil when it could not be asked.
    static func state(on machine: AppStore) async -> State? {
        let script = #"""
        f="$HOME/.claude/CLAUDE.md"
        v=$(sed -n 's/.*herdr-show:start v\([0-9][0-9]*\).*/\1/p' "$f" 2>/dev/null | head -1)
        if [ -n "$v" ]; then echo "$v"; elif grep -q 'herdr-show:start' "$f" 2>/dev/null; then echo 0; else echo none; fi
        """#
        guard let r = try? await machine.exec(argv: ["sh", "-c", script], cwd: nil, on: nil, timeout: 10, input: nil), r.code == 0 else { return nil }
        let out = String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if out == "none" { return .missing }
        return (Int(out) ?? 0) >= version ? .current : .old
    }

    /// Writes the note (or removes it). Returns what went wrong, or nil.
    static func write(add: Bool, on machine: AppStore) async -> String? {
        // Replace the note between its markers, or drop it.
        let py = #"""
        import os, re, sys
        note = sys.stdin.read().strip()
        # Claude Code always; Codex and Gemini where they are installed.
        for name, always in (("~/.claude/CLAUDE.md", True), ("~/.codex/AGENTS.md", False), ("~/.gemini/GEMINI.md", False)):
            p = os.path.expanduser(name)
            if not always and not os.path.isdir(os.path.dirname(p)):
                continue
            old = open(p).read() if os.path.exists(p) else ""
            new = re.sub(r"\n*<!-- herdr-show:start[^>]*-->.*?<!-- herdr-show:end -->\n*", "\n", old, flags=re.S).strip("\n")
            if sys.argv[1] == "add":
                new = (new + "\n\n" if new else "") + note
            if new != old.strip("\n"):
                os.makedirs(os.path.dirname(p), exist_ok=True)
                open(p, "w").write(new + "\n" if new else "")
        """#
        do {
            let r = try await machine.exec(argv: ["python3", "-c", py, add ? "add" : "remove"], cwd: nil, on: nil, timeout: 20, input: Data(text.utf8))
            return r.code == 0 ? nil : String(String(decoding: r.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).suffix(200))
        } catch {
            return error.localizedDescription
        }
    }
}


/// Settings → File viewer: nothing is installed for the viewer. The one
/// optional step is a note that tells agents how to write links the person
/// can tap: web addresses, and machine:/path for files.
struct ViewerSection: View {
    @Environment(AppStore.self) private var store
    @Environment(Fleet.self) private var fleet
    @State private var noted: [ObjectIdentifier: AgentNote.State] = [:]
    @State private var busy = false
    @State private var error: String?

    private var connected: [AppStore] { fleet.stores.filter { $0.phase == .connected } }
    private var phases: String { fleet.stores.map { "\($0.phase)" }.joined(separator: "|") }
    private var allNoted: Bool { !connected.isEmpty && connected.allSatisfy { noted[$0.fleetKey] == .current } }
    private var anyOld: Bool { connected.contains { noted[$0.fleetKey] == .old } }

    var body: some View {
        Section {
            ForEach(fleet.stores, id: \.fleetKey) { m in
                HStack {
                    Text(m.machineTitle).font(HF.ui(15.5)).foregroundStyle(HC.fg)
                    Spacer()
                    Text(text(for: m)).font(HF.ui(14)).foregroundStyle(noted[m.fleetKey] == .current ? HC.done : (noted[m.fleetKey] == .old ? HC.blocked : HC.muted))
                }
            }
            Button { write(add: true) } label: {
                HStack {
                    Text(allNoted ? "Write the note again" : (anyOld ? "Update the note for agents" : "Tell agents how to write links"))
                    if busy { Spacer(); ProgressView() }
                }
            }
            .disabled(busy || connected.isEmpty)
            .task(id: phases) { await refresh() }
            if noted.values.contains(where: { $0 != .missing }) {
                Button("Remove the note", role: .destructive) { write(add: false) }
                    .disabled(busy || connected.isEmpty)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(HC.blocked).font(HF.ui(13.5))
            }
        } header: {
            Text("File viewer")
        } footer: {
            Text("Tap a web address to open it in the browser, or a file link (machine:/path) to fetch that file from its machine and view it here. Agents write links this way once they are told how: this adds a short note to the instructions of Claude Code, and of Codex and Gemini where they are installed, on each connected machine.")
        }
    }

    private func text(for m: AppStore) -> String {
        guard m.phase == .connected else { return "Not connected" }
        switch noted[m.fleetKey] {
        case .current?: return "Agents know"
        case .old?: return "Out of date"
        case .missing?: return "No note"
        case nil: return "Checking…"
        }
    }

    private func refresh() async {
        for m in fleet.stores {
            guard m.phase == .connected else { noted[m.fleetKey] = nil; continue }
            noted[m.fleetKey] = await AgentNote.state(on: m)
        }
    }

    private func write(add: Bool) {
        busy = true
        error = nil
        let targets = connected
        Task {
            var failed: [String] = []
            for m in targets {
                if let problem = await AgentNote.write(add: add, on: m) { failed.append("\(m.machineTitle): \(problem)") }
            }
            busy = false
            await refresh()
            if failed.isEmpty {
                store.toast(add ? "Agents know how to write links" : "Note removed",
                            body: add ? "On \(targets.map(\.machineTitle).joined(separator: ", ")). New agent sessions pick it up." : nil, level: "success")
            } else {
                error = failed.joined(separator: "\n")
            }
        }
    }
}
