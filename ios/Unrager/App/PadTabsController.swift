import MidgarUI
import UIKit
import UnragerKit

/// The iPad's tabs. A wide window stands the app's sidebar in the system's own
/// split view, beside the chosen tab's stack; any other window, and a wide one
/// whose sidebar is closed, floats the tabs in a bar along the bottom, with the
/// same sidebar a swipe away as a drawer (`AppSidebar`). The tab's feed fills
/// the rest as a board of cards, and a post opens on the tab's own stack the
/// platform's way (`PostOpening`).
final class PadTabsController: UIViewController {
    /// A tab was chosen from the bar.
    var onSelect: ((Int) -> Void)?
    /// The tab already showing was tapped again.
    var onReselect: ((Int) -> Void)?
    /// The round compose button.
    var onCompose: (() -> Void)?
    /// What a long press on the compose button offers: the tab in front's own
    /// choices where it has them.
    var composeMenu: (() -> [UIMenuElement])?
    /// Makes the sidebar for the split view's column.
    var makeSidebarColumn: (() -> UIViewController)?
    /// The sidebar moved into its column, or out of it.
    var onArrangementChange: (() -> Void)?

    private(set) var selectedIndex = 0
    private(set) var layout = PadLayout.resolve(window: CGSize(width: 834, height: 1194))

    private var tabs: [TabItem] = []
    private var controllers: [UINavigationController] = []

    /// The system's split view, in a window wide enough for the sidebar to stand.
    private var split: UISplitViewController?
    private let bar = TabChromeBar()
    /// Where the reader's thumbs reach in this window, read from where the
    /// window sits on the screen.
    private(set) var reach = PadReach.standard
    /// The compose button: level with the floating bar in the corner where
    /// there is room, just above its outer end where there isn't, and on its
    /// own in the trailing corner beside a standing sidebar.
    private let composeOrb = UIButton(configuration: .unragerProminentGlass())
    /// The way back and the open post's own actions, low and to one side.
    private let dock = DetailDock()
    private var dockConstraints: [NSLayoutConstraint] = []
    private var barConstraints: [NSLayoutConstraint] = []
    /// The floating bar's width, and the width it has with every tab showing.
    private var barWidth: NSLayoutConstraint?
    private var fullBarWidth: CGFloat = 0
    /// Whether the floating bar has drawn in to the chosen tab, which it does
    /// as the reader scrolls on, the way the phone's tab bar does.
    private var barMinimized = false
    /// The list a drag in progress is scrolling.
    private weak var draggedList: UIScrollView?
    /// The window width the controls were last laid out for: the size a resize
    /// is going to, never a frame read halfway through it.
    private var layoutWidth: CGFloat = 0

    override var childForStatusBarStyle: UIViewController? { frontStack }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DesignSystem.Color.background

        bar.onTab = { [weak self] index in self?.tapped(index) }
        view.addManaged(bar)
        configureComposeOrb()
        view.addManaged(dock)
        dock.isHidden = true
        dock.alpha = 0
        dock.onWayBack = { [weak self] in self?.goBack() }

        let scrollWatch = UIPanGestureRecognizer(target: self, action: #selector(listDragged))
        scrollWatch.delegate = self
        scrollWatch.cancelsTouchesInView = false
        scrollWatch.delaysTouchesBegan = false
        scrollWatch.delaysTouchesEnded = false
        view.addGestureRecognizer(scrollWatch)

        NotificationCenter.default.addObserver(self, selector: #selector(windowMoved),
                                               name: PadReach.windowMoved, object: nil)
    }

    private func configureComposeOrb() {
        var config = UIButton.Configuration.unragerProminentGlass()
        config.image = DesignSystem.icon("square.and.pencil", pointSize: 20, weight: .semibold)
        composeOrb.configuration = config
        composeOrb.accessibilityLabel = "New post"
        composeOrb.accessibilityHint = "Touch and hold for more."
        composeOrb.addAction(UIAction { [weak self] _ in self?.onCompose?() }, for: .touchUpInside)
        composeOrb.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.composeMenu?() ?? [])
            },
        ])
        composeOrb.pointerStyleProvider = { button, _, _ in
            UIPointerStyle(effect: .lift(UITargetedPreview(view: button)), shape: .roundedRect(button.bounds, radius: button.bounds.height / 2))
        }
        view.addManaged(composeOrb)
    }

    // MARK: - Window

    /// The system moved the window without resizing it — another app took the
    /// other side of the screen, or the window was dragged — so the edge its
    /// thumb is on may have changed with no layout pass to say so.
    @objc private func windowMoved() {
        refreshReach(animated: true)
    }

    /// Reads where the thumbs are and, if that moved, puts the floating
    /// controls under them.
    private func refreshReach(animated: Bool = false) {
        let read = PadReach.reading(view)
        guard read != reach else { return }
        reach = read
        layoutFloatingControls()
        if animated { animateLayout() }
    }

    /// The layout for a window of `size`, with the sidebar as the reader left it.
    private func resolvedLayout(for size: CGSize) -> PadLayout {
        PadLayout.resolve(window: size, screen: view.window?.windowScene?.screen.bounds.size,
                          closed: !ClientSettings.padSidebarShown)
    }

    /// A window about to change size moves its controls with the system's own
    /// animation, from the size it is going to have, rather than catching up on
    /// the next layout pass at whatever size that pass happens to read.
    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard size.width > 0, size.height > 0 else { return }
        #if DEBUG
        ResizeTimer.shared.begin(size)
        #endif
        coordinator.animate { _ in
            self.apply(self.resolvedLayout(for: size), width: size.width)
            self.view.layoutIfNeeded()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        apply(resolvedLayout(for: size), width: size.width)
        refreshReach()
        applyBoard()
        applySafeArea()
        #if DEBUG
        logLayout(size)
        #endif
    }

    #if DEBUG
    private var loggedSize: CGSize = .zero

    private func logLayout(_ size: CGSize) {
        guard ProcessInfo.processInfo.environment["UNRAGER_LAYOUT_LOG"] != nil, size != loggedSize else { return }
        loggedSize = size
        let page = frontStack?.view
        AppLogger.shared.info(
            "pad layout \(layout) view=\(size) page=\(page?.frame ?? .zero) insets=\(page?.safeAreaInsets ?? .zero) bar=\(bar.frame)",
            category: .app)
    }
    #endif

    /// Takes on a new layout: where the sidebar stands, then the controls that
    /// float over the page.
    private func apply(_ resolved: PadLayout, width: CGFloat) {
        let widthMoved = abs(width - layoutWidth) > 0.5
        let changed = resolved != layout || barConstraints.isEmpty
        guard changed || widthMoved else { return }
        layoutWidth = width
        layout = resolved
        if layout.chrome != .bottom { setBarMinimized(false) }
        arrange()
        layoutFloatingControls()
        guard changed else { return }
        refreshDock()
        applyFloatingVisibility()
        applyBoard()
        applySafeArea()
    }

    private func animateLayout() {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0.2,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.view.layoutIfNeeded()
        }
    }

    // MARK: - Sidebar

    /// Whether this window has room for the sidebar to stand, open or closed.
    var standsSidebar: Bool { split != nil }

    /// Closes the standing sidebar, or opens it again: ⌘\ and the menu bar.
    func toggleSidebar() {
        guard let split else { return }
        let opens = split.displayMode == .secondaryOnly
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.3) {
            split.preferredDisplayMode = opens ? .oneBesideSecondary : .secondaryOnly
            split.view.layoutIfNeeded()
        }
    }

    /// Puts the tab in front where this window shows it: beside the sidebar in
    /// a split view when there is room, filling the window when there is not.
    /// The stacks themselves move over whole, as they were left.
    private func arrange() {
        guard !controllers.isEmpty, layout.hasSidebarRoom != (split != nil) || frontStack?.parent == nil else { return }
        let hadSplit = split != nil
        if layout.hasSidebarRoom != hadSplit {
            clearStage()
            if layout.hasSidebarRoom { installSplit() }
        }
        showFrontStack()
        if hadSplit != (split != nil) { onArrangementChange?() }
    }

    private func installSplit() {
        guard let column = makeSidebarColumn?() else { return }
        let split = UISplitViewController(style: .doubleColumn)
        split.preferredSplitBehavior = .tile
        split.preferredDisplayMode = ClientSettings.padSidebarShown ? .oneBesideSecondary : .secondaryOnly
        split.minimumPrimaryColumnWidth = PadLayout.narrowestSidebar
        split.maximumPrimaryColumnWidth = PadLayout.widestSidebar
        split.preferredPrimaryColumnWidth = layout.metrics.sidebar
        split.setViewController(column, for: .primary)
        split.view.backgroundColor = DesignSystem.Color.background
        embed(split)
        split.delegate = self
        self.split = split
    }

    private func showFrontStack() {
        guard let front = frontStack else { return }
        if let split {
            guard split.viewController(for: .secondary) !== front else { return }
            split.setViewController(front, for: .secondary)
        } else if front.parent !== self {
            clearStage()
            embed(front)
        }
    }

    /// Fills the window with `child`, under everything that floats.
    private func embed(_ child: UIViewController) {
        addChild(child)
        child.view.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(child.view, at: 0)
        child.view.pinEdges(to: view)
        child.didMove(toParent: self)
    }

    /// Takes whatever fills the window out of it, keeping every stack alive.
    /// The split view has to give its columns back first: one that still counts a
    /// stack as its own takes the navigation bar off it, or the whole page.
    private func clearStage() {
        if let split {
            split.delegate = nil
            split.setViewController(nil, for: .secondary)
            split.setViewController(nil, for: .primary)
        }
        split = nil
        for child in children { release(child) }
        for stack in controllers where stack.parent != nil { release(stack) }
    }

    private func release(_ child: UIViewController) {
        child.willMove(toParent: nil)
        child.viewIfLoaded?.removeFromSuperview()
        child.removeFromParent()
    }

    // MARK: - Tabs

    func setControllers(_ controllers: [UINavigationController], tabs: [TabItem], selected: Int) {
        self.controllers = controllers
        self.tabs = tabs
        selectedIndex = controllers.indices.contains(selected) ? selected : 0
        refreshItems()
        showSelection()
    }

    /// Moves to the tab at `index`, from wherever it was chosen.
    func select(_ index: Int) {
        guard controllers.indices.contains(index) else { return }
        setBarMinimized(false)
        selectedIndex = index
        refreshItems()
        showSelection()
    }

    private func showSelection() {
        guard isViewLoaded, layoutWidth > 0 else { return }
        arrange()
        showFrontStack()
        refreshBoard()
        view.setNeedsLayout()
    }

    /// Re-reads each tab's `tabBarItem` — a Home tab that names the feed it is
    /// on, and the unread count — so the bar never disagrees with the screens
    /// behind it. The bar's width is made of its tabs, so a change in their
    /// number places it again.
    func refreshItems() {
        let count = bar.tabCount
        bar.setTabs(zip(tabs, controllers).map { tab, controller in
            let item = controller.tabBarItem
            return TabChromeBar.Tab(title: item?.title ?? tab.title, image: item?.image ?? DesignSystem.icon(tab.symbol),
                                    badge: item?.badgeValue)
        }, chosen: selectedIndex)
        if bar.tabCount != count, layoutWidth > 0 { layoutFloatingControls() }
    }

    /// A tap on the bar: another tab is chosen; the tab in front closes what is
    /// open over its list or, on the list itself, is reported, since two in a
    /// row flip Home between For You and Following. A bar drawn in only opens.
    private func tapped(_ index: Int) {
        if barMinimized {
            setBarMinimized(false)
        } else if index != selectedIndex {
            onSelect?(index)
        } else if pageOnScreen {
            frontStack?.popToRootViewController(animated: true)
        } else {
            onReselect?(index)
        }
    }

    /// The tab in front's own stack.
    private var frontStack: UINavigationController? {
        controllers.indices.contains(selectedIndex) ? controllers[selectedIndex] : nil
    }

    /// Whether a post or a page is open over the tab's own list.
    private var pageOnScreen: Bool { (frontStack?.viewControllers.count ?? 0) > 1 }

    // MARK: - Keyboard

    override var keyCommands: [UIKeyCommand]? {
        guard pageOnScreen else { return nil }
        let back = UIKeyCommand(title: "Back", action: #selector(goBack), input: UIKeyCommand.inputEscape)
        back.wantsPriorityOverSystemBehavior = true
        return [back]
    }

    /// Escape, and the dock's own way back, step back one page.
    @objc private func goBack() {
        frontStack?.popViewController(animated: true)
    }

    // MARK: - Board

    /// A tab pushed or popped a screen: the board belongs to whatever feed is in
    /// front now, and the dock and the bar to whatever page is, so ask again.
    func refreshBoard() {
        applySafeArea()
        applyBoard()
        refreshDock()
        applyFloatingVisibility(animated: true)
    }

    /// A page is about to show on the tab in front: the bar makes way for the
    /// post's dock, and comes back as the post closes, with the system's own
    /// zoom or slide rather than after it — and back again if a swipe back is
    /// let go of before it lands.
    func stackWillShow(_ navigationController: UINavigationController) {
        guard navigationController === frontStack else { return }
        setBarMinimized(false)
        refreshDock()
        applyFloatingVisibility(animated: true, alongside: navigationController.transitionCoordinator)
    }

    /// Boards every feed of the tab in front, where the tab's list spreads into
    /// one; Settings is a column of forms and reads better as one.
    private func applyBoard() {
        for (index, controller) in controllers.enumerated() {
            let boards = index == selectedIndex && tabs[index].offersBoard
            for host in boardHosts(in: controller.topViewController) {
                host.setGrid(boards)
                host.setChromeCarriesCompose(true)
            }
        }
    }

    /// Every feed in the tab's front screen — a profile's own posts, and the
    /// replies list it holds under the same header, so switching tabs on a
    /// profile keeps the board. A pushed list is a reading screen and returns
    /// nothing, so nothing behind it animates.
    private func boardHosts(in controller: UIViewController?) -> [FeedViewController] {
        guard let controller else { return [] }
        var hosts: [FeedViewController] = []
        if let feed = controller as? FeedViewController { hosts.append(feed) }
        for child in controller.children { hosts.append(contentsOf: boardHosts(in: child)) }
        return hosts
    }

    // MARK: - Minimising the bar

    /// Draws the floating bar in to the chosen tab, or lets it out again.
    private func setBarMinimized(_ minimized: Bool) {
        let wanted = minimized && layout.chrome == .bottom && dockProvider == nil
        guard wanted != barMinimized else { return }
        barMinimized = wanted
        let change = {
            self.bar.setMinimized(wanted)
            self.barWidth?.constant = self.currentBarWidth
            self.view.layoutIfNeeded()
        }
        guard view.window != nil, !UIAccessibility.isReduceMotionEnabled else {
            change()
            return
        }
        UIView.animate(withDuration: 0.32, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.2,
                       options: [.allowUserInteraction, .beginFromCurrentState], animations: change)
    }

    private var currentBarWidth: CGFloat {
        barMinimized ? layout.metrics.barItemWidth + 20 : fullBarWidth
    }

    /// How far a finger travels before the bar answers it.
    private static let barDragThreshold: CGFloat = 28

    /// Follows a drag on the list in front: scrolling on draws the bar in,
    /// scrolling back lets it out, and a list back at its top always shows it.
    @objc private func listDragged(_ gesture: UIPanGestureRecognizer) {
        guard layout.chrome == .bottom else { return }
        switch gesture.state {
        case .began:
            let touched = view.hitTest(gesture.location(in: view), with: nil)
            draggedList = touched.flatMap(Self.verticalList(holding:))
        case .changed:
            guard let list = draggedList else { return }
            let travel = gesture.translation(in: view)
            guard abs(travel.y) > abs(travel.x), abs(travel.y) > Self.barDragThreshold else { return }
            gesture.setTranslation(.zero, in: view)
            setBarMinimized(travel.y < 0 && !Self.isAtTop(list))
        default:
            if let list = draggedList, Self.isAtTop(list) { setBarMinimized(false) }
            draggedList = nil
        }
    }

    private static func isAtTop(_ list: UIScrollView) -> Bool {
        list.contentOffset.y <= -list.adjustedContentInset.top + 8
    }

    /// The list `view` sits in that scrolls up and down, if it has more to
    /// show than fits.
    private static func verticalList(holding view: UIView) -> UIScrollView? {
        var next: UIView? = view
        while let candidate = next {
            if let list = candidate as? UIScrollView, list.isScrollEnabled,
               list.contentSize.height > list.bounds.height {
                return list
            }
            next = candidate.superview
        }
        return nil
    }

    // MARK: - Floating controls

    /// Places the bar, the compose button and the dock for this window.
    private func layoutFloatingControls() {
        NSLayoutConstraint.deactivate(barConstraints + dockConstraints)
        let metrics = layout.metrics
        let safe = view.safeAreaLayoutGuide
        let lift = PadLayout.barLift(for: layout.frame)
        let margin = PadReach.dockMargin
        let gap = PadReach.dockGap
        let plan = reach.dock(width: layoutWidth, tabs: bar.tabCount, itemWidth: metrics.barItemWidth,
                              maximumBar: metrics.barWidth, button: metrics.barHeight)
        fullBarWidth = plan.barWidth
        let width = bar.widthAnchor.constraint(equalToConstant: currentBarWidth).priority(.defaultHigh)
        barWidth = width
        bar.setHeight(metrics.barHeight)
        barConstraints = [
            width,
            bar.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -lift),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: margin),
            bar.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -margin),
            composeOrb.widthAnchor.constraint(equalToConstant: metrics.barHeight),
            composeOrb.heightAnchor.constraint(equalToConstant: metrics.barHeight),
            plan.composeBesideBar || layout.chrome == .sidebar
                ? composeOrb.bottomAnchor.constraint(equalTo: bar.bottomAnchor)
                : composeOrb.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -gap),
            controlsSide == .leading
                ? composeOrb.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: margin)
                : composeOrb.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -margin),
        ]
        switch (plan.placement, plan.composeBesideBar) {
        case (.centred, _):
            barConstraints.append(bar.centerXAnchor.constraint(equalTo: safe.centerXAnchor))
        case (.hugging(.leading), true):
            barConstraints.append(bar.leadingAnchor.constraint(equalTo: composeOrb.trailingAnchor, constant: gap))
        case (.hugging(.trailing), true):
            barConstraints.append(bar.trailingAnchor.constraint(equalTo: composeOrb.leadingAnchor, constant: -gap))
        case (.hugging(.leading), false):
            barConstraints.append(bar.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: margin))
        case (.hugging(.trailing), false):
            barConstraints.append(bar.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -margin))
        }
        let inset: CGFloat = 16
        dockConstraints = [
            dock.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -lift),
            dock.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: margin),
            dock.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -margin),
            controlsSide == .trailing
                ? dock.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -inset).priority(.defaultHigh)
                : dock.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: inset).priority(.defaultHigh),
        ]
        dock.setHeight(metrics.barHeight)
        NSLayoutConstraint.activate(barConstraints + dockConstraints)
    }

    /// The side the compose button and the dock go to: under the thumb, and
    /// always away from a sidebar that stands.
    private var controlsSide: PadReach.Side {
        layout.chrome == .sidebar ? .trailing : reach.primarySide
    }

    /// The open page's dock, where it has one: a post's reply, repost, like and
    /// share within reach of a thumb.
    private var dockProvider: (any DetailDockProviding)? {
        guard pageOnScreen else { return nil }
        return frontStack?.topViewController as? any DetailDockProviding
    }

    /// Which floating controls show: the bar and its compose button, or the
    /// dock of the post that is open. A standing sidebar needs no bar.
    private func applyFloatingVisibility(animated: Bool = false,
                                         alongside coordinator: (any UIViewControllerTransitionCoordinator)? = nil) {
        let showsDock = dockProvider != nil
        let showsBar = !showsDock && layout.chrome == .bottom
        if showsDock { dock.isHidden = false }
        for (control, shows) in [(bar, showsBar), (composeOrb, !showsDock), (dock, showsDock)] as [(UIView, Bool)] {
            control.isUserInteractionEnabled = shows
            control.accessibilityElementsHidden = !shows
        }
        let change = {
            self.dock.alpha = showsDock ? 1 : 0
            self.bar.alpha = showsBar ? 1 : 0
            self.composeOrb.alpha = showsDock ? 0 : 1
        }
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            change()
            dock.isHidden = !showsDock
            return
        }
        if let coordinator {
            coordinator.animate { _ in
                change()
            } completion: { context in
                guard !context.isCancelled else {
                    self.refreshDock()
                    self.applyFloatingVisibility(animated: true)
                    return
                }
                self.dock.isHidden = self.dock.alpha == 0
            }
            return
        }
        UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            change()
        } completion: { _ in
            self.dock.isHidden = self.dock.alpha == 0
        }
    }

    /// Fills the dock for the post on top of the tab's stack: the way back, and
    /// the post's own actions.
    private func refreshDock() {
        guard let provider = dockProvider, let top = frontStack?.topViewController else { return }
        provider.onDockChange = { [weak self, weak top] in
            guard let self, let top, self.frontStack?.topViewController === top else { return }
            self.refreshDock()
        }
        dock.configure(actions: provider.dockActions())
    }

    /// Where the bar starts, for a message that has to stay above it; nil while
    /// the sidebar stands instead.
    func bottomBarTop(in window: UIWindow) -> CGFloat? {
        guard layout.chrome == .bottom, bar.window === window else { return nil }
        return bar.convert(bar.bounds, to: window).minY
    }

    /// The bar, the compose button and the dock float over the page, so every
    /// list inside the tab in front is given their height as a bottom inset:
    /// content scrolls under the glass, as it does under the system's bars, and
    /// its last row can always be brought clear.
    private func applySafeArea() {
        guard let front = frontStack else { return }
        let dockClearance = layout.metrics.barHeight + PadLayout.barLift(for: layout.frame) + 10
        for screen in front.viewControllers {
            let docked = screen !== front.viewControllers.first && screen is any DetailDockProviding
            screen.viewIfLoaded?.clearBottomBar(docked ? dockClearance : layout.metrics.barClearance)
        }
    }
}

extension PadTabsController: UISplitViewControllerDelegate {
    /// The sidebar opened or closed, from its own button, a swipe or ⌘\: that
    /// is how the next window opens, and a closed one hands the tabs to the bar.
    func splitViewController(_ svc: UISplitViewController, willChangeTo displayMode: UISplitViewController.DisplayMode) {
        guard svc === split else { return }
        ClientSettings.padSidebarShown = displayMode != .secondaryOnly
        let size = view.bounds.size
        apply(resolvedLayout(for: size), width: size.width)
    }
}

extension PadTabsController: UIGestureRecognizerDelegate {
    /// The watch on the list's drags never competes with the list, or with
    /// anything else, for the touch.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}
