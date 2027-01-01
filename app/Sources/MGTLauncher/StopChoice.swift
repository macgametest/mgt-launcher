import Foundation

/// Which game ⌥⌘K and "Stop <game>" stop: the one started last. Never a launcher.
enum StopChoice: Equatable {
    /// The game in the game slot (or the one that is starting there).
    case slot
    /// A store launcher's game that runs in the launcher's open session (its library id).
    case launcherGame(String)

    /// `slot`: when that game was started, nil for none. `running`: what runs, by game; `canStop`: the ids of the
    /// launchers' games that can be stopped by themselves.
    static func make(slot: Date?, slotID: String?, running: SortedPrograms, canStop: Set<String>) -> StopChoice? {
        // A game counts from its first program: one it starts later does not make it newer.
        let last = running.games.compactMap { id, programs -> (id: String, started: UInt64)? in
            guard canStop.contains(id), id != slotID, let first = programs.map(\.key.started).min() else { return nil }
            return (id, first)
        }.max { ($0.started, $0.id) < ($1.started, $1.id) }
        guard let last else { return slot == nil ? nil : .slot }
        if let slot, slot.timeIntervalSince1970 * 1_000_000 >= Double(last.started) { return .slot }
        return .launcherGame(last.id)
    }
}
