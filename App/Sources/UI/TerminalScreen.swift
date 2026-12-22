import SwiftUI
import HerdrKit

/// Full-screen terminal. The SwiftTerm view sits in `TerminalHost` and is never
/// rebuilt by store changes: everything that reads the store lives in small
/// sibling views (title, banners, observers, key bar).
struct TerminalScreen: View {
    let address: String
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var controller: TerminalController
    @AppStorage("terminalFontSize") private var fontSize = 13.0
    @AppStorage("terminalAlwaysFit") private var alwaysFit = false

    init(address: String) {
        self.address = address
        let size = UserDefaults.standard.object(forKey: "terminalFontSize") as? Double ?? 13
        let fit = UserDefaults.standard.bool(forKey: "terminalAlwaysFit")
        _controller = State(initialValue: TerminalController(address: address, fontSize: CGFloat(size), alwaysFit: fit))
    }

    var body: some View {
        TerminalHost(controller: controller)
            .background(Color(uiColor: .herdr("background")))
            .ignoresSafeArea(.container, edges: .horizontal)
            .overlay(alignment: .top) { TerminalBanner(controller: controller) }
            .safeAreaInset(edge: .bottom, spacing: 0) { TerminalBottomBar(controller: controller, address: address) }
            .background { TerminalObservers(controller: controller, address: address) }
            .onChange(of: fontSize) { _, v in controller.setFontSize(CGFloat(v)) }
            .onChange(of: alwaysFit) { _, v in controller.setAlwaysFit(v) }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { TerminalTitle(address: address) }
                ToolbarItem(placement: .topBarTrailing) { TerminalMenu(controller: controller, address: address) }
            }
            .onAppear {
                controller.onOpenLink = { [weak store] link in
                    guard let store else { return }
                    // A bare word is only a guess: the viewer opens if the file is really there.
                    FileViewer.shared.open(link, cwd: store.terminals[address]?.cwd, from: store)
                }
                controller.appear(store: store)
                store.visibleTerminal = address
                store.markSeen(address)
            }
            .onDisappear {
                controller.disappear()
                if store.visibleTerminal == address { store.visibleTerminal = nil }
            }
            .onChange(of: scenePhase) { _, p in
                controller.setSceneActive(p == .active)
                if p == .active { store.markSeen(address) }
            }
    }
}

/// Invisible: forwards store changes for this one terminal to the controller.
private struct TerminalObservers: View {
    let controller: TerminalController
    let address: String
    @Environment(AppStore.self) private var store

    var body: some View {
        let rec = store.terminals[address]
        let connected = store.phase == .connected
        Color.clear
            .onChange(of: connected) { _, c in controller.storeChanged(connected: c, record: store.terminals[address]) }
            .onChange(of: rec?.isLive) { _, _ in controller.storeChanged(connected: connected, record: rec) }
            .onChange(of: rec?.raw["pid"]) { _, _ in controller.storeChanged(connected: connected, record: rec) }
            .onChange(of: SizeKey(cols: rec?.cols ?? 0, rows: rec?.rows ?? 0)) { _, s in
                controller.recordSizeChanged(cols: s.cols, rows: s.rows)
            }
            .onChange(of: rec?.statusWord) { _, _ in store.markSeen(address) }
    }
    private struct SizeKey: Equatable { var cols: Int; var rows: Int }
}

// MARK: Title

/// The name of what is on screen. Tapping it lists the other terminals in the
/// same space, to switch without going back.
struct TerminalTitle: View {
    @Environment(AppStore.self) private var store
    @Environment(Navigator.self) private var nav
    let address: String
    @State private var switching = false

    var body: some View {
        Button { switching = true } label: {
            HStack(spacing: 8) {
                name
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HC.accent)
                    .frame(width: 26, height: 26)
                    .background(HC.accent.opacity(0.14), in: .circle)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("switch-terminal")
        .accessibilityHint("Shows the other terminals in this space")
        .sheet(isPresented: $switching) {
            SpaceSwitcher(address: address).environment(store).environment(nav)
        }
    }

    private var name: some View {
        let att = store.attention(of: address)
        let rec = store.terminals[address]
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                ProgramIcon(program: store.programKey(of: address), size: 16)
                Text(store.displayName(of: address))
                    .font(HF.ui(15.5, .semibold))
                    .foregroundStyle(HC.fg)
                    .lineLimit(1)
                StatusMark(attention: att, compact: true)
            }
            if let rec {
                Text("\(store.tildePath(rec.cwd)) · \(address)")
                    .font(HF.ui(11.5)).foregroundStyle(HC.dim).lineLimit(1)
            }
        }
        .frame(maxWidth: 230)
        .accessibilityElement(children: .combine)
    }
}

/// The terminals of one space, by tab. Picking one shows it in place of the current one.
struct SpaceSwitcher: View {
    let address: String
    @Environment(AppStore.self) private var store
    @Environment(Navigator.self) private var nav
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let space = store.space(of: address)
        let name = space.map { store.spaceName($0) } ?? ""
        NavigationStack {
            List {
                if let space {
                    // One list, in tab order: a tab usually holds one terminal, which already carries its name.
                    Section {
                        ForEach(space.tabs.flatMap { $0.panes.compactMap(\.terminal) }, id: \.self) { row($0) }
                    }
                    Section {
                        Button { go(.space(space.id)) } label: {
                            Label("All of \(name.isEmpty ? "~" : name)", systemImage: "rectangle.grid.1x2")
                        }
                        Button { dismiss(); nav.newAgentSpace = space.id; nav.showNewAgent = true } label: {
                            Label("New agent here", systemImage: "plus")
                        }
                    }
                } else {
                    // Not in the layout (a sub-agent, or a terminal started elsewhere): offer every terminal.
                    ForEach(store.terminals.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { row($0) }
                }
            }
            .navigationTitle(space == nil ? store.machineTitle : (name.isEmpty ? "~" : name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ addr: String) -> some View {
        let rec = store.terminals[addr]
        return Button { go(.terminal(addr)) } label: {
            HStack(spacing: 10) {
                ProgramIcon(program: store.programKey(of: addr), size: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.displayName(of: addr)).font(HF.ui(15.5, .medium)).foregroundStyle(HC.fg).lineLimit(1)
                    Text(store.tildePath(rec?.cwd ?? "")).font(HF.ui(12)).foregroundStyle(HC.dim).lineLimit(1)
                }
                Spacer(minLength: 6)
                StatusMark(attention: store.attention(of: addr))
                Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HC.accent).opacity(addr == address ? 1 : 0)
            }
            .frame(minHeight: 40)
            .contentShape(.rect)
        }
        .accessibilityIdentifier("switch-to-\(addr)")
    }

    private func go(_ route: Route) {
        dismiss()
        if route != .terminal(address) { nav.swap(route) }
    }
}

// MARK: Menu

private struct TerminalMenu: View {
    let controller: TerminalController
    let address: String
    @Environment(AppStore.self) private var store
    @State private var confirmKill = false

    var body: some View {
        Menu {
            Toggle(isOn: Binding(get: { controller.fitToPhone }, set: {
                if !$0 { controller.alwaysFit = false }   // this terminal only; the setting stays on
                controller.setFitToPhone($0)
            })) {
                Label("Fit to this screen", systemImage: "iphone")
            }
            Button("Reset zoom", systemImage: "arrow.up.left.and.down.right.magnifyingglass") { controller.viewport.resetZoom() }
            Divider()
            Button("Interrupt", systemImage: "stop.circle") { interrupt() }
            Button("Reload screen", systemImage: "arrow.clockwise") { controller.retry() }
            Button("Copy address", systemImage: "doc.on.doc") { UIPasteboard.general.string = address }
            Divider()
            Button("Kill terminal", systemImage: "xmark.octagon", role: .destructive) { confirmKill = true }
        } label: {
            Image(systemName: "ellipsis")
        }
        .confirmationDialog("Kill \(store.displayName(of: address))?", isPresented: $confirmKill, titleVisibility: .visible) {
            Button("Kill", role: .destructive) {
                Task {
                    do { try await store.kill(address) } catch { store.toast("Couldn't kill", body: error.localizedDescription, level: "error") }
                }
            }
        } message: {
            Text("The program stops on \(store.machineTitle).")
        }
    }

    private func interrupt() {
        Task {
            do { try await store.interrupt(address) } catch { controller.send([0x03]) }
        }
    }
}

// MARK: Banner

private struct TerminalBanner: View {
    let controller: TerminalController
    @Environment(AppStore.self) private var store

    var body: some View {
        Group {
            switch controller.phase {
            case .live:
                EmptyView()
            case .attaching:
                capsule { Spinner(color: HC.working, size: 13); Text("Attaching…") }
            case .restarting:
                capsule { Spinner(color: HC.working, size: 13); Text("Restarting…") }
            case .lost:
                capsule {
                    Spinner(color: HC.working, size: 13)
                    Text(store.phase == .connected ? "Reattaching…" : "Reconnecting to \(store.machineTitle)…")
                }
            case .ended(let reason):
                capsule {
                    Image(systemName: "stop.circle").foregroundStyle(HC.idle)
                    Text("Ended · \(reason)")
                    Button("Output") { controller.showHistory() }.buttonStyle(.glass).controlSize(.small)
                }
            case .failed(let msg):
                capsule {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(HC.blocked)
                    Text(msg).lineLimit(2)
                    Button("Retry") { controller.retry() }.buttonStyle(.glass).controlSize(.small)
                }
            }
        }
        .animation(.smooth, value: controller.phase)
    }

    private func capsule<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 9) { c() }
            .font(HF.ui(14, .medium))
            .foregroundStyle(HC.fg)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassEffect(.regular, in: .capsule)
            .padding(.top, 8)
            .padding(.horizontal, 16)
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

// MARK: Bottom bar (key bar / quick actions / compose)

private struct TerminalBottomBar: View {
    let controller: TerminalController
    let address: String
    @Environment(AppStore.self) private var store
    @State private var composing = false
    @State private var draft = ""
    @State private var sending = false
    @State private var confirmInterrupt = false
    @State private var dictation = Dictation()
    /// What was in the box when the current recording began; speech is added after it.
    @State private var dictationBase = ""
    @AppStorage("composeAlwaysMic") private var alwaysMic = false
    @FocusState private var composeFocused: Bool

    var body: some View {
        let rec = store.terminals[address]
        let isAgent = rec?.statusWord != nil || (ProgramCatalog.info(store.programKey(of: address))?.isAgent ?? false)
        let attention = store.attention(of: address)
        let blocked = attention == .blocked
        GlassEffectContainer(spacing: 8) {
            Group {
                if composing {
                    composeBar(isAgent: isAgent)
                } else if controller.keyboardVisible {
                    KeyBar(controller: controller)
                } else {
                    actions(isAgent: isAgent, blocked: blocked, working: attention == .working)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
        }
        // Fixed 44-pt controls: past this size the bar would push the terminal off-screen.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .confirmationDialog("Interrupt \(store.displayName(of: address))?", isPresented: $confirmInterrupt, titleVisibility: .visible) {
            Button("Interrupt", role: .destructive) { interrupt() }
        } message: {
            Text("Stops the agent's current turn.")
        }
        .animation(.smooth(duration: 0.25), value: composing)
        .animation(.smooth(duration: 0.25), value: controller.keyboardVisible)
        .onChange(of: dictation.text) { _, spoken in
            guard !spoken.isEmpty else { return }
            draft = dictationBase.isEmpty ? spoken : dictationBase + " " + spoken
        }
        .onChange(of: dictation.error) { _, message in
            if let message { store.toast("Dictation", body: message, level: "error") }
        }
        .onDisappear { dictation.cancel() }
    }

    private func startDictation() {
        dictationBase = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        composeFocused = false
        composing = true
        dictation.start()
    }

    private func micButton() -> some View {
        glassIcon(dictation.recording ? "stop.fill" : (dictation.transcribing ? "ellipsis" : "mic"),
                  label: dictation.recording ? "Stop dictation" : (dictation.transcribing ? "Transcribing" : "Dictate"),
                  tint: dictation.recording ? HC.blocked : nil) {
            if dictation.recording { dictation.stop() } else if !dictation.transcribing { startDictation() }
        }
    }

    // Keyboard hidden: big friendly actions. Interrupt sits on the far left,
    // away from Enter, and asks first (it's also in the … menu).
    private func actions(isAgent: Bool, blocked: Bool, working: Bool) -> some View {
        HStack(spacing: 8) {
            glassIcon("keyboard", label: "Show keyboard") { controller.showKeyboard() }
            if working {
                glassIcon("stop.fill", label: "Interrupt", tint: HC.blocked) { confirmInterrupt = true }
            }
            if isAgent {
                Button {
                    if alwaysMic { startDictation() } else { composing = true; composeFocused = true }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "text.bubble")
                        Text(blocked ? "Reply" : "Send prompt").lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .font(HF.ui(15, .medium))
                    .foregroundStyle(HC.muted)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .frame(maxWidth: .infinity)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .contentShape(.capsule)
                .glassEffect(.regular.interactive(), in: .capsule)
            } else {
                Spacer(minLength: 0)
            }
            if blocked {
                ForEach(quickReplies, id: \.key) { r in
                    glassText(r.key, label: r.label) { controller.send(r.key) }
                }
            }
            micButton()
            glassText("esc", label: "Escape") { controller.send([0x1b]) }
            glassIcon("return", label: "Enter") { controller.send([0x0d]) }
        }
    }

    /// Permission prompts: Claude Code and Codex show numbered menus
    /// ("1. Yes / 2. Yes, and don't ask again / 3. No (esc)"); others take y/n.
    private var quickReplies: [(key: String, label: String)] {
        switch store.programKey(of: address) {
        case "claude", "codex": [("1", "Option 1, yes"), ("2", "Option 2")]
        default: [("y", "Yes"), ("n", "No")]
        }
    }

    private func interrupt() {
        Task { do { try await store.interrupt(address) } catch { controller.send([0x03]) } }
    }

    private func composeBar(isAgent: Bool) -> some View {
        HStack(spacing: 8) {
            glassIcon("xmark", label: "Close") { dictation.cancel(); composing = false; composeFocused = false }
            TextField(isAgent ? "Message \(store.displayName(of: address))" : "Command", text: $draft, axis: .vertical)
                .font(HF.ui(15.5))
                .lineLimit(1...5)
                .focused($composeFocused)
                .textInputAutocapitalization(.sentences)
                .submitLabel(.send)
                .onSubmit(submit)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .glassEffect(.regular, in: .rect(cornerRadius: 22))
            micButton()
            Button(action: submit) {
                Image(systemName: "arrow.up").font(.system(size: 17, weight: .bold)).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(HC.accentFg)
            .contentShape(.circle)
            .glassEffect(.regular.tint(HC.accent).interactive(), in: .circle)
            .disabled(sending || (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !dictation.busy))
            .accessibilityLabel("Send")
        }
        .overlay(alignment: .top) { DictationNote(text: dictation.status) }
    }

    /// Keeps the draft until the text is delivered; on failure it stays in the
    /// field and a toast says so (the phone may be reconnecting).
    private func submit() {
        // Send always ends dictation, even when there is nothing to send yet;
        // words still being transcribed are waited for and sent too.
        if dictation.busy {
            Task {
                await dictation.finish()
                let spoken = dictation.text
                if !spoken.isEmpty { draft = dictationBase.isEmpty ? spoken : dictationBase + " " + spoken }
                dictation.cancel()
                submit()
            }
            return
        }
        dictation.cancel()
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        controller.reclaim()
        let isAgent = store.terminals[address]?.statusWord != nil
        sending = true
        Task {
            var sent = false
            if isAgent, (try? await store.send(address, text: text)) != nil { sent = true }
            if !sent, controller.phase == .live {
                controller.send(text); controller.send([0x0d]); sent = true
            }
            sending = false
            if sent {
                if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                store.toast("Not sent", body: "Not connected to \(store.machineTitle). Your text is still in the box.", level: "error")
            }
        }
    }

    private func glassIcon(_ symbol: String, label: String, tint: Color? = nil, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint ?? HC.fg)
        .contentShape(.circle)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(label)
    }

    private func glassText(_ t: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(HF.mono(14, .semibold)).frame(minWidth: 44, minHeight: 44).padding(.horizontal, 2)
        }
        .buttonStyle(.plain)
        .foregroundStyle(HC.fg)
        .contentShape(.capsule)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel(label)
    }
}

/// Glass key row above the software keyboard.
struct KeyBar: View {
    let controller: TerminalController

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    key("esc", label: "Escape") { controller.send([0x1b]) }
                    key("tab", label: "Tab") { controller.send([0x09]) }
                    toggle("ctrl", on: controller.ctrlLatched) { controller.ctrlLatched.toggle() }
                    toggle("alt", on: controller.altLatched) { controller.altLatched.toggle() }
                    symbol("arrow.left", label: "Left") { controller.arrow("D") }
                    symbol("arrow.up", label: "Up") { controller.arrow("A") }
                    symbol("arrow.down", label: "Down") { controller.arrow("B") }
                    symbol("arrow.right", label: "Right") { controller.arrow("C") }
                    key("^C", label: "Control C") { controller.send([0x03]) }
                    key("|", label: "Pipe") { controller.send("|") }
                    key("~", label: "Tilde") { controller.send("~") }
                    key("/", label: "Slash") { controller.send("/") }
                    key("-", label: "Dash") { controller.send("-") }
                    symbol("doc.on.clipboard", label: "Paste") { controller.paste() }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            symbol("keyboard.chevron.compact.down", label: "Hide keyboard") { controller.hideKeyboard() }
        }
    }

    private func key(_ t: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(HF.mono(14, .medium)).frame(minWidth: 40, minHeight: 38).padding(.horizontal, 4)
        }
        .buttonStyle(.plain)
        .foregroundStyle(HC.fg)
        .contentShape(.rect(cornerRadius: 10))
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 10))
        .accessibilityLabel(label)
    }

    private func toggle(_ t: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(HF.mono(14, on ? .bold : .medium)).frame(minWidth: 44, minHeight: 38).padding(.horizontal, 4)
        }
        .buttonStyle(.plain)
        .foregroundStyle(on ? HC.accentFg : HC.fg)
        .contentShape(.rect(cornerRadius: 10))
        .glassEffect(on ? .regular.tint(HC.accent).interactive() : .regular.interactive(), in: .rect(cornerRadius: 10))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func symbol(_ s: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: s).font(.system(size: 14, weight: .semibold)).frame(minWidth: 40, minHeight: 38)
        }
        .buttonStyle(.plain)
        .foregroundStyle(HC.fg)
        .contentShape(.rect(cornerRadius: 10))
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 10))
        .accessibilityLabel(label)
    }
}

/// A small line above a compose box while dictation has something to wait for.
struct DictationNote: View {
    let text: String?
    var body: some View {
        if let text {
            Text(text)
                .font(HF.ui(12.5)).foregroundStyle(HC.fg)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
                .offset(y: -38)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }
}
