import Combine
import UIKit
import UnragerKit

/// Home feed with source switching (For You / Following / Mentions / Bookmarks),
/// an Originals toggle, and a floating Liquid-Glass compose button.
final class HomeViewController: FeedViewController {
    private var following = false
    private var originals = false
    private var chronological = false
    private let titleButton = UIButton(type: .system)
    private var filterWasEnabled = AppSettings.filterEnabled
    private var hiddenObserver: AnyCancellable?
    private var settingsObservers = Set<AnyCancellable>()

    /// The Home tab reopens on whatever mode it was last left on
    /// (`ClientSettings.homeFollowing`); Originals is restored too. Local state
    /// is authoritative — the feed loads from it immediately, with no wait for
    /// the server session.
    init() {
        let restoredFollowing = ClientSettings.homeFollowing
        let restoredOriginals = ClientSettings.homeOriginals
        following = restoredFollowing
        originals = restoredOriginals
        chronological = ClientSettings.followingChronological
        super.init(viewModel: TimelineViewModel(source: .home(following: restoredFollowing, originals: restoredOriginals)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureTitleMenu()
        configureNavItems()
        hiddenObserver = viewModel.hiddenPosts
            .map(\.count)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshRightBarItems() }
        configureComposeButton()
        updateTabBarItem()
        setChronologicalSort(chronological && following)
        observeSettingsChanges()
    }

    /// Rules or strictness saved in the filter editor re-judge the filtered
    /// feed on screen, and a new server address reloads whatever is showing
    /// from the new server, starting at the top: both were loaded under the
    /// old setting.
    private func observeSettingsChanges() {
        NotificationCenter.default.publisher(for: AppSettings.filterRulesDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, AppSettings.filterEnabled, self.viewModel.usesFilterCollect else { return }
                AppLogger.shared.info("filter rules changed: reloading Home", category: .timeline)
                self.viewModel.refresh()
            }
            .store(in: &settingsObservers)
        reloadOnServerChange().store(in: &settingsObservers)
    }

    /// Coming back from Settings, a changed rage-filter switch (or the server's
    /// setting arriving after launch) re-judges the feed on screen: it was
    /// loaded under the old setting.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard filterWasEnabled != AppSettings.filterEnabled else { return }
        filterWasEnabled = AppSettings.filterEnabled
        if case .home = viewModel.source { viewModel.refresh() }
    }

    private var isHomeSource: Bool {
        if case .home = viewModel.source { return true }
        return false
    }

    /// The title rides as a *leading* bar item (X's own pattern), so its
    /// position never jumps when the trailing cluster changes between modes.
    /// The nav item's own title is blanked — the tab is titled "Home", which
    /// would otherwise render redundantly in the centre.
    private func configureTitleMenu() {
        navigationItem.title = ""
        navigationItem.leftBarButtonItem = UIBarButtonItem(customView: titleButton)
        titleButton.showsLargeContentViewer = true
        titleButton.addInteraction(UILargeContentViewerInteraction())
        updateTitle()
    }

    private lazy var filterButton = UIBarButtonItem(
        image: DesignSystem.icon("line.3.horizontal.decrease.circle"), menu: filterMenu())

    private func configureNavItems() {
        refreshRightBarItems()
    }

    /// One trailing menu button carries both feed filters — Originals and (on
    /// Following) the chronological sort — so the bar holds at most two
    /// trailing items and the header never crowds or lurches on a mode switch.
    private func filterMenu() -> UIMenu {
        var children: [UIMenuElement] = [
            UIAction(title: "Originals only", image: DesignSystem.icon("line.3.horizontal.decrease"),
                     state: originals ? .on : .off) { [weak self] _ in self?.toggleOriginals() },
        ]
        if following {
            children.append(UIAction(title: "Chronological order", image: DesignSystem.icon("clock"),
                                     state: chronological ? .on : .off) { [weak self] _ in self?.toggleChronological() })
        }
        let hidden = viewModel.hiddenPosts.value.count
        if hidden > 0, isHomeSource {
            children.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Hidden posts (\(hidden))", image: DesignSystem.icon("eye.slash")) { [weak self] _ in
                    guard let self else { return }
                    self.navigationController?.pushViewController(
                        HiddenPostsViewController(viewModel: self.viewModel), animated: true)
                },
            ]))
        }
        return UIMenu(children: children)
    }

    private func refreshRightBarItems() {
        filterButton.menu = filterMenu()
        let filterActive = originals || (chronological && following)
        filterButton.image = DesignSystem.icon(
            filterActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        navigationItem.rightBarButtonItems = [isHomeSource ? filterButton : nil, unreadBarButton].compactMap { $0 }
    }

    private func updateTitle() {
        let name = HomeFeedChoice.title(for: viewModel.source)
        titleButton.menu = sourceMenu()
        titleButton.showsMenuAsPrimaryAction = true
        var config = UIButton.Configuration.plain()
        config.title = name
        config.image = DesignSystem.icon("chevron.down", pointSize: 12, weight: .semibold)
        config.imagePlacement = .trailing
        config.imagePadding = 4
        config.baseForegroundColor = DesignSystem.Color.label
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = DesignSystem.Typography.barTitle()
            return out
        }
        titleButton.configuration = config
        titleButton.largeContentTitle = name
        titleButton.titleLabel?.numberOfLines = 1
        titleButton.titleLabel?.lineBreakMode = .byTruncatingTail
        titleButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private func sourceMenu() -> UIMenu {
        let active = HomeFeedChoice(source: viewModel.source)
        return UIMenu(children: HomeFeedChoice.allCases.map { choice in
            UIAction(title: choice.title, image: DesignSystem.icon(choice.symbol),
                     state: choice == active ? .on : .off) { [weak self] _ in self?.choose(choice) }
        })
    }

    /// The feed the Home tab is showing, for the sidebar to mark.
    var currentChoice: HomeFeedChoice? { HomeFeedChoice(source: viewModel.source) }

    /// Opens one of the feeds the title menu offers, for the sidebars' own rows.
    /// The iPhone's can choose one before the tab has ever been shown, so the
    /// screen loads first.
    func selectFeed(_ choice: HomeFeedChoice) {
        loadViewIfNeeded()
        switch choice {
        case .forYou: switchHome(following: false)
        case .following: switchHome(following: true)
        case .mentions:
            viewModel.updateSource(.mentions)
            afterSwitch()
        case .bookmarks:
            viewModel.updateSource(.bookmarks(query: ""))
            afterSwitch()
        }
    }

    private func choose(_ choice: HomeFeedChoice) {
        switch choice {
        case .forYou: switchHome(following: false)
        case .following: switchHome(following: true)
        case .mentions:
            viewModel.updateSource(.mentions)
            afterSwitch()
        case .bookmarks: promptBookmarks()
        }
    }

    private func promptBookmarks() {
        let alert = UIAlertController(
            title: "Bookmarks",
            message: "Search your bookmarks by keyword, or leave it empty to see them all.",
            preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = "keyword (optional)"
            $0.autocapitalizationType = .none
            $0.returnKeyType = .search
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Show", style: .default) { [weak self, weak alert] _ in
            let query = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self?.viewModel.updateSource(.bookmarks(query: query))
            self?.afterSwitch()
        })
        present(alert, animated: true)
    }

    private func switchHome(following: Bool, persist: Bool = true) {
        self.following = following
        if persist { ClientSettings.homeFollowing = following }
        viewModel.updateSource(.home(following: following, originals: originals))
        setChronologicalSort(chronological && following)
        updateTabBarItem()
        afterSwitch()
    }

    /// Flips For You ↔ Following — bound to a double-tap on the Home tab.
    func toggleFeedMode() {
        Haptics.selection()
        switchHome(following: !following)
    }

    #if DEBUG
    /// Screenshot router entry point: jump straight to the Following feed
    /// without persisting the mode, so a QA run can't contaminate later runs
    /// (or the user's real preference).
    func debugSwitchToFollowing() { switchHome(following: true, persist: false) }

    /// Screenshot router: scrolls the feed `points` past its top once it has
    /// had time to load.
    func debugScroll(by points: CGFloat) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self else { return }
            self.collectionView.setContentOffset(
                CGPoint(x: 0, y: points - self.collectionView.adjustedContentInset.top), animated: false)
        }
    }
    #endif

    private func toggleOriginals() {
        originals.toggle()
        ClientSettings.homeOriginals = originals
        Haptics.selection()
        if case .home = viewModel.source {
            viewModel.updateSource(.home(following: following, originals: originals))
        }
        refreshRightBarItems()
    }

    /// Toggles strict newest-first ordering of the Following feed.
    private func toggleChronological() {
        chronological.toggle()
        ClientSettings.followingChronological = chronological
        Haptics.selection()
        setChronologicalSort(chronological && following)
        refreshRightBarItems()
    }

    /// Mirrors the live feed mode onto the tab bar so the Home tab reads
    /// "Following" (not "For You") while in Following mode, and vice versa.
    private func updateTabBarItem() {
        let title = following ? "Following" : "For You"
        let image = DesignSystem.icon(following ? "person.2.fill" : "sparkles")
        tabBarItem.title = title
        tabBarItem.image = image
        navigationController?.tabBarItem.title = title
        navigationController?.tabBarItem.image = image
        noteScreenForWindow()
    }

    private func afterSwitch() {
        setChronologicalSort(isHomeSource && chronological && following)
        updateTitle()
        refreshRightBarItems()
        scrollToTop(animated: false)
    }

    private func configureComposeButton() {
        var config = UIButton.Configuration.unragerProminentGlass()
        config.image = DesignSystem.icon("square.and.pencil", pointSize: 20, weight: .semibold)
        let button = UIButton(configuration: config)
        button.setConcentricCorners(minimum: 28)
        button.addAction(UIAction { [weak self] _ in self?.presentCompose() }, for: .touchUpInside)
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.composeMenuElements() ?? [])
            },
        ])
        button.accessibilityLabel = "Compose"
        button.accessibilityHint = "Starts a new post. Touch and hold for more."
        view.addManaged(button)
        composeButton = button
        composeInColumn = button.trailingAnchor.constraint(
            equalTo: contentGuide.trailingAnchor, constant: -DesignSystem.Spacing.l)
        composeAtEdge = button.trailingAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -DesignSystem.Spacing.l)
        var placement = [
            button.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -DesignSystem.Spacing.l),
            button.widthAnchor.constraint(equalToConstant: 56),
            button.heightAnchor.constraint(equalToConstant: 56),
        ]
        if let composeInColumn { placement.append(composeInColumn) }
        NSLayoutConstraint.activate(placement)
    }

    /// The compose button rides the column's corner, or the window's when the
    /// feed is a board across the whole window.
    private weak var composeButton: UIButton?
    private var composeInColumn: NSLayoutConstraint?
    private var composeAtEdge: NSLayoutConstraint?

    override func setGrid(_ on: Bool) {
        let wasGrid = usesGrid
        super.setGrid(on)
        guard let composeButton, usesGrid != wasGrid else { return }
        composeInColumn?.isActive = !usesGrid
        composeAtEdge?.isActive = usesGrid
        guard composeButton.window != nil else { return }
        UIView.animate(withDuration: 0.25) { composeButton.superview?.layoutIfNeeded() }
    }

    /// The iPad's chrome carries compose — the rail's Post, or the round button
    /// beside the floating bar — so the feed's own goes away rather than
    /// doubling it, or hiding behind the bar in a narrow window.
    override func setChromeCarriesCompose(_ carries: Bool) {
        guard let composeButton, composeButton.alpha != (carries ? 0 : 1) else { return }
        composeButton.isUserInteractionEnabled = !carries
        composeButton.accessibilityElementsHidden = carries
        guard composeButton.window != nil else {
            composeButton.alpha = carries ? 0 : 1
            return
        }
        UIView.animate(withDuration: 0.2) { composeButton.alpha = carries ? 0 : 1 }
    }

    private func presentCompose(opensPhotoPicker: Bool = false) {
        let compose = ComposeViewController(mode: .new, opensPhotoPicker: opensPhotoPicker)
        present(UINavigationController.sheet(rootViewController: compose), animated: true)
    }

    /// What a touch and hold on the compose button offers, built each time it
    /// opens so it reflects the feed as it is then: writing, the feed's own
    /// shortcuts, and which app a post goes through.
    func composeMenuElements() -> [UIMenuElement] {
        let writing = UIMenu(options: .displayInline, children: [
            UIAction(title: "New post", image: DesignSystem.icon("square.and.pencil")) { [weak self] _ in
                self?.presentCompose()
            },
            UIAction(title: "Post with a photo", image: DesignSystem.icon("photo.badge.plus")) { [weak self] _ in
                self?.presentCompose(opensPhotoPicker: true)
            },
        ])
        var feed: [UIMenuElement] = [
            UIAction(title: "Refresh", image: DesignSystem.icon("arrow.clockwise")) { [weak self] _ in
                Haptics.selection()
                self?.viewModel.refresh()
            },
            UIAction(title: "Jump to top", image: DesignSystem.icon("arrow.up.to.line")) { [weak self] _ in
                Haptics.selection()
                self?.scrollToTop(animated: true)
            },
        ]
        if viewModel.supportsSeenTracking, viewModel.unreadCount > 0 {
            feed.append(UIAction(
                title: "Mark \(viewModel.unreadCount) as read", image: DesignSystem.icon("checkmark.circle")
            ) { [weak self] _ in
                Haptics.success()
                self?.viewModel.markAllRead()
            })
        }
        let viaX = AppSettings.composeViaOfficialApp
        let destination = UIAction(
            title: "Post with the X app", image: DesignSystem.icon("arrow.up.forward.app"),
            state: viaX ? .on : .off
        ) { _ in
            Haptics.selection()
            AppSettings.composeViaOfficialApp.toggle()
        }
        return [writing, UIMenu(options: .displayInline, children: feed), UIMenu(options: .displayInline, children: [destination])]
    }
}

/// The feeds the Home title menu switches between, and the title each source
/// shows: a keyword-filtered Bookmarks list names its keyword, so the header
/// never reads as the full list.
enum HomeFeedChoice: CaseIterable {
    case forYou, following, mentions, bookmarks

    static let keywordLimit = 18

    init?(source: TimelineViewModel.Source) {
        switch source {
        case let .home(following, _): self = following ? .following : .forYou
        case .mentions: self = .mentions
        case .bookmarks: self = .bookmarks
        default: return nil
        }
    }

    /// A stable name for the sidebar's rows.
    var key: String {
        switch self {
        case .forYou: "forYou"
        case .following: "following"
        case .mentions: "mentions"
        case .bookmarks: "bookmarks"
        }
    }

    var title: String {
        switch self {
        case .forYou: "For You"
        case .following: "Following"
        case .mentions: "Mentions"
        case .bookmarks: "Bookmarks"
        }
    }

    var symbol: String {
        switch self {
        case .forYou: "sparkles"
        case .following: "person.2"
        case .mentions: "at"
        case .bookmarks: "bookmark"
        }
    }

    static func title(for source: TimelineViewModel.Source) -> String {
        guard let choice = HomeFeedChoice(source: source) else { return "Home" }
        guard case let .bookmarks(query) = source else { return choice.title }
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return choice.title }
        let shown = keyword.count > keywordLimit ? String(keyword.prefix(keywordLimit - 1)) + "…" : keyword
        return "\(choice.title) · \u{201C}\(shown)\u{201D}"
    }
}
