import SwiftUI
import HerdrKit

/// Settings → File viewer: nothing is installed for the viewer. The one
/// optional step is a note that tells agents how to write links the person
/// can tap: web addresses, and machine:/path for files.
struct ViewerSection: View {
    @Environment(AppStore.self) private var store
    @Environment(Fleet.self) private var fleet
    @State private var noted: [ObjectIdentifier: Bool] = [:]
    @State private var busy = false
    @State private var error: String?

    private var connected: [AppStore] { fleet.stores.filter { $0.phase == .connected } }
    private var phases: String { fleet.stores.map { "\($0.phase)" }.joined(separator: "|") }
    private var allNoted: Bool { !connected.isEmpty && connected.allSatisfy { noted[$0.fleetKey] == true } }

    var body: some View {
        Section {
            ForEach(fleet.stores, id: \.fleetKey) { m in
                HStack {
                    Text(m.machineTitle).font(HF.ui(15.5)).foregroundStyle(HC.fg)
                    Spacer()
                    Text(text(for: m)).font(HF.ui(14)).foregroundStyle(noted[m.fleetKey] == true ? HC.done : HC.muted)
                }
            }
            Button { write(add: true) } label: {
                HStack {
                    Text(allNoted ? "Update the note for agents" : "Tell agents how to write links")
                    if busy { Spacer(); ProgressView() }
                }
            }
            .disabled(busy || connected.isEmpty)
            .task(id: phases) { await refresh() }
            if noted.values.contains(true) {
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
        case true?: return "Agents know"
        case false?: return "No note"
        case nil: return "Checking…"
        }
    }

    private func refresh() async {
        for m in fleet.stores {
            guard m.phase == .connected else { noted[m.fleetKey] = nil; continue }
            let r = try? await m.exec(argv: ["sh", "-c", #"grep -q 'Links the user can open' "$HOME/.claude/CLAUDE.md" 2>/dev/null"#], cwd: nil, on: nil, timeout: 10, input: nil)
            if let r { noted[m.fleetKey] = r.code == 0 }
        }
    }

    /// The note for Claude Code, kept between markers so it can be replaced or removed.
    static let note = """
    <!-- herdr-show:start -->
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

    private func write(add: Bool) {
        busy = true
        error = nil
        let targets = connected
        Task {
            var failed: [String] = []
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
                new = re.sub(r"\n*<!-- herdr-show:start -->.*?<!-- herdr-show:end -->\n*", "\n", old, flags=re.S).strip("\n")
                if sys.argv[1] == "add":
                    new = (new + "\n\n" if new else "") + note
                if new != old.strip("\n"):
                    os.makedirs(os.path.dirname(p), exist_ok=True)
                    open(p, "w").write(new + "\n" if new else "")
            """#
            for m in targets {
                do {
                    let r = try await m.exec(argv: ["python3", "-c", py, add ? "add" : "remove"], cwd: nil, on: nil, timeout: 20, input: Data(Self.note.utf8))
                    if r.code != 0 {
                        failed.append("\(m.machineTitle): \(String(decoding: r.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).suffix(200))")
                    }
                } catch {
                    failed.append("\(m.machineTitle): \(error.localizedDescription)")
                }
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
