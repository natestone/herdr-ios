import SwiftUI

@main
struct HerdrApp: App {
    @UIApplicationDelegateAdaptor(HerdrAppDelegate.self) private var appDelegate
    @State private var fleet = Fleet()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(fleet)
                .environment(fleet.current)
                .onChange(of: scenePhase) { _, phase in fleet.stores.forEach { $0.scenePhaseChanged(phase) } }
                .onAppear { HerdrAppDelegate.store = fleet.current }
                .onChange(of: fleet.currentID) { _, _ in HerdrAppDelegate.store = fleet.current }
                // Machines added, edited or removed in Settings.
                .onChange(of: fleet.current.machines) { _, _ in fleet.sync(from: fleet.current) }
                // After a good connection: ask for notifications once, and keep
                // this phone's push token registered on every connected box.
                .onChange(of: fleet.stores.map(\.phase)) { _, _ in registerForPushes() }
                .onChange(of: Push.shared.token) { _, _ in registerForPushes() }
        }
    }

    private func registerForPushes() {
        let connected = fleet.stores.filter { $0.phase == .connected }
        guard !connected.isEmpty else { return }
        Task {
            await Push.shared.requestIfNeeded()
            guard !AppStore.isDemoMode else { return }
            for store in connected { await Push.shared.upload(to: store) }
        }
    }
}
