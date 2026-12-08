import SwiftUI
import UniformTypeIdentifiers
import HerdrKit

/// Settings → Notifications: permission, this device's push token, and the
/// notifier on every machine (install with your APNs key, test, status).
///
/// Each machine sends its own notifications, so each one needs the notifier.
struct NotificationSection: View {
    @Environment(AppStore.self) private var store
    @Environment(Fleet.self) private var fleet
    @State private var push = Push.shared
    @State private var notifier: [ObjectIdentifier: NotifierState] = [:]
    @State private var showSetup = false
    @State private var testing = false

    enum NotifierState: Equatable { case unknown, notInstalled, noKey, stopped, running }

    var body: some View {
        Section {
            row("Permission", value: permissionText, ok: push.authorization == .authorized)
            row("This device", value: push.token == nil ? "No push token yet" : "Ready", ok: push.token != nil)
            ForEach(fleet.stores, id: \.fleetKey) { m in
                row(m.machineTitle, value: text(for: m), ok: state(of: m) == .running && push.registered(on: m.activeMachine))
            }
            if push.authorization == .denied {
                Button("Allow in iOS Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                }
            } else if push.authorization == .notDetermined {
                Button("Allow notifications") { Task { await push.requestIfNeeded(); await uploadAll() } }
            }
            // The sheet and the task hang off this one row. On the Section they
            // would be applied to every row, and several copies of one sheet
            // dismiss each other the moment it opens.
            Button(running.isEmpty ? "Set up…" : "Set up or reinstall…") { showSetup = true }
                .disabled(connected.isEmpty)
                .sheet(isPresented: $showSetup, onDismiss: { Task { await refresh() } }) {
                    NotifierSetup(machines: fleet.stores, withKey: fleet.stores.filter { [.running, .stopped].contains(state(of: $0)) })
                }
                .task(id: phases) {
                    await push.refreshAuthorization()
                    await uploadAll()
                    await refresh()
                }
            if !running.isEmpty {
                Button { test() } label: {
                    HStack { Text("Send a test notification"); if testing { Spacer(); ProgressView() } }
                }
                .disabled(testing || push.token == nil)
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Each machine sends its own notifications: it pushes to Apple directly when an agent needs you or finishes, so they arrive even when Herdr is closed. That means every machine needs the notifier; Set up installs it on all the connected ones at once.")
        }
    }

    private var connected: [AppStore] { fleet.stores.filter { $0.phase == .connected } }
    private var running: [AppStore] { connected.filter { state(of: $0) == .running } }
    private var phases: String { fleet.stores.map { "\($0.phase)" }.joined(separator: "|") }
    private func state(of m: AppStore) -> NotifierState { notifier[m.fleetKey] ?? .unknown }

    private var permissionText: String {
        switch push.authorization {
        case .authorized, .provisional, .ephemeral: "Allowed"
        case .denied: "Off"
        default: "Not asked"
        }
    }

    private func text(for m: AppStore) -> String {
        guard m.phase == .connected else { return "Not connected" }
        switch state(of: m) {
        case .unknown: return "Checking…"
        case .notInstalled: return "Not set up"
        case .noKey: return "Needs an APNs key"
        case .stopped: return "Installed, not running"
        case .running: return push.registered(on: m.activeMachine) ? "Running" : "Running, device not registered"
        }
    }

    private func row(_ title: String, value: String, ok: Bool) -> some View {
        HStack {
            Text(title).font(HF.ui(15.5)).foregroundStyle(HC.fg)
            Spacer()
            Text(value).font(HF.ui(14)).foregroundStyle(ok ? HC.done : HC.muted).multilineTextAlignment(.trailing)
        }
    }

    private func uploadAll() async {
        for m in connected { await push.upload(to: m) }
    }

    private func refresh() async {
        let script = #"d="$HOME/.config/herdr-ios"; [ -f "$d/herdr-notify.py" ] || { echo none; exit 0; }; [ -f "$d/apns.json" ] || { echo nokey; exit 0; }; if systemctl --user is-active --quiet herdr-notify 2>/dev/null || pgrep -f herdr-notify.py >/dev/null; then echo running; else echo stopped; fi"#
        for m in fleet.stores {
            guard m.phase == .connected else { notifier[m.fleetKey] = .unknown; continue }
            guard let r = try? await m.exec(argv: ["sh", "-c", script], cwd: nil, on: nil, timeout: 10, input: nil) else { continue }
            switch String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) {
            case "running": notifier[m.fleetKey] = .running
            case "stopped": notifier[m.fleetKey] = .stopped
            case "nokey": notifier[m.fleetKey] = .noKey
            default: notifier[m.fleetKey] = .notInstalled
            }
        }
    }

    private func test() {
        testing = true
        let targets = running
        Task {
            var worked: [String] = []
            var failed: [String] = []
            for m in targets {
                await push.upload(to: m, force: true)
                let r = try? await m.exec(argv: ["sh", "-c", #"python3 "$HOME/.config/herdr-ios/herdr-notify.py" --test"#], cwd: nil, on: nil, timeout: 30, input: nil)
                if r?.code == 0 {
                    worked.append(m.machineTitle)
                } else {
                    let err = r.map { String(decoding: $0.stderr + $0.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "Not connected"
                    failed.append("\(m.machineTitle): \(err.suffix(320))")
                }
            }
            testing = false
            // One toast per outcome, so a machine that works isn't hidden by one that doesn't.
            if !worked.isEmpty {
                store.toast("Test sent from \(worked.joined(separator: ", "))", body: "It should arrive in a few seconds. Lock the device to see it as a notification.", level: "success")
            }
            for f in failed { store.toast("Test failed", body: f, level: "error", address: nil, duration: 20) }
        }
    }
}

/// Installs herdr-notify on the chosen machines with the person's APNs key.
private struct NotifierSetup: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// Every machine; only the connected ones can be installed on.
    var machines: [AppStore]
    /// Machines that already hold a key, to copy it from.
    var withKey: [AppStore]
    @State private var skipped: Set<ObjectIdentifier> = []
    @State private var keyID = ""
    @State private var teamID = Push.shared.teamID ?? ""
    @State private var keyPEM: String?
    @State private var keyName: String?
    @State private var picking = false
    @State private var step: String?
    @State private var error: String?

    private var targets: [AppStore] { machines.filter { $0.phase == .connected && !skipped.contains($0.fleetKey) } }
    private var cleanKeyID: String { keyID.filter { !$0.isWhitespace }.uppercased() }
    private var cleanTeamID: String { teamID.filter { !$0.isWhitespace }.uppercased() }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { picking = true } label: {
                        HStack {
                            Label(keyName ?? "Choose AuthKey_….p8", systemImage: "key")
                            Spacer()
                            if keyPEM != nil { Image(systemName: "checkmark").foregroundStyle(HC.done) }
                        }
                    }
                    Button { paste() } label: { Label("Paste the key's text", systemImage: "doc.on.clipboard") }
                    ForEach(withKey.filter { $0.phase == .connected }, id: \.fleetKey) { m in
                        Button { copyKey(from: m) } label: { Label("Use the key already on \(m.machineTitle)", systemImage: "arrow.down.doc") }
                    }
                    TextField("Key ID", text: $keyID)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .font(HF.mono(15))
                    TextField("Team ID", text: $teamID)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .font(HF.mono(15))
                } header: {
                    Text("APNs key")
                } footer: {
                    Text("Create one at developer.apple.com → Certificates, IDs & Profiles → Keys, with Apple Push Notifications service enabled. It's stored only on your machines (~/.config/herdr-ios, readable by you alone).")
                }
                Section {
                    ForEach(machines, id: \.fleetKey) { m in
                        Toggle(isOn: Binding(get: { m.phase == .connected && !skipped.contains(m.fleetKey) },
                                             set: { if $0 { skipped.remove(m.fleetKey) } else { skipped.insert(m.fleetKey) } })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.machineTitle)
                                if m.phase != .connected { Text("Not connected").font(HF.ui(12.5)).foregroundStyle(HC.dim) }
                            }
                        }
                        .disabled(m.phase != .connected || step != nil)
                    }
                } header: {
                    Text("Install on")
                } footer: {
                    Text("Every machine that runs agents needs it. A machine that isn't connected now can be set up later; it can reuse the key from one that has it.")
                }
                Section {
                    Button { install() } label: {
                        HStack {
                            Text(targets.count == 1 ? "Install on \(targets[0].machineTitle)" : "Install on \(targets.count) machines")
                            if let step { Spacer(); Text(step).foregroundStyle(HC.muted); ProgressView() }
                        }
                    }
                    .disabled(step != nil || missing != nil)
                    if let missing, step == nil {
                        Label(missing, systemImage: "info.circle").foregroundStyle(HC.muted).font(HF.ui(13.5))
                    }
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(HC.blocked).font(HF.ui(13.5))
                    }
                } footer: {
                    Text("Copies herdr-notify (a short Python script) to each machine, runs it as a service (launchd on a Mac, systemd on Linux), and sends a test notification.")
                }
            }
            .navigationTitle("Notifications")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
            .fileImporter(isPresented: $picking, allowedContentTypes: [UTType(filenameExtension: "p8") ?? .data, .data, .text]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let text = try? String(contentsOf: url, encoding: .utf8), text.contains("BEGIN PRIVATE KEY") else {
                    error = "That file isn't an APNs .p8 key."; return
                }
                keyPEM = text; keyName = url.lastPathComponent; error = nil
                // AuthKey_ABCDE12345.p8 names its key id.
                if keyID.isEmpty, let m = url.lastPathComponent.firstMatch(of: /AuthKey_([A-Z0-9]{10})/) { keyID = String(m.1) }
            }
        }
    }

    /// What still has to be filled in before Install can run, in plain words.
    private var missing: String? {
        var need: [String] = []
        if keyPEM == nil { need.append("the .p8 key") }
        if cleanKeyID.count != 10 { need.append("a 10-character Key ID" + (cleanKeyID.isEmpty ? "" : " (it has \(cleanKeyID.count))")) }
        if cleanTeamID.count != 10 { need.append("a 10-character Team ID" + (cleanTeamID.isEmpty ? "" : " (it has \(cleanTeamID.count))")) }
        if targets.isEmpty { need.append("a connected machine") }
        return need.isEmpty ? nil : "Still needed: " + need.joined(separator: ", ") + "."
    }

    private func paste() {
        guard let text = UIPasteboard.general.string, text.contains("BEGIN PRIVATE KEY") else {
            error = "The clipboard doesn't hold an APNs key. Copy the whole .p8 file's text, including the BEGIN and END lines."; return
        }
        keyPEM = text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        keyName = "Pasted key"; error = nil
    }

    private func copyKey(from m: AppStore) {
        error = nil
        Task {
            let script = #"d="$HOME/.config/herdr-ios"; cat "$d/apns.json" && printf '\n---KEY---\n' && cat "$d/AuthKey.p8""#
            guard let r = try? await m.exec(argv: ["sh", "-c", script], cwd: nil, on: nil, timeout: 15, input: nil), r.code == 0 else {
                error = "Couldn't read the key on \(m.machineTitle)."; return
            }
            let parts = String(decoding: r.stdout, as: UTF8.self).components(separatedBy: "\n---KEY---\n")
            guard parts.count == 2, parts[1].contains("BEGIN PRIVATE KEY"),
                  let cfg = try? JSONSerialization.jsonObject(with: Data(parts[0].utf8)) as? [String: Any] else {
                error = "The key on \(m.machineTitle) couldn't be read."; return
            }
            keyPEM = parts[1]; keyName = "Key from \(m.machineTitle)"
            if let k = cfg["key_id"] as? String { keyID = k }
            if let t = cfg["team_id"] as? String { teamID = t }
        }
    }

    private func install() {
        guard let keyPEM, let script = Bundle.main.url(forResource: "herdr-notify", withExtension: "py").flatMap({ try? Data(contentsOf: $0) }) else {
            error = "The notifier script is missing from the app."; return
        }
        error = nil
        let apns: [String: Any] = ["key_id": cleanKeyID, "team_id": cleanTeamID, "bundle_id": Bundle.main.bundleIdentifier ?? "",
                                   "key_path": "~/.config/herdr-ios/AuthKey.p8"]
        guard let service = Bundle.main.url(forResource: "install-service", withExtension: "sh").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }) else {
            error = "The service installer is missing from the app."; return
        }
        let targets = targets
        Task {
            var failed: [String] = []
            for m in targets {
                let name = m.machineTitle
                var at = "Install"
                func mark(_ s: String) { at = s; step = targets.count > 1 ? "\(name): \(s)" : s }
                do {
                    mark("Key")
                    try await put("AuthKey.p8", Data(keyPEM.utf8), mode: "600", on: m)
                    mark("Config")
                    try await put("apns.json", try JSONSerialization.data(withJSONObject: apns, options: [.prettyPrinted, .sortedKeys]), mode: "600", on: m)
                    mark("Script")
                    try await put("herdr-notify.py", script, mode: "755", on: m)
                    mark("Service")
                    // launchd on macOS, systemd on Linux, a background process otherwise.
                    try await sh(service, on: m)
                    mark("Test")
                    await Push.shared.upload(to: m, force: true)
                    try await sh(#"python3 "$HOME/.config/herdr-ios/herdr-notify.py" --test"#, on: m)
                } catch {
                    failed.append("\(name): \(at) failed: \(error.localizedDescription)")
                }
            }
            step = nil
            if failed.isEmpty {
                store.toast("Notifications are on", body: targets.count > 1 ? "A test notification from each machine is on its way." : "A test notification is on its way.", level: "success")
                dismiss()
            } else {
                self.error = failed.joined(separator: "\n")
            }
        }
    }

    private func put(_ name: String, _ data: Data, mode: String, on m: AppStore) async throws {
        try await sh(#"d="$HOME/.config/herdr-ios"; mkdir -p "$d" && chmod 700 "$d" && cat > "$d/$1" && chmod "$2" "$d/$1""#, args: [name, mode], input: data, on: m)
    }

    private func sh(_ script: String, args: [String] = [], input: Data? = nil, on m: AppStore) async throws {
        let r = try await m.exec(argv: ["sh", "-c", script, "sh"] + args, cwd: nil, on: nil, timeout: 30, input: input)
        guard r.code == 0 else {
            let msg = String(decoding: r.stderr + r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw HerdrError(message: msg.isEmpty ? "exit \(r.code.map(String.init) ?? "signal")" : String(msg.suffix(300)))
        }
    }
}
