import SwiftUI
import UIKit
import HerdrKit

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = "system"
    /// Off: machines go by the names given here. On: by what each calls itself.
    @AppStorage("machineOwnNames") private var ownNames = false
    @AppStorage("terminalFontSize") private var fontSize = 13.0
    @AppStorage("sidebarStyle") private var sidebarStyle = "over"
    @AppStorage("terminalAlwaysFit") private var alwaysFit = false
    @AppStorage("terminalScrollSpeed") private var scrollSpeed = 1.5
    @AppStorage("terminalTapOpensKeyboard") private var tapOpensKeyboard = false
    @AppStorage("composeAlwaysMic") private var alwaysMic = false
    @AppStorage("speechEngine") private var dictationEngine = "whisper"
    @State private var whisper = WhisperModel.shared
    @State private var editing: MachineConfig?
    @State private var confirmForget: MachineConfig?

    /// The Whisper model: fetch it ahead of the first dictation, or remove it.
    @ViewBuilder private var whisperRow: some View {
        switch whisper.state {
        case .missing:
            Button("Download the speech model (about 630 MB)") { Task { try? await whisper.load() } }
        case .downloading(let done):
            ProgressView(value: done) { Text("Downloading the speech model, \(Int(done * 100))%") }
        case .preparing:
            HStack { Text("Getting the speech model ready…"); Spacer(); ProgressView() }
        case .onDisk, .ready:
            HStack {
                Text("Speech model downloaded").foregroundStyle(HC.muted)
                Spacer()
                Button("Remove", role: .destructive) { whisper.remove() }
            }
        case .failed(let why):
            VStack(alignment: .leading, spacing: 6) {
                Text("The speech model could not be loaded: \(why)").font(HF.ui(13)).foregroundStyle(HC.blocked)
                Button("Try again") { Task { try? await whisper.load() } }
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Machines") {
                    ForEach(store.machines) { m in
                        HStack(spacing: 12) {
                            Image(systemName: "server.rack").foregroundStyle(HC.muted).frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.label).font(HF.ui(15.5, .medium)).foregroundStyle(HC.fg)
                                Text(verbatim: "\(m.user)@\(m.host):\(m.port)").font(HF.mono(11.5)).foregroundStyle(HC.dim)
                            }
                            Spacer()
                            if m.id == store.activeMachine?.id, fleet.stores.count > 1 {
                                Text("On screen").font(HF.ui(12)).foregroundStyle(HC.dim)
                            }
                            ConnectionDot(phase: phase(of: m))
                        }
                        .contentShape(.rect)
                        .onTapGesture { editing = m }
                        .swipeActions {
                            Button("Remove", role: .destructive) { store.removeMachine(m.id) }
                            if phase(of: m) == .connected {
                                Button("Disconnect") { (fleet.store(for: m.id) ?? store).disconnect() }.tint(HC.muted)
                            } else {
                                Button("Connect") { connect(m) }.tint(HC.accent)
                            }
                        }
                    }
                    Button { editing = MachineConfig(label: "", host: "", user: "") } label: {
                        Label("Add machine", systemImage: "plus")
                    }
                    Toggle("Use each machine's own name", isOn: $ownNames)
                    if store.phase == .connected {
                        Button("Disconnect", role: .destructive) { store.disconnect() }
                    } else if store.activeMachine != nil {
                        Button("Reconnect") { store.reconnect() }
                    }
                    if let m = store.activeMachine, let fp = store.hostKeyFingerprint(m) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Host key").font(HF.ui(13, .medium)).foregroundStyle(HC.muted)
                            Text(fp).font(HF.mono(11)).foregroundStyle(HC.fg).textSelection(.enabled).lineLimit(2)
                        }
                        Button("Forget host key", role: .destructive) { confirmForget = m }
                    }
                }
                .confirmationDialog("Forget the host key?", isPresented: Binding(get: { confirmForget != nil }, set: { if !$0 { confirmForget = nil } }),
                                    titleVisibility: .visible, presenting: confirmForget) { m in
                    Button("Forget", role: .destructive) { store.forgetHostKey(m); if store.phase != .connected { store.reconnect() } }
                } message: { m in
                    Text("Only after \(m.host) was reinstalled. The next key it presents will be trusted and pinned.")
                }

                NotificationSection()
                ViewerSection()

                Section("Appearance") {
                    Picker("Theme", selection: $appearance) {
                        Text("System").tag("system")
                        Text("Graphite (dark)").tag("dark")
                        Text("Paper (light)").tag("light")
                    }
                    Picker("Sidebar", selection: $sidebarStyle) {
                        Text("Over the terminal").tag("over")
                        Text("Beside the terminal").tag("beside")
                    }
                    Text("On iPad and wide iPhones. Over keeps the terminal at full width and slides the sidebar on top of it; Beside splits the screen between them.")
                        .font(HF.ui(12.5)).foregroundStyle(HC.dim)
                    VStack(alignment: .leading, spacing: 10) {
                        Stepper(value: $fontSize, in: 9...20, step: 1) {
                            HStack {
                                Text("Terminal text")
                                Spacer()
                                Text("\(Int(fontSize)) pt").foregroundStyle(HC.muted).monospacedDigit()
                            }
                        }
                        Text("The quick brown fox → 0123 {}[]")
                            .font(HF.mono(fontSize))
                            .foregroundStyle(HC.fg)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                    Toggle("Fit terminals to this screen", isOn: $alwaysFit)
                    Text(alwaysFit
                         ? "Every terminal is resized to this screen, so text is always shown at the size above. The program is resized on your computer too while you look at it here, and gets its size back when you leave."
                         : "Terminals keep the size they have on your computer and are shrunk to fit this screen, so text can look smaller than the size above. Pinch to zoom, or turn this on to always show text at that size.")
                        .font(HF.ui(12.5)).foregroundStyle(HC.dim)
                }

                ModSettingsView()

                Section("Terminal input") {
                    Stepper(value: $scrollSpeed, in: 0.5...8, step: 0.25) {
                        HStack {
                            Text("Scroll speed")
                            Spacer()
                            Text("\(scrollSpeed.formatted(.number.precision(.fractionLength(0...2))))×").foregroundStyle(HC.muted).monospacedDigit()
                        }
                    }
                    Toggle("Tap a terminal to open the keyboard", isOn: $tapOpensKeyboard)
                    Toggle("Start prompts with the mic", isOn: $alwaysMic)
                    Picker("Dictation", selection: $dictationEngine) {
                        Text("Whisper, on this device").tag("whisper")
                        Text("Apple, new engine").tag("modern")
                        Text("Apple, classic").tag("classic")
                    }
                    if dictationEngine == "whisper" { whisperRow }
                    Text("Scroll speed is how far a drag scrolls in full-screen programs such as Claude Code. With tap turned off, the keyboard only opens from the keyboard button. With the mic turned on, tapping Send prompt starts dictation instead of opening the keyboard. Both dictation engines run on this device; the new one is more accurate and downloads its language model the first time you use it.")
                        .font(HF.ui(12.5)).foregroundStyle(HC.dim)
                }

                Section("About") {
                    LabeledContent("Herdr for iOS", value: appVersion)
                    if let h = store.hello {
                        LabeledContent("Core", value: h.coreName)
                        LabeledContent("herdr-core", value: h.version)
                        LabeledContent("Core id", value: String(h.coreID.prefix(12)))
                    } else {
                        LabeledContent("Core", value: "Not connected")
                    }
                    NavigationLink("Licenses") { LicensesView() }
                }
            }
            .scrollContentBackground(.hidden)
            .background(HC.canvas)
            .font(HF.ui(15.5))
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } }
            }
            .sheet(item: $editing) { m in
                NavigationStack {
                    ScrollView { MachineForm(machine: m).padding(16) }
                        .background(HC.canvas)
                        .navigationTitle(m.host.isEmpty ? "Add machine" : m.label)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { editing = nil } } }
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    /// Every machine keeps its own connection; `store` is only the one on screen.
    private func phase(of m: MachineConfig) -> ConnectionPhase {
        fleet.store(for: m.id)?.phase ?? (m.id == store.activeMachine?.id ? store.phase : .idle)
    }

    private func connect(_ m: MachineConfig) {
        if let s = fleet.store(for: m.id) { s.connect(to: m) } else { store.connect(to: m) }
    }

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }
}

struct LicensesView: View {
    private struct Entry: Identifiable { var id: String { title }; var title: String; var text: String }

    private var entries: [Entry] {
        func file(_ name: String, _ ext: String) -> String? {
            Bundle.main.url(forResource: name, withExtension: ext).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
        func asset(_ name: String) -> String? {
            NSDataAsset(name: name).flatMap { String(data: $0.data, encoding: .utf8) }
        }
        return [
            file("OFL", "txt").map { Entry(title: "Geist (SIL OFL 1.1)", text: $0) },
            file("OFL-JetBrainsMono", "txt").map { Entry(title: "JetBrains Mono (SIL OFL 1.1)", text: $0) },
            file("LICENSE-SymbolsNerdFont", "txt").map { Entry(title: "Symbols Nerd Font (MIT)", text: $0) },
            asset("License-Lucide").map { Entry(title: "Lucide icons (ISC)", text: $0) },
            asset("License-LobeHub").map { Entry(title: "LobeHub icons (MIT)", text: $0) },
            Entry(title: "Brand marks", text: "Brand icons from Simple Icons (CC0 1.0). Agent and brand marks are trademarks of their owners."),
            Entry(title: "SwiftTerm (MIT)", text: "SwiftTerm by Miguel de Icaza. https://github.com/migueldeicaza/SwiftTerm"),
            Entry(title: "Citadel (MIT)", text: "Citadel by Orlandos. https://github.com/orlandos-nl/Citadel"),
        ].compactMap { $0 }
    }

    var body: some View {
        List(entries) { e in
            NavigationLink(e.title) {
                ScrollView {
                    Text(e.text).font(HF.mono(11.5)).foregroundStyle(HC.muted).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                .background(HC.canvas)
                .navigationTitle(e.title)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .scrollContentBackground(.hidden)
        .background(HC.canvas)
        .navigationTitle("Licenses")
    }
}
