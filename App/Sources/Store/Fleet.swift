import Foundation
import Observation
import SwiftUI

/// Every saved machine, each with its own live connection.
///
/// One `AppStore` is pinned to each machine and stays connected; `current`
/// is the one the detail pane, sheets and settings act on. The sidebar lists
/// all of them, and opening a session on another machine makes it current.
@MainActor @Observable
final class Fleet {
    /// One store per machine, in the saved order. Before the first machine is
    /// added (and in demo mode) this is a single unpinned store.
    private(set) var stores: [AppStore] = []
    var currentID: UUID? {
        didSet { UserDefaults.standard.set(currentID?.uuidString, forKey: "activeMachine") }
    }
    @ObservationIgnored private var started = false

    var current: AppStore {
        stores.first { $0.pinnedID != nil && $0.pinnedID == currentID } ?? stores[0]
    }

    init() {
        #if DEBUG
        // HERDR_DEMO_FLEET=1 (with HERDR_DEMO=1): two pretend machines, to look at the list.
        if AppStore.isDemo, ProcessInfo.processInfo.environment["HERDR_DEMO_FLEET"] == "1" {
            let pretend = [MachineConfig(label: "studio", host: "studio", user: "dev"),
                           MachineConfig(label: "laptop", host: "laptop", user: "dev")]
            stores = pretend.map { m in
                let s = AppStore(pinnedTo: m.id)
                s.demoMachines = pretend
                return adopt(s, as: m.id)
            }
            currentID = pretend[0].id
            return
        }
        #endif
        let seed = AppStore()      // reads the saved machines and the last active one
        guard !seed.machines.isEmpty, !AppStore.isDemoMode else { stores = [seed]; return }
        let active = seed.activeMachineID
        stores = seed.machines.map { m in m.id == active ? adopt(seed, as: m.id) : make(m.id) }
        currentID = active
    }

    func store(for machine: UUID) -> AppStore? { stores.first { $0.pinnedID == machine } }

    func activate(_ store: AppStore) {
        guard let id = store.pinnedID, id != currentID else { return }
        currentID = id
    }

    /// Launch: bring every machine up, not just the one on screen.
    func connectAll() {
        started = true
        for s in stores where s.phase == .idle {
            if let m = s.activeMachine { s.connect(to: m) }
        }
    }

    /// The machine list changed in `source` (added, edited or removed in
    /// Settings): give every other store the new list and add or drop stores.
    func sync(from source: AppStore) {
        let machines = source.machines
        if machines.isEmpty {
            for s in stores where s !== source { s.disconnect() }
            source.pinnedID = nil
            source.fleetRedirect = nil
            stores = [source]
            currentID = nil
            return
        }
        var next: [AppStore] = []
        for m in machines {
            if let s = store(for: m.id) {
                if s !== source { s.fleetUpdate(machines: machines) }
                next.append(s)
            } else if source.pinnedID == nil, source.activeMachineID == m.id {
                next.append(adopt(source, as: m.id))      // the first machine, added during onboarding
            } else {
                let s = make(m.id)
                if started, source.pinnedID != nil { s.connect(to: m) }
                next.append(s)
            }
        }
        for s in stores where !next.contains(where: { $0 === s }) { s.disconnect() }
        stores = next
        if store(for: currentID ?? UUID()) == nil { currentID = next.first?.pinnedID }
    }

    private func make(_ id: UUID) -> AppStore { adopt(AppStore(pinnedTo: id), as: id) }

    @discardableResult
    private func adopt(_ store: AppStore, as id: UUID) -> AppStore {
        store.pinnedID = id
        store.fleetRedirect = { [weak self, weak store] machine in
            guard let self, let store else { return }
            self.sync(from: store)
            guard let target = self.store(for: machine.id) else { return }
            self.currentID = machine.id
            target.connect(to: machine)
        }
        return store
    }
}

extension AppStore {
    /// Stable identity for lists of stores.
    nonisolated var fleetKey: ObjectIdentifier { ObjectIdentifier(self) }
}
