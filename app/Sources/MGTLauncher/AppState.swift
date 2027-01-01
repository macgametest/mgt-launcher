import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, accounts, graphics, storage, about

    var id: String { rawValue }
    var title: String { self == .storage ? "Wine and Storage" : rawValue.capitalized }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .accounts: return "person.crop.circle"
        case .graphics: return "display"
        case .storage: return "externaldrive"
        case .about: return "info.circle"
        }
    }
}

/// UI state shared by the windows and the menu bar.
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    /// The tile the Game menu acts on.
    @Published var selectedGameID: String?
    /// Debug snapshots only (MGT_SNAPSHOT_OPEN=runtimes): the Runtimes sheet of the shared 64-bit setup over the library.
    @Published var debugRuntimesOpen = false
    /// View > Check Games…
    @Published var checkGamesOpen = false
    /// The games the library shows now, in order: the Arrange items move within these.
    @Published var visibleGames: [Game] = []
    /// Prefills the search of an install window opened from a library tile.
    @Published var installSearch: [Store: String] = [:]
    /// The tab Settings opens on: the last one used.
    @Published var settingsTab: SettingsTab = SettingsTab(rawValue: UserDefaults.standard.string(forKey: "settingsTab") ?? "") ?? .general {
        didSet {
            #if DEBUG
            if ProcessInfo.processInfo.environment["MGT_SNAPSHOT"]?.isEmpty == false { return }   // snapshots keep the user's tab
            #endif
            UserDefaults.standard.set(settingsTab.rawValue, forKey: "settingsTab")
        }
    }
    /// A section of a Settings tab to scroll to when it shows (General's "Log Files ›" opens Wine and Storage at "logs").
    @Published var settingsScrollTarget: String?
    @Published var appearance: AppAppearance = .current {
        didSet { AppAppearance.apply(appearance) }
    }
    @Published var theme: AppTheme = .current {
        didSet { AppTheme.apply(theme) }
    }

    var selectedGame: Game? {
        selectedGameID.flatMap { GameLibrary.shared.game($0) }
    }
}
