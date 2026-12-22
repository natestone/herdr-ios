import SwiftUI
import HerdrKit

enum Route: Hashable {
    case space(String)
    case terminal(String)
}

/// Per-window navigation state. iPhone pushes onto `path`; iPad/landscape
/// selects in the sidebar and shows a detail stack.
@MainActor @Observable
final class Navigator {
    var path: [Route] = []
    var selection: Route?
    var split = false
    var showNewAgent = false
    var newAgentSpace: String?
    var showSettings = false
    var modSheet: ModInfo?
    /// The machine the path and selection belong to. Addresses repeat across
    /// machines ("t3" exists on each), so a route alone doesn't say which.
    var owner: ObjectIdentifier?

    /// Call before opening a route on `store`: routes from another machine are dropped.
    func use(_ store: AppStore) {
        guard owner != store.fleetKey else { return }
        if owner != nil { selection = nil; path = [] }
        owner = store.fleetKey
    }

    func open(_ r: Route) {
        if split {
            selection = r
            path = []
        } else {
            path.append(r)
        }
    }

    /// Show `r` in place of what is on screen, so Back still leads where it did.
    func swap(_ r: Route) {
        if split { selection = r; path = [] }
        else if path.isEmpty { path = [r] }
        else if path.dropLast().last == r { path.removeLast() }
        else { path[path.count - 1] = r }
    }

    /// Open a freshly created terminal: under its space on phone so Back goes somewhere sensible.
    func openNew(terminal: String) {
        if split { selection = .terminal(terminal); path = [] } else { path = [.terminal(terminal)] }
    }
}

struct MainView: View {
    @Environment(AppStore.self) private var store
    @Environment(Fleet.self) private var fleet
    @Environment(\.horizontalSizeClass) private var hsc
    @State private var nav = Navigator()
    @State private var viewer = FileViewer.shared
    /// A machine whose agents have no note about links yet, or an old one.
    @State private var noteOffer: NoteOffer?
    @State private var noteChecked: Set<ObjectIdentifier> = []

    struct NoteOffer { var machine: AppStore; var old: Bool; var key: String }

    /// Once per launch for each machine that connects: when its agents have
    /// not been told how to write links (or were told an older way), offer to
    /// write the note. Asked once per machine for each wording.
    private func offerNote() async {
        guard !AppStore.isDemoMode else { return }
        for m in fleet.stores where m.phase == .connected && !noteChecked.contains(m.fleetKey) {
            noteChecked.insert(m.fleetKey)
            let key = "agentNote.asked." + (m.pinnedID?.uuidString ?? "default")
            guard UserDefaults.standard.integer(forKey: key) < AgentNote.version,
                  let state = await AgentNote.state(on: m), state != .current else { continue }
            while noteOffer != nil { try? await Task.sleep(for: .seconds(1)) }
            noteOffer = NoteOffer(machine: m, old: state == .old, key: key)
        }
    }

    var body: some View {
        @Bindable var nav = nav
        Group {
            if hsc == .regular {
                SplitMain()
            } else {
                NavigationStack(path: $nav.path) {
                    HomeView()
                        .navigationDestination(for: Route.self) { RouteView(route: $0) }
                }
            }
        }
        .environment(nav)
        .onChange(of: hsc, initial: true) { _, v in
            nav.split = v == .regular
            // Carry the visible screen across a size-class change.
            if nav.split, let last = nav.path.last { nav.selection = last; nav.path = [] }
            else if !nav.split, let sel = nav.selection, nav.path.isEmpty { nav.path = [sel] }
        }
        .sheet(isPresented: $nav.showNewAgent) {
            NewAgentSheet(initialSpace: nav.newAgentSpace) { machine, addr in
                fleet.activate(machine)
                nav.use(machine)
                nav.openNew(terminal: addr)
            }
        }
        .sheet(isPresented: $nav.showSettings) { SettingsView() }
        // The file viewer: full screen on a phone, or when expanded on iPad
        // (where it is otherwise a panel over the trailing edge; see SplitMain).
        .fullScreenCover(isPresented: Binding(get: { viewer.item != nil && (hsc != .regular || viewer.expanded) }, set: { _ in })) {
            FileViewerView()
        }
        .sheet(item: $nav.modSheet) { mod in ModFullSheet(mod: mod) }
        .task(id: fleet.stores.map { "\($0.phase == .connected)" }.joined()) { await offerNote() }
        .alert(noteOffer.map { $0.old ? "Update the link instructions on \($0.machine.machineTitle)?" : "Tell agents on \($0.machine.machineTitle) how to write links?" } ?? "",
               isPresented: Binding(get: { noteOffer != nil }, set: { if !$0 { noteOffer = nil } }), presenting: noteOffer) { offer in
            Button(offer.old ? "Update" : "Write the note") {
                UserDefaults.standard.set(AgentNote.version, forKey: offer.key)
                Task {
                    if let problem = await AgentNote.write(add: true, on: offer.machine) {
                        store.toast("Note not written", body: "\(offer.machine.machineTitle): \(problem)", level: "error")
                    } else {
                        store.toast("Agents know how to write links", body: "On \(offer.machine.machineTitle). New agent sessions pick it up.", level: "success")
                    }
                }
            }
            Button("Not now", role: .cancel) { UserDefaults.standard.set(AgentNote.version, forKey: offer.key) }
        } message: { offer in
            Text(offer.old
                 ? "This machine has an older version of the note that tells agents how to write links you can tap. Agents following it may write links that don't open."
                 : "Agents on this machine haven't been told how to write links you can tap (web addresses, and machine:/path for files). This adds a short note to their instructions. You can also do it later in Settings → File viewer.")
        }
        .onChange(of: store.pendingOpen, initial: true) { _, a in
            guard let a else { return }
            store.pendingOpen = nil
            nav.use(store)
            nav.showNewAgent = false; nav.showSettings = false; nav.modSheet = nil
            if nav.split ? nav.selection != .terminal(a) : nav.path.last != .terminal(a) { nav.open(.terminal(a)) }
        }
        #if DEBUG
        .task(id: store.spaces.isEmpty) { debugOpen() }
        #endif
    }

    #if DEBUG
    /// Launch-time navigation for verification without taps:
    /// HERDR_DEBUG_OPEN=t1 | <space id> | <space name> | settings | new
    /// HERDR_DEBUG_OPEN_MOD=<mod> (full sheet of a mod)
    @State private var debugOpened = false
    private func debugOpen() {
        guard !debugOpened, !store.spaces.isEmpty else { return }
        let env = ProcessInfo.processInfo.environment
        debugOpened = true
        if let target = env["HERDR_DEBUG_OPEN"], !target.isEmpty {
            if target == "settings" { nav.showSettings = true }
            else if target == "new" { nav.showNewAgent = true }
            else if store.terminals[target] != nil { nav.open(.terminal(target)) }
            else if let s = store.spaces.first(where: { $0.id == target || store.spaceName($0) == target }) { nav.open(.space(s.id)) }
        }
        if let f = env["HERDR_DEBUG_VIEW"], !f.isEmpty {
            FileViewer.shared.debugShow(URL(fileURLWithPath: f), on: store)
        }
        if let m = env["HERDR_DEBUG_OPEN_MOD"], let mod = ModCatalog.all().first(where: { $0.name == m }) {
            nav.modSheet = mod
        }
    }
    #endif
}

struct RouteView: View {
    @Environment(AppStore.self) private var store
    var route: Route
    var body: some View {
        Group {
            switch route {
            case .space(let id): SpaceView(spaceID: id)
            case .terminal(let a): AgentScreen(address: a)
            }
        }
        // Again once the layout arrives, since a route can be on screen before its space is known.
        .task(id: store.spaces.count) { RecentSpaces.shared.note(route, on: store) }
    }
}

// MARK: iPad / landscape

private struct SplitMain: View {
    @Environment(Navigator.self) private var nav
    @Environment(AppStore.self) private var store
    @State private var visibility: NavigationSplitViewVisibility = .all
    @State private var viewer = FileViewer.shared
    /// "over": the sidebar slides over a full-width detail, so opening or
    /// closing it never resizes the terminal. "beside": the two share the width.
    @AppStorage("sidebarStyle") private var sidebarStyle = "over"

    var body: some View {
        @Bindable var nav = nav
        NavigationSplitView(columnVisibility: $visibility) {
            HomeView(sidebar: true)
                .navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 420)
        } detail: {
            NavigationStack(path: $nav.path) {
                Group {
                    if let sel = nav.selection {
                        RouteView(route: sel).id(DetailKey(machine: store.fleetKey, route: sel))
                    } else {
                        EmptyDetail()
                    }
                }
                .navigationDestination(for: Route.self) { RouteView(route: $0) }
            }
        }
        .modifier(SidebarStyle(over: sidebarStyle == "over"))
        // The file viewer slides over the trailing edge, so the terminal keeps its width.
        .overlay(alignment: .trailing) {
            if viewer.item != nil, !viewer.expanded {
                GeometryReader { geo in
                    FileViewerView(panel: true)
                        .frame(width: min(max(380, geo.size.width * 0.5), 720))
                        .overlay(alignment: .leading) { Rectangle().fill(HC.border).frame(width: HM.hairline) }
                        .shadow(color: .black.opacity(0.25), radius: 18, x: -4)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .transition(.move(edge: .trailing))
            }
        }
        .animation(.smooth(duration: 0.28), value: viewer.item != nil && !viewer.expanded)
        // Opening the sidebar puts the keyboard away, whoever had it (terminal, prompt box, chat).
        .onChange(of: visibility) { _, now in
            guard now != .detailOnly else { return }
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
    }
}

private struct SidebarStyle: ViewModifier {
    var over: Bool
    func body(content: Content) -> some View {
        if over {
            content.navigationSplitViewStyle(.prominentDetail)
        } else {
            content.navigationSplitViewStyle(.balanced)
        }
    }
}

/// The same address on two machines is two different screens.
private struct DetailKey: Hashable { var machine: ObjectIdentifier; var route: Route }

private struct EmptyDetail: View {
    @Environment(Navigator.self) private var nav
    @Environment(Fleet.self) private var fleet

    var body: some View {
        let recents = recents
        VStack(spacing: 14) {
            Image("HerdrMark").resizable().frame(width: 52, height: 52).clipShape(.rect(cornerRadius: 12)).opacity(0.9)
            Text(recents.isEmpty ? "Pick an agent or a space" : "Jump back in").font(HF.ui(17, .medium)).foregroundStyle(HC.muted)
            if !recents.isEmpty {
                VStack(spacing: 8) {
                    ForEach(recents, id: \.entry) { r in
                        Button { open(r) } label: {
                            HStack(spacing: 12) {
                                SpaceBadge(name: r.entry.name, colorKey: SpaceBadge.colorKey(for: r.spaceID ?? r.entry.space), size: 26)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(r.entry.name).font(HF.ui(15.5, .medium)).foregroundStyle(HC.fg).lineLimit(1)
                                    Text(subtitle(r)).font(HF.ui(12.5)).foregroundStyle(HC.dim).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                if r.spaceID == nil, case .connecting = r.store.phase { ProgressView().controlSize(.small) }
                                else { Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(HC.dim) }
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 54)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .herdrCard()
                        .disabled(r.spaceID == nil)
                        .opacity(r.spaceID == nil ? 0.55 : 1)
                    }
                }
                .frame(maxWidth: 360)
                .padding(.vertical, 4)
            }
            Button { nav.showNewAgent = true } label: { Label("New agent", systemImage: "plus") }
                .buttonStyle(.glass)
                .font(HF.ui(15, .medium))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(HC.canvas)
    }

    private struct Recent {
        var entry: RecentSpaces.Entry
        var store: AppStore
        /// The space as it is on the machine now; nil while it isn't connected or the space is gone.
        var spaceID: String?
    }

    /// Recent spaces whose machine is still saved, newest first.
    private var recents: [Recent] {
        RecentSpaces.shared.entries.compactMap { e in
            guard let store = fleet.stores.first(where: { $0.pinnedID == e.machine }) else { return nil }
            let space = store.spaces.first { $0.id == e.space && $0.folder == e.folder } ?? store.spaces.first { $0.folder == e.folder }
            return Recent(entry: e, store: store, spaceID: space?.id)
        }
    }

    private func subtitle(_ r: Recent) -> String {
        let place = fleet.stores.count > 1 ? r.store.machineTitle + " · " : ""
        if r.spaceID != nil { return place + r.store.tildePath(r.entry.folder) }
        switch r.store.phase {
        case .connected: return place + "No longer open"
        case .connecting: return place + "Connecting…"
        default: return place + "Not connected"
        }
    }

    private func open(_ r: Recent) {
        guard let id = r.spaceID else { return }
        fleet.activate(r.store)
        nav.use(r.store)
        nav.open(.space(id))
    }
}

// MARK: Home

struct HomeView: View {
    @Environment(Fleet.self) private var fleet
    @Environment(AppStore.self) private var store
    @Environment(Navigator.self) private var nav
    var sidebar = false

    var body: some View {
        let many = fleet.stores.count > 1
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                // Every machine, each with its own sessions; the one on screen is `store`.
                ForEach(fleet.stores, id: \.fleetKey) { machine in
                    MachineSection(showHeader: many).environment(machine)
                }
                ModCardsSection().id("mods")
                Color.clear.frame(height: 90)
            }
            .padding(.horizontal, 16)
        }
        #if DEBUG
        .task(id: store.spaces.count) {
            // HERDR_DEBUG_SCROLL=mods scrolls home to the mod cards (screenshots).
            guard ProcessInfo.processInfo.environment["HERDR_DEBUG_SCROLL"] == "mods", !store.spaces.isEmpty else { return }
            try? await Task.sleep(for: .seconds(1))
            proxy.scrollTo("mods", anchor: .top)
        }
        #endif
        }
        .scrollIndicators(.hidden)
        .background(sidebar ? HC.chrome : HC.canvas)
        .refreshable { for machine in fleet.stores { await machine.refresh() } }
        .navigationTitle(many ? "Herdr" : store.machineTitle)
        .toolbarTitleDisplayMode(sidebar ? .inline : .large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { nav.showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
            }
        }
        .safeAreaInset(edge: .bottom) { HomeBottomBar(model: HomeModel(store: store)) }
    }
}

/// One machine in the home list: its name and connection, then its agents
/// (Idle folded away by default), spaces and other terminals. The environment's
/// `AppStore` is this machine's, which may not be the one on screen.
private struct MachineSection: View {
    @Environment(Fleet.self) private var fleet
    @Environment(AppStore.self) private var store
    @Environment(Navigator.self) private var nav
    var showHeader: Bool
    @AppStorage("homeIdleCollapsed") private var idleCollapsed = true
    @State private var collapsed = false

    var body: some View {
        // One pass over the store's precomputed rows; grouping is O(n).
        let model = HomeModel(store: store)
        let current = fleet.current === store
        if showHeader { header(model) }
        if !(showHeader && collapsed) {
            if !(showHeader && store.phase == .connected) { ConnectionBanner() }
            if model.isEmpty {
                if showHeader {
                    if store.phase == .connected {
                        Text("No agents running").font(HF.ui(13.5)).foregroundStyle(HC.dim).padding(.horizontal, 6).padding(.top, 10)
                    }
                } else {
                    EmptyHome()
                }
            }
            ForEach(model.sections) { section in
                let idle = section.title == "Idle"
                if idle {
                    Button { withAnimation(.smooth(duration: 0.2)) { idleCollapsed.toggle() } } label: {
                        HStack(spacing: 0) {
                            SectionLabel(title: section.title, count: section.rows.count, tint: section.tint)
                            Image(systemName: idleCollapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(HC.dim)
                                .padding(.top, 12).padding(.trailing, 8)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(idleCollapsed ? "Shows idle agents" : "Hides idle agents")
                } else {
                    SectionLabel(title: section.title, count: section.rows.count, tint: section.tint)
                }
                if !(idle && idleCollapsed) {
                    CardList(items: section.rows, insetSeparator: 42) { item in
                        Button { open(.terminal(item.row.address)) } label: {
                            AgentRowView(row: item.row, indent: item.isChild)
                        }
                        .buttonStyle(RowButtonStyle(selected: current && nav.selection == .terminal(item.row.address)))
                        .contextMenu { AgentMenu(address: item.row.address) }
                    }
                }
            }
            if !model.spaces.isEmpty {
                SectionLabel(title: "Spaces", count: model.spaces.count)
                CardList(items: model.spaces, insetSeparator: 46) { s in
                    Button { open(.space(s.id)) } label: { SpaceRowView(item: s) }
                        .buttonStyle(RowButtonStyle(selected: current && nav.selection == .space(s.id)))
                }
            }
            if !model.others.isEmpty {
                SectionLabel(title: "Other terminals", count: model.others.count)
                CardList(items: model.others, insetSeparator: 42) { t in
                    Button { open(.terminal(t.address)) } label: { TerminalRowView(record: t) }
                        .buttonStyle(RowButtonStyle(selected: current && nav.selection == .terminal(t.address)))
                }
            }
        }
    }

    /// Opening a session on another machine puts that machine on screen.
    private func open(_ route: Route) {
        fleet.activate(store)
        nav.use(store)
        nav.open(route)
    }

    private func header(_ model: HomeModel) -> some View {
        HStack(spacing: 8) {
            Button { withAnimation(.smooth(duration: 0.2)) { collapsed.toggle() } } label: {
                HStack(spacing: 8) {
                    ConnectionDot(phase: store.phase)
                    Text(store.machineTitle).font(HF.ui(16.5, .semibold)).foregroundStyle(HC.fg).lineLimit(1)
                    if model.blocked > 0 {
                        Text("\(model.blocked) need\(model.blocked == 1 ? "s" : "") you")
                            .font(HF.ui(12, .semibold)).foregroundStyle(HC.blocked).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(HC.dim)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHint(collapsed ? "Shows this machine's sessions" : "Hides this machine's sessions")
        }
        .padding(.horizontal, 6)
        .padding(.top, 22)
        .padding(.bottom, 2)
    }
}

/// Precomputed, cheap view model for the home list. Built once per render
/// from the store's derived functions; rows are plain values.
struct HomeModel {
    struct Item: Identifiable { var id: String { row.address }; var row: AgentRow; var isChild: Bool }
    struct Section: Identifiable { var id: String { title }; var title: String; var tint: Color?; var rows: [Item] }
    struct SpaceItem: Identifiable, Hashable {
        var id: String; var name: String; var colorKey: String; var tabs: Int; var agents: Int
        var attention: Attention; var folder: String; var program: String?
    }

    var sections: [Section] = []
    var spaces: [SpaceItem] = []
    var others: [TerminalRecord] = []
    var blocked = 0
    var agents = 0
    var isEmpty: Bool { sections.isEmpty && spaces.isEmpty && others.isEmpty }

    @MainActor init(store: AppStore) {
        let rows = store.agentRows()
        agents = rows.count
        // Nest sub-agents under their parent (when the parent is listed).
        let present = Set(rows.map(\.address))
        var children: [String: [AgentRow]] = [:]
        for r in rows { if let p = r.parent, present.contains(p) { children[p, default: []].append(r) } }
        let groups: [(Attention, String, Color?)] = [(.blocked, "Needs you", HC.blocked), (.working, "Working", nil),
                                                     (.done, "Done", nil), (.idle, "Idle", nil)]
        for (att, title, tint) in groups {
            var items: [Item] = []
            for r in rows where (r.attention == att || (att == .idle && r.attention == .none)) {
                if let p = r.parent, present.contains(p) { continue }
                items.append(Item(row: r, isChild: false))
                for c in children[r.address] ?? [] { items.append(Item(row: c, isChild: true)) }
            }
            if att == .blocked { blocked = items.count }
            if !items.isEmpty { sections.append(Section(title: title, tint: tint, rows: items)) }
        }
        var agentsBySpace: [String: Int] = [:]
        for r in rows { if let s = r.spaceID { agentsBySpace[s, default: 0] += 1 } }
        spaces = store.spaces.map { s in
            let name = store.spaceName(s)
            let firstTerminal = s.tabs.lazy.flatMap(\.panes).compactMap(\.terminal).first
            return SpaceItem(id: s.id, name: name.isEmpty ? "~" : name, colorKey: SpaceBadge.colorKey(for: s.id),
                             tabs: s.tabs.count, agents: agentsBySpace[s.id] ?? 0,
                             attention: store.attention(ofSpace: s.id),
                             folder: store.tildePath(s.folder), program: firstTerminal.flatMap { store.programKey(of: $0) })
        }
        others = store.otherTerminals()
    }
}

struct RowButtonStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if selected || configuration.isPressed {
                    RoundedRectangle(cornerRadius: HM.rowRadius).fill(configuration.isPressed ? HC.hover : HC.selected)
                        .padding(.horizontal, -8).padding(.vertical, 2)
                }
            }
    }
}

struct SpaceRowView: View {
    var item: HomeModel.SpaceItem
    var body: some View {
        HStack(spacing: 12) {
            SpaceBadge(name: item.name, colorKey: item.colorKey)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).font(HF.ui(15.5, .medium)).foregroundStyle(HC.fg).lineLimit(1)
                Text(subtitle).font(HF.ui(12.5, relativeTo: .caption)).foregroundStyle(HC.dim).lineLimit(1)
            }
            Spacer(minLength: 6)
            StatusMark(attention: item.attention, compact: true)
            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(HC.dim)
        }
        .frame(minHeight: 52)
        .contentShape(.rect)
    }
    private var subtitle: String {
        var parts: [String] = []
        if !item.folder.isEmpty, item.folder != item.name { parts.append(item.folder) }
        if item.tabs > 0 { parts.append(item.tabs == 1 ? "1 tab" : "\(item.tabs) tabs") }
        if item.agents > 0 { parts.append(item.agents == 1 ? "1 agent" : "\(item.agents) agents") }
        if item.tabs == 0 { parts.append("No tabs") }
        return parts.joined(separator: " · ")
    }
}

struct TerminalRowView: View {
    @Environment(AppStore.self) private var store
    var record: TerminalRecord
    var body: some View {
        HStack(spacing: 10) {
            ProgramIcon(program: store.programKey(of: record.address), size: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.displayName(of: record.address)).font(HF.ui(15.5, .medium)).foregroundStyle(HC.fg).lineLimit(1)
                Text(store.tildePath(record.cwd)).font(HF.ui(12.5, relativeTo: .caption)).foregroundStyle(HC.dim).lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(record.address).font(HF.mono(11)).foregroundStyle(HC.dim)
        }
        .frame(minHeight: 50)
        .contentShape(.rect)
    }
}

struct AgentMenu: View {
    @Environment(AppStore.self) private var store
    var address: String
    var body: some View {
        Button("Interrupt", systemImage: "stop.circle", role: .destructive) { Task { try? await store.interrupt(address) } }
        Button("Copy address", systemImage: "doc.on.doc") { UIPasteboard.general.string = address }
    }
}

private struct EmptyHome: View {
    @Environment(AppStore.self) private var store
    @Environment(Navigator.self) private var nav
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack").font(.system(size: 34, weight: .light)).foregroundStyle(HC.dim)
            Text(store.phase == .connected ? "No agents running" : "Waiting for \(store.machineTitle)")
                .font(HF.ui(16, .medium)).foregroundStyle(HC.muted)
            if store.phase == .connected {
                Button { nav.showNewAgent = true } label: { Label("Start an agent", systemImage: "plus") }
                    .buttonStyle(.glass).font(HF.ui(15, .medium))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }
}

/// Shown above the lists while the connection isn't live.
struct ConnectionBanner: View {
    @Environment(AppStore.self) private var store
    var body: some View {
        switch store.phase {
        case .connected:
            EmptyView()
        case .connecting(let step):
            HStack(spacing: 10) {
                Spinner(color: HC.working, size: 13)
                Text(step.isEmpty ? "Reconnecting…" : "\(step)…").font(HF.ui(14, .medium)).foregroundStyle(HC.fg)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .herdrCard()
            .padding(.top, 8)
        case .failed(let msg):
            failed(msg)
        case .idle:
            failed("Disconnected")
        }
    }

    private func failed(_ msg: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.horizontal.circle").foregroundStyle(HC.blocked)
            Text(msg).font(HF.ui(14, .medium)).foregroundStyle(HC.fg).lineLimit(2)
            Spacer()
            Button("Retry") { store.reconnect() }.buttonStyle(.glass).font(HF.ui(14, .semibold))
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
        .herdrCard()
        .padding(.top, 8)
    }
}

/// Floating glass bar: machine status on the left, New agent on the right.
private struct HomeBottomBar: View {
    @Environment(AppStore.self) private var store
    @Environment(Navigator.self) private var nav
    var model: HomeModel
    @Namespace private var ns

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button { nav.showSettings = true } label: {
                    // Large text: drop the icon, then the name, then the agent count;
                    // "needs you" is the part worth keeping.
                    ViewThatFits(in: .horizontal) {
                        status(icon: true, name: true, count: true)
                        status(icon: false, name: true, count: true)
                        status(icon: false, name: false, count: true)
                        status(icon: false, name: false, count: model.blocked == 0)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
                }
                .accessibilityLabel("\(store.machineTitle), \(summary)\(model.blocked > 0 ? ", \(model.blocked) need\(model.blocked == 1 ? "s" : "") you" : "")")
                .buttonStyle(.plain)
                .contentShape(.capsule)
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("status", in: ns)

                Spacer(minLength: 0)

                Button { nav.newAgentSpace = nil; nav.showNewAgent = true } label: {
                    Image(systemName: "plus").font(.system(size: 20, weight: .semibold)).frame(width: 48, height: 48)
                }
                .buttonStyle(.plain)
                .foregroundStyle(HC.accentFg)
                .contentShape(.circle)
                .glassEffect(.regular.tint(HC.accent).interactive(), in: .circle)
                .glassEffectID("new", in: ns)
                .accessibilityLabel("New agent")
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private var summary: String {
        model.agents == 1 ? "1 agent" : "\(model.agents) agents"
    }

    private func status(icon: Bool, name: Bool, count: Bool) -> some View {
        HStack(spacing: 8) {
            ConnectionDot(phase: store.phase)
            if icon { Image(systemName: "server.rack").font(.system(size: 12, weight: .medium)).foregroundStyle(HC.muted) }
            if name { Text(store.machineTitle).font(HF.ui(14.5, .semibold)).foregroundStyle(HC.fg).lineLimit(1) }
            if count { Text(summary).font(HF.ui(13)).foregroundStyle(HC.muted).lineLimit(1) }
            if model.blocked > 0 {
                Text("\(count || name ? "· " : "")\(model.blocked) need\(model.blocked == 1 ? "s" : "") you")
                    .font(HF.ui(13, .medium)).foregroundStyle(HC.blocked).lineLimit(1)
            }
        }
        .fixedSize()
    }
}

// MARK: Mods

struct ModCardsSection: View {
    @Environment(Navigator.self) private var nav
    // Demo mode (screenshots) shows no mods: they'd read the builder's real data.
    private let mods = AppStore.isDemoMode ? [] : ModCatalog.all()

    var body: some View {
        if !mods.isEmpty {
            SectionLabel(title: "Mods", count: mods.count)
            VStack(spacing: 12) {
                ForEach(mods) { mod in
                    // The mod draws its own header (title, fold, expand ⤢); long-press
                    // the card for the full view too.
                    ModPanelView(mod: mod.name)
                        .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 300, alignment: .top)
                        .clipShape(.rect(cornerRadius: HM.cardRadius))
                        .contextMenu {
                            Button("Open \(mod.title)", systemImage: "arrow.up.left.and.arrow.down.right") { nav.modSheet = mod }
                        }
                    .herdrCard()
                }
            }
        }
    }
}

struct ModFullSheet: View {
    var mod: ModInfo
    var body: some View { ModSheetView(mod: mod.name) }
}
