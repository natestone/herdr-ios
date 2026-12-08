import Foundation
import Observation
import HerdrKit

/// The last few spaces looked at, across machines, so a fresh launch can
/// offer a way straight back to them.
@MainActor @Observable
final class RecentSpaces {
    static let shared = RecentSpaces()
    static let limit = 3

    struct Entry: Codable, Hashable {
        /// The machine it lives on; nil before any machine is saved (demo mode).
        var machine: UUID?
        var space: String
        var name: String
        var folder: String
    }

    private(set) var entries: [Entry]

    private init() {
        let data = UserDefaults.standard.data(forKey: "recentSpaces") ?? Data()
        entries = (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    /// Record that a route on `store` is on screen: a space, or a terminal inside one.
    func note(_ route: Route, on store: AppStore) {
        let space: SpaceRef?
        switch route {
        case .space(let id): space = store.spaces.first { $0.id == id }
        case .terminal(let a): space = store.spaces.first { $0.tabs.contains { $0.panes.contains { $0.terminal == a } } }
        }
        guard let space else { return }
        let name = store.spaceName(space)
        let entry = Entry(machine: store.pinnedID, space: space.id, name: name.isEmpty ? "~" : name, folder: space.folder)
        guard entries.first != entry else { return }
        entries.removeAll { $0.machine == entry.machine && ($0.space == entry.space || $0.folder == entry.folder) }
        entries.insert(entry, at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: "recentSpaces") }
    }
}
