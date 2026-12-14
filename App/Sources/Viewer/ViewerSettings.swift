import SwiftUI
import HerdrKit

/// Settings → File viewer: nothing is installed for the viewer. The one
/// optional step is a note that tells Claude Code how to put a file on this
/// screen (by stamping its terminal with a "herdr.show" label, using `hc`).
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
                    Text(allNoted ? "Update the note for Claude Code" : "Tell Claude Code how to show files")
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
            Text("Tap a file path in a terminal or chat to view the file here; that needs no setup. For an agent to open a file on this screen by itself, it has to know how: this adds a short note to ~/.claude/CLAUDE.md on each connected machine. Nothing else is installed.")
        }
    }

    private func text(for m: AppStore) -> String {
        guard m.phase == .connected else { return "Not connected" }
        switch noted[m.fleetKey] {
        case true?: return "Claude Code knows"
        case false?: return "No note"
        case nil: return "Checking…"
        }
    }

    private func refresh() async {
        for m in fleet.stores {
            guard m.phase == .connected else { noted[m.fleetKey] = nil; continue }
            let r = try? await m.exec(argv: ["sh", "-c", #"grep -q 'herdr-show:start' "$HOME/.claude/CLAUDE.md" 2>/dev/null"#], cwd: nil, on: nil, timeout: 10, input: nil)
            if let r { noted[m.fleetKey] = r.code == 0 }
        }
    }

    /// The note for Claude Code, kept between markers so it can be replaced or removed.
    static let note = """
    <!-- herdr-show:start -->
    ## Showing files to the user (Herdr)
    The user works in Herdr (a Mac app, and an iPhone/iPad app where they can't open files themselves). Herdr has a file viewer for images, PDFs, Markdown, HTML, text and code. There are two ways to get a file in front of them.

    **1. Make it clickable.** Whenever you create or mention a file they may want to look at (a screenshot, figure, PDF, report, Markdown or HTML file), write its full absolute path on a line of its own, for example:

        /home/me/project/out/screenshot_2.png

    In Herdr a full path is a link: Cmd-click on the Mac, or a tap on the phone, opens that file in the viewer. A bare file name or a relative path is not clickable, so always give the absolute path (`realpath FILE` prints it). List several files as several lines. Don't wrap the path in quotes or brackets or end it with punctuation.

    **2. Open it for them.** To put one file on their screen right away, run this in your terminal (it needs `HC_TERMINAL_ID`, which Herdr sets):

        hc label "$HC_TERMINAL_ID" "herdr.show=$(date +%s):$$:$(realpath PATH_TO_FILE)"

    Use this for the main result they asked to see, not for every file you touch. One file per command. Still print the path as in 1.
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
                store.toast(add ? "Claude Code knows how to show files" : "Note removed",
                            body: add ? "On \(targets.map(\.machineTitle).joined(separator: ", ")). New agent sessions pick it up." : nil, level: "success")
            } else {
                error = failed.joined(separator: "\n")
            }
        }
    }
}
