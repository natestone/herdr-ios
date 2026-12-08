import SwiftUI
import HerdrKit

/// Start an agent (or shell): pick program, where, optional first task.
struct NewAgentSheet: View {
    @Environment(AppStore.self) private var current
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    var initialSpace: String?
    /// The machine it was started on, and the new terminal's address there.
    var onCreated: (AppStore, String) -> Void

    /// The machine picked with the chips; nil until one is tapped, meaning the one on screen.
    @State private var machine: ObjectIdentifier?
    @State private var browsing = false

    @State private var program = "claude"
    @State private var target: Target = .newFolder
    @State private var folder = ""
    @State private var task = ""
    @State private var busy = false
    @State private var error: String?
    @State private var showAllPrograms = false
    @FocusState private var focus: Field?

    enum Target: Hashable { case space(String), newFolder }
    enum Field { case folder, task }

    private static let featured = ["claude", "codex", "shell"]

    /// The machine the agent will start on.
    private var store: AppStore {
        fleet.stores.first { $0.fleetKey == machine } ?? current
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if fleet.stores.count > 1 {
                        SectionLabel(title: "Machine")
                        machineChips
                    }
                    SectionLabel(title: "Program")
                    programGrid
                    SectionLabel(title: "Where")
                    whereSection
                    if program != "shell" {
                        SectionLabel(title: "Task (optional)")
                        TextField("What should it work on?", text: $task, axis: .vertical)
                            .font(HF.ui(15.5))
                            .lineLimit(3...8)
                            .focused($focus, equals: .task)
                            .padding(14)
                            .herdrCard()
                    }
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(HF.ui(13.5)).foregroundStyle(HC.blocked)
                            .padding(.top, 14)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 30)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(HC.canvas)
            .navigationTitle("New agent")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $browsing) {
                FolderBrowser(store: store, start: folder.trimmingCharacters(in: .whitespaces).isEmpty ? store.home : expand(folder)) { picked in
                    folder = store.tildePath(picked)
                    target = .newFolder
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Once Start is pressed the box is already starting it: no take-backs.
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                        .disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button("Start", systemImage: "arrow.up") { start() }
                            .buttonStyle(.glassProminent)
                            .disabled(!canStart)
                    }
                }
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(busy)
        .presentationDragIndicator(.visible)
        .onAppear { pickDefaultTarget(preferring: initialSpace) }
    }

    private func pickDefaultTarget(preferring space: String?) {
        if let s = space ?? store.selectedSpaceID, store.spaces.contains(where: { $0.id == s }) { target = .space(s) }
        else if let s = store.spaces.first { target = .space(s.id) }
        else { target = .newFolder }
    }

    // MARK: Machine chips

    private var machineChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(fleet.stores, id: \.fleetKey) { s in
                    let sel = s === store
                    Button {
                        guard !sel else { return }
                        machine = s.fleetKey
                        folder = ""
                        error = nil
                        pickDefaultTarget(preferring: nil)
                    } label: {
                        HStack(spacing: 7) {
                            ConnectionDot(phase: s.phase)
                            Text(s.machineTitle).font(HF.ui(14, .medium)).foregroundStyle(HC.fg).lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 38)
                        .background(sel ? HC.selected : HC.background, in: .capsule)
                        .overlay(Capsule().strokeBorder(sel ? HC.accent : HC.border, lineWidth: sel ? 1.5 : 1))
                        .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(sel ? .isSelected : [])
                }
            }
            .padding(.vertical, 1)
        }
        .disabled(busy)
    }

    private var canStart: Bool {
        if busy || store.phase != .connected { return false }
        if case .newFolder = target { return !folder.trimmingCharacters(in: .whitespaces).isEmpty }
        return true
    }

    // MARK: Program grid

    private var programs: [ProgramInfo] {
        var list = Self.featured.compactMap { ProgramCatalog.info($0) }
        if showAllPrograms {
            list += ProgramCatalog.launchable.filter { !Self.featured.contains($0.key) }
        }
        return list
    }

    private var programGrid: some View {
        VStack(spacing: 10) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 10)], spacing: 10) {
                ForEach(programs, id: \.key) { p in
                    let sel = p.key == program
                    Button { program = p.key } label: {
                        VStack(spacing: 8) {
                            ProgramIcon(program: p.key, size: 26)
                            Text(p.key == "shell" ? "Shell" : p.name)
                                .font(HF.ui(13.5, .medium)).foregroundStyle(HC.fg).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, minHeight: 78)
                        .background(sel ? HC.selected : HC.background, in: .rect(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(sel ? HC.accent : HC.border, lineWidth: sel ? 1.5 : 1))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(sel ? .isSelected : [])
                }
            }
            if !showAllPrograms {
                Button { withAnimation(.smooth) { showAllPrograms = true } } label: {
                    Label("More agents", systemImage: "chevron.down").font(HF.ui(13.5, .medium))
                }
                .buttonStyle(.glass)
                .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: Where

    private var whereSection: some View {
        VStack(spacing: 0) {
            ForEach(store.spaces) { s in
                let name = store.spaceName(s)
                Button { target = .space(s.id) } label: {
                    HStack(spacing: 12) {
                        SpaceBadge(name: name.isEmpty ? "~" : name, colorKey: SpaceBadge.colorKey(for: s.id))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(name.isEmpty ? "~" : name).font(HF.ui(15.5, .medium)).foregroundStyle(HC.fg)
                            let path = store.tildePath(s.folder)
                            if path != (name.isEmpty ? "~" : name) {
                                Text(path).font(HF.ui(12.5)).foregroundStyle(HC.dim).lineLimit(1)
                            }
                        }
                        Spacer()
                        if target == .space(s.id) {
                            Image(systemName: "checkmark").font(.system(size: 14, weight: .bold)).foregroundStyle(HC.accent)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 52)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                Rectangle().fill(HC.border).frame(height: HM.hairline).padding(.leading, 48)
            }
            Button { target = .newFolder; focus = .folder } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder.badge.plus").font(.system(size: 15)).foregroundStyle(HC.muted).frame(width: 22)
                    Text("New space in a folder").font(HF.ui(15.5, .medium)).foregroundStyle(HC.fg)
                    Spacer()
                    if target == .newFolder {
                        Image(systemName: "checkmark").font(.system(size: 14, weight: .bold)).foregroundStyle(HC.accent)
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 50)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if target == .newFolder {
                HStack(spacing: 8) {
                    TextField("~/projects/my-app", text: $folder)
                        .font(HF.mono(14))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .folder)
                        .padding(12)
                        .background(HC.canvas, in: .rect(cornerRadius: 8))
                    Button { focus = nil; browsing = true } label: {
                        Label("Browse", systemImage: "folder").font(HF.ui(14, .medium))
                    }
                    .buttonStyle(.glass)
                    .disabled(store.phase != .connected)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
        .herdrCard()
    }

    // MARK: Start

    private func start() {
        let argv = ProgramCatalog.info(program)?.run
        let taskText = task.trimmingCharacters(in: .whitespacesAndNewlines)
        let t: String? = program == "shell" || taskText.isEmpty ? nil : taskText
        let store = store      // the machine picked now, whatever happens to the chips later
        busy = true
        error = nil
        Task {
            do {
                let addr: String
                switch target {
                case .space(let id):
                    addr = try await store.newTab(inSpace: id, argv: argv, task: t, name: nil)
                case .newFolder:
                    addr = try await store.newSpace(folder: expand(folder), argv: argv, task: t)
                }
                busy = false
                dismiss()
                if !addr.isEmpty { onCreated(store, addr) }
            } catch {
                busy = false
                self.error = error.localizedDescription
            }
        }
    }

    private func expand(_ path: String) -> String {
        let p = path.trimmingCharacters(in: .whitespaces)
        if p == "~" { return store.home }
        if p.hasPrefix("~/") { return store.home + p.dropFirst(1) }
        if !p.hasPrefix("/") { return store.home + "/" + p }
        return p
    }
}

/// Walks the folders on a machine so a new space can be pointed at one.
private struct FolderBrowser: View {
    var store: AppStore
    var start: String
    var onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var folders: [String] = []
    @State private var loading = true
    @State private var error: String?
    @State private var showHidden = false

    var body: some View {
        List {
            Section {
                if path != "/", !path.isEmpty {
                    Button { load((path as NSString).deletingLastPathComponent) } label: {
                        Label("Up one level", systemImage: "arrow.turn.left.up").foregroundStyle(HC.fg)
                    }
                }
                ForEach(visible, id: \.self) { name in
                    Button { load(path == "/" ? "/" + name : path + "/" + name) } label: {
                        HStack {
                            Label(name, systemImage: "folder").foregroundStyle(HC.fg)
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(HC.dim)
                        }
                        .contentShape(.rect)
                    }
                }
                if !loading, visible.isEmpty, error == nil {
                    Text("No folders in here").foregroundStyle(HC.muted)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(HC.blocked).font(HF.ui(13.5))
                }
            } header: {
                Text(verbatim: path.isEmpty ? "…" : store.tildePath(path)).font(HF.mono(12.5)).textCase(nil)
            }
            Section {
                Toggle("Show hidden folders", isOn: $showHidden)
            }
        }
        .overlay { if loading { ProgressView() } }
        .navigationTitle(store.machineTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Use this folder") { onPick(path); dismiss() }
                    .disabled(path.isEmpty)
            }
        }
        .task { if path.isEmpty { load(start) } }
    }

    private var visible: [String] { showHidden ? folders : folders.filter { !$0.hasPrefix(".") } }

    private func load(_ target: String) {
        loading = true
        error = nil
        Task {
            defer { loading = false }
            // Prints where it ended up, then one folder per line. -L so links to folders count.
            let script = #"cd "$1" 2>/dev/null || cd "$HOME" || exit 1; pwd; ls -1ApL 2>/dev/null | grep '/$' || true"#
            do {
                let r = try await store.exec(argv: ["sh", "-c", script, "sh", target], cwd: nil, on: nil, timeout: 15, input: nil)
                var lines = String(decoding: r.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
                guard r.code == 0, !lines.isEmpty else { error = "Couldn't read that folder."; return }
                path = lines.removeFirst()
                folders = lines.map { String($0.dropLast()) }
                    .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
