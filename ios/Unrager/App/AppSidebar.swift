import Combine
import MidgarUI
import UIKit
import UnragerKit

/// The app's one sidebar: the whole catalog, whichever tabs the bar carries,
/// then what otherwise takes a menu to reach: Home's feeds and hidden posts,
/// Notifications' filters and Settings' pages. On an iPhone, and in an iPad
/// window without room for it, a swipe from the left or the bar button pulls it
/// over the first screen of each tab; a wide iPad window stands it in a column
/// (`PadTabsController`). Unrager sells nothing, so nothing in it is locked; its
/// one card is a server that does not answer.
@MainActor
final class AppSidebar: NSObject {
    /// Everything the sidebar is made from besides the catalog.
    struct Facts: Equatable {
        var tabs = TabItem.defaults
        var name, handle, unread: String?
        var server = "", version = ""
        var serverDown = false
        var hidden = 0
    }

    enum Identifier {
        static let cards = "cards"
        static let places = "places"
        static let server = "card.server"
        static let hidden = "home.hidden"
        static func section(_ tab: TabItem) -> String { "section.\(tab.rawValue)" }
        static func feed(_ choice: HomeFeedChoice) -> String { "home.\(choice.key)" }
        static func category(_ category: NotificationCategory) -> String { "notifications.\(category.rawValue)" }
        static func page(_ page: SettingsPage) -> String { "settings.\(page.rawValue)" }
    }

    /// The feeds Home's title menu switches to that have no tab of their own.
    static let feeds: [HomeFeedChoice] = [.forYou, .following]

    /// The engine, for the calls the root makes as its stacks move: the bar button and leaving.
    let engine: MidgarSidebar
    private weak var root: RootViewController?
    private weak var column: MidgarSidebarColumn?
    private var account: Whoami?
    private var serverDown = false
    private var check: Task<Void, Never>?
    private var hiddenWatch: AnyCancellable?
    private weak var watchedHome: HomeViewController?

    init(root: RootViewController) {
        self.root = root
        engine = MidgarSidebar(host: root, configuration: MidgarSidebarConfiguration(isStaged: { AppSidebar.isStaged }))
        super.init()
        engine.delegate = self
    }

    /// Starts listening for the swipe, and asks the server whether it answers
    /// now, on every return to the app and whenever its address changes.
    func install() {
        engine.install()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(serverChanged), name: AppSettings.serverURLDidChange, object: nil)
        center.addObserver(self, selector: #selector(checkServer), name: UIApplication.didBecomeActiveNotification, object: nil)
        checkServer()
    }

    /// Builds the panel once the window shows, and gives the first look when it is due.
    func warm() {
        engine.warm()
        engine.peekWhenDue()
    }

    /// The same sidebar, for the split view of a window wide enough to stand it.
    func makeColumn() -> UIViewController {
        let column = MidgarSidebarColumn(of: engine)
        self.column = column
        return column
    }

    /// The window moved the sidebar into its column, or out of it: every tab's
    /// first screen gains or loses the button that opens the drawer.
    func arrangementChanged() {
        engine.widthChanged()
        for case let stack as UINavigationController in root?.viewControllers ?? [] {
            stack.viewControllers.first.map(engine.offerButton)
        }
        guard root?.viewIfLoaded?.window != nil else { return }
        warm()
    }

    /// Marks where the reader is now, in a sidebar that stands.
    func stand() {
        column?.stand()
    }

    /// A stack came to rest on `screen`: back on a first screen, the first look may be due.
    func shown(_ screen: UIViewController, in stack: UINavigationController) {
        if stack.viewControllers.first === screen { engine.peekWhenDue() }
        reload()
    }

    /// The tabs, a badge or the hidden posts changed: what the sidebar lists follows.
    func reload() {
        watchHidden()
        engine.reload()
    }

    /// A launch that drives itself, a demo tour with its `-unrager.` settings
    /// or a screenshot route, never spends the first look.
    nonisolated static var isStaged: Bool {
        let process = ProcessInfo.processInfo
        return ["UNRAGER_SCREEN", "UNRAGER_TOUR"].contains { process.environment[$0]?.isEmpty == false }
            || process.arguments.contains { $0.hasPrefix("-unrager.") }
    }

    static func content(_ facts: Facts) -> MidgarSidebarContent {
        var sections: [MidgarSidebarSection] = []
        if facts.serverDown {
            let status = MidgarSidebarStatus(
                symbol: "server.rack", health: .trouble, title: "Server not answering", status: facts.server,
                isAlarming: true, spokenLabel: "Server not answering at \(facts.server). Opens Settings")
            sections.append(MidgarSidebarSection(id: Identifier.cards, items: [MidgarSidebarItem(id: Identifier.server, kind: .status(status))]))
        }
        sections.append(MidgarSidebarSection(id: Identifier.places, items: TabItem.allCases.map { tab in
            let unread = tab == .notifications ? facts.unread : nil
            return .row(tab.rawValue, title: tab.title, symbol: tab.symbol, badge: unread,
                        spokenLabel: unread.map { "\(tab.title), \($0) unread" })
        }))
        if facts.tabs.contains(.home) {
            let hidden = facts.hidden > 0 ? "\(facts.hidden)" : nil
            let feeds = Self.feeds.map { MidgarSidebarItem.row(Identifier.feed($0), title: $0.title, symbol: $0.symbol) }
            let hiddenRow = MidgarSidebarItem.row(Identifier.hidden, title: "Hidden posts", symbol: "eye.slash", badge: hidden,
                                                  spokenLabel: hidden.map { "Hidden posts, \($0)" })
            sections.append(section(.home, feeds + [hiddenRow]))
        }
        sections.append(section(.notifications, NotificationCategory.allCases.map {
            .row(Identifier.category($0), title: $0.title, symbol: $0.symbol, tint: categoryTints[$0])
        }))
        sections.append(section(.settings, SettingsPage.allCases.map { page in
            let tile = tiles[page]
            return .row(Identifier.page(page), title: page.title, symbol: tile?.symbol ?? page.symbol, tint: tile?.tint,
                        symbolStyle: tile == nil ? .plain : .tile)
        }))
        let handle = facts.handle.map { "@\($0)" }
        let line = [facts.name == nil ? nil : handle, facts.server].compactMap { $0 }.joined(separator: " · ")
        return MidgarSidebarContent(
            header: MidgarSidebarHeader(name: facts.name ?? handle ?? "Unrager", subtitle: line, spokenLabel: TabItem.myProfile.title),
            sections: sections,
            footer: MidgarSidebarFooter(text: "Unrager \(facts.version)", symbol: SettingsPage.changelog.symbol,
                                        spokenLabel: SettingsPage.changelog.title, spokenValue: "Unrager \(facts.version)")
        )
    }

    /// Each kind of notification in the colour its rows wear in the list; All keeps the accent.
    private static let categoryTints: [NotificationCategory: MidgarColor] = [
        .mentions: MidgarColor(DesignSystem.Color.quote),
        .likes: MidgarColor(DesignSystem.Color.like),
        .reposts: MidgarColor(DesignSystem.Color.retweet),
        .follows: MidgarColor(DesignSystem.Color.follow),
    ]

    /// Settings' pages stand on tiles as the Settings app marks its rows.
    private static let tiles: [SettingsPage: (symbol: String, tint: MidgarColor)] = [
        .filter: ("line.3.horizontal.decrease", MidgarColor(.systemOrange)),
        .notifications: ("bell.fill", MidgarColor(.systemRed)),
        .tabs: ("square.grid.2x2.fill", MidgarColor(.systemBlue)),
        .changelog: ("sparkles", MidgarColor(.systemPurple)),
    ]

    private static func section(_ tab: TabItem, _ items: [MidgarSidebarItem]) -> MidgarSidebarSection {
        MidgarSidebarSection(id: Identifier.section(tab), title: tab.title, items: items)
    }

    /// The server as the header names it: its host, and its port when it has one.
    static func serverName(_ url: URL) -> String {
        let host = url.host(percentEncoded: false) ?? url.absoluteString
        return url.port.map { "\(host):\($0)" } ?? host
    }

    private var facts: Facts {
        var facts = Facts()
        facts.tabs = root?.tabs ?? TabItem.defaults
        facts.name = account?.name ?? AppEnvironment.shared.rememberedName
        facts.handle = account?.handle ?? AppEnvironment.shared.rememberedHandle
        facts.server = Self.serverName(AppSettings.serverURL)
        facts.serverDown = serverDown
        facts.unread = root?.stack(of: .notifications)?.tabBarItem.badgeValue
        facts.hidden = home?.viewModel.hiddenPosts.value.count ?? 0
        facts.version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return facts
    }

    private var home: HomeViewController? { root?.stack(of: .home)?.viewControllers.first as? HomeViewController }

    /// Hidden posts arrive as Home's feed loads, while its first screen is in front.
    private func watchHidden() {
        guard let home = home, home !== watchedHome else { return }
        watchedHome = home
        hiddenWatch = home.viewModel.hiddenPosts.map(\.count).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.engine.reload() } }
    }

    @objc private func serverChanged() {
        account = nil
        checkServer()
    }

    @objc private func checkServer() {
        check?.cancel()
        let server = AppSettings.serverURLString
        check = Task { [weak self] in
            let answered = (try? await AppEnvironment.shared.api.health()) != nil
            let account = answered ? await AppEnvironment.shared.whoami() : nil
            guard let self, !Task.isCancelled, AppSettings.serverURLString == server else { return }
            serverDown = !answered
            if let account { self.account = account }
            engine.reload()
        }
    }

}

extension AppSidebar: MidgarSidebarDelegate {
    func sidebarContent(_ sidebar: MidgarSidebar) -> MidgarSidebarContent {
        Self.content(facts)
    }

    /// The tab in front, or the feed or filter its first screen shows.
    func sidebarStandingItem(_ sidebar: MidgarSidebar) -> String? {
        guard let root, root.tabs.indices.contains(root.selectedIndex) else { return nil }
        if let place = root.pushedPlace { return place.rawValue }
        let screen = (root.selectedViewController as? UINavigationController)?.viewControllers.first
        if let choice = (screen as? HomeViewController)?.currentChoice {
            switch choice {
            case .forYou: return TabItem.home.rawValue
            case .following: return Identifier.feed(.following)
            case .mentions, .bookmarks: return (choice == .mentions ? TabItem.mentions : .bookmarks).rawValue
            }
        }
        if let category = (screen as? NotificationsViewController)?.currentCategory, category != .all {
            return Identifier.category(category)
        }
        return root.tabs[root.selectedIndex].rawValue
    }

    func sidebarFront(_ sidebar: MidgarSidebar) -> UIViewController? {
        guard let root, root.presentedViewController == nil, let stack = root.selectedViewController as? UINavigationController,
              stack.viewControllers.count == 1, stack.transitionCoordinator == nil else { return nil }
        return stack.topViewController
    }

    func sidebar(_ sidebar: MidgarSidebar, didSelect item: MidgarSidebarItem) { go(to: item.id) }

    func sidebar(_ sidebar: MidgarSidebar, didSelectLocked item: MidgarSidebarItem) { go(to: item.id) }

    private func go(to id: String) {
        guard let root else { return }
        if id == Identifier.server {
            checkServer()
            root.openSettings(nil)
        } else if let tab = TabItem(rawValue: id) {
            root.goToPlace(tab)
        } else if id == Identifier.hidden, let home {
            root.showList(of: .home)
            root.stack(of: .home)?.pushViewController(HiddenPostsViewController(viewModel: home.viewModel), animated: true)
        } else if let choice = Self.feeds.first(where: { Identifier.feed($0) == id }) {
            (root.showList(of: .home) as? HomeViewController)?.selectFeed(choice)
        } else if let category = NotificationCategory.allCases.first(where: { Identifier.category($0) == id }) {
            (root.showList(of: .notifications) as? NotificationsViewController)?.selectCategory(category)
        } else if let page = SettingsPage.allCases.first(where: { Identifier.page($0) == id }) {
            root.openSettings(page)
        }
    }

    func sidebarDidSelectHeader(_ sidebar: MidgarSidebar) {
        root?.goToPlace(.myProfile)
    }

    func sidebarDidSelectFooter(_ sidebar: MidgarSidebar) {
        root?.openSettings(.changelog)
    }

    /// A wide iPad window stands this same sidebar in a column instead.
    func sidebarYieldsToSystem(_ sidebar: MidgarSidebar) -> Bool {
        root?.standsSidebar ?? true
    }

    /// A row that likes or marks read on a swipe to the right keeps it, and so do a post's media and an article's pictures.
    func sidebar(_ sidebar: MidgarSidebar, keepsSwipeAt view: UIView) -> Bool {
        if view is MediaContentView || view is ArticleMediaView { return true }
        guard let cell = view as? UICollectionViewCell, let list = cell.superview as? UICollectionView,
              let indexPath = list.indexPath(for: cell) else { return false }
        return (list.delegate as? RightSwipeRows)?.swipesRight(at: indexPath) == true
    }
}
