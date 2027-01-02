import UIKit
import UnragerKit

/// The root of the app: the user's chosen tabs (up to five, ordered, edited in
/// Settings → Edit Tabs), each its own navigation stack, and the routing that
/// puts a tapped post, a notification or a deep link where the reader can see
/// it. The chrome around the tabs is the platform's: the native bar on iPhone,
/// and on iPad a standing sidebar in a wide window and a floating bar in any
/// other. `AppSidebar` is the one sidebar of them all. A post opens on the tab's own stack everywhere (`PostOpening`).
///
/// Routing, badges, toasts and the hardware keyboard live here rather than in
/// either chrome, so both behave the same and the commands have one home.
final class RootViewController: UIViewController {
    override var childForStatusBarStyle: UIViewController? { selectedViewController }

    private var selectedTabs: [TabItem] = []
    private var stacks: [UIViewController] = []
    private var currentIndex = 0

    private var phoneChrome: PhoneTabsController?
    private var padChrome: PadTabsController?
    /// The app's sidebar: a drawer over a tab's first screen, or a column of a wide iPad window.
    private var sidebar: AppSidebar?
    /// Timestamp of the last re-tap on the active Home tab; a second re-tap
    /// within the window is treated as a double-tap and toggles For You ↔
    /// Following.
    private var lastHomeReselect: TimeInterval = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DesignSystem.Color.background
        installChrome()
        rebuildTabs()
        NotificationCenter.default.addObserver(
            self, selector: #selector(serverChanged), name: AppSettings.serverURLDidChange, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        sidebar?.warm()
    }

    // MARK: - Tabs

    /// Each tab's navigation stack, in bar order.
    var viewControllers: [UIViewController]? { stacks }

    #if DEBUG
    /// Selects a tab by identity for the screenshot routes, and answers its
    /// stack: the user can reorder or drop tabs, so a route that assumed a bar
    /// index would open the wrong screen on a device that did.
    func debugSelect(_ item: TabItem) -> UINavigationController? {
        guard let index = selectedTabs.firstIndex(of: item) else { return nil }
        selectedIndex = index
        return stacks[index] as? UINavigationController
    }

    /// Opens the sidebar's drawer once the first screen has settled.
    func debugOpenSidebar() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.sidebar?.engine.open() }
    }
    #endif

    /// The tab showing. Setting it is the same switch the bar makes.
    var selectedIndex: Int {
        get { currentIndex }
        set {
            guard newValue != currentIndex, stacks.indices.contains(newValue) else { return }
            sidebar?.engine.leave()
            currentIndex = newValue
            phoneChrome?.selectedIndex = newValue
            padChrome?.select(newValue)
            refreshWindowTitle()
        }
    }

    var selectedViewController: UIViewController? {
        stacks.indices.contains(currentIndex) ? stacks[currentIndex] : nil
    }

    /// The iPad's split view, floating bar, board and dock; the phone's native tab bar.
    private var usesPadChrome: Bool { traitCollection.userInterfaceIdiom == .pad }

    private func installChrome() {
        let sidebar = AppSidebar(root: self)
        self.sidebar = sidebar
        if usesPadChrome {
            let chrome = PadTabsController()
            chrome.onSelect = { [weak self] index in self?.chromeChose(index) }
            chrome.onReselect = { [weak self] index in self?.chromeReselected(index) }
            chrome.onCompose = { [weak self] in self?.newTweetCommand() }
            chrome.composeMenu = { [weak self] in self?.composeMenuElements() ?? [] }
            chrome.makeSidebarColumn = { [weak sidebar] in sidebar?.makeColumn() ?? UIViewController() }
            chrome.onArrangementChange = { [weak sidebar] in sidebar?.arrangementChanged() }
            addChild(chrome)
            view.addManaged(chrome.view)
            chrome.view.pinEdges(to: view)
            chrome.didMove(toParent: self)
            padChrome = chrome
        } else {
            let chrome = PhoneTabsController()
            chrome.onSelect = { [weak self] index in self?.chromeChose(index) }
            chrome.onReselect = { [weak self] index in self?.chromeReselected(index) }
            addChild(chrome)
            view.addManaged(chrome.view)
            chrome.view.pinEdges(to: view)
            chrome.didMove(toParent: self)
            phoneChrome = chrome
        }
        sidebar.install()
    }

    private func installStacks() {
        if let padChrome {
            padChrome.setControllers(stacks.compactMap { $0 as? UINavigationController }, tabs: selectedTabs, selected: currentIndex)
        } else {
            phoneChrome?.setControllers(stacks, selected: currentIndex)
        }
    }

    /// A new server has its own filter setting: ask it, and drop timelines
    /// saved from the old one.
    @objc private func serverChanged() {
        TimelineCache.shared.clearAll()
        ProfileCache.shared.clearAll()
        SessionSync.restore()
    }

    /// Rebuilds the tab bar from `ClientSettings.tabs`, keeping the stack of
    /// every tab that survives the edit (scroll position, pushed screens) and
    /// the selected tab when it does.
    func rebuildTabs() {
        let previouslySelected = selectedTabs.indices.contains(currentIndex) ? selectedTabs[currentIndex] : nil
        let existing = Dictionary(
            uniqueKeysWithValues: zip(selectedTabs, stacks).map { ($0, $1) })
        selectedTabs = ClientSettings.tabs
        stacks = selectedTabs.map { existing[$0] ?? $0.makeViewController() }
        for case let nav as UINavigationController in stacks {
            nav.delegate = self
        }
        if let previouslySelected, let index = selectedTabs.firstIndex(of: previouslySelected) {
            currentIndex = index
        } else if !stacks.indices.contains(currentIndex) {
            currentIndex = 0
        }
        installStacks()
        AppMenu.rebuild()
        refreshWindowTitle()
        sidebar?.reload()
    }

    private func chromeChose(_ index: Int) {
        guard stacks.indices.contains(index) else { return }
        currentIndex = index
        phoneChrome?.selectedIndex = index
        padChrome?.select(index)
        refreshWindowTitle()
    }

    private func chromeReselected(_ index: Int) {
        guard stacks.indices.contains(index), index == currentIndex else {
            lastHomeReselect = 0
            return
        }
        guard let nav = stacks[index] as? UINavigationController,
              nav.viewControllers.count == 1,
              let home = nav.viewControllers.first as? HomeViewController else {
            lastHomeReselect = 0
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        if now - lastHomeReselect < 0.45 {
            home.toggleFeedMode()
            lastHomeReselect = 0
        } else {
            lastHomeReselect = now
        }
    }

    // MARK: - Routing by place

    /// The tabs the bar carries, in its order.
    var tabs: [TabItem] { selectedTabs }

    /// The navigation stack of `tab`, when the bar carries it.
    func stack(of tab: TabItem) -> UINavigationController? {
        guard let index = selectedTabs.firstIndex(of: tab) else { return nil }
        return stacks[index] as? UINavigationController
    }

    /// Brings `tab`'s first screen in front: its own tab, as it was left, when
    /// the bar carries it, else pushed onto the stack in front, the way a banner
    /// opens Notifications without its tab. Answers that screen.
    @discardableResult
    func show(_ tab: TabItem) -> UIViewController? {
        if let index = selectedTabs.firstIndex(of: tab) {
            selectedIndex = index
            return stack(of: tab)?.viewControllers.first
        }
        let screen = tab.makeRoot()
        screen.title = tab.title
        (selectedViewController as? UINavigationController)?.pushViewController(screen, animated: true)
        return screen
    }

    /// Whether the sidebar stands in a column of this window, open or closed.
    var standsSidebar: Bool { padChrome?.standsSidebar ?? false }

    /// The place without a tab of its own that is open over the tab in front,
    /// and the screen that shows it.
    private weak var pushedScreen: UIViewController?
    private var pushedTab: TabItem?

    var pushedPlace: TabItem? {
        guard let pushedScreen, (selectedViewController as? UINavigationController)?.viewControllers.contains(pushedScreen) == true
        else { return nil }
        return pushedTab
    }

    /// Goes to `tab` as the sidebar does: a tab as it was left, or back at its
    /// list when it is in front already, and a place the bar lacks once, however
    /// often its row is tapped in a sidebar that stays out.
    func goToPlace(_ tab: TabItem) {
        let front = selectedViewController as? UINavigationController
        if selectedTabs.contains(tab) {
            if stack(of: tab) === front { front?.popToRootViewController(animated: true) }
            show(tab)
            return
        }
        if pushedPlace == tab, let pushedScreen {
            front?.popToViewController(pushedScreen, animated: true)
            return
        }
        if pushedPlace != nil { front?.popToRootViewController(animated: false) }
        pushedScreen = show(tab)
        pushedTab = tab
    }

    /// Brings `tab`'s own list in front, with nothing open over it.
    @discardableResult
    func showList(of tab: TabItem) -> UIViewController? {
        stack(of: tab)?.popToRootViewController(animated: false)
        return show(tab)
    }

    /// Settings, which the bar always carries, at its list with `page` pushed over it.
    func openSettings(_ page: SettingsPage?) {
        guard let index = selectedTabs.firstIndex(of: .settings), let stack = stack(of: .settings) else { return }
        selectedIndex = index
        stack.popToRootViewController(animated: false)
        if let page { stack.pushViewController(page.makeViewController(), animated: true) }
    }

    // MARK: - Hardware keyboard and menu bar

    override var keyCommands: [UIKeyCommand]? {
        [
            command("n", title: "New Post", action: #selector(newTweetCommand)),
            command("r", title: "Refresh", action: #selector(refreshCommand)),
            command("f", title: "Search", action: #selector(searchCommand)),
            command("\\", title: "Toggle Sidebar", action: #selector(toggleSidebarCommand)),
            command("[", title: "Back", action: #selector(backCommand)),
        ]
    }

    /// The tab's stack steps back one page — the iPad's Escape and the dock's
    /// own Back, reachable from the menu bar and the phone's keyboard too.
    @objc func backCommand() {
        (selectedViewController as? UINavigationController)?.popViewController(animated: true)
    }

    private var canGoBack: Bool {
        guard presentedViewController == nil,
              let nav = selectedViewController as? UINavigationController else { return false }
        return nav.viewControllers.count > 1
    }

    private func command(_ input: String, title: String, action: Selector) -> UIKeyCommand {
        let command = UIKeyCommand(title: title, action: action, input: input, modifierFlags: .command)
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    /// ⌘1…⌘5 jump straight to the tab in that slot, the order the bar shows.
    @objc func selectTabCommand(_ sender: UICommand) {
        let slot = (sender.propertyList as? Int)
            ?? (sender.propertyList as? NSNumber)?.intValue
            ?? Int((sender as? UIKeyCommand)?.input ?? "")
        guard let slot, selectedTabs.indices.contains(slot - 1) else { return }
        selectedIndex = slot - 1
    }

    @objc func newTweetCommand() {
        presentCompose()
    }

    private func presentCompose(opensPhotoPicker: Bool = false) {
        guard presentedViewController == nil else { return }
        sidebar?.engine.leave()
        let compose = ComposeViewController(mode: .new, opensPhotoPicker: opensPhotoPicker)
        present(UINavigationController.sheet(rootViewController: compose), animated: true)
    }

    /// What a long press on the iPad's compose buttons offers: Home's own menu
    /// — refresh, jump to top, mark read — when its feed is in front, and the
    /// two ways to start a post everywhere else.
    private func composeMenuElements() -> [UIMenuElement] {
        if let home = (selectedViewController as? UINavigationController)?.topViewController as? HomeViewController {
            return home.composeMenuElements()
        }
        return [
            UIAction(title: "New post", image: DesignSystem.icon("square.and.pencil")) { [weak self] _ in
                self?.presentCompose()
            },
            UIAction(title: "Post with a photo", image: DesignSystem.icon("photo.badge.plus")) { [weak self] _ in
                self?.presentCompose(opensPhotoPicker: true)
            },
        ]
    }

    @objc func refreshCommand() {
        if let nav = selectedViewController as? UINavigationController,
           let feed = nav.topViewController as? FeedViewController {
            feed.viewModel.refresh()
        }
    }

    @objc func searchCommand() {
        guard presentedViewController == nil, let index = selectedTabs.firstIndex(of: .search) else { return }
        selectedIndex = index
        let nav = stacks[index] as? UINavigationController
        nav?.popToRootViewController(animated: false)
        (nav?.viewControllers.first as? SearchViewController)?.focusSearchField()
    }

    /// Hides or shows the sidebar, standing or drawer, the way the system's toggle.
    @objc func toggleSidebarCommand() {
        if standsSidebar {
            padChrome?.toggleSidebar()
        } else {
            sidebar?.engine.toggle()
        }
    }

    override func validate(_ command: UICommand) {
        switch command.action {
        case #selector(toggleSidebarCommand):
            command.attributes = presentedViewController == nil ? [] : .disabled
        case #selector(newTweetCommand):
            command.attributes = presentedViewController == nil ? [] : .disabled
        case #selector(refreshCommand):
            command.attributes = topFeed() == nil ? .disabled : []
        case #selector(searchCommand):
            let canSearch = presentedViewController == nil && selectedTabs.contains(.search)
            command.attributes = canSearch ? [] : .disabled
        case #selector(backCommand):
            command.attributes = canGoBack ? [] : .disabled
        default:
            super.validate(command)
        }
    }

    private func topFeed() -> FeedViewController? {
        (selectedViewController as? UINavigationController)?.topViewController as? FeedViewController
    }

    /// Names the window for the screen on top, so the window list can tell a
    /// thread from For You. A pushed screen uses its own title; a tab root uses
    /// the name the bar shows, which follows For You / Following.
    func refreshWindowTitle() {
        padChrome?.refreshItems()
        padChrome?.refreshBoard()
        sidebar?.stand()
        guard let scene = view.window?.windowScene else { return }
        let nav = selectedViewController as? UINavigationController
        let pushed = (nav?.viewControllers.count ?? 0) > 1
        let screen = nav?.topViewController?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tab = selectedViewController?.tabBarItem.title
            ?? (selectedTabs.indices.contains(currentIndex) ? selectedTabs[currentIndex].title : "Unrager")
        let name = pushed && screen?.isEmpty == false ? screen! : tab
        guard scene.title != name || scene.subtitle != "Unrager" else { return }
        scene.title = name
        scene.subtitle = "Unrager"
    }

    // MARK: - Notifications tab

    private var notificationsTabIndex: Int? {
        selectedTabs.firstIndex(of: .notifications)
    }

    /// Whether the user's tab bar carries Notifications. Without it the unread
    /// count has no list to clear it, so it isn't tracked on the app icon.
    var hasNotificationsTab: Bool { notificationsTabIndex != nil }

    /// Sets the live unread badge on the Notifications tab item (nil clears it).
    /// No-op when the Notifications tab isn't in the user's bar — the count is
    /// still tracked, just nowhere to show it.
    func setNotificationsBadge(_ value: String?) {
        guard let index = notificationsTabIndex,
              let item = (stacks[index] as? UINavigationController)?.tabBarItem
                ?? stacks[index].tabBarItem else { return }
        item.badgeColor = DesignSystem.Color.badge
        item.badgeValue = value
        padChrome?.refreshItems()
        sidebar?.reload()
    }

    private weak var activeToast: NotificationToast?

    /// Drops an in-app Liquid Glass toast for freshly-arrived notifications while
    /// the app is foregrounded, on the window so it shows above an open sheet. A
    /// single item shows who-did-what + the snippet; a batch coalesces into a
    /// count. Tapping deep-links into the activity.
    func showNotificationToast(_ notifications: [XNotification]) {
        guard let first = notifications.first else { return }
        activeToast?.dismiss()
        let content = notifications.count > 1
            ? NotificationPresentation.toastSummary(count: notifications.count)
            : NotificationPresentation.toastContent(for: first)
        let toast = NotificationToast(badge: content.badge, title: content.title, subtitle: content.subtitle) {
            [weak self] in self?.handleToastTap(notifications)
        }
        activeToast = toast
        toast.present(in: view.window ?? view, below: barDepth())
    }

    /// How far the navigation bar on screen reaches below the status bar, for a
    /// toast that drops in under its buttons. Zero while something covers it.
    private func barDepth() -> CGFloat {
        guard presentedViewController == nil, let window = view.window,
              let nav = selectedViewController as? UINavigationController, !nav.isNavigationBarHidden else { return 0 }
        return max(0, nav.navigationBar.convert(nav.navigationBar.bounds, to: window).maxY - window.safeAreaInsets.top)
    }

    private func handleToastTap(_ notifications: [XNotification]) {
        guard notifications.count == 1, let notif = notifications.first else {
            showNotificationsTab()
            return
        }
        NotificationCenterService.shared.markSeen(notif)
        if let tweetID = notif.targetTweetID {
            openInNotificationsStack(ThreadViewController(tweetID: tweetID))
        } else if let handle = notif.actors.first?.handle {
            openInNotificationsStack(ProfileViewController(handle: handle))
        } else {
            showNotificationsTab()
        }
    }

    /// Switches to the Notifications tab at its root — where a tapped summary
    /// banner lands — or, without that tab, pushes the list onto the stack in
    /// front.
    func showNotificationsTab() {
        afterClosingSheets { [weak self] in
            guard let self else { return }
            guard let index = self.notificationsTabIndex else {
                (self.selectedViewController as? UINavigationController)?
                    .pushViewController(NotificationsViewController(), animated: true)
                return
            }
            self.selectedIndex = index
            (self.stacks[index] as? UINavigationController)?.popToRootViewController(animated: false)
        }
    }

    /// Pushes a view controller onto the Notifications tab's stack — used to
    /// deep-link a tapped banner or toast — or, without that tab, onto the
    /// stack in front, leaving what the user was reading underneath.
    func openInNotificationsStack(_ controller: UIViewController) {
        afterClosingSheets { [weak self] in
            guard let self else { return }
            guard let index = self.notificationsTabIndex else {
                (self.selectedViewController as? UINavigationController)?
                    .pushViewController(controller, animated: true)
                return
            }
            self.selectedIndex = index
            guard let nav = self.stacks[index] as? UINavigationController else { return }
            nav.popToRootViewController(animated: false)
            nav.pushViewController(controller, animated: true)
        }
    }

    // MARK: - Routing past sheets

    /// A route held back by a sheet that can't be closed for it (a composer
    /// with a draft), run once that sheet is dismissed.
    private var pendingRoute: (() -> Void)?

    /// Runs `route` where the user can see it: at once when nothing is
    /// presented, after closing the sheets when something is, and once the
    /// sheet closes on its own when it holds unsaved work.
    private func afterClosingSheets(_ route: @escaping () -> Void) {
        sidebar?.engine.leave()
        guard let presented = presentedViewController else {
            pendingRoute = nil
            route()
            return
        }
        if Self.holdsUnsavedWork(presented) {
            pendingRoute = route
            return
        }
        pendingRoute = nil
        dismiss(animated: true, completion: route)
    }

    /// Whether any sheet in the chain refuses to be swiped away, which is how
    /// the composer marks a draft.
    private static func holdsUnsavedWork(_ presented: UIViewController) -> Bool {
        var controller: UIViewController? = presented
        while let current = controller {
            if current.isModalInPresentation
                || (current as? UINavigationController)?.topViewController?.isModalInPresentation == true {
                return true
            }
            controller = current.presentedViewController
        }
        return false
    }

    /// A sheet closing (its own Cancel or Post goes through here) releases a
    /// route it held back.
    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        super.dismiss(animated: flag) { [weak self] in
            completion?()
            guard let self, self.presentedViewController == nil, let route = self.pendingRoute else { return }
            self.pendingRoute = nil
            route()
        }
    }
}

extension RootViewController: UINavigationControllerDelegate {
    func navigationController(
        _ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool
    ) {
        padChrome?.stackWillShow(navigationController)
        sidebar?.engine.offerButton(on: viewController)
    }

    func navigationController(
        _ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool
    ) {
        refreshWindowTitle()
        padChrome?.refreshBoard()
        sidebar?.shown(viewController, in: navigationController)
    }
}

extension UIViewController {
    /// The size of the app's own window: the root's view, which is the window
    /// everywhere but a DEBUG run hosting the app at another size.
    var appWindowSize: CGSize {
        var current: UIViewController? = self
        while let controller = current {
            if controller is RootViewController { return controller.view.bounds.size }
            current = controller.parent ?? controller.presentingViewController
        }
        return view.window?.bounds.size ?? view.bounds.size
    }

    /// Tells the window list this screen is what's on top, and gives the iPad's
    /// chrome the tab titles it shows.
    func noteScreenForWindow() {
        var current: UIViewController? = self
        while let controller = current {
            if let root = controller as? RootViewController {
                root.refreshWindowTitle()
                return
            }
            current = controller.parent ?? controller.presentingViewController
        }
    }
}

extension UINavigationController {
    /// A sheet on a phone; a centred card on iPad, where a full-height sheet
    /// would only stretch a short piece of writing across the window.
    static func sheet(rootViewController: UIViewController) -> UINavigationController {
        let nav = UINavigationController(rootViewController: rootViewController)
        if UIDevice.current.userInterfaceIdiom == .pad {
            nav.modalPresentationStyle = .formSheet
            nav.preferredContentSize = CGSize(width: 620, height: 440)
        }
        return nav
    }
}
