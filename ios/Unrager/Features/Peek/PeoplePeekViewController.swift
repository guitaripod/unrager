import UIKit
import UnragerKit

/// The people behind one notification, previewed as a stack of cards: the faces
/// the row showed first, then the likers or reposters X lists for the post, and
/// a last card into the full list. A card is a person's banner, face, name,
/// standing, bio and counts; a follower who hasn't been followed back can be
/// followed without leaving the stack.
final class PeoplePeekViewController: UIViewController {
    private let group: PeekGroup
    private let startPage: Int
    private var people: [PeekPerson]
    private var peopleByID: [String: PeekPerson] = [:]

    private var metrics: PeekMetrics?
    private var appliedMetrics = false
    private var currentPage = 0
    private var isClosing = false
    private var didAnimateIn = false
    private var hasPositioned = false
    private var startApplied = false
    private var userScrolled = false

    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let dim = UIView()
    private let container = PeekPassThroughView()
    private let content = PeekPassThroughStack()
    private let headerPill = UIVisualEffectView.glass()
    private let badge = UIImageView()
    private let titleLabel = UILabel()
    private let countLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private var closeTop: NSLayoutConstraint!
    private let pager = PeekPagerView()
    private var carousel: UICollectionView!
    private let carouselLayout = UICollectionViewFlowLayout()
    private var carouselHeight: NSLayoutConstraint!
    private var pagerHeight: NSLayoutConstraint!
    private lazy var dataSource = makeDataSource()

    private let profiles = PeekProfileLoader()
    private let social = SocialAPI(baseURL: { AppSettings.serverURL })
    private var cachedReads: Set<String> = []
    private var aheadTask: Task<Void, Never>?
    private var engagementTask: Task<Void, Never>?
    private var following: Set<String> = []
    private let selection = UISelectionFeedbackGenerator()
    private let openHaptic = UIImpactFeedbackGenerator(style: .soft)
    #if DEBUG
    private var benchmark: PeekBenchmark?
    #endif

    init(group: PeekGroup, startIndex: Int = 0) {
        self.group = group
        self.people = group.people
        self.startPage = max(0, startIndex)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        for person in people { peopleByID[person.restID] = person }
        currentPage = min(startPage, max(0, people.count - 1))
        startApplied = startPage < people.count
        profiles.onProfile = { [weak self] user, followed in self?.apply(user: user, followedByMe: followed) }
        buildBackdrop()
        buildContent()
        buildHeader()
        buildCarousel()
        applyInitialSnapshot()
        let initial = PeekMetrics.make(view: view.bounds.size, safe: view.safeAreaInsets)
        metrics = initial
        apply(initial)
        loadEngagement()
        view.accessibilityViewIsModal = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        selection.prepare()
        openHaptic.prepare()
        guard !didAnimateIn else { return }
        container.alpha = 0
        container.transform = UIAccessibility.isReduceMotionEnabled
            ? .identity
            : CGAffineTransform(scaleX: 0.92, y: 0.92).translatedBy(x: 0, y: 22)
        dim.alpha = 0
        blur.alpha = 0
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didAnimateIn else { return }
        didAnimateIn = true
        openHaptic.impactOccurred()
        let updates = {
            self.container.alpha = 1
            self.container.transform = .identity
            self.dim.alpha = 1
            self.blur.alpha = 1
        }
        guard !UIAccessibility.isReduceMotionEnabled else {
            updates()
            return
        }
        UIView.animate(withDuration: 0.44, delay: 0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0.2,
                       options: [.allowUserInteraction]) {
            updates()
        }
        UIAccessibility.post(notification: .screenChanged, argument: carousel)
        startBenchmarkIfAsked()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safeTop = max(view.window?.safeAreaInsets.top ?? 0, view.safeAreaInsets.top,
                          view.window?.windowScene?.statusBarManager?.statusBarFrame.height ?? 0)
        if abs(closeTop.constant - (safeTop + 8)) > 0.5 {
            closeTop.constant = safeTop + 8
        }
        let next = PeekMetrics.make(view: view.bounds.size, safe: view.safeAreaInsets)
        guard next != metrics || !appliedMetrics else { return }
        appliedMetrics = true
        metrics = next
        apply(next)
    }

    override var keyCommands: [UIKeyCommand]? {
        let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapePressed))
        escape.wantsPriorityOverSystemBehavior = true
        return [escape]
    }

    @objc private func escapePressed() {
        close()
    }

    // MARK: - Build

    private func buildBackdrop() {
        blur.translatesAutoresizingMaskIntoConstraints = false
        blur.isUserInteractionEnabled = false
        view.addSubview(blur)
        blur.pinEdges(to: view)

        dim.translatesAutoresizingMaskIntoConstraints = false
        dim.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor.black.withAlphaComponent(0.42)
                : UIColor.black.withAlphaComponent(0.18)
        }
        if UIAccessibility.isReduceTransparencyEnabled {
            blur.isHidden = true
            dim.backgroundColor = DesignSystem.Color.background.withAlphaComponent(0.98)
        }
        view.addSubview(dim)
        dim.pinEdges(to: view)

        let tap = UITapGestureRecognizer(target: self, action: #selector(backdropTapped))
        dim.addGestureRecognizer(tap)
    }

    private func buildContent() {
        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container)
        container.pinEdges(to: view)

        content.axis = .vertical
        content.alignment = .center
        content.spacing = 0
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -16),
        ])

        var config = UIButton.Configuration.unragerGlass()
        config.image = DesignSystem.icon("xmark", pointSize: 12, weight: .bold)
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
        closeButton.configuration = config
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.accessibilityLabel = "Close"
        closeButton.addAction(UIAction { [weak self] _ in self?.close() }, for: .touchUpInside)
        container.addSubview(closeButton)
        closeTop = closeButton.topAnchor.constraint(equalTo: container.topAnchor, constant: 67)
        NSLayoutConstraint.activate([
            closeTop,
            closeButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            closeButton.widthAnchor.constraint(equalToConstant: 34),
            closeButton.heightAnchor.constraint(equalToConstant: 34),
        ])
    }

    private func buildHeader() {
        headerPill.translatesAutoresizingMaskIntoConstraints = false
        headerPill.setCapsuleCorners()
        headerPill.isUserInteractionEnabled = true
        badge.image = group.style.badge(diameter: 24, glyphSize: 11)
        badge.contentMode = .center
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.widthAnchor.constraint(equalToConstant: 24).isActive = true
        badge.heightAnchor.constraint(equalToConstant: 24).isActive = true

        titleLabel.text = group.title
        titleLabel.font = DesignSystem.Typography.barTitle()
        titleLabel.textColor = DesignSystem.Color.label
        titleLabel.numberOfLines = 1

        countLabel.text = PeekCopy.people(group.total)
        countLabel.font = DesignSystem.Typography.barCaption()
        countLabel.textColor = DesignSystem.Color.secondaryLabel
        countLabel.numberOfLines = 1

        let dot = UIView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.backgroundColor = DesignSystem.Color.tertiaryLabel
        dot.layer.cornerRadius = 1.5
        dot.widthAnchor.constraint(equalToConstant: 3).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 3).isActive = true

        let row = UIStackView(arrangedSubviews: [badge, titleLabel, dot, countLabel])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        headerPill.contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: headerPill.contentView.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: headerPill.contentView.bottomAnchor, constant: -8),
            row.leadingAnchor.constraint(equalTo: headerPill.contentView.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: headerPill.contentView.trailingAnchor, constant: -14),
        ])
        content.addArrangedSubview(headerPill)
    }

    private func buildCarousel() {
        carouselLayout.scrollDirection = .horizontal
        carouselLayout.minimumLineSpacing = PeekMetrics.gap
        carouselLayout.minimumInteritemSpacing = 0
        carousel = UICollectionView(frame: .zero, collectionViewLayout: carouselLayout)
        carousel.translatesAutoresizingMaskIntoConstraints = false
        carousel.backgroundColor = .clear
        carousel.clipsToBounds = false
        carousel.showsHorizontalScrollIndicator = false
        carousel.contentInsetAdjustmentBehavior = .never
        carousel.decelerationRate = .fast
        carousel.alwaysBounceHorizontal = true
        carousel.delaysContentTouches = true
        carousel.delegate = self
        carousel.dataSource = dataSource
        carousel.backgroundView = UIView()
        carousel.backgroundView?.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(backdropTapped)))
        content.addArrangedSubview(carousel)
        carousel.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        carouselHeight = carousel.heightAnchor.constraint(equalToConstant: 400)
        carouselHeight.isActive = true
        content.addArrangedSubview(pager)
        pager.isUserInteractionEnabled = true
        pager.translatesAutoresizingMaskIntoConstraints = false
        pagerHeight = pager.heightAnchor.constraint(equalToConstant: 30)
        pagerHeight.isActive = true
        pager.widthAnchor.constraint(equalToConstant: PeekPagerView.width).isActive = true
    }

    private func applyInitialSnapshot() {
        var snapshot = NSDiffableDataSourceSnapshot<Int, PeekItem>()
        snapshot.appendSections([0])
        snapshot.appendItems(people.map { .person($0.restID) })
        dataSource.apply(snapshot, animatingDifferences: false)
        guard !people.isEmpty else { return }
        pager.show(page: currentPage, of: people.count, animated: false)
    }

    private func makeDataSource() -> UICollectionViewDiffableDataSource<Int, PeekItem> {
        let person = UICollectionView.CellRegistration<PeekPersonCell, String> { [weak self] cell, _, id in
            guard let self, let person = self.peopleByID[id] else { return }
            let metrics = self.metrics ?? PeekMetrics.make(view: self.view.bounds.size, safe: self.view.safeAreaInsets)
            cell.configure(person: person, group: self.group, density: metrics.density,
                           onOpen: { [weak self] in self?.open(person) },
                           onFollow: { [weak self] in self?.follow(person) })
        }
        let more = UICollectionView.CellRegistration<PeekMoreCell, PeekItem> { [weak self] cell, _, _ in
            guard let self else { return }
            let metrics = self.metrics ?? PeekMetrics.make(view: self.view.bounds.size, safe: self.view.safeAreaInsets)
            cell.configure(group: self.group, remaining: self.remainingPeople, density: metrics.density) { [weak self] in
                self?.seeAll()
            }
        }
        return UICollectionViewDiffableDataSource(collectionView: carousel) { collectionView, indexPath, item in
            switch item {
            case .person(let id):
                return collectionView.dequeueConfiguredReusableCell(using: person, for: indexPath, item: id)
            case .more:
                return collectionView.dequeueConfiguredReusableCell(using: more, for: indexPath, item: item)
            }
        }
    }

    // MARK: - Measurements

    private func apply(_ metrics: PeekMetrics) {
        carouselHeight.constant = metrics.card.height
        carouselLayout.itemSize = metrics.card
        carouselLayout.sectionInset = UIEdgeInsets(top: 0, left: metrics.sideInset,
                                                   bottom: 0, right: metrics.sideInset)
        content.setCustomSpacing(metrics.headerGap, after: headerPill)
        content.setCustomSpacing(metrics.pagerGap, after: carousel)
        pagerHeight.constant = metrics.pagerHeight
        carouselLayout.invalidateLayout()
        carousel.layoutIfNeeded()
        let count = dataSource.snapshot().numberOfItems(inSection: 0)
        currentPage = min(currentPage, max(0, count - 1))
        carousel.setContentOffset(CGPoint(x: metrics.offset(forPage: currentPage), y: 0), animated: false)
        pager.show(page: currentPage, of: count, animated: false)
        updateTransforms()
        if !hasPositioned {
            hasPositioned = true
            carousel.alpha = 0
        }
        if carousel.alpha == 0 {
            UIView.animate(withDuration: 0.16) { self.carousel.alpha = 1 }
        }
        loadDetails(page: currentPage)
    }

    private var itemCount: Int {
        dataSource.snapshot().numberOfItems(inSection: 0)
    }

    private var remainingPeople: Int {
        max(0, group.total - people.count)
    }

    // MARK: - Scrolling

    private func scroll(to page: Int, animated: Bool) {
        guard let metrics, itemCount > 0 else { return }
        let page = min(max(0, page), itemCount - 1)
        carousel.setContentOffset(CGPoint(x: metrics.offset(forPage: page), y: 0), animated: animated)
        if !animated { updateTransforms() }
    }

    /// The card in front is a touch larger and the ones either side recede a
    /// little, interpolated from the scroll offset. Only layer transforms, and
    /// only the three cells on screen.
    private func updateTransforms() {
        guard let metrics else { return }
        let centre = carousel.contentOffset.x + carousel.bounds.width / 2
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        for cell in carousel.visibleCells {
            let distance = abs(cell.frame.midX - centre) / max(1, metrics.step)
            let t = min(1, distance)
            if reduceMotion {
                cell.layer.transform = CATransform3DIdentity
                cell.alpha = 1 - 0.38 * t
                cell.layer.zPosition = 0
            } else {
                var transform = CATransform3DIdentity
                transform = CATransform3DTranslate(transform, 0, -3 * (1 - t), 0)
                transform = CATransform3DScale(transform, 1 - 0.075 * t, 1 - 0.075 * t, 1)
                cell.layer.transform = transform
                cell.alpha = 1 - 0.42 * t
                cell.layer.zPosition = 1 - t
            }
        }
    }

    // MARK: - Details

    private func loadDetails(page: Int) {
        guard let metrics, page >= 0, page < itemCount else { return }
        switch dataSource.itemIdentifier(for: IndexPath(item: page, section: 0)) {
        case .person(let id):
            guard let person = peopleByID[id] else { return }
            readCache(person)
            profiles.request(restID: person.restID, handle: person.handle)
            prefetch(around: page, metrics: metrics)
            scheduleAhead(page)
        default:
            break
        }
    }

    private func scheduleAhead(_ page: Int) {
        aheadTask?.cancel()
        aheadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled, let self, self.currentPage == page else { return }
            self.loadDetailsPage(page + 1)
        }
    }

    private func loadDetailsPage(_ page: Int) {
        guard page >= 0, page < itemCount,
              case .person(let id)? = dataSource.itemIdentifier(for: IndexPath(item: page, section: 0)),
              let person = peopleByID[id] else { return }
        readCache(person)
        profiles.request(restID: person.restID, handle: person.handle)
    }

    private func readCache(_ person: PeekPerson) {
        guard cachedReads.insert(person.restID).inserted else { return }
        Task { [weak self] in
            guard let snapshot = await ProfileCache.shared.load(handle: person.handle) else { return }
            var seeded = PeekPerson(user: snapshot.user)
            if let followed = snapshot.followedByMe { seeded.followedByMe = followed }
            self?.apply(person: seeded)
        }
    }

    private func apply(user: User, followedByMe: Bool?) {
        var person = PeekPerson(user: user)
        if let followedByMe { person.followedByMe = followedByMe }
        apply(person: person)
    }

    private func apply(person: PeekPerson) {
        guard let index = people.firstIndex(where: { $0.restID == person.restID }) else { return }
        guard people[index] != person else { return }
        people[index] = person
        peopleByID[person.restID] = person
        var snapshot = dataSource.snapshot()
        let item = PeekItem.person(person.restID)
        guard snapshot.indexOfItem(item) != nil else { return }
        snapshot.reconfigureItems([item])
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func prefetch(around page: Int, metrics: PeekMetrics) {
        let scale = max(view.traitCollection.displayScale, 1)
        for index in [page - 1, page, page + 1] where index >= 0 && index < itemCount {
            guard case .person(let id)? = dataSource.itemIdentifier(for: IndexPath(item: index, section: 0)),
                  let person = peopleByID[id] else { continue }
            if let avatar = person.avatarURL {
                ImageLoader.prefetch(avatar, pointSize: CGSize(width: 76, height: 76), scale: scale)
            }
            if let banner = person.bannerURL {
                ImageLoader.prefetch(banner, pointSize: CGSize(width: 780, height: 260), scale: scale)
            }
        }
    }

    // MARK: - Wider list

    private func loadEngagement() {
        guard let engagement = group.engagement else {
            appendMoreIfNeeded()
            return
        }
        engagementTask = Task { [weak self] in
            let loaded = await engagement()
            guard !Task.isCancelled, let self else { return }
            self.merge(engagement: loaded)
            self.appendMoreIfNeeded()
        }
    }

    private func merge(engagement: [PeekPerson]) {
        let merged = PeekMerge.people(named: people, engagement: engagement)
        let known = Set(people.map(\.restID))
        let added = merged.filter { !known.contains($0.restID) }
        let changed = merged.filter { person in peopleByID[person.restID].map { $0 != person } ?? false }
        people = merged
        for person in merged { peopleByID[person.restID] = person }
        var snapshot = dataSource.snapshot()
        if !added.isEmpty {
            snapshot.appendItems(added.map { .person($0.restID) }, toSection: 0)
        }
        if !changed.isEmpty {
            snapshot.reconfigureItems(changed.map { .person($0.restID) })
        }
        dataSource.apply(snapshot, animatingDifferences: !added.isEmpty)
        pager.show(page: currentPage, of: snapshot.numberOfItems(inSection: 0), animated: true)
        applyStartPageIfNeeded()
    }

    private func applyStartPageIfNeeded() {
        guard !startApplied, !userScrolled, startPage > 0, startPage < itemCount else { return }
        startApplied = true
        currentPage = startPage
        scroll(to: startPage, animated: false)
        pager.show(page: startPage, of: itemCount, animated: false)
    }

    private func appendMoreIfNeeded() {
        guard remainingPeople > 0, group.onSeeAll != nil else { return }
        var snapshot = dataSource.snapshot()
        guard snapshot.indexOfItem(.more) == nil else { return }
        snapshot.appendItems([.more], toSection: 0)
        dataSource.apply(snapshot, animatingDifferences: true)
        pager.show(page: currentPage, of: snapshot.numberOfItems(inSection: 0), animated: true)
        applyStartPageIfNeeded()
    }

    // MARK: - Actions

    private func open(_ person: PeekPerson) {
        Haptics.tap()
        close { self.group.onOpenProfile?(person.handle) }
    }

    private func seeAll() {
        close { self.group.onSeeAll?() }
    }

    private func follow(_ person: PeekPerson) {
        guard !following.contains(person.restID), var current = peopleByID[person.restID],
              current.offersFollowBack else { return }
        following.insert(person.restID)
        let original = current.followedByMe
        current.followedByMe = true
        apply(person: current)
        group.onFollowed?(person.restID)
        Haptics.success()
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.social.follow(userID: person.restID)
                self.following.remove(person.restID)
                if !result.following { self.revert(person.restID, to: original) }
            } catch {
                AppLogger.shared.warn("peek follow failed: \(error)", category: .timeline)
                self.following.remove(person.restID)
                self.revert(person.restID, to: original)
                Haptics.error()
            }
        }
    }

    private func revert(_ restID: String, to followed: Bool?) {
        guard var person = peopleByID[restID] else { return }
        person.followedByMe = followed
        apply(person: person)
    }

    @objc private func backdropTapped() {
        close()
    }

    private func close(completion: (() -> Void)? = nil) {
        guard !isClosing else { return }
        isClosing = true
        aheadTask?.cancel()
        engagementTask?.cancel()
        let updates = {
            self.container.alpha = 0
            self.container.transform = UIAccessibility.isReduceMotionEnabled
                ? .identity
                : CGAffineTransform(scaleX: 0.96, y: 0.96)
            self.dim.alpha = 0
            self.blur.alpha = 0
        }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseIn, .allowUserInteraction],
                       animations: updates) { _ in
            self.dismiss(animated: false) { completion?() }
        }
    }

    // MARK: - Frame benchmark

    private func startBenchmarkIfAsked() {
        #if DEBUG
        guard PeekBenchmark.isRequested else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard let self, self.view.window != nil, let carousel = self.carousel else { return }
            let benchmark = PeekBenchmark()
            self.benchmark = benchmark
            benchmark.start(on: carousel)
        }
        #endif
    }
}

extension PeoplePeekViewController: UICollectionViewDelegate {
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        userScrolled = true
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let metrics else { return }
        let count = itemCount
        guard count > 0 else { return }
        let page = metrics.page(forOffset: scrollView.contentOffset.x, limit: count)
        if page != currentPage {
            currentPage = page
            pager.show(page: page, of: count, animated: true)
            selection.selectionChanged()
            selection.prepare()
            loadDetails(page: page)
        }
        updateTransforms()
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard let metrics, itemCount > 0 else { return }
        let page = metrics.page(forOffset: targetContentOffset.pointee.x, limit: itemCount)
        targetContentOffset.pointee = CGPoint(x: metrics.offset(forPage: page), y: 0)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard let metrics else { return }
        let page = metrics.page(forOffset: scrollView.contentOffset.x, limit: itemCount)
        currentPage = page
        scroll(to: page, animated: false)
        loadDetails(page: page)
    }
}

/// A view that lets a tap in its empty space reach what is behind it.
final class PeekPassThroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// The same pass-through for the stack, so the gaps between the header, card and
/// pager dismiss the peek rather than doing nothing.
final class PeekPassThroughStack: UIStackView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}
