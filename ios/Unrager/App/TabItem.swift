import UIKit
import UnragerKit

/// One selectable root tab. The user picks up to five (`RootViewController`
/// honors the order); the catalog is fixed. Each case knows its label, SF
/// Symbol, and how to build its root view controller. Bookmarks and My Profile
/// resolve asynchronously (a keyword prompt / a `whoami` lookup), so their roots
/// are lightweight hosts that defer the real screen.
enum TabItem: String, CaseIterable, Sendable {
    case home
    case search
    case notifications
    case mentions
    case bookmarks
    case myProfile
    case settings

    static let defaults: [TabItem] = [.home, .search, .notifications, .settings]
    static let maxCount = 5

    /// The tab that can never be removed: Settings holds the server address and
    /// Edit Tabs itself, so a bar without it has no way back to either.
    static let required: TabItem = .settings

    /// Clamps a selection to the bar's invariants: de-duplicated, capped at
    /// `maxCount`, never empty (falls back to the defaults), and always
    /// carrying `required` (which takes the last slot when the cap cut it).
    static func sanitized(_ items: [TabItem]) -> [TabItem] {
        var seen = Set<TabItem>()
        let unique = items.filter { seen.insert($0).inserted }
        var capped = Array(unique.prefix(maxCount))
        if capped.isEmpty { return defaults }
        if !capped.contains(required) {
            if capped.count == maxCount { capped.removeLast() }
            capped.append(required)
        }
        return capped
    }

    /// Decodes a persisted raw value, folding the legacy separate "For You" /
    /// "Following" entries into the single Home tab — the live tab itself
    /// toggles between the two modes, so two rows only contradicted the bar.
    static func resolve(persisted raw: String) -> TabItem? {
        if raw == "forYou" || raw == "following" { return .home }
        return TabItem(rawValue: raw)
    }

    var title: String {
        switch self {
        case .home: return "Home"
        case .search: return "Search"
        case .notifications: return "Notifications"
        case .mentions: return "Mentions"
        case .bookmarks: return "Bookmarks"
        case .myProfile: return "My Profile"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .search: return "magnifyingglass"
        case .notifications: return "bell.fill"
        case .mentions: return "at"
        case .bookmarks: return "bookmark.fill"
        case .myProfile: return "person.crop.circle.fill"
        case .settings: return "gearshape.fill"
        }
    }

    /// Whether the tab's own list spreads into a board of cards on an iPad —
    /// Settings' pages are forms and read better as one column.
    var offersBoard: Bool { self != .settings }

    /// The Edit Tabs subtitle; only Home needs one (to explain that the single
    /// entry carries both feed modes).
    var subtitle: String? {
        self == .home ? "Toggles For You / Following" : nil
    }

    /// List-style tabs read better with large titles; Notifications matches
    /// the compact centered header the feed tabs use (its nav bar carries the
    /// filter menu instead).
    private var prefersLargeTitles: Bool {
        switch self {
        case .settings, .mentions, .bookmarks, .myProfile: return true
        case .home, .search, .notifications: return false
        }
    }

    @MainActor
    func makeViewController() -> UIViewController {
        if self == .settings, UIDevice.current.userInterfaceIdiom == .pad {
            let split = SettingsSplitViewController()
            split.tabBarItem = UITabBarItem(title: title, image: DesignSystem.icon(symbol), selectedImage: nil)
            return split
        }
        let root = makeRoot()
        root.title = title
        root.tabBarItem = UITabBarItem(title: title, image: DesignSystem.icon(symbol), selectedImage: nil)
        let nav = StatusNavigationController(rootViewController: root)
        nav.navigationBar.prefersLargeTitles = prefersLargeTitles
        return nav
    }

    /// The tab's first screen, unwrapped: the sidebar pushes it onto another
    /// tab's stack when the bar does not carry it.
    @MainActor
    func makeRoot() -> UIViewController {
        switch self {
        case .home: return HomeViewController()
        case .search: return SearchViewController()
        case .notifications: return NotificationsViewController()
        case .mentions: return MentionsViewController()
        case .bookmarks: return BookmarksViewController()
        case .myProfile: return MyProfileViewController()
        case .settings: return SettingsViewController()
        }
    }
}

/// The pages Settings opens from its list that the sidebars list too: the
/// iPad's rail under Settings and the iPhone's sidebar in a section of its own.
enum SettingsPage: String, CaseIterable, Sendable {
    case filter
    case notifications
    case tabs
    case changelog

    var title: String {
        switch self {
        case .filter: return "Rage filter"
        case .notifications: return "Notifications"
        case .tabs: return "Edit tabs"
        case .changelog: return "What's new"
        }
    }

    var symbol: String {
        switch self {
        case .filter: return "line.3.horizontal.decrease.circle"
        case .notifications: return "bell"
        case .tabs: return "square.grid.2x2"
        case .changelog: return "sparkles"
        }
    }

    @MainActor
    func makeViewController() -> UIViewController {
        switch self {
        case .filter: return FilterSettingsViewController()
        case .notifications: return NotificationSettingsViewController()
        case .tabs: return EditTabsViewController()
        case .changelog: return ChangelogViewController()
        }
    }
}
