import UIKit
import Combine
import UnragerKit

/// A conversation: ancestors above the focal tweet, then replies. Reuses
/// `TweetCell`. Tapping a reply opens its own thread; the focal tweet is
/// emphasized with an absolute timestamp and (for the viewer's own tweets) a
/// post-analytics block.
///
/// When opened from the feed the focal `Tweet` is already in hand, so it renders
/// instantly — the screen never blanks. Ancestors stream in above and replies
/// below with an animated diff, and the focal tweet's on-screen position is
/// pinned when ancestors prepend so the view never jumps.
final class ThreadViewController: UIViewController, TweetActionHandling {
    let tweetID: String
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, String>!
    private var tweetsByID: [String: Tweet] = [:]
    /// The replies on screen, in the order they are shown.
    private var replies = ReplyList() {
        didSet { replyIDs = Set(replies.ids) }
    }
    private var replyIDs = Set<String>()
    /// The other orders this thread was read in, so going back to one is
    /// instant and picks up where it was.
    private var readOrders: [ReplySort: ReplyList] = [:]
    /// The order the reader chose, and the one the rows are in: they differ
    /// while X puts the conversation in the new order.
    private var chosenSort = AppSettings.replySort
    private var shownSort = AppSettings.replySort
    private var isReordering = false
    private var offersSort = false
    /// Counts the times the replies were asked for anew. An answer to an
    /// earlier question is dropped.
    private var epoch = 0
    /// Reads one page of the conversation: a cursor, and the order it is in.
    var fetchPage: @MainActor (String?, ReplySort) async throws -> ThreadView
    /// The replies as the list shows them, and the order chosen for them.
    var shownReplies: [String] { dataSource.snapshot().itemIdentifiers(inSection: .replies) }
    var sortChoice: ReplySort { chosenSort }
    /// The chips over the replies, none when there is nothing to sort.
    var sortChips: [LensChip] { offersSort ? ReplySort.chips : [] }
    private var ancestorOrder: [String] = []
    private var focalID: String?
    /// When opened from a notification/permalink (by id), scroll to the focal
    /// tweet once the thread lands so the user starts on the post the
    /// notification is about, not the conversation root. Cleared after the
    /// first scroll. False for feed-opened threads (focal already at top).
    private var scrollToFocalOnLoad = false
    /// Holds the focal at the top across async ancestor-image height changes
    /// after a notification/permalink open, until the user first drags or
    /// posts a reply.
    private var focalPin = FocalPin()
    private var selfHandle: String?
    private var loadingMore = false
    private var didRenderFocal = false
    private var threadLoaded = false
    private var repliesFailure: String?
    private var failedLoadWasReload = false
    /// The reply the user just posted from here, to scroll to once the
    /// reloaded thread shows it.
    private var postedReplyID: String?
    private let emptyState = EmptyStateView()
    private let loadingSkeleton = FeedSkeletonView()
    /// The iPad dock listening for the focal post's state.
    var onDockChange: (() -> Void)?

    private enum Section: Int { case ancestors, focal, replies }

    /// The focal post's cell, and where it sits in another view's coordinates —
    /// what a card lifted off the board flies into.
    func focalCell() -> TweetCell? {
        guard let focalID, let indexPath = dataSource.indexPath(for: focalID) else { return nil }
        return collectionView.cellForItem(at: indexPath) as? TweetCell
    }

    private let footer = PagingFooter()
    private var cancellables = Set<AnyCancellable>()
    private var videoSettle: DispatchWorkItem?
    private var laidOutWidth: CGFloat = 0
    /// The state each row was last bound with, so the thread's own updates —
    /// the full conversation landing over the focal post, a re-sort, a reload —
    /// re-bind only the rows that actually changed.
    private var renderedRows: [String: ThreadRowState] = [:]

    private lazy var registration = UICollectionView.CellRegistration<TweetCell, String> {
        [weak self] cell, _, id in
        guard let self, let tweet = self.tweetsByID[id] else { return }
        let width = self.collectionView.bounds.width
        let isFocal = id == self.focalID
        let ownTweet = self.viewerHandle?.caseInsensitiveCompare(tweet.author.handle) == .orderedSame
        let indent = self.indentLevel(for: id)
        let implied = self.impliedReplyHandles(for: id)
        let statsOpen = self.expandedStats.contains(id)
        cell.configure(with: tweet, imagesEnabled: AppSettings.imagesEnabled,
                       contentWidth: max(120, width - CGFloat(min(indent, 3)) * ThreadRailView.step),
                       impliedReplyHandles: implied,
                       focal: isFocal, indentLevel: indent,
                       stats: PostStatsPolicy.content(
                           for: tweet, expanded: statsOpen, isOwn: ownTweet,
                           changed: { [weak self] in self?.reconfigure(id, animated: true) }),
                       viewerHandle: self.viewerHandle)
        self.renderedRows[id] = ThreadRowState(
            tweet: tweet, width: width, indent: indent, implied: implied, focal: isFocal,
            own: ownTweet, statsOpen: statsOpen,
            imagesEnabled: AppSettings.imagesEnabled, viewer: self.viewerHandle)
        self.applyFlag(to: cell, author: tweet.author)
        cell.onTapAuthor = { [weak self] in self?.push(ProfileViewController(handle: tweet.author.handle)) }
        if let reposter = tweet.retweetedBy {
            cell.onTapReposter = { [weak self] in self?.push(ProfileViewController(handle: reposter.handle)) }
        }
        cell.onLike = { [weak self, weak cell] in self?.toggleLike(tweet, cell: cell) }
        cell.onReply = { [weak self] in self?.reply(to: tweet) }
        cell.onToggleRetweet = { [weak self, weak cell] in self?.toggleRetweet(tweet, cell: cell) }
        cell.onQuote = { [weak self] in self?.presentQuote(tweet) }
        cell.onViewQuotes = { [weak self] in self?.openQuotes(of: tweet) }
        cell.onToggleBookmark = { [weak self, weak cell] in self?.toggleBookmark(tweet, cell: cell) }
        cell.onShare = { [weak self] in self?.shareTweet(tweet) }
        cell.onToggleStats = { [weak self] in self?.toggleStats(id) }
        if OwnPost.canDelete(tweet, viewerHandle: self.viewerHandle) {
            cell.onDelete = { [weak self] in self?.confirmDelete(tweet) }
        }
        if ownTweet {
            cell.enableLikers { [weak self] in self?.push(LikersViewController(tweetID: tweet.restID, tweet: tweet)) }
        }
        cell.onTapItem = { [weak self] index in self?.openMedia(tweet, at: index, inRowOf: tweet) }
        cell.onTapQuotedMedia = { [weak self] quoted, index in self?.openMedia(quoted, at: index, inRowOf: tweet) }
        cell.onTapCard = { [weak self] url in self?.openLink(url) }
        cell.onTapQuoted = { [weak self] quoted in self?.push(ThreadViewController(tweet: quoted)) }
        cell.onTapMissingQuote = { [weak self] id in self?.push(ThreadViewController(tweetID: id)) }
        cell.onTapMention = { [weak self] handle in self?.push(ProfileViewController(handle: handle)) }
        cell.onTapHashtag = { [weak self] query in
            self?.push(SearchResultsViewController(query: query, product: .top))
        }
    }

    /// Tweet ids whose stats strip the user opened.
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

    /// Opens by id only — used from notifications / likers taps where the focal
    /// `Tweet` isn't in hand; falls back to a spinner until the thread loads.
    init(tweetID: String) {
        self.tweetID = tweetID
        fetchPage = { try await AppEnvironment.shared.api.thread(id: tweetID, cursor: $0, sort: $1) }
        super.init(nibName: nil, bundle: nil)
        scrollToFocalOnLoad = true
    }

    /// Opens from a `Tweet` already in hand (the feed) so the focal tweet renders
    /// instantly while ancestors and replies stream in.
    convenience init(tweet: Tweet) {
        self.init(tweetID: tweet.restID)
        scrollToFocalOnLoad = false
        focalID = tweet.restID
        tweetsByID[tweet.restID] = tweet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Thread"
        view.backgroundColor = DesignSystem.Color.background

        let contentGuide = makeContentGuide()
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: makeLayout())
        collectionView.selfSizingInvalidation = .enabled
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        view.addManaged(collectionView)
        collectionView.pinEdges(to: contentGuide)
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(pullToRefresh), for: .valueChanged)
        collectionView.refreshControl = refresh

        emptyState.isHidden = true
        emptyState.onRetry = { [weak self] in self?.load() }
        view.addManaged(emptyState)
        emptyState.pinEdges(to: contentGuide, safeAreaOf: view)

        loadingSkeleton.isHidden = true
        view.addManaged(loadingSkeleton)
        NSLayoutConstraint.activate([
            loadingSkeleton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            loadingSkeleton.leadingAnchor.constraint(equalTo: contentGuide.leadingAnchor),
            loadingSkeleton.trailingAnchor.constraint(equalTo: contentGuide.trailingAnchor),
        ])

        let reply = UIBarButtonItem(
            image: DesignSystem.icon("arrowshape.turn.up.left"),
            primaryAction: UIAction { [weak self] _ in self?.replyToFocal() })
        reply.accessibilityLabel = "Reply"
        navigationItem.rightBarButtonItem = reply

        let reg = registration
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { cv, ip, id in
            cv.dequeueConfiguredReusableCell(using: reg, for: ip, item: id)
        }
        footer.attach(to: collectionView)
        footer.onRetry = { [weak self] in self?.retryReplies() }
        footer.install(on: dataSource)
        let footerProvider = dataSource.supplementaryViewProvider
        let sortBar = sortBarRegistration
        dataSource.supplementaryViewProvider = { cv, kind, ip in
            kind == LensBarView.kind
                ? cv.dequeueConfiguredReusableSupplementary(using: sortBar, for: ip)
                : footerProvider?(cv, kind, ip)
        }
        renderFocalIfAvailable()
        resolveSelfHandle()
        observeDisplayChanges()
        holdFocalAsRowsChange()
        load()
    }

    /// Keeps a held focal in place when the list alone grows or shrinks: a
    /// footer that goes away or a page of replies landing lays out the list
    /// without laying out this screen, and the list would settle for the
    /// nearest offset its new height allows.
    private func holdFocalAsRowsChange() {
        collectionView.publisher(for: \.contentSize)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, self.focalPin.isHeld else { return }
                self.scrollFocalToTop()
            }
            .store(in: &cancellables)
    }

    /// A text-size change re-renders every row; Twemoji art landing re-renders
    /// the rows on screen, whose native emoji glyphs it replaces.
    private func observeDisplayChanges() {
        NotificationCenter.default.publisher(for: Engagement.didSettle)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, note.object as? String == self.focalID else { return }
                self.onDockChange?()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: AppSettings.fontScaleDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.dataSource.reconfigureAllItems() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: TwemojiCache.imagesDidLoad)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.dataSource.reconfigureVisibleItems(of: self.collectionView) {
                    ($0 as? TweetCell)?.awaitsLoadedEmoji ?? true
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                InlineVideoPlayback.pauseAll(in: self.collectionView)
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settleVideoPlayback() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: OwnPost.didDelete)
            .compactMap { $0.userInfo?[OwnPost.idKey] as? String }
            .sink { [weak self] id in self?.removeDeleted(id) }
            .store(in: &cancellables)
    }

    /// Takes a deleted post out of the conversation; when it was the post the
    /// thread is about, the thread itself goes.
    private func removeDeleted(_ id: String) {
        guard id != focalID, id != tweetID else {
            leaveDeletedThread()
            return
        }
        for sort in readOrders.keys { readOrders[sort]?.remove(id) }
        guard replyIDs.contains(id) || ancestorOrder.contains(id) else { return }
        replies.remove(id)
        ancestorOrder.removeAll { $0 == id }
        tweetsByID[id] = nil
        var snapshot = dataSource.snapshot()
        if snapshot.indexOfItem(id) != nil {
            snapshot.deleteItems([id])
            dataSource.apply(snapshot, animatingDifferences: true)
        }
        updateFooter()
    }

    /// Pops the thread when it is on top, or drops it from under whatever was
    /// pushed over it.
    private func leaveDeletedThread() {
        guard let navigation = navigationController else { return }
        if navigation.topViewController === self {
            navigation.popViewController(animated: true)
        } else {
            navigation.setViewControllers(navigation.viewControllers.filter { $0 !== self }, animated: false)
        }
    }

    /// The list layout, with swipe actions on every row. The replies carry the
    /// chips that sort them, which stay under the navigation bar while the
    /// replies scroll, and a status footer.
    private func makeLayout() -> UICollectionViewCompositionalLayout {
        UICollectionViewCompositionalLayout { [weak self] sectionIndex, environment in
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
            if sectionIndex == Section.replies.rawValue {
                section.boundarySupplementaryItems = [LensBarView.boundaryItem(), PagingFooter.boundaryItem()]
            }
            return section
        }
    }

    /// A thread is always a page that can go back, so a rightward swipe is the
    /// way back and never a row's action.
    private func leadingSwipeActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        nil
    }

    /// Reply and Like on a leftward swipe, the side the way back never uses.
    private func trailingSwipeActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath), let tweet = tweetsByID[id] else { return nil }
        let reply = UIContextualAction(style: .normal, title: "Reply") { [weak self] _, _, done in
            self?.reply(to: tweet)
            done(true)
        }
        reply.image = DesignSystem.icon("arrowshape.turn.up.left.fill", pointSize: 18)
        reply.backgroundColor = DesignSystem.Color.accent
        let like = UIContextualAction(style: .normal, title: tweet.favorited ? "Unlike" : "Like") { [weak self] _, _, done in
            self?.toggleLike(tweet, cell: self?.collectionView.cellForItem(at: indexPath) as? TweetCell)
            done(true)
        }
        like.image = DesignSystem.icon(tweet.favorited ? "heart.slash.fill" : "heart.fill", pointSize: 18)
        like.backgroundColor = DesignSystem.Color.like
        return UISwipeActionsConfiguration(actions: [reply, like])
    }

    /// Brings what frames the replies in step with them: the chips over them,
    /// and the footer, "Loading replies…" until the thread first lands or
    /// while a later page is in flight, a retry when a load failed, and "No
    /// replies yet" once a finished thread has none.
    private func updateFooter() {
        updateOffersSort()
        if let failure = repliesFailure {
            footer.set(.failed(failure))
        } else if !threadLoaded {
            footer.set(.loading("Loading replies…"))
        } else if loadingMore {
            footer.set(.loading("Loading more…"))
        } else if replies.ids.isEmpty, !isReordering {
            footer.set(.note("No replies yet"))
        } else {
            footer.set(.hidden)
        }
    }

    private func retryReplies() {
        repliesFailure = nil
        updateFooter()
        if failedLoadWasReload { load() } else { loadMore() }
    }

    // MARK: - Reply order

    private lazy var sortBarRegistration = UICollectionView.SupplementaryRegistration<LensBarView>(
        elementKind: LensBarView.kind) { [weak self] bar, _, _ in
        self?.configureSortBar(bar)
    }

    private func configureSortBar(_ bar: LensBarView) {
        bar.onSelect = { [weak self] id in ReplySort(rawValue: id).map { self?.chooseSort($0) } }
        bar.configure(chips: sortChips, selected: chosenSort.rawValue)
        bar.setBusy(isReordering)
    }

    private func refreshSortBar() {
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: LensBarView.kind) {
            (collectionView.supplementaryView(forElementKind: LensBarView.kind, at: indexPath) as? LensBarView)
                .map(configureSortBar)
        }
    }

    /// Shows the chips when there is something to put in order: at once for a
    /// post that says it has the replies, so nothing moves when they land, and
    /// then by the conversations that came. Chips already up stay up while
    /// later pages arrive.
    private func updateOffersSort() {
        let promised = (focalTweet?.replyCount ?? 0) >= ReplySort.fewestBranches
        let offers: Bool
        if threadLoaded {
            offers = promised && !replies.isComplete
                || ReplyBranches.split(replies.ids.compactMap { tweetsByID[$0] }).count >= ReplySort.fewestBranches
        } else {
            offers = promised && repliesFailure == nil
        }
        guard offers != offersSort else { return }
        offersSort = offers
        refreshSortBar()
        DispatchQueue.main.async { [weak self] in
            guard let list = self?.collectionView, list.window != nil else { return }
            list.performBatchUpdates(nil)
        }
    }

    /// Puts the replies in `sort` order: at once when the thread already knows
    /// it, otherwise the rows step back until X answers. A choice made while
    /// another is on its way replaces it.
    func chooseSort(_ sort: ReplySort) {
        guard sort != chosenSort else { return }
        chosenSort = sort
        AppSettings.replySort = sort
        refreshSortBar()
        guard threadLoaded else { return load() }
        epoch += 1
        loadingMore = false
        repliesFailure = nil
        if sort == shownSort {
            setReordering(false)
            updateFooter()
        } else if let known = knownOrder(sort) {
            show(known, in: sort)
        } else {
            setReordering(true)
            updateFooter()
            fetchOrder(sort)
        }
    }

    /// The order as this thread read it before, or worked out here when every
    /// reply is in hand. `top` is X's own ranking, so only X can give it.
    private func knownOrder(_ sort: ReplySort) -> ReplyList? {
        if let read = readOrders[sort] { return read }
        let loaded = replies.ids.compactMap { tweetsByID[$0] }
        guard sort != .top, replies.isComplete,
              ReplyBranches.split(loaded).count >= focalTweet?.replyCount ?? .max else { return nil }
        return ReplyList(ids: ReplyBranches.sorted(loaded, by: sort).map(\.restID), isComplete: true)
    }

    private func fetchOrder(_ sort: ReplySort) {
        let asked = epoch
        let started = CACurrentMediaTime()
        Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await fetchPage(nil, sort)
                guard asked == epoch else { return }
                var list = ReplyList()
                list.append(takeIn(page, sort: sort), cursor: page.cursor)
                let answered = CACurrentMediaTime()
                show(list, in: sort)
                AppLogger.shared.info(
                    "replies in \(sort.rawValue) order: \(list.ids.count) rows, answered in "
                        + "\(Int((answered - started) * 1000)) ms, shown in "
                        + "\(Int((CACurrentMediaTime() - answered) * 1000)) ms", category: .thread)
            } catch {
                guard asked == epoch else { return }
                AppLogger.shared.warn("replies in \(sort.rawValue) order failed: \(error)", category: .thread)
                chosenSort = shownSort
                AppSettings.replySort = shownSort
                setReordering(false)
                updateFooter()
                showToast("Couldn't sort the replies")
            }
        }
    }

    /// Trades the replies on screen for `list`, keeping the order they were in
    /// for the way back. A reader further down starts over at the first reply;
    /// one who still sees the post keeps their place.
    private func show(_ list: ReplyList, in sort: ReplySort) {
        readOrders[shownSort] = replies
        readOrders[sort] = nil
        replies = list
        shownSort = sort
        isReordering = false
        refreshSortBar()
        InlineVideoPlayback.pauseAll(in: collectionView)
        applyReplies()
        returnToFirstReply()
        raiseReplies()
        updateFooter()
        scheduleVideoSettle()
        UIAccessibility.post(notification: .announcement, argument: sort.announcement)
    }

    private func applyReplies() {
        var snapshot = dataSource.snapshot()
        let shown = Set(snapshot.itemIdentifiers)
        snapshot.deleteItems(snapshot.itemIdentifiers(inSection: .replies))
        snapshot.appendItems(replies.ids, toSection: .replies)
        let stale = ThreadRowState.stale(
            among: replies.ids.filter(shown.contains),
            rendered: renderedRows, state: { [weak self] in self?.rowState(for: $0) })
        if !stale.isEmpty { snapshot.reconfigureItems(stale) }
        dataSource.apply(snapshot, animatingDifferences: false)
        collectionView.layoutIfNeeded()
    }

    /// Brings the first reply up under the pinned chips when the reader is
    /// below it. The new rows are measured where they land before the end of
    /// the list is known, so the offset is held to it only afterwards.
    private func returnToFirstReply() {
        guard let focalID, let indexPath = dataSource.indexPath(for: focalID),
              let focal = collectionView.layoutAttributesForItem(at: indexPath) else { return }
        let start = max(topOffset, focal.frame.maxY - collectionView.adjustedContentInset.top)
        guard collectionView.contentOffset.y > start else { return }
        collectionView.setContentOffset(CGPoint(x: 0, y: start), animated: false)
        collectionView.layoutIfNeeded()
        guard maxOffset < start else { return }
        collectionView.setContentOffset(CGPoint(x: 0, y: maxOffset), animated: false)
        collectionView.layoutIfNeeded()
    }

    private static let steppedBackAlpha: CGFloat = 0.35

    private var visibleReplyCells: [UICollectionViewCell] {
        collectionView.indexPathsForVisibleItems
            .filter { $0.section == Section.replies.rawValue }
            .sorted()
            .compactMap(collectionView.cellForItem)
    }

    /// Fades the replies back while X works out their new order, and forward
    /// again when it couldn't.
    private func setReordering(_ reordering: Bool) {
        guard reordering != isReordering else { return refreshSortBar() }
        isReordering = reordering
        refreshSortBar()
        let cells = visibleReplyCells
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            cells.forEach { $0.contentView.alpha = reordering ? Self.steppedBackAlpha : 1 }
        }
    }

    /// Lets the replies rise into their new order, each a touch behind the one
    /// above; under Reduce Motion they only fade in.
    private func raiseReplies() {
        let rise: CGFloat = UIAccessibility.isReduceMotionEnabled ? 0 : 14
        for (index, cell) in visibleReplyCells.enumerated() {
            cell.contentView.alpha = 0
            cell.contentView.transform = CGAffineTransform(translationX: 0, y: rise)
            UIView.animate(
                withDuration: 0.36, delay: Double(min(index, 6)) * 0.025,
                usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: [.allowUserInteraction]
            ) {
                cell.contentView.alpha = 1
                cell.contentView.transform = .identity
            }
        }
    }

    /// Keeps a page's posts and returns the replies it adds, in order: never
    /// the post itself or one above it, which a later page can repeat, nor one
    /// deleted here. A server too old to sort sends X's own ranking whatever
    /// was asked, so its pages are put in order here.
    private func takeIn(_ page: ThreadView, sort: ReplySort) -> [String] {
        let above = Set(ancestorOrder + [focalID].compactMap { $0 })
        let fresh = page.replies.filter {
            !above.contains($0.restID) && !TimelineViewModel.wasDeleted($0.restID)
        }
        for reply in fresh { tweetsByID[reply.restID] = reply }
        return (page.sort == nil ? ReplyBranches.sorted(fresh, by: sort) : fresh).map(\.restID)
    }

    /// The account whose post this row already sits under, so its reply caption
    /// names only anyone else it tags: its parent, whenever that is in the
    /// thread, since every order keeps an answer under what it answers. Nil
    /// when the parent isn't on screen, and the caption names everyone.
    private func impliedReplyHandles(for id: String) -> Set<String>? {
        guard let parentID = tweetsByID[id]?.inReplyToTweetID, let parent = tweetsByID[parentID],
              parentID == focalID || ancestorOrder.contains(parentID) || replyIDs.contains(parentID)
        else { return nil }
        return [parent.author.handle.lowercased()]
    }

    /// Shows the placeholder posts while the conversation is on its way.
    private func showLoading() {
        guard loadingSkeleton.isHidden else { return }
        loadingSkeleton.alpha = 0
        loadingSkeleton.isHidden = false
        UIView.animate(withDuration: 0.25) { self.loadingSkeleton.alpha = 1 }
    }

    private func hideLoading() {
        guard !loadingSkeleton.isHidden else { return }
        loadingSkeleton.layer.removeAllAnimations()
        loadingSkeleton.isHidden = true
    }

    /// Paints just the focal tweet immediately (when handed a `Tweet`), so the
    /// screen shows content before the network round-trip resolves.
    private func renderFocalIfAvailable() {
        guard let focalID, tweetsByID[focalID] != nil else {
            showLoading()
            return
        }
        var snapshot = NSDiffableDataSourceSnapshot<Section, String>()
        snapshot.appendSections([.ancestors, .focal, .replies])
        snapshot.appendItems([focalID], toSection: .focal)
        dataSource.apply(snapshot, animatingDifferences: false)
        didRenderFocal = true
        onDockChange?()
    }

    /// The signed-in handle: the confirmed one once `whoami` answers, the one
    /// the app last knew until then.
    private var viewerHandle: String? { selfHandle ?? AppEnvironment.shared.currentHandle }

    /// Resolves the signed-in handle so stats, Liked by and Delete show on the
    /// viewer's own posts, the focal one and any reply. Redraws the rows it
    /// wrote once known, since rows drawn before it answered couldn't tell.
    private func resolveSelfHandle() {
        Task { [weak self] in
            guard let me = await AppEnvironment.shared.whoami() else { return }
            guard let self else { return }
            self.selfHandle = me.handle
            var snapshot = self.dataSource.snapshot()
            let own = snapshot.itemIdentifiers.filter {
                self.tweetsByID[$0]?.author.handle.caseInsensitiveCompare(me.handle) == .orderedSame
            }
            guard !own.isEmpty else { return }
            snapshot.reconfigureItems(own)
            await self.dataSource.apply(snapshot, animatingDifferences: false)
        }
    }

    @objc private func pullToRefresh() { load() }

    private func load() {
        emptyState.isHidden = true
        repliesFailure = nil
        if !didRenderFocal { showLoading() }
        epoch += 1
        loadingMore = false
        setReordering(false)
        updateFooter()
        let asked = epoch
        let sort = chosenSort
        Task {
            defer { collectionView.refreshControl?.endRefreshing() }
            do {
                let thread = try await fetchPage(nil, sort)
                guard asked == epoch else { return }
                guard let focal = thread.focal ?? knownFocal else {
                    hideLoading()
                    emptyState.isHidden = false
                    emptyState.show(symbol: "exclamationmark.triangle", title: "Couldn't load thread",
                                    subtitle: "The conversation is unavailable.", showRetry: true)
                    return
                }
                hideLoading()
                focalID = focal.restID
                for tweet in thread.ancestors + [focal] {
                    tweetsByID[tweet.restID] = tweet
                }
                ancestorOrder = uniqued(thread.ancestors.map(\.restID)).filter { $0 != focal.restID }
                var list = ReplyList()
                list.append(takeIn(thread, sort: sort), cursor: thread.cursor)
                replies = list
                readOrders = [:]
                shownSort = sort
                threadLoaded = true
                applyThread(ancestors: ancestorOrder, focal: focal.restID, reconfigureExisting: true)
                updateFooter()
                DispatchQueue.main.async { [weak self] in self?.revealPostedReply() }
            } catch {
                guard asked == epoch else { return }
                guard !didRenderFocal else {
                    AppLogger.shared.warn("thread load failed (focal already shown): \(error)", category: .thread)
                    repliesFailure = "Couldn't load replies"
                    failedLoadWasReload = true
                    updateFooter()
                    revealPostedReply()
                    return
                }
                AppLogger.shared.warn("thread load failed: \(error)", category: .thread)
                hideLoading()
                footer.set(.hidden)
                emptyState.isHidden = false
                emptyState.show(symbol: "exclamationmark.triangle", title: "Couldn't load thread",
                                subtitle: error.localizedDescription, showRetry: true)
            }
        }
    }

    /// The focal tweet already in hand (instant render from the feed, or a
    /// previous page), used when a response omits `focal` — continuation pages
    /// carry only replies and a cursor.
    private var knownFocal: Tweet? {
        focalID.flatMap { tweetsByID[$0] }
    }

    /// Drops duplicate ids while preserving order — continuation pages can
    /// repeat the focal or an ancestor, and a diffable snapshot with duplicate
    /// identifiers is a fatal inconsistency.
    private func uniqued(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// Reply depth used for the thread's indentation: a direct reply to the
    /// focal is level 1, a reply-to-a-reply level 2, and so on, so the structure
    /// reads at a glance. Ancestors and the focal stay flush (level 0).
    private func indentLevel(for id: String) -> Int {
        guard replyIDs.contains(id), let tweet = tweetsByID[id] else { return 0 }
        var level = 1
        var current = tweet.inReplyToTweetID
        while let parent = current, parent != focalID, replyIDs.contains(parent), level < 5 {
            level += 1
            current = tweetsByID[parent]?.inReplyToTweetID
        }
        return level
    }

    /// The state this row would be bound with now, for the thread's own updates
    /// to compare against what it was last bound with.
    private func rowState(for id: String) -> ThreadRowState? {
        guard let tweet = tweetsByID[id] else { return nil }
        return ThreadRowState(
            tweet: tweet, width: collectionView.bounds.width, indent: indentLevel(for: id),
            implied: impliedReplyHandles(for: id), focal: id == focalID,
            own: viewerHandle?.caseInsensitiveCompare(tweet.author.handle) == .orderedSame,
            statsOpen: expandedStats.contains(id), imagesEnabled: AppSettings.imagesEnabled,
            viewer: viewerHandle)
    }

    /// Applies the full thread. When ancestors are prepended above an
    /// already-visible focal tweet, the content offset is corrected after layout
    /// so the focal tweet stays put — no scroll jump.
    private func applyThread(ancestors: [String], focal: String, reconfigureExisting: Bool = false) {
        defer { onDockChange?() }
        let anchorBefore = focalCellFrameMinusOffset()
        let alreadyShown = Set(dataSource.snapshot().itemIdentifiers)
        var snapshot = NSDiffableDataSourceSnapshot<Section, String>()
        snapshot.appendSections([.ancestors, .focal, .replies])
        snapshot.appendItems(ancestors, toSection: .ancestors)
        snapshot.appendItems([focal], toSection: .focal)
        snapshot.appendItems(replies.ids, toSection: .replies)
        if reconfigureExisting {
            let stale = ThreadRowState.stale(
                among: snapshot.itemIdentifiers.filter(alreadyShown.contains),
                rendered: renderedRows, state: { [weak self] in self?.rowState(for: $0) })
            if !stale.isEmpty { snapshot.reconfigureItems(stale) }
        }
        let shouldPinFocal = didRenderFocal && !ancestors.isEmpty
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            if self.scrollToFocalOnLoad, !ancestors.isEmpty {
                self.scrollToFocalOnLoad = false
                self.focalPin.hold()
                self.scrollFocalToTop()
            } else if shouldPinFocal, let anchorBefore {
                self.pinFocal(toScreenY: anchorBefore)
            }
        }
        didRenderFocal = true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        reconfigureForWidthChange()
        if focalPin.isHeld { scrollFocalToTop() }
        scheduleVideoSettle()
    }

    /// Rows measure their media and body against the list width when configured,
    /// so a rotation or a resized window re-renders the visible ones at the new
    /// width; off-screen rows re-measure as they dequeue.
    private func reconfigureForWidthChange() {
        let width = collectionView.bounds.width
        guard width > 0, width != laidOutWidth else { return }
        laidOutWidth = width
        guard dataSource != nil else { return }
        dataSource.reconfigureVisibleItems(of: collectionView)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        settleVideoPlayback()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        videoSettle?.cancel()
        InlineVideoPlayback.pauseAll(in: collectionView)
    }

    /// Lets the clips on screen start once the layout has stopped moving: the
    /// rows grow as pictures and ancestors land and the focal post is held in
    /// place, so a clip is judged only after a quiet moment, and never while
    /// the reader's finger or momentum is moving the list.
    private func scheduleVideoSettle() {
        videoSettle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settleVideoPlayback() }
        videoSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func settleVideoPlayback() {
        guard isViewLoaded, !collectionView.isDragging, !collectionView.isDecelerating else { return }
        InlineVideoPlayback.settle(in: collectionView, isShowing: view.window != nil)
    }

    /// Brings the focal tweet to the top of the viewport (used when a thread is
    /// opened by id from a notification, so ancestors sit above it off-screen).
    /// Re-applied on every layout pass while `focalPin` holds, so ancestor
    /// images loading in and growing can't leave the focal scrolled past; the
    /// user's first drag or a posted reply releases the pin.
    private func scrollFocalToTop() {
        guard let focalID, let indexPath = dataSource.indexPath(for: focalID),
              let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { return }
        let topInset = collectionView.adjustedContentInset.top
        let target = max(0, attributes.frame.minY - topInset)
        setBottomInset(focalPin.bottomInset(
            focalOffset: target, viewportHeight: collectionView.bounds.height,
            contentHeight: collectionView.contentSize.height, safeAreaBottom: collectionView.safeAreaInsets.bottom))
        if abs(collectionView.contentOffset.y - target) > 0.5 {
            collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }
    }

    private func setBottomInset(_ inset: CGFloat) {
        guard abs(collectionView.contentInset.bottom - inset) > 0.5 else { return }
        collectionView.contentInset.bottom = inset
    }

    /// Lets go of the focal and takes away the room the pin added under the
    /// last reply, which would otherwise stay on as empty space below the
    /// conversation. `settling` glides the list back within its rows at once;
    /// a drag is left to bounce back on its own.
    private func releaseFocalPin(settling: Bool) {
        guard focalPin.isHeld else { return }
        focalPin.release()
        setBottomInset(0)
        guard settling else { return }
        let settled = min(collectionView.contentOffset.y, maxOffset)
        if settled < collectionView.contentOffset.y - 0.5 {
            collectionView.setContentOffset(CGPoint(x: 0, y: settled), animated: true)
        }
    }

    /// The furthest the list scrolls down: its last row resting on the bottom
    /// inset, or the top when the rows don't fill the screen.
    private var maxOffset: CGFloat {
        max(topOffset, collectionView.contentSize.height - collectionView.bounds.height
            + collectionView.adjustedContentInset.bottom)
    }

    /// The focal cell's top in the collection's content space minus the current
    /// vertical offset — i.e. its on-screen Y, captured before a diff.
    private func focalCellFrameMinusOffset() -> CGFloat? {
        guard let focalID, let indexPath = dataSource.indexPath(for: focalID),
              let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { return nil }
        return attributes.frame.minY - collectionView.contentOffset.y
    }

    /// The content offset that puts the first row flush under the navigation
    /// bar — negative by the top inset, so clamping to 0 would shove content up.
    private var topOffset: CGFloat { -collectionView.adjustedContentInset.top }

    /// Keeps the focal at `screenY` across a reload, as far as the rows allow:
    /// never past the last one, which would leave empty space under it.
    private func pinFocal(toScreenY screenY: CGFloat) {
        collectionView.layoutIfNeeded()
        guard let focalID, let indexPath = dataSource.indexPath(for: focalID),
              let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { return }
        let target = min(max(topOffset, attributes.frame.minY - screenY), maxOffset)
        collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
    }

    /// The next page of the order on screen, added under what is there.
    func loadMore() {
        guard !loadingMore, !isReordering, !replies.isComplete, repliesFailure == nil, threadLoaded,
              let cursor = replies.cursor else { return }
        loadingMore = true
        updateFooter()
        let asked = epoch
        let sort = shownSort
        Task {
            do {
                let page = try await fetchPage(cursor, sort)
                guard asked == epoch else { return }
                let before = replies.ids.count
                replies.append(takeIn(page, sort: sort), cursor: page.cursor)
                var snapshot = dataSource.snapshot()
                snapshot.appendItems(Array(replies.ids[before...]), toSection: .replies)
                await dataSource.apply(snapshot, animatingDifferences: true)
            } catch {
                guard asked == epoch else { return }
                AppLogger.shared.warn("thread loadMore failed: \(error)", category: .thread)
                repliesFailure = "Couldn't load more replies"
                failedLoadWasReload = false
            }
            guard asked == epoch else { return }
            loadingMore = false
            updateFooter()
        }
    }

    private func replyToFocal() {
        guard let focalID, let focal = tweetsByID[focalID] else { return }
        reply(to: focal)
    }

    private func reply(to tweet: Tweet) {
        let compose = ComposeViewController(mode: .reply(to: tweet))
        compose.onPosted = { [weak self] posted in
            guard let self else { return }
            if posted.likedReplyTarget {
                self.confirmEngagement(id: tweet.restID) { $0.togglingLike(to: true) }
            }
            self.releaseFocalPin(settling: true)
            self.postedReplyID = posted.id
            self.load()
        }
        present(UINavigationController.sheet(rootViewController: compose), animated: true)
    }

    /// Scrolls to the reply the user just posted once the reloaded thread
    /// holds it; when X hasn't surfaced it yet, says it went through instead.
    private func revealPostedReply() {
        guard let id = postedReplyID else { return }
        postedReplyID = nil
        guard let indexPath = dataSource.indexPath(for: id) else {
            showToast("Reply posted", symbol: "checkmark")
            return
        }
        collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: true)
    }

    func presentQuote(_ tweet: Tweet) {
        let compose = ComposeViewController(mode: .quote(of: tweet))
        present(UINavigationController.sheet(rootViewController: compose), animated: true)
    }

    func tweetCell(for tweet: Tweet) -> TweetCell? {
        guard let indexPath = dataSource.indexPath(for: tweet.restID) else { return nil }
        return collectionView.cellForItem(at: indexPath) as? TweetCell
    }

    /// Opens tapped media full screen rather than navigating into the post.
    private func openMedia(_ post: Tweet, at position: Int, inRowOf row: Tweet) {
        guard openMedia(of: post, at: position, inRowOf: row, onClose: { [weak self] in self?.settleVideoPlayback() }) else {
            if post.restID != focalID { push(ThreadViewController(tweet: post)) }
            return
        }
        InlineVideoPlayback.pauseAll(in: collectionView)
    }

    func toggleLike(_ tweet: Tweet, cell: TweetCell?) {
        Engagement.toggle(.like, tweet: tweet, cell: cell, host: self) { [weak self] on in
            self?.confirmEngagement(id: tweet.restID) { $0.togglingLike(to: on) }
        }
    }

    /// Optimistic repost toggle, same contract as `toggleLike`.
    func toggleRetweet(_ tweet: Tweet, cell: TweetCell?) {
        Engagement.toggle(.repost, tweet: tweet, cell: cell, host: self) { [weak self] on in
            self?.confirmEngagement(id: tweet.restID) { $0.togglingRetweet(to: on) }
        }
    }

    /// Optimistic bookmark toggle, same contract as `toggleLike`.
    func toggleBookmark(_ tweet: Tweet, cell: TweetCell?) {
        Engagement.toggle(.bookmark, tweet: tweet, cell: cell, host: self) { [weak self] on in
            self?.confirmEngagement(id: tweet.restID) { $0.togglingBookmark(to: on) }
        }
    }

    /// The shared confirmed-engagement write-back: swaps in `transform`'s copy
    /// (nil = already in that state) and reconfigures the row.
    private func confirmEngagement(id: String, _ transform: (Tweet) -> Tweet?) {
        defer { if id == focalID { onDockChange?() } }
        guard let updated = tweetsByID[id].flatMap(transform) else { return }
        tweetsByID[id] = updated
        var snapshot = dataSource.snapshot()
        guard snapshot.indexOfItem(id) != nil else { return }
        snapshot.reconfigureItems([id])
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func push(_ vc: UIViewController) {
        navigationController?.pushViewController(vc, animated: true)
    }

    /// Decorates a thread row with the author's country flag: synchronously on
    /// a session-cache hit, otherwise lazily via a direct label update on the
    /// visible cells showing that author — never a snapshot churn.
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

    // MARK: - Ask with thread context

    /// The "Ask" submenu for a thread row: the TUI's preset prompts, each
    /// opening the conversational ask sheet seeded with the thread as context
    /// (focal + loaded replies, ancestors when the asked tweet is a reply).
    func askMenu(for tweet: Tweet) -> UIMenu {
        UIMenu(title: "Ask", image: DesignSystem.icon("sparkles"),
               children: AskConversationViewController.presets(hasReplies: !replies.ids.isEmpty).map { preset in
            UIAction(title: preset.label) { [weak self] _ in
                self?.presentAsk(about: tweet, prompt: preset.prompt)
            }
        })
    }

    private func presentAsk(about tweet: Tweet, prompt: String) {
        let sheet = AskConversationViewController(context: askContext(for: tweet), initialPrompt: prompt)
        let nav = UINavigationController(rootViewController: sheet)
        nav.sheetPresentationController?.holdAnswer()
        nav.sheetPresentationController?.selectedDetentIdentifier = .large
        present(nav, animated: true)
    }

    /// Builds the ask context the way the TUI does: asking the focal sends its
    /// loaded replies; asking a reply sends the full ancestor chain root-first
    /// (thread ancestors, focal, intermediate replies), its same-level
    /// siblings, and its own loaded children.
    private func askContext(for tweet: Tweet) -> AskConversationViewController.Context {
        let ancestorTweets = ancestorOrder.compactMap { tweetsByID[$0] }
        let directChildren: (String) -> [Tweet] = { [self] parentID in
            replies.ids.compactMap { tweetsByID[$0] }.filter { $0.inReplyToTweetID == parentID }
        }
        guard tweet.restID != focalID else {
            return .init(tweet: tweet, ancestors: ancestorTweets, siblings: [],
                         replies: focalID.map(directChildren) ?? [])
        }
        var chain: [Tweet] = []
        var currentID = tweet.inReplyToTweetID
        var guardCount = 0
        while let id = currentID, id != focalID, guardCount < 32 {
            guardCount += 1
            guard let parent = tweetsByID[id] else { break }
            chain.append(parent)
            currentID = parent.inReplyToTweetID
        }
        var ancestors = ancestorTweets
        if let focal = knownFocal { ancestors.append(focal) }
        ancestors.append(contentsOf: chain.reversed())
        let siblings = tweet.inReplyToTweetID.map(directChildren)?
            .filter { $0.restID != tweet.restID } ?? []
        return .init(tweet: tweet, ancestors: ancestors, siblings: siblings,
                     replies: directChildren(tweet.restID))
    }

    private lazy var keyboardCursor = CollectionKeyboardCursor(collectionView: collectionView)

    /// Arrow keys walk the conversation and Return opens the reply under the
    /// ring, the same as tapping it. A field being edited keeps every key for
    /// itself.
    override var keyCommands: [UIKeyCommand]? {
        guard view.window != nil else { return nil }
        return [
            traversalCommand("Post above", UIKeyCommand.inputUpArrow, repeats: true),
            traversalCommand("Post below", UIKeyCommand.inputDownArrow, repeats: true),
            traversalCommand("Post to the left", UIKeyCommand.inputLeftArrow, repeats: true),
            traversalCommand("Post to the right", UIKeyCommand.inputRightArrow, repeats: true),
            traversalCommand("Open post", "\r"),
        ]
    }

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
        case "\r": openSelectedPost()
        default: break
        }
    }

    private func openSelectedPost() {
        guard let indexPath = keyboardCursor.indexPath,
              let id = dataSource.itemIdentifier(for: indexPath), id != focalID,
              let tweet = tweetsByID[id] else { return }
        push(ThreadViewController(tweet: tweet))
    }
}

extension ThreadViewController: UICollectionViewDelegate {
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        releaseFocalPin(settling: false)
        InlineVideoPlayback.pauseAll(in: collectionView)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settleVideoPlayback() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settleVideoPlayback() }
    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { settleVideoPlayback() }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { settleVideoPlayback() }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? TweetCell)?.releaseVideo()
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        keyboardCursor.clear()
        guard let id = dataSource.itemIdentifier(for: indexPath), id != focalID,
              let tweet = tweetsByID[id] else { return }
        push(ThreadViewController(tweet: tweet))
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard indexPath.section == Section.replies.rawValue else { return }
        if isReordering { cell.contentView.alpha = Self.steppedBackAlpha }
        guard indexPath.item >= replies.ids.count - 4 else { return }
        loadMore()
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath), let tweet = tweetsByID[id] else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { [weak self] _ in
            self?.tweetContextMenu(tweet)
        }
    }
}

extension ThreadViewController: DetailDockProviding {
    /// Reply, repost, like and share for the post the thread is about, read
    /// from its row while that row shows the post — so a like still on its way
    /// reads as liked — and from the model otherwise.
    func dockActions() -> [DetailDock.Action] {
        guard let focal = focalTweet else { return [] }
        let cell = focalCell().flatMap { $0.tweetID == focal.restID ? $0 : nil }
        let liked = cell?.engagement(.like).on ?? focal.favorited
        let reposted = cell?.engagement(.repost).on ?? focal.retweeted
        let repostMenu = UIMenu(children: [
            UIAction(title: reposted ? "Undo repost" : "Repost", image: DesignSystem.icon("arrow.2.squarepath"),
                     attributes: reposted ? [.destructive] : []) { [weak self] _ in
                guard let self, let focal = self.focalTweet else { return }
                self.toggleRetweet(focal, cell: self.focalCell())
                self.onDockChange?()
            },
            UIAction(title: "Quote", image: DesignSystem.icon("quote.bubble")) { [weak self] _ in
                guard let self, let focal = self.focalTweet else { return }
                self.presentQuote(focal)
            },
        ])
        return [
            DetailDock.Action(id: "reply", symbol: "bubble.left", title: "Reply") { [weak self] in
                self?.replyToFocal()
            },
            DetailDock.Action(id: "repost", symbol: "arrow.2.squarepath", title: reposted ? "Undo repost" : "Repost",
                              isOn: reposted, onTint: DesignSystem.Color.retweet, menu: repostMenu),
            DetailDock.Action(id: "like", symbol: "heart", title: liked ? "Unlike" : "Like", isOn: liked,
                              onSymbol: "heart.fill", onTint: DesignSystem.Color.like) { [weak self] in
                guard let self, let focal = self.focalTweet else { return }
                self.toggleLike(focal, cell: self.focalCell())
                self.onDockChange?()
            },
            DetailDock.Action(id: "share", symbol: "square.and.arrow.up", title: "Share") { [weak self] in
                guard let self, let focal = self.focalTweet else { return }
                self.shareTweet(focal)
            },
        ]
    }

    private var focalTweet: Tweet? {
        focalID.flatMap { tweetsByID[$0] }
    }
}

#if DEBUG
extension ThreadViewController {
    /// Screenshot-QA hook (`UNRAGER_SCREEN=thread:<id>:newest:800`): once the
    /// thread is up, picks each named order and scrolls to each number of
    /// points in turn, three seconds apart. `open-1` opens the post's second
    /// photo or clip as a tap on it would, `page-2` goes to the third in the
    /// gallery, and `close` closes it.
    func debugRun(_ steps: [String]) {
        for (index, step) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3 * Double(index + 1)) { [weak self] in
                guard let self else { return }
                if let sort = ReplySort(rawValue: step) { chooseSort(sort) }
                if step.hasPrefix("open-"), let post = focalID.flatMap({ self.tweetsByID[$0] }), let position = Int(step.dropFirst(5)) {
                    openMedia(post, at: position, inRowOf: post)
                }
                if step.hasPrefix("page-") {
                    (presentedViewController as? MediaViewerViewController)?.debugRun([String(step.dropFirst(5))])
                }
                if step == "close" { dismiss(animated: true) }
                if let points = Double(step) {
                    collectionView.setContentOffset(CGPoint(x: 0, y: points), animated: true)
                }
            }
        }
    }
}
#endif
