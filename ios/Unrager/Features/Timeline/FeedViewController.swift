import UIKit
import Combine
import UnragerKit

/// Generic tweet-feed screen: compositional layout + diffable data source over
/// `Tweet.ID`, prefetching, pull-to-refresh and infinite scroll. Home, Search,
/// profile timelines, bookmarks and mentions all reuse it by swapping the
/// view model's `Source`.
class FeedViewController: UIViewController, TweetActionHandling {
    let viewModel: TimelineViewModel
    private(set) var collectionView: UICollectionView!
    /// The centred, width-capped column the list lives in; subclasses pin their
    /// own floating chrome (Home's compose button) to it so it rides with the
    /// posts rather than the screen edge.
    private(set) var contentGuide: UILayoutGuide!
    private var laidOutWidth: CGFloat = 0
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var tweetsByID: [String: Tweet] = [:]
    /// The post the list last drew as pinned.
    private var shownPinnedID: String?
    private var cancellables = Set<AnyCancellable>()
    private let emptyState = EmptyStateView()
    /// With a header on the feed (a profile), the empty and error state sits
    /// under it, so a header that grows moves it down.
    private var headerSizeObserver: NSKeyValueObservation?
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private let skeleton = FeedSkeletonView()
    private var showsSkeleton = false
    private var contentSizeObservation: NSKeyValueObservation?
    /// Until when rows coming on screen glide in one after another: set when a
    /// list that was empty first fills, so the first posts arrive as a wave
    /// rather than all at once.
    private var entranceUntil: CFTimeInterval = 0
    private let collectingLabel = UILabel()
    private var collectingStorage: MetalCollectingView?
    private var showsCollecting = false
    /// Built only when the filter's collect-then-show phase actually runs: it
    /// owns a Metal device and compiles its shader, which feeds that never
    /// collect (profiles, search, bookmarks) have no reason to pay for.
    private var collectingView: MetalCollectingView {
        if let collectingStorage { return collectingStorage }
        let made = MetalCollectingView(frame: .zero)
        made.isHidden = true
        view.addManaged(made)
        made.pinEdges(to: view)
        view.insertSubview(made, belowSubview: collectionView)
        collectingStorage = made
        return made
    }
    private var lastErrorText: String?
    /// A glass "updated Nm ago" pill in the middle of Home's navigation bar,
    /// surfacing the materialized buffer's freshness. It drifts in and out
    /// without taking any space, so nothing on screen ever moves, and it is
    /// non-interactive: taps pass straight through. Hidden on non-Home feeds
    /// and while the buffer is cold.
    private let freshnessPill = UIVisualEffectView.glass()
    private let freshnessLabel = UILabel()
    /// Re-derives the "updated Nm ago" pill while the feed is on screen, so it
    /// climbs live instead of freezing at the value from the last load.
    private var freshnessTimer: Timer?
    /// Auto-hides the "updated Nm ago" pill a few seconds after it appears, and
    /// stays hidden (the 20s tick won't re-pop it) until the feed is entered
    /// again — it's a glance, not a permanent fixture.
    private var freshnessHideWork: DispatchWorkItem?
    private var freshnessDismissed = false
    /// Set while the pill says a refresh failed, so the "updated Nm ago" tick
    /// can't write over the notice before it has been read.
    private var staleNoticeShowing = false
    /// The pill's two places: centred in the navigation bar between its
    /// controls, or just under the bar when it would run into them.
    private var freshnessInBar: NSLayoutConstraint!
    private var freshnessUnderBar: NSLayoutConstraint!
    private var freshnessCentre: NSLayoutConstraint!
    /// Set between drag-begin and the feed coming to rest. No inline video plays
    /// while scrolling, so `AVPlayer` allocation/decode never lands on the scroll
    /// path — the source of the start-of-scroll frame spike.
    private var isScrolling = false
    /// A feed replace (e.g. the network result landing over the instant cache
    /// seed) that arrived mid-scroll; held until the scroll settles so tweets
    /// never reflow under the user's finger.
    private var pendingTweets: [Tweet]?

    /// Navigation hooks; if unset, falls back to opening the X URL in the browser.
    var openTweet: ((Tweet) -> Void)?
    var openProfile: ((String) -> Void)?

    /// Called on every scroll of the list, for screens that animate with it.
    var onScroll: ((UIScrollView) -> Void)?

    /// Optional scrolling header (e.g. a profile header) shown above the feed.
    var headerView: UIView?

    /// Whether each post's author is ringed for how they stand with the viewer.
    /// A profile's own posts are all one author, whose header already says it.
    var showsAuthorStanding: Bool { headerView == nil }

    /// Draws every row again after something they all follow has changed.
    func redrawRows() {
        guard dataSource != nil else { return }
        dataSource.reconfigureVisibleItems(of: collectionView)
    }

    /// The post every row here quotes, when the screen already shows it.
    var impliedQuoteID: String? { nil }

    /// Keeps an empty feed blank (no spinner, empty or error state) for a
    /// screen whose header already says why there are no posts.
    var hidesEmptyState = false {
        didSet { if oldValue != hidesEmptyState, dataSource != nil { updateChrome() } }
    }
    static let headerKind = "feed-header"
    static let footerKind = "feed-footer"

    private lazy var cellRegistration = UICollectionView.CellRegistration<TweetCell, String> {
        [weak self] cell, indexPath, id in
        guard let self, let tweet = self.tweetsByID[id] else { return }
        PerfProbe.time("configure") {
            self.configure(cell, with: tweet, id: id, width: self.contentWidth)
        }
        self.applyFlag(to: cell, author: tweet.author)
        cell.onTapAuthor = { [weak self] in self?.handleProfile(tweet.author.handle) }
        if let reposter = tweet.retweetedBy {
            cell.onTapReposter = { [weak self] in self?.handleProfile(reposter.handle) }
        }
        cell.onTapItem = { [weak self] index in self?.openMedia(tweet, at: index, inRowOf: tweet) }
        cell.onTapQuotedMedia = { [weak self] quoted, index in self?.openMedia(quoted, at: index, inRowOf: tweet) }
        cell.onTapCard = { [weak self] url in self?.openLink(url) }
        cell.onReply = { [weak self] in self?.presentReply(tweet) }
        cell.onTapQuoted = { [weak self] quoted in self?.handleSelect(quoted) }
        cell.onTapMissingQuote = { [weak self] id in
            PostOpening.open(ThreadViewController(tweetID: id), on: self?.navigationController, zoomingFrom: nil)
        }
        cell.onLike = { [weak self, weak cell] in self?.toggleLike(tweet, cell: cell) }
        cell.onToggleRetweet = { [weak self, weak cell] in self?.toggleRetweet(tweet, cell: cell) }
        cell.onQuote = { [weak self] in self?.presentQuote(tweet) }
        cell.onViewQuotes = { [weak self] in self?.openQuotes(of: tweet) }
        cell.onToggleBookmark = { [weak self, weak cell] in self?.toggleBookmark(tweet, cell: cell) }
        cell.onShare = { [weak self] in self?.shareTweet(tweet) }
        cell.onTapMention = { [weak self] handle in self?.handleProfile(handle) }
        cell.onTapHashtag = { [weak self] query in self?.openHashtag(query) }
        cell.onShowMore = { [weak self] in self?.expandBody(id) }
        cell.onToggleStats = { [weak self] in self?.toggleStats(id) }
        cell.onTapReplyCaption = { [weak self] in
            guard let parentID = tweet.inReplyToTweetID else { return }
            self?.navigationController?.pushViewController(ThreadViewController(tweetID: parentID), animated: true)
        }
        if self.canDeleteTweet(tweet) {
            cell.onDelete = { [weak self] in self?.confirmDelete(tweet) }
        }
        if self.isOwnTweet(tweet) {
            cell.enableLikers { [weak self] in
                self?.navigationController?.pushViewController(LikersViewController(tweetID: tweet.restID, tweet: tweet), animated: true)
            }
        }
    }

    /// The width a post's text and pictures are measured against: the list on a
    /// phone or a narrow window, one column of the board when it is wide.
    private var contentWidth: CGFloat {
        if usesGrid, let gridLayout { return gridLayout.columnWidth }
        return max(120, collectionView.bounds.width)
    }

    /// Lays a post out for the list or for the board, from one place, so a
    /// measured height is measured against exactly what the cell will show.
    private func configure(_ cell: TweetCell, with tweet: Tweet, id: String, width: CGFloat) {
        cell.showsCardSurface = usesGrid
        let limit = expandedBodies.contains(id) ? 0 : (usesGrid ? TweetCell.cardBodyLineLimit : TweetCell.feedBodyLineLimit)
        cell.configure(
            with: tweet, imagesEnabled: AppSettings.imagesEnabled,
            contentWidth: max(120, width), seen: viewModel.isSeen(tweet.restID),
            bodyLineLimit: limit,
            stats: PostStatsPolicy.content(
                for: tweet, expanded: expandedStats.contains(id), isOwn: isOwnTweet(tweet),
                changed: { [weak self] in self?.reconfigure(id, animated: true) }),
            viewerHandle: AppEnvironment.shared.currentHandle,
            pinned: viewModel.pinnedID == id,
            showsStanding: showsAuthorStanding,
            impliedQuoteID: impliedQuoteID)
    }

    /// Tweet ids the user expanded past the feed's body line cap; those rows
    /// render their full text until the screen goes away.
    private var expandedBodies = Set<String>()

    /// Tweet ids whose stats strip the user opened; those rows keep it until the
    /// screen goes away.
    private var expandedStats = Set<String>()

    private func toggleStats(_ id: String) {
        if expandedStats.contains(id) {
            expandedStats.remove(id)
        } else {
            expandedStats.insert(id)
            PostStatsStore.shared.retryIfFailed(id)
        }
        reconfigure(id, animated: true)
    }

    /// Re-renders one row, easing its height if it changed.
    private func reconfigure(_ id: String, animated: Bool) {
        var snapshot = dataSource.snapshot()
        guard snapshot.itemIdentifiers.contains(id) else { return }
        snapshot.reconfigureItems([id])
        dataSource.apply(snapshot, animatingDifferences: animated)
    }

    /// Re-renders one row with its full body after a "Show more" tap.
    private func expandBody(_ id: String) {
        expandedBodies.insert(id)
        var snapshot = dataSource.snapshot()
        guard snapshot.itemIdentifiers.contains(id) else { return }
        snapshot.reconfigureItems([id])
        dataSource.apply(snapshot, animatingDifferences: true)
    }

    init(viewModel: TimelineViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DesignSystem.Color.background
        configureCollectionView()
        configureFreshness()
        configureDataSource()
        configureNavigationDefaults()
        configureUnreadButton()
        bind()
        viewModel.first()
    }

    /// Whether this feed shows its posts as a board of cards — an iPad window
    /// with room for more than one beside another. A feed with a header of its
    /// own (a profile) always keeps its single list.
    private(set) var usesGrid = false
    private var gridLayout: MasonryLayout?
    /// The list sits in the reading column; the board takes the window, so a
    /// wide screen is filled instead of bordered by margins.
    private var guidePins: [NSLayoutConstraint] = []
    private var boardPins: [NSLayoutConstraint] = []
    private var boardCap: NSLayoutConstraint?
    private var gridHeights: [String: CGFloat] = [:]
    /// Each post's most recent measured height at any width, for guessing.
    private var lastGridHeight: [String: CGFloat] = [:]
    private var measuringCell: TweetCell?

    /// Switches between the list and the board. The collection view keeps its
    /// place by index, so the reader lands on the post they were reading.
    func setGrid(_ on: Bool) {
        wantsGrid = on
        applyGridMode()
    }

    /// Whether the iPad's chrome carries the compose button, as a round one of
    /// its own. Where it does, the feed keeps its own floating button out of the way: two ways to compose
    /// in one window is one too many.
    func setChromeCarriesCompose(_ carries: Bool) {}

    /// The window this feed is laid out in, which decides how many posts the
    /// board may set side by side — a mini sets two where a 13-inch iPad sets
    /// three, and a tall window sets two wider ones.
    private var windowSize: CGSize { appWindowSize }

    /// The board's shape in this window: the narrowest a card may get, the most
    /// that may sit beside another, and the widest the board grows.
    private var boardProfile: PadLayout.Board {
        PadLayout.board(window: windowSize, screen: view.window?.windowScene?.screen.bounds.size)
    }

    /// The width the board lays its cards out in: the window, up to the width
    /// its columns need, so a huge window doesn't stretch three cards across it.
    private var boardWidth: CGFloat {
        max(0, min(view.clearWidth - 20, boardProfile.maximumWidth))
    }

    /// Puts the feed in the board or the list for the window it has now, and
    /// says whether it moved from one to the other. The mode is settled before
    /// the old layout is asked anything at the new width, so a window leaving
    /// the board never measures posts for a board it no longer shows.
    @discardableResult
    private func applyGridMode() -> Bool {
        guard isViewLoaded else { return false }
        let profile = boardProfile
        let fits = MasonryLayout.columns(for: boardWidth, minimum: profile.minimumColumnWidth,
                                         maximum: profile.maximumColumns, spacing: 10) >= 2
        let wanted = wantsGrid && fits
        boardCap?.constant = profile.maximumWidth
        guard wanted != usesGrid else {
            refreshBoardRules(profile)
            return false
        }
        let top = topVisiblePost()
        if !wanted { gridLayout?.retire() }
        usesGrid = wanted
        NSLayoutConstraint.deactivate(wanted ? guidePins : boardPins)
        NSLayoutConstraint.activate(wanted ? boardPins : guidePins)
        if wanted { boardHeaderHeight = measureBoardHeader() }
        let layout = wanted ? makeGridLayout() : makeLayout()
        (layout as? MasonryLayout)?.anchorOnFirstBuild(top)
        collectionView.setCollectionViewLayout(layout, animated: false)
        dataSource.reconfigureVisibleItems(of: collectionView)
        return true
    }

    /// The post nearest the top of the screen, for a board taking over from
    /// the list to open on. Read from the cells on screen, never from the
    /// layout, which would lay itself out again at the new width to answer.
    private func topVisiblePost() -> Int? {
        guard collectionView != nil else { return nil }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        return collectionView.visibleCells
            .compactMap { cell -> (Int, CGFloat)? in
                guard cell.frame.maxY > top, let indexPath = collectionView.indexPath(for: cell) else { return nil }
                return (indexPath.item, cell.frame.minY)
            }
            .min { $0.1 < $1.1 }?.0
    }

    /// A feed with a header (a profile) keeps it across the top of the board and
    /// spreads its posts underneath, so a wide window spends its width on posts
    /// instead of stretching one column of them.
    private var boardHeaderHeight: CGFloat = 0

    private func measureBoardHeader() -> CGFloat {
        guard let headerView, view.bounds.width > 0 else { return 0 }
        let height = headerView.systemLayoutSizeFitting(
            CGSize(width: boardWidth, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel).height
        return ceil(height)
    }

    /// Re-measures the header after its contents changed (a profile loading its
    /// name, a banner resolving) and moves the board under it without a jump.
    func refreshBoardHeader() {
        guard usesGrid else {
            if headerView != nil, collectionView != nil { collectionView.performBatchUpdates(nil) }
            return
        }
        let height = measureBoardHeader()
        guard height > 0, height != boardHeaderHeight else { return }
        boardHeaderHeight = height
        (collectionView.collectionViewLayout as? MasonryLayout)?.headerHeight = height
        collectionView.collectionViewLayout.invalidateLayout()
    }

    private var wantsGrid = false

    private func makeGridLayout() -> MasonryLayout {
        let layout = MasonryLayout()
        applyBoard(profile: boardProfile, to: layout)
        layout.numberOfItems = { [weak self] in
            guard let self, self.dataSource != nil else { return 0 }
            return self.dataSource.snapshot().numberOfItems
        }
        layout.headerHeight = boardHeaderHeight
        layout.heightForItem = { [weak self] indexPath in self?.gridHeight(at: indexPath) ?? 320 }
        layout.knownHeightForItem = { [weak self] indexPath in self?.knownGridHeight(at: indexPath) }
        layout.estimatedHeightForItem = { [weak self] indexPath in self?.estimatedGridHeight(at: indexPath) ?? 320 }
        gridLayout = layout
        return layout
    }

    /// A window that only changes height can still turn from landscape to
    /// portrait, and with it from three narrow columns to two wider ones, while
    /// the board keeps its width: the rules are re-read on every pass and the
    /// board laid out again only when they changed.
    private func refreshBoardRules(_ profile: PadLayout.Board) {
        guard usesGrid, let gridLayout, appliedBoard != profile else { return }
        applyBoard(profile: profile, to: gridLayout)
        gridLayout.invalidateLayout()
    }

    private var appliedBoard: PadLayout.Board?

    /// Gives the board the window's own column rules: how narrow a card may get,
    /// how many may sit beside another, and a mini's tighter gutters.
    private func applyBoard(profile: PadLayout.Board, to layout: MasonryLayout) {
        appliedBoard = profile
        layout.minimumColumnWidth = profile.minimumColumnWidth
        layout.maximumColumns = profile.maximumColumns
        layout.columnSpacing = profile.dense ? 8 : 10
        layout.itemSpacing = profile.dense ? 8 : 10
        layout.sectionInset = UIEdgeInsets(top: 8, left: profile.dense ? 8 : 10,
                                           bottom: 24, right: profile.dense ? 8 : 10)
    }

    /// The post's height at the current column width, measured once with a
    /// stand-in cell and kept until the width or the post's shape changes.
    private func gridHeight(at indexPath: IndexPath) -> CGFloat {
        guard let id = dataSource.itemIdentifier(for: indexPath), let tweet = tweetsByID[id] else { return 320 }
        let key = gridHeightKey(id: id)
        if let known = gridHeights[key] { return known }
        let cell = measuringCell ?? {
            let made = TweetCell(frame: .zero)
            measuringCell = made
            return made
        }()
        #if DEBUG
        let measureStart = CACurrentMediaTime()
        #endif
        configure(cell, with: tweet, id: id, width: contentWidth)
        #if DEBUG
        let configured = CACurrentMediaTime()
        #endif
        let height = cell.fittedHeight(forWidth: max(120, contentWidth))
        gridHeights[key] = height
        lastGridHeight[id] = height
        #if DEBUG
        ResizeTimer.shared.noteMeasure(CACurrentMediaTime() - measureStart, configuring: configured - measureStart)
        #endif
        return height
    }

    private func gridHeightKey(id: String) -> String {
        gridHeightKey(id: id, width: contentWidth)
    }

    /// A post's measured height is kept per column width, so a window that goes
    /// back to a width it had (a split opened and closed, a turn and back) lays
    /// its board out at once instead of measuring every post again.
    private func gridHeightKey(id: String, width: CGFloat) -> String {
        let stats = expandedStats.contains(id) ? "s1" : "s0"
        let body = expandedBodies.contains(id) ? "b1" : "b0"
        let images = AppSettings.imagesEnabled ? "i1" : "i0"
        let pin = viewModel.pinnedID == id ? "p1" : "p0"
        let type = traitCollection.preferredContentSizeCategory.rawValue
        return "\(id)|\(Int(width))|\(stats)|\(body)|\(images)|\(pin)|\(Int(DesignSystem.Typography.scale * 100))|\(type)"
    }

    private func knownGridHeight(at indexPath: IndexPath) -> CGFloat? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return gridHeights[gridHeightKey(id: id)]
    }

    /// A guess at a post's height in a column it has not been measured in yet,
    /// for posts below the screen until they are: the height it had the last
    /// time it was measured, or one from what the post carries.
    private func estimatedGridHeight(at indexPath: IndexPath) -> CGFloat {
        guard let id = dataSource.itemIdentifier(for: indexPath), let tweet = tweetsByID[id] else { return 320 }
        if let last = lastGridHeight[id] { return last }
        let width = contentWidth
        let lines = min(CGFloat(TweetCell.cardBodyLineLimit), ceil(CGFloat(tweet.text.count) * 8 / max(width - 70, 120)))
        let media: CGFloat = tweet.media.isEmpty || !AppSettings.imagesEnabled ? 0 : (width - 70) * 0.62 + 8
        let quote: CGFloat = tweet.quotedTweet != nil ? 140 : (tweet.quotedTweetID != nil ? 44 : 0)
        return 112 + lines * 21 + media + quote
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        positionSkeleton()
        reconfigureForWidthChange()
        standStraight()
    }

    /// Puts the list back against its own leading edge. It only scrolls up and
    /// down, but UIKit keeps what was on screen in place when the safe area
    /// moves, and a page pushed as the sidebar takes its column was left
    /// scrolled sideways by the sidebar's width.
    private func standStraight() {
        let edge = -collectionView.adjustedContentInset.left
        guard abs(collectionView.contentOffset.x - edge) > 0.5 else { return }
        collectionView.contentOffset.x = edge
    }

    /// Rows measure their media and body against the list width when configured,
    /// so a rotation or a resized window re-renders the visible ones at the new
    /// width; off-screen rows re-measure as they dequeue.
    private func reconfigureForWidthChange() {
        let width = collectionView.bounds.width
        guard width > 0, width != laidOutWidth else { return }
        laidOutWidth = width
        if gridHeights.count > 8000 {
            gridHeights.removeAll()
            lastGridHeight.removeAll()
        }
        let switched = applyGridMode()
        if usesGrid, !switched, let grid = collectionView.collectionViewLayout as? MasonryLayout {
            applyBoard(profile: boardProfile, to: grid)
            grid.invalidateLayout()
        }
        guard dataSource != nil, !switched else { return }
        dataSource.reconfigureVisibleItems(of: collectionView)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        settleVideoPlayback()
        freshnessDismissed = false
        startFreshnessTimer()
        if ScrollBenchmark.isRequested, case .home = viewModel.source {
            ScrollBenchmark.shared.start(on: collectionView) { [weak self] in
                self?.dataSource.snapshot().numberOfItems ?? 0
            }
        }
        #if DEBUG
        readFromBenchDepth()
        #endif
    }

    #if DEBUG
    /// `UNRAGER_BENCH_DEPTH=N` puts Home's reader N posts down as soon as the
    /// feed holds that many, so `UNRAGER_RESIZE_BENCH` times a resize with a
    /// long board above the screen rather than at its top.
    private func readFromBenchDepth(tries: Int = 90) {
        guard tries > 0, case .home = viewModel.source,
              let depth = Int(ProcessInfo.processInfo.environment["UNRAGER_BENCH_DEPTH"] ?? "") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            guard self.dataSource.snapshot().numberOfItems > depth else {
                return self.readFromBenchDepth(tries: tries - 1)
            }
            self.collectionView.scrollToItem(at: IndexPath(item: depth, section: 0), at: .top, animated: false)
            AppLogger.shared.info("bench depth \(depth)", category: .app)
        }
    }
    #endif

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        freshnessTimer?.invalidate()
        freshnessTimer = nil
        pauseAllVideos()
    }

    /// Ticks the freshness pill every 20s while visible so "updated Nm ago"
    /// stays current; torn down off screen.
    private func startFreshnessTimer() {
        freshnessTimer?.invalidate()
        freshnessTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.viewModel.tickFreshness()
        }
    }

    private func configureNavigationDefaults() {
        if openTweet == nil {
            openTweet = { [weak self] tweet in
                guard let self else { return }
                let id = tweet.restID
                PostOpening.open(ThreadViewController(tweet: tweet), on: navigationController,
                                 zoomingFrom: usesGrid ? { [weak self] in self?.visibleCell(for: id) } : nil)
            }
        }
        if openProfile == nil {
            openProfile = { [weak self] handle in
                self?.navigationController?.pushViewController(ProfileViewController(handle: handle), animated: true)
            }
        }
    }

    func askMenu(for tweet: Tweet) -> UIMenu {
        let api = AppEnvironment.shared.api
        return UIMenu(title: "Ask", image: DesignSystem.icon("sparkles"), children: AskPreset.allCases.map { preset in
            UIAction(title: preset.title) { [weak self] _ in
                self?.presentStream(title: preset.title) { api.askStream(tweetID: tweet.restID, preset: preset) }
            }
        })
    }

    func tweetCell(for tweet: Tweet) -> TweetCell? { cell(for: tweet) }

    /// The on-screen card for `id`, which an opening post zooms out of and a
    /// closing one back into.
    func visibleCell(for id: String) -> TweetCell? {
        guard let indexPath = dataSource.indexPath(for: id) else { return nil }
        return collectionView.cellForItem(at: indexPath) as? TweetCell
    }

    private func cell(for tweet: Tweet) -> TweetCell? {
        guard let index = dataSource.indexPath(for: tweet.restID) else { return nil }
        return collectionView.cellForItem(at: index) as? TweetCell
    }

    /// Decorates the row with the author's country flag: synchronously when
    /// the author already resolved this session, otherwise lazily — the
    /// resolve lands as a direct label update on whichever cells currently
    /// show that author, with no snapshot churn.
    private func applyFlag(to cell: TweetCell, author: User) {
        let flags = AppEnvironment.shared.flags
        if let known = flags.cached(restID: author.restID) {
            cell.setFlag(known.flag)
            return
        }
        let authorID = author.restID
        flags.resolve(restID: authorID, screenName: author.handle) { [weak self] resolved in
            self?.updateVisibleFlags(authorID: authorID, flag: resolved.flag)
        }
    }

    private func updateVisibleFlags(authorID: String, flag: String?) {
        guard let flag, !flag.isEmpty else { return }
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: indexPath),
                  let tweet = tweetsByID[id], tweet.author.restID == authorID,
                  let cell = collectionView.cellForItem(at: indexPath) as? TweetCell else { continue }
            cell.setFlag(flag)
        }
    }

    private func presentReply(_ tweet: Tweet) {
        let compose = ComposeViewController(mode: .reply(to: tweet))
        compose.onPosted = { [weak self] posted in
            guard let self else { return }
            if posted.likedReplyTarget { self.viewModel.applyLike(id: tweet.restID, favorited: true) }
            self.showToast("Reply posted", symbol: "checkmark")
        }
        present(UINavigationController.sheet(rootViewController: compose), animated: true)
    }

    private func configureCollectionView() {
        let layout: UICollectionViewLayout = usesGrid ? makeGridLayout() : makeLayout()
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.selfSizingInvalidation = .enabled
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        collectionView.keyboardDismissMode = .onDrag
        contentGuide = makeContentGuide()
        view.addManaged(collectionView)
        guidePins = collectionView.pinEdges(to: contentGuide)
        let cap = collectionView.widthAnchor.constraint(lessThanOrEqualToConstant: boardProfile.maximumWidth)
        boardCap = cap
        boardPins = [
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            collectionView.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor, constant: -20).priority(.defaultHigh),
            cap,
        ]
        if usesGrid {
            NSLayoutConstraint.deactivate(guidePins)
            NSLayoutConstraint.activate(boardPins)
        }

        let refresh = UIRefreshControl()
        refresh.tintColor = refreshTextColor
        refresh.addTarget(self, action: #selector(pullToRefresh), for: .valueChanged)
        collectionView.refreshControl = refresh

        emptyState.isHidden = true
        emptyState.onRetry = { [weak self] in self?.viewModel.refresh() }
        if headerView == nil {
            view.addManaged(emptyState)
            emptyState.pinEdges(to: contentGuide, safeAreaOf: view)
        } else {
            collectionView.addSubview(emptyState)
            headerSizeObserver = collectionView.observe(\.contentSize) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.positionSkeleton() }
            }
        }

        loadingIndicator.hidesWhenStopped = true
        view.addManaged(loadingIndicator)

        skeleton.isHidden = true
        collectionView.addSubview(skeleton)
        contentSizeObservation = collectionView.observe(\.contentSize) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.positionSkeleton() }
        }

        collectingLabel.font = DesignSystem.Typography.metric()
        collectingLabel.textColor = DesignSystem.Color.secondaryLabel
        collectingLabel.textAlignment = .center
        collectingLabel.isHidden = true
        view.addManaged(collectingLabel)
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            collectingLabel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            collectingLabel.topAnchor.constraint(equalTo: loadingIndicator.bottomAnchor, constant: DesignSystem.Spacing.m),
        ])

    }

    /// How far above the feed's top edge the navigation bar's controls are
    /// centred: the pill sits between them, over nothing.
    private static var navBarCentreInset: CGFloat {
        if #available(iOS 26.0, *) { return 31 }
        return 22
    }

    /// Builds the freshness pill: a dim caption on a glass capsule, centred in
    /// the navigation bar between its two controls and non-interactive.
    private func configureFreshness() {
        freshnessLabel.font = DesignSystem.Typography.barCaption()
        freshnessLabel.textColor = DesignSystem.Color.secondaryLabel
        freshnessLabel.textAlignment = .center
        freshnessPill.clipsToBounds = true
        freshnessPill.isUserInteractionEnabled = false
        freshnessPill.isHidden = true
        freshnessPill.alpha = 0
        freshnessPill.contentView.addManaged(freshnessLabel)
        view.addManaged(freshnessPill)
        freshnessInBar = freshnessPill.centerYAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.topAnchor, constant: -Self.navBarCentreInset)
        freshnessUnderBar = freshnessPill.topAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.topAnchor, constant: DesignSystem.Spacing.s)
        freshnessCentre = freshnessPill.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor)
        NSLayoutConstraint.activate([
            freshnessCentre,
            freshnessInBar,
            freshnessLabel.topAnchor.constraint(equalTo: freshnessPill.contentView.topAnchor, constant: DesignSystem.Spacing.xs),
            freshnessLabel.bottomAnchor.constraint(equalTo: freshnessPill.contentView.bottomAnchor, constant: -DesignSystem.Spacing.xs),
            freshnessLabel.leadingAnchor.constraint(equalTo: freshnessPill.contentView.leadingAnchor, constant: DesignSystem.Spacing.m),
            freshnessLabel.trailingAnchor.constraint(equalTo: freshnessPill.contentView.trailingAnchor, constant: -DesignSystem.Spacing.m),
        ])
    }

    /// Opens tapped media full screen instead of navigating into the thread.
    private func openMedia(_ post: Tweet, at position: Int, inRowOf row: Tweet) {
        guard openMedia(of: post, at: position, inRowOf: row, onClose: { [weak self] in self?.settleVideoPlayback() })
        else { return handleSelect(post) }
        pauseAllVideos()
    }

    /// A list-configured section so rows get native swipe actions, with the
    /// list's own separators suppressed (the cell draws its own) and the
    /// profile header riding along as a boundary item.
    private func makeLayout() -> UICollectionViewCompositionalLayout {
        let hasHeader = headerView != nil
        let layout = UICollectionViewCompositionalLayout { [weak self] _, environment in
            var config = UICollectionLayoutListConfiguration(appearance: .plain)
            config.showsSeparators = false
            config.backgroundColor = .clear
            config.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                self?.leadingSwipeActions(at: indexPath)
            }
            config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                self?.trailingSwipeActions(at: indexPath)
            }
            let section = NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
            var supplementaries: [NSCollectionLayoutBoundarySupplementaryItem] = []
            if hasHeader {
                let headerSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1), heightDimension: .estimated(160))
                supplementaries.append(NSCollectionLayoutBoundarySupplementaryItem(
                    layoutSize: headerSize, elementKind: Self.headerKind, alignment: .top))
            }
            let footerSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1), heightDimension: .estimated(56))
            supplementaries.append(NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: footerSize, elementKind: Self.footerKind, alignment: .bottom))
            section.boundarySupplementaryItems = supplementaries
            return section
        }
        return layout
    }

    private func tweet(at indexPath: IndexPath) -> Tweet? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return tweetsByID[id]
    }

    /// Like on a rightward swipe, where the feed is the tab's own screen; on a
    /// page that can go back, the swipe goes back and Like waits on the left.
    private func leadingSwipeActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard isAtRootOfStack, let tweet = tweet(at: indexPath) else { return nil }
        let config = UISwipeActionsConfiguration(actions: [likeAction(for: tweet, at: indexPath)])
        config.performsFirstActionWithFullSwipe = true
        return config
    }

    func swipesRight(at indexPath: IndexPath) -> Bool {
        leadingSwipeActions(at: indexPath) != nil
    }

    private func likeAction(for tweet: Tweet, at indexPath: IndexPath) -> UIContextualAction {
        let like = UIContextualAction(style: .normal, title: tweet.favorited ? "Unlike" : "Like") { [weak self] _, _, done in
            self?.toggleLike(tweet, cell: self?.collectionView.cellForItem(at: indexPath) as? TweetCell)
            done(true)
        }
        like.image = DesignSystem.icon(tweet.favorited ? "heart.slash.fill" : "heart.fill", pointSize: 18)
        like.backgroundColor = DesignSystem.Color.like
        return like
    }

    private func trailingSwipeActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let tweet = tweet(at: indexPath) else { return nil }
        let reply = UIContextualAction(style: .normal, title: "Reply") { [weak self] _, _, done in
            self?.presentReply(tweet)
            done(true)
        }
        reply.image = DesignSystem.icon("arrowshape.turn.up.left.fill", pointSize: 18)
        reply.backgroundColor = DesignSystem.Color.accent

        let api = AppEnvironment.shared.api
        let ask = UIContextualAction(style: .normal, title: "Ask") { [weak self] _, _, done in
            self?.presentStream(title: AskPreset.explain.title) { api.askStream(tweetID: tweet.restID, preset: .explain) }
            done(true)
        }
        ask.image = DesignSystem.icon("sparkles", pointSize: 18)
        ask.backgroundColor = DesignSystem.Color.quote
        let actions = isAtRootOfStack ? [reply, ask] : [reply, likeAction(for: tweet, at: indexPath), ask]
        return UISwipeActionsConfiguration(actions: actions)
    }

    private func configureDataSource() {
        let registration = cellRegistration
        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) {
            collectionView, indexPath, id in
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }
        let headerReg = UICollectionView.SupplementaryRegistration<HostReusableView>(
            elementKind: Self.headerKind) { [weak self] host, _, _ in
            if let header = self?.headerView { host.host(header) }
        }
        let footerReg = UICollectionView.SupplementaryRegistration<FeedFooterView>(
            elementKind: Self.footerKind) { [weak self] footer, _, _ in
            self?.configureFooter(footer)
        }
        dataSource.supplementaryViewProvider = { collectionView, kind, indexPath in
            if kind == Self.footerKind {
                return collectionView.dequeueConfiguredReusableSupplementary(using: footerReg, for: indexPath)
            }
            return collectionView.dequeueConfiguredReusableSupplementary(using: headerReg, for: indexPath)
        }
    }

    /// The end-of-list footer: "You're all caught up" once the cursor is
    /// exhausted, "Couldn't load more" after the next page failed, "Scroll to
    /// retry" while paging stalled but the cursor lives, and a spinner while
    /// a non-empty list is still loading.
    private func configureFooter(_ footer: FeedFooterView) {
        let count = dataSource.snapshot().numberOfItems
        guard count > 0 else { footer.setHidden(); return }
        if viewModel.isExhausted {
            footer.show(text: "You're all caught up", showsRetry: false)
        } else if viewModel.isLoading.value {
            footer.showLoading()
        } else {
            footer.show(text: viewModel.pageLoadFailed ? "Couldn't load more" : "Scroll to retry", showsRetry: true)
            footer.onRetry = { [weak self] in self?.viewModel.loadMoreIfNeeded(currentIndex: count - 1) }
        }
    }

    /// Re-renders the footer to reflect the current load/exhaustion state.
    private func refreshFooter() {
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: Self.footerKind) {
            if let footer = collectionView.supplementaryView(forElementKind: Self.footerKind, at: indexPath) as? FeedFooterView {
                configureFooter(footer)
            }
        }
    }

    private func bind() {
        viewModel.tweets
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tweets in self?.apply(tweets) }
            .store(in: &cancellables)

        viewModel.isRefreshing
            .receive(on: DispatchQueue.main)
            .sink { [weak self] refreshing in
                guard let self, let rc = self.collectionView.refreshControl else { return }
                if refreshing {
                    rc.attributedTitle = self.refreshTitle("Loading new posts…")
                } else {
                    rc.endRefreshing()
                }
            }
            .store(in: &cancellables)

        viewModel.freshness
            .receive(on: DispatchQueue.main)
            .sink { [weak self] freshness in self?.applyFreshness(freshness) }
            .store(in: &cancellables)

        viewModel.isLoading
            .receive(on: DispatchQueue.main)
            .sink { [weak self] loading in
                if loading { self?.lastErrorText = nil }
                self?.updateChrome()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.pauseAllVideos() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settleVideoPlayback() }
            .store(in: &cancellables)

        viewModel.collectingProgress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateChrome() }
            .store(in: &cancellables)

        viewModel.errorMessage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in self?.handleError(message) }
            .store(in: &cancellables)

        viewModel.seenChanged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] ids in self?.reconfigure(ids) }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: TwemojiCache.imagesDidLoad)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reconfigureVisibleForEmoji() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: AppSettings.fontScaleDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reloadForFontScale() }
            .store(in: &cancellables)

        remeasureWhenSystemTextSizeChanges()

        NotificationCenter.default.publisher(for: OwnPost.didDelete)
            .compactMap { $0.userInfo?[OwnPost.idKey] as? String }
            .sink { [weak self] id in self?.viewModel.remove(id: id) }
            .store(in: &cancellables)
    }

    /// The system's text size scales every font too, so a change there measures
    /// the board again just as the app's own text size does.
    private func remeasureWhenSystemTextSizeChanges() {
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (feed: FeedViewController, _) in
            feed.reloadForFontScale()
        }
    }

    /// Re-renders every row (on- and off-screen) after a text-size change so
    /// fonts re-resolve and self-sizing heights re-measure.
    private func reloadForFontScale() {
        gridHeights.removeAll()
        lastGridHeight.removeAll()
        collectionView.collectionViewLayout.invalidateLayout()
        var snapshot = dataSource.snapshot()
        guard snapshot.numberOfItems > 0 else { return }
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// Re-renders the on-screen rows whose emoji just got their Twemoji art, so
    /// a cold-cache emoji flips from the native glyph to the flat image — never
    /// during a scroll, so it stays off the hot path, and never a row the new
    /// art doesn't touch, whose photos would reload for nothing.
    private func reconfigureVisibleForEmoji() {
        guard !isScrolling else { return }
        let visible = collectionView.indexPathsForVisibleItems.compactMap { indexPath -> String? in
            guard let cell = collectionView.cellForItem(at: indexPath) as? TweetCell, cell.awaitsLoadedEmoji else { return nil }
            return dataSource.itemIdentifier(for: indexPath)
        }
        guard !visible.isEmpty else { return }
        var snapshot = dataSource.snapshot()
        let present = visible.filter { snapshot.itemIdentifiers.contains($0) }
        guard !present.isEmpty else { return }
        snapshot.reconfigureItems(present)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// Dims (or restores) the rows whose read state changed. Rows on screen are
    /// updated in place — a reconfigure would rebuild each one's photos and
    /// restart its video, once a second while scrolling Following — and rows off
    /// screen pick the state up when they are next dequeued.
    private func reconfigure(_ ids: [String]) {
        let changed = Set(ids)
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: indexPath), changed.contains(id),
                  let cell = collectionView.cellForItem(at: indexPath) as? TweetCell else { continue }
            cell.setSeen(viewModel.isSeen(id))
        }
        updateUnreadCount()
    }

    /// Display the feed strictly newest-first. Used by the Following feed's
    /// chronological toggle; re-sorts whatever's already loaded without a
    /// refetch, and orders every later page on arrival.
    private(set) var chronologicalSort = false

    func setChronologicalSort(_ on: Bool) {
        guard on != chronologicalSort else { return }
        chronologicalSort = on
        apply(viewModel.tweets.value)
    }

    /// Reorders tweets before they are shown — a subclass hook the Profile
    /// screen sets to its Posts sort; the identity (X's order) by default.
    /// Applied in `apply` to every arriving page.
    var displaySort: ([Tweet]) -> [Tweet] = { $0 }

    /// Reorders the currently loaded list under `displaySort` without a
    /// refetch, the way `setChronologicalSort` re-applies the current value.
    func resortDisplayed() {
        apply(viewModel.tweets.value)
    }

    /// Publishes the model's tweets to the list. Replacing the list mid-scroll
    /// (a network result landing over the cache seed) would reflow tweets under
    /// the user's finger, so while they are scrolling it is held until the
    /// scroll settles; a pure pagination append (more tweets than shown, same
    /// prefix) only grows the bottom and is applied at once.
    private func apply(_ incoming: [Tweet]) {
        let chronological = chronologicalSort ? incoming.sorted { $0.createdAt > $1.createdAt } : incoming
        let tweets = displaySort(chronological)
        let hadItems = dataSource.snapshot().numberOfItems > 0
        let activelyScrolling = collectionView.isDragging || collectionView.isDecelerating
        if hadItems, !tweets.isEmpty, activelyScrolling, !isPureAppend(tweets) {
            pendingTweets = tweets
            return
        }
        pendingTweets = nil
        applyNow(tweets)
    }

    /// True when `tweets` only adds rows after the current list (infinite scroll)
    /// — those grow the bottom and never disturb the viewport, so they needn't
    /// be deferred.
    private func isPureAppend(_ tweets: [Tweet]) -> Bool {
        let current = dataSource.snapshot().itemIdentifiers
        guard tweets.count >= current.count else { return false }
        return zip(current, tweets).allSatisfy { $0 == $1.restID }
    }

    /// The posts of `shown` whose "Pinned" line comes or goes with this update:
    /// the post itself is the same, so nothing else would redraw its row.
    private func repinned(among shown: [String: Tweet]) -> [String] {
        let previous = shownPinnedID
        shownPinnedID = viewModel.pinnedID
        guard previous != shownPinnedID else { return [] }
        return [previous, shownPinnedID].compactMap { $0 }.filter { shown[$0] != nil }
    }

    /// Applies `tweets` to the list. Once the user has scrolled into it, their
    /// viewport is held still across the update: the topmost visible tweet is
    /// the anchor, the snapshot applies without animation, and the anchor's
    /// on-screen position is restored, so inserts and removals above it never
    /// shove the content.
    private func applyNow(_ tweets: [Tweet]) {
        var changed: [String] = []
        var shown: [String: Tweet] = [:]
        for tweet in tweets {
            if let existing = tweetsByID[tweet.restID], existing.displayDiffers(from: tweet) {
                changed.append(tweet.restID)
            }
            shown[tweet.restID] = tweet
        }
        changed += repinned(among: shown).filter { tweetsByID[$0] != nil && !changed.contains($0) }
        tweetsByID = shown
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(tweets.map(\.restID), toSection: 0)
        if !changed.isEmpty { snapshot.reconfigureItems(changed) }
        if !tweets.isEmpty { lastErrorText = nil }

        let hadItems = dataSource.snapshot().numberOfItems > 0
        let growsBottomOnly = hadItems && changed.isEmpty && isPureAppend(tweets)
        let scrolledIn = collectionView.contentOffset.y > -collectionView.adjustedContentInset.top + 1
        let anchor = (hadItems && !tweets.isEmpty && !growsBottomOnly && scrolledIn)
            ? scrollAnchor(in: snapshot) : nil
        let animated = hadItems && anchor == nil && !growsBottomOnly && !tweets.isEmpty
        if !hadItems, !tweets.isEmpty { entranceUntil = CACurrentMediaTime() + 0.7 }
        PerfProbe.time("snapshot") {
            dataSource.apply(snapshot, animatingDifferences: animated) { [weak self] in
                if let anchor { self?.restoreScrollAnchor(anchor) }
            }
        }
        updateChrome()
        updateUnreadCount()
        if !isScrolling {
            DispatchQueue.main.async { [weak self] in self?.settleVideoPlayback() }
        }
        DispatchQueue.main.async { [weak self] in self?.pageIfContentFitsScreen() }
    }

    /// A feed whose loaded posts don't fill the screen never scrolls, so no row
    /// reaches the point that asks for the next page; ask for it here, until the
    /// screen is full or the feed has ended.
    private func pageIfContentFitsScreen() {
        let count = dataSource.snapshot().numberOfItems
        guard isViewLoaded, view.window != nil, count > 0, collectionView.bounds.height > 0,
              collectionView.contentSize.height < collectionView.bounds.height else { return }
        viewModel.loadMoreIfNeeded(currentIndex: count - 1)
    }

    /// Flushes a deferred feed replace once the scroll comes to rest.
    private func flushPendingTweets() {
        guard let pending = pendingTweets else { return }
        pendingTweets = nil
        applyNow(pending)
    }

    /// The topmost on-screen tweet that survives into `snapshot`, with its
    /// distance below the viewport top — the anchor for a scroll-stable update.
    private func scrollAnchor(in snapshot: NSDiffableDataSourceSnapshot<Int, String>) -> (id: String, offset: CGFloat)? {
        let surviving = Set(snapshot.itemIdentifiers)
        for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
            guard let id = dataSource.itemIdentifier(for: indexPath), surviving.contains(id),
                  let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { continue }
            return (id, attributes.frame.minY - collectionView.contentOffset.y)
        }
        return nil
    }

    /// Puts the anchor row back where it was on screen. Offsets are bounded by
    /// the resting position under the navigation bar (`-adjustedContentInset.top`),
    /// not 0, which sits a bar's height lower.
    private func restoreScrollAnchor(_ anchor: (id: String, offset: CGFloat)) {
        guard let indexPath = dataSource.indexPath(for: anchor.id) else { return }
        collectionView.restore(UICollectionView.ScrollAnchor(indexPath: indexPath, distanceFromTop: anchor.offset),
                               at: indexPath)
    }

    // MARK: - Inline video playback (scroll-aware)

    func pauseAllVideos() {
        InlineVideoPlayback.pauseAll(in: collectionView)
    }

    /// Plays only the most visible clip and pauses the rest — the "one video at
    /// a time, only at rest" rule. Called when the feed settles; never while
    /// scrolling.
    func settleVideoPlayback() {
        PerfProbe.time("settle") { settleVideoPlaybackNow() }
    }

    private func settleVideoPlaybackNow() {
        isScrolling = false
        InlineVideoPlayback.settle(
            in: collectionView, isShowing: isViewLoaded && view.window != nil && !view.isHidden && !collectionView.isHidden)
    }

    /// Centralizes empty/loading/error chrome: a subtle centered spinner while a
    /// feed (or feed switch) is loading, and the illustrated empty/error state
    /// only once a load has settled — so switching feeds no longer flashes
    /// "Nothing here yet" for a frame.
    private func updateChrome() {
        refreshFooter()
        guard dataSource.snapshot().numberOfItems == 0, !hidesEmptyState else {
            emptyState.isHidden = true
            loadingIndicator.stopAnimating()
            hideCollecting()
            hideSkeleton()
            return
        }
        if viewModel.awaitingQuery {
            hideSkeleton()
            loadingIndicator.stopAnimating()
            hideCollecting()
            emptyState.isHidden = false
            emptyState.show(symbol: "magnifyingglass", title: "Search X",
                            subtitle: "Find posts, people, and topics.", showRetry: false)
        } else if viewModel.collectingProgress.value != nil, MetalCollectingView.isSupported {
            hideSkeleton()
            emptyState.isHidden = true
            loadingIndicator.stopAnimating()
            collectingLabel.isHidden = true
            showCollecting()
        } else if viewModel.isLoading.value || !viewModel.hasLoadedOnce {
            emptyState.isHidden = true
            hideCollecting()
            if viewModel.usesFilterCollect, AppSettings.filterEnabled {
                loadingIndicator.startAnimating()
                updateCollectingLabel()
            } else {
                showSkeleton()
            }
        } else if let error = lastErrorText {
            hideSkeleton()
            loadingIndicator.stopAnimating()
            hideCollecting()
            emptyState.isHidden = false
            emptyState.show(symbol: "exclamationmark.triangle", title: viewModel.failureTitle, subtitle: error, showRetry: true)
        } else {
            hideSkeleton()
            loadingIndicator.stopAnimating()
            hideCollecting()
            emptyState.isHidden = false
            let empty = viewModel.emptyContent
            emptyState.show(symbol: empty.symbol, title: empty.title, subtitle: empty.subtitle, showRetry: true)
        }
    }

    /// Shows the placeholder posts where the real ones will land.
    private func showSkeleton() {
        loadingIndicator.stopAnimating()
        collectingLabel.isHidden = true
        guard !showsSkeleton else { return }
        showsSkeleton = true
        positionSkeleton()
        if skeleton.isHidden { skeleton.alpha = 0 }
        skeleton.isHidden = false
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState]) { self.skeleton.alpha = 1 }
    }

    /// Dissolves the placeholders while the first posts rise through them.
    private func hideSkeleton() {
        guard showsSkeleton else { return }
        showsSkeleton = false
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.skeleton.alpha = 0
        } completion: { _ in
            if !self.showsSkeleton { self.skeleton.isHidden = true }
        }
    }

    /// Puts the placeholders just under the header (a profile's, say), or at
    /// the top of the list when there is none.
    /// The placeholder takes the shape the posts will: the board's columns and
    /// gutters, or the list.
    private var skeletonShape: FeedSkeletonView.Shape {
        guard usesGrid, let grid = gridLayout else { return .init(columns: 1, spacing: 0, inset: 0) }
        return .init(columns: grid.columns(for: collectionView.bounds.width),
                     spacing: grid.columnSpacing, inset: grid.sectionInset.left)
    }

    private func positionSkeleton() {
        guard isViewLoaded, collectionView != nil else { return }
        let width = collectionView.bounds.width
        guard width > 0 else { return }
        let headerBottom = collectionView.collectionViewLayout.layoutAttributesForSupplementaryView(
            ofKind: Self.headerKind, at: IndexPath(item: 0, section: 0))?.frame.maxY ?? 0
        skeleton.arrange(skeletonShape)
        let frame = CGRect(x: 0, y: headerBottom, width: width, height: skeleton.fittingHeight(width: width))
        if skeleton.frame != frame { skeleton.frame = frame }
        guard headerView != nil else { return }
        let inset = collectionView.adjustedContentInset
        let room = collectionView.bounds.height - inset.top - inset.bottom - headerBottom
        let emptyFrame = CGRect(x: 0, y: headerBottom, width: width, height: max(room, 260))
        if emptyState.frame != emptyFrame { emptyState.frame = emptyFrame }
    }

    /// Reveals the full-screen Metal collecting state, driving the latest
    /// progress into the shader and starting its display link.
    private func showCollecting() {
        if let progress = viewModel.collectingProgress.value {
            collectingView.update(collected: progress, target: TimelineViewModel.targetSurvivors)
        }
        guard !showsCollecting else { return }
        showsCollecting = true
        if collectingView.isHidden { collectingView.alpha = 0 }
        collectingView.isHidden = false
        collectingView.start()
        UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState]) { self.collectingView.alpha = 1 }
    }

    /// Dissolves the collecting state under the arriving posts, then pauses its
    /// display link so it draws nothing while hidden.
    private func hideCollecting() {
        guard let collectingStorage, showsCollecting else { return }
        showsCollecting = false
        UIView.animate(withDuration: 0.35, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            collectingStorage.alpha = 0
        } completion: { [weak self] _ in
            guard self?.showsCollecting != true else { return }
            collectingStorage.isHidden = true
            collectingStorage.stop()
        }
    }

    /// While collect-then-show filtering is gathering a batch, replaces the bare
    /// spinner caption with "collecting posts… N/25". Used only on the
    /// fallback (no-Metal) path.
    private func updateCollectingLabel() {
        if let progress = viewModel.collectingProgress.value {
            collectingLabel.isHidden = false
            collectingLabel.text = "collecting posts… \(progress)/\(TimelineViewModel.targetSurvivors)"
        } else {
            collectingLabel.isHidden = true
        }
    }

    /// A failed refresh over posts already shown flags them as saved ones; a
    /// failed next page leaves them alone (nothing on screen is stale) and
    /// turns the footer into "Couldn't load more" with a retry.
    private func handleError(_ message: String) {
        lastErrorText = message
        if dataSource.snapshot().numberOfItems == 0 {
            updateChrome()
        } else if viewModel.pageLoadFailed {
            refreshFooter()
            UIAccessibility.post(notification: .announcement, argument: "Couldn't load more posts")
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            showStaleNotice()
        }
    }

    /// Says so when a refresh failed over posts already on screen, which would
    /// otherwise pass for live ones: the saved posts stay, with a note on top.
    private func showStaleNotice() {
        freshnessDismissed = false
        staleNoticeShowing = true
        presentFreshness("Couldn't refresh · saved posts")
        UIAccessibility.post(notification: .announcement, argument: freshnessLabel.text)
    }

    @objc func pullToRefresh() { viewModel.refresh() }

    /// A dim, caption-sized pull-to-refresh title for the "Loading new posts…"
    /// state.
    private func refreshTitle(_ text: String) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [.foregroundColor: refreshTextColor,
                         .font: DesignSystem.Typography.caption()])
    }

    /// The colour of the pull-to-refresh spinner and its caption; a screen
    /// that pulls down over a picture picks one that reads on it.
    var refreshTextColor: UIColor { DesignSystem.Color.secondaryLabel }

    /// Shows or hides the freshness pill. It floats over the feed and never
    /// mutates a row or moves the list.
    private func applyFreshness(_ text: String?) {
        guard let text, !text.isEmpty else {
            freshnessHideWork?.cancel()
            freshnessDismissed = false
            staleNoticeShowing = false
            freshnessPill.layer.removeAllAnimations()
            freshnessPill.isHidden = true
            freshnessPill.alpha = 0
            return
        }
        guard !staleNoticeShowing else { return }
        freshnessLabel.text = text
        guard !freshnessDismissed else { return }
        presentFreshness(text)
    }

    /// Lets the pill drift down into place with a soft spring, holds it for a
    /// few seconds, then fades it away.
    private func presentFreshness(_ text: String) {
        freshnessHideWork?.cancel()
        freshnessLabel.text = text
        let wasShowing = !freshnessPill.isHidden && freshnessPill.alpha > 0.5
        freshnessPill.isHidden = false
        guard placeFreshnessPill() else {
            freshnessPill.isHidden = true
            return
        }
        freshnessPill.layer.cornerRadius = freshnessPill.bounds.height / 2
        if !wasShowing {
            freshnessPill.alpha = 0
            if UIAccessibility.isReduceMotionEnabled {
                UIView.animate(withDuration: 0.2, delay: 0, options: [.allowUserInteraction]) {
                    self.freshnessPill.alpha = 1
                }
            } else {
                freshnessPill.transform = CGAffineTransform(translationX: 0, y: -10).scaledBy(x: 0.94, y: 0.94)
                UIView.animate(withDuration: 0.55, delay: 0, usingSpringWithDamping: 0.82,
                               initialSpringVelocity: 0.4, options: [.allowUserInteraction]) {
                    self.freshnessPill.alpha = 1
                    self.freshnessPill.transform = .identity
                }
            }
        }
        scheduleFreshnessHide()
    }

    /// Centres the pill in the gap between the navigation bar's controls when
    /// the bar has no title of its own and the gap is wide enough, in fewer
    /// words when that is what fits. A titled screen and the longer failure
    /// note hang it just under the bar, over the top of the list; how fresh the
    /// feed is isn't worth covering a post for, so without room it says nothing
    /// and the answer is false.
    private func placeFreshnessPill() -> Bool {
        freshnessUnderBar.isActive = false
        freshnessInBar.isActive = true
        let gap = navigationBarGap()
        freshnessCentre.constant = (gap.lowerBound + gap.upperBound) / 2 - view.bounds.midX
        view.layoutIfNeeded()
        let titled = !(navigationItem.title ?? "").isEmpty || navigationItem.titleView != nil
        let room = gap.upperBound - gap.lowerBound
        if !titled, freshnessPill.bounds.width > room, !staleNoticeShowing {
            freshnessLabel.text = freshnessLabel.text?.replacingOccurrences(of: "updated ", with: "")
            view.layoutIfNeeded()
            return freshnessPill.bounds.width <= room
        }
        guard titled || freshnessPill.bounds.width > room else { return true }
        freshnessCentre.constant = 0
        freshnessInBar.isActive = false
        freshnessUnderBar.isActive = true
        view.layoutIfNeeded()
        return true
    }

    /// The free stretch of the navigation bar between the controls on its left
    /// and those on its right, with a margin off each.
    private func navigationBarGap() -> ClosedRange<CGFloat> {
        let items = (navigationItem.leftBarButtonItems ?? []) + (navigationItem.rightBarButtonItems ?? [])
        let frames = items.filter { !$0.isHidden }.compactMap { item -> CGRect? in
            if let control = item.customView, control.window != nil { return control.convert(control.bounds, to: view) }
            return item.frame(in: view)
        }.filter { !$0.isEmpty }
        let middle = view.bounds.midX
        let margin = DesignSystem.Spacing.m
        let left = frames.filter { $0.midX < middle }.map(\.maxX).max() ?? view.safeAreaInsets.left
        let right = frames.filter { $0.midX >= middle }.map(\.minX).min() ?? view.bounds.width - view.safeAreaInsets.right
        return left + margin...max(left + margin, right - margin)
    }

    /// Fades the freshness pill out ~3s after it shows, so it reads as a brief
    /// "here's how fresh this is" glance.
    private func scheduleFreshnessHide() {
        freshnessHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let drifts = !UIAccessibility.isReduceMotionEnabled
            UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseIn]) {
                self.freshnessPill.alpha = 0
                if drifts { self.freshnessPill.transform = CGAffineTransform(translationX: 0, y: -6) }
            } completion: { _ in
                self.freshnessDismissed = true
                self.staleNoticeShowing = false
                self.freshnessPill.isHidden = true
                self.freshnessPill.transform = .identity
            }
        }
        freshnessHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func handleSelect(_ tweet: Tweet) {
        if let openTweet {
            openTweet(tweet)
        } else if let url = URL(string: tweet.url) {
            UIApplication.shared.open(url)
        }
    }

    private func handleProfile(_ handle: String) {
        if let openProfile {
            openProfile(handle)
        } else if let url = URL(string: "https://x.com/\(handle)") {
            UIApplication.shared.open(url)
        }
    }

    /// Opens a tapped `#hashtag` as a search-results feed pushed onto the stack.
    private func openHashtag(_ query: String) {
        Haptics.selection()
        let results = SearchResultsViewController(query: query, product: .top)
        navigationController?.pushViewController(results, animated: true)
    }

    /// Optimistic like through `Engagement`: the row flips now, and the
    /// confirmed state is written back into the view model (so a second tap
    /// can unlike and reconfigures don't revert the heart).
    func toggleLike(_ tweet: Tweet, cell: TweetCell?) {
        Engagement.toggle(.like, tweet: tweet, cell: cell, host: self) { [weak self] on in
            self?.viewModel.applyLike(id: tweet.restID, favorited: on)
        }
    }

    /// Optimistic repost toggle, same contract as `toggleLike`.
    func toggleRetweet(_ tweet: Tweet, cell: TweetCell?) {
        Engagement.toggle(.repost, tweet: tweet, cell: cell, host: self) { [weak self] on in
            self?.viewModel.applyRetweet(id: tweet.restID, retweeted: on)
        }
    }

    /// Optimistic bookmark toggle, same contract as `toggleLike`.
    func toggleBookmark(_ tweet: Tweet, cell: TweetCell?) {
        Engagement.toggle(.bookmark, tweet: tweet, cell: cell, host: self) { [weak self] on in
            self?.viewModel.applyBookmark(id: tweet.restID, bookmarked: on)
        }
    }

    /// Opens the compose screen prefilled with a quote preview of `tweet`;
    /// posting sends `quote_tweet_id`.
    func presentQuote(_ tweet: Tweet) {
        let compose = ComposeViewController(mode: .quote(of: tweet))
        present(UINavigationController.sheet(rootViewController: compose), animated: true)
    }

    // MARK: - Unread navigation

    private lazy var unreadButtonView: UIButton = {
        var config = UIButton.Configuration.tinted()
        config.cornerStyle = .capsule
        config.image = DesignSystem.icon("arrow.down.to.line", pointSize: 11, weight: .bold)
        config.imagePlacement = .leading
        config.imagePadding = 4
        config.baseForegroundColor = DesignSystem.Color.accent
        config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 12)
        let button = UIButton(configuration: config)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.titleLabel?.numberOfLines = 1
        button.titleLabel?.lineBreakMode = .byClipping
        button.addAction(UIAction { [weak self] _ in self?.jumpToNextUnread() }, for: .touchUpInside)
        button.menu = UIMenu(children: [
            UIAction(title: "Mark all as read", image: DesignSystem.icon("checkmark.circle")) { [weak self] _ in
                self?.markAllReadFromPill()
            },
        ])
        button.showsMenuAsPrimaryAction = false
        return button
    }()

    /// Marking every loaded tweet read (the TUI's `U`), from the pill's menu by
    /// press-and-hold or a right-click: rows dim, the pill clears, and the
    /// server's read tracker catches up in one batch.
    private func markAllReadFromPill() {
        Haptics.success()
        viewModel.markAllRead()
        updateUnreadCount()
    }

    private lazy var unreadButton: UIBarButtonItem = {
        let item = UIBarButtonItem(customView: unreadButtonView)
        item.isHidden = true
        return item
    }()

    /// Shows a "⤓ N" pill — a jump-down glyph and the unread count — only while
    /// there are unread tweets below the fold (the jump scrolls *down* to the
    /// next one). Hidden entirely at zero, so there's no bare, inert arrow.
    func updateUnreadCount() {
        guard viewModel.supportsSeenTracking else { return }
        let count = viewModel.unreadCount
        let appears = unreadButton.isHidden && count > 0
        unreadButton.isHidden = count == 0
        if appears { makeRoomInBar() }
        guard count > 0 else { return }
        unreadButtonView.configuration?.title = count > 99 ? "99+" : "\(count)"
        unreadButtonView.accessibilityLabel = "\(count) unread, jump to next unread"
        unreadButtonView.accessibilityHint = "Scrolls to the next unread post. Long-press for more."
    }

    /// Places the freshness pill again once a button that just joined the bar
    /// has been laid out, or lets it go when the bar has no room left for it.
    private func makeRoomInBar() {
        guard !freshnessPill.isHidden else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.freshnessPill.isHidden else { return }
            self.navigationController?.navigationBar.layoutIfNeeded()
            if !self.placeFreshnessPill() { self.freshnessPill.isHidden = true }
        }
    }

    /// Shows the "jump to next unread" button only on seen-tracking feeds
    /// (Following / Mentions). Subclasses that own `rightBarButtonItems` call
    /// `unreadBarButton` to fold it into their own bar.
    func configureUnreadButton() {
        guard !(self is HomeViewController) else { return }
        navigationItem.rightBarButtonItem = viewModel.supportsSeenTracking ? unreadButton : nil
    }

    /// The unread button when the current source supports seen-tracking, else
    /// nil — for subclasses composing their own bar-button array.
    var unreadBarButton: UIBarButtonItem? { viewModel.supportsSeenTracking ? unreadButton : nil }

    /// Walks the *displayed* order (the diffable snapshot, which reflects the
    /// chronological re-sort when it's on — model indices don't), wrapping to
    /// the top, and scrolls to the first unread row past the viewport.
    private func jumpToNextUnread() {
        let ids = dataSource.snapshot().itemIdentifiers
        guard !ids.isEmpty else { return }
        let visible = min(collectionView.indexPathsForVisibleItems.map(\.item).max() ?? -1, ids.count - 1)
        let ordered = Array((visible + 1)..<ids.count) + Array(0...max(0, visible))
        guard let next = ordered.first(where: { $0 >= 0 && $0 < ids.count && !viewModel.isSeen(ids[$0]) })
        else { return }
        Haptics.selection()
        collectionView.scrollToItem(at: IndexPath(item: next, section: 0), at: .top, animated: true)
    }

    private lazy var keyboardCursor = CollectionKeyboardCursor(collectionView: collectionView)

    /// Arrow keys walk the posts — down and up within a column, left and right
    /// across the board — Return opens the one under the ring, and Delete asks
    /// to delete it when it is the reader's own. A field being edited keeps
    /// every key for itself.
    override var keyCommands: [UIKeyCommand]? {
        guard view.window != nil, !view.isHidden, !collectionView.isHidden else { return nil }
        return [
            traversalCommand("Post above", UIKeyCommand.inputUpArrow, repeats: true),
            traversalCommand("Post below", UIKeyCommand.inputDownArrow, repeats: true),
            traversalCommand("Post to the left", UIKeyCommand.inputLeftArrow, repeats: true),
            traversalCommand("Post to the right", UIKeyCommand.inputRightArrow, repeats: true),
            traversalCommand("Open post", "\r"),
            traversalCommand("Delete post", UIKeyCommand.inputDelete),
        ]
    }

    /// The arrows and Return carry priority so the system's focus engine does
    /// not take them first; Tab is untouched, so focus still moves on. A held
    /// arrow walks on, while Return and Delete fire once however long they are
    /// held.
    private func traversalCommand(
        _ title: String, _ input: String, repeats: Bool = false
    ) -> UIKeyCommand {
        let command = UIKeyCommand(title: title, action: #selector(handleTraversalKey(_:)), input: input)
        command.wantsPriorityOverSystemBehavior = true
        command.repeatBehavior = repeats ? .repeatable : .nonRepeatable
        return command
    }

    /// A text field being edited keeps every key for itself.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(handleTraversalKey(_:)), view.window?.isEditingText == true { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc private func handleTraversalKey(_ command: UIKeyCommand) {
        switch command.input {
        case UIKeyCommand.inputUpArrow: keyboardCursor.move(.up)
        case UIKeyCommand.inputDownArrow: keyboardCursor.move(.down)
        case UIKeyCommand.inputLeftArrow: keyboardCursor.move(.left)
        case UIKeyCommand.inputRightArrow: keyboardCursor.move(.right)
        case "\r":
            guard let tweet = keyboardSelectedTweet else { return }
            handleSelect(tweet)
        case UIKeyCommand.inputDelete:
            guard let tweet = keyboardSelectedTweet, canDeleteTweet(tweet) else { return }
            confirmDelete(tweet)
        default:
            break
        }
    }

    private var keyboardSelectedTweet: Tweet? {
        guard let indexPath = keyboardCursor.indexPath,
              let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return tweetsByID[id]
    }
}

extension FeedViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        keyboardCursor.clear()
        guard let id = dataSource.itemIdentifier(for: indexPath), let tweet = tweetsByID[id] else { return }
        handleSelect(tweet)
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        viewModel.loadMoreIfNeeded(currentIndex: indexPath.item)
        if let id = dataSource.itemIdentifier(for: indexPath) { viewModel.enqueueSeen([id]) }
        glideIn(cell, at: indexPath)
    }

    /// While the first posts of an empty list arrive, each row fades up into
    /// place a beat after the one above it.
    private func glideIn(_ cell: UICollectionViewCell, at indexPath: IndexPath) {
        guard CACurrentMediaTime() < entranceUntil, !UIAccessibility.isReduceMotionEnabled else { return }
        cell.alpha = 0
        cell.transform = CGAffineTransform(translationX: 0, y: 18)
        UIView.animate(withDuration: 0.5, delay: Double(min(indexPath.item, 7)) * 0.05,
                       usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
            cell.alpha = 1
            cell.transform = .identity
        }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? TweetCell)?.releaseVideo()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { onScroll?(scrollView) }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isScrolling = true
        pauseAllVideos()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settleVideoPlayback(); flushPendingTweets() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settleVideoPlayback(); flushPendingTweets() }
    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { settleVideoPlayback(); flushPendingTweets() }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { settleVideoPlayback(); flushPendingTweets() }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath), let tweet = tweetsByID[id] else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { [weak self] _ in
            self?.tweetContextMenu(tweet)
        }
    }
}

extension FeedViewController: UICollectionViewDataSourcePrefetching {
    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard AppSettings.imagesEnabled else { return }
        let scale = max(traitCollection.displayScale, 1)
        for indexPath in indexPaths {
            guard let id = dataSource.itemIdentifier(for: indexPath), let tweet = tweetsByID[id] else { continue }
            if let avatar = tweet.author.avatarURL.flatMap(URL.init) {
                let side = TweetCell.avatarSize
                ImageLoader.prefetch(avatar, pointSize: CGSize(width: side, height: side), scale: scale)
            }
            for request in mediaRequests(for: tweet) {
                ImageLoader.prefetch(request.url, pointSize: request.size, scale: scale)
            }
            Task { await TwemojiCache.shared.prewarm(graphemesIn: tweet.text) }
        }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            guard let id = dataSource.itemIdentifier(for: indexPath), let tweet = tweetsByID[id] else { continue }
            for request in mediaRequests(for: tweet) { ImageLoader.cancelPrefetch(request.url) }
        }
    }

    /// Every picture the row will load for `tweet` and the size it loads it
    /// at, so a prefetched decode is the one the row asks for (or joins).
    private func mediaRequests(for tweet: Tweet) -> [(url: URL, size: CGSize)] {
        MediaContentView.imageRequests(
            for: tweet, contentWidth: contentWidth, bleedsEdgeToEdge: true)
    }
}

/// A list whose rows answer a swipe to the right themselves, a like or a
/// mark as read, which the iPhone's sidebar then leaves to them.
@MainActor
protocol RightSwipeRows: AnyObject {
    func swipesRight(at indexPath: IndexPath) -> Bool
}

extension FeedViewController: RightSwipeRows {}
