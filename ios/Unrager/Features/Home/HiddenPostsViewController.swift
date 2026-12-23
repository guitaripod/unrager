import Combine
import UIKit
import UnragerKit

/// What the rage filter hid from Home in this session, each with the rule that
/// hid it and a way to show it anyway. The filter drops posts before the feed
/// ever draws them, so without this a hidden post — wrongly hidden or not — was
/// simply gone.
final class HiddenPostsViewController: UIViewController {
    private let viewModel: TimelineViewModel
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var postsByID: [String: HiddenPost] = [:]
    private let emptyState = EmptyStateView()
    private var cancellable: AnyCancellable?
    private var emojiObserver: AnyCancellable?
    private var showing = Set<String>()

    init(viewModel: TimelineViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
        title = "Hidden posts"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private lazy var registration = UICollectionView.CellRegistration<HiddenPostCell, String> {
        [weak self] cell, _, id in
        guard let self, let post = self.postsByID[id] else { return }
        cell.configure(with: post)
        cell.onShow = { [weak self] in self?.show(post) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DesignSystem.Color.background
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = rulesButton()

        var config = UICollectionLayoutListConfiguration(appearance: .plain)
        config.backgroundColor = .clear
        config.itemSeparatorHandler = { indexPath, separators in
            var separators = separators
            if indexPath.item == 0 { separators.topSeparatorVisibility = .hidden }
            return separators
        }
        config.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in
            guard let self, self.isAtRootOfStack, let id = self.dataSource.itemIdentifier(for: indexPath),
                  let post = self.postsByID[id] else { return nil }
            return UISwipeActionsConfiguration(actions: [self.openAction(for: post)])
        }
        config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
            guard let self, let id = self.dataSource.itemIdentifier(for: indexPath),
                  let post = self.postsByID[id] else { return nil }
            let action = UIContextualAction(style: .normal, title: "Show") { _, _, done in
                self.show(post)
                done(true)
            }
            action.backgroundColor = DesignSystem.Color.accent
            return UISwipeActionsConfiguration(actions: self.isAtRootOfStack ? [action] : [action, self.openAction(for: post)])
        }
        collectionView = UICollectionView(frame: view.bounds,
                                          collectionViewLayout: UICollectionViewCompositionalLayout.list(using: config))
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        let contentGuide = makeContentGuide()
        view.addManaged(collectionView)
        collectionView.pinEdges(to: contentGuide)

        emptyState.isHidden = true
        view.addManaged(emptyState)
        emptyState.pinEdges(to: contentGuide, safeAreaOf: view)
        emptyState.show(symbol: "eye", title: "Nothing hidden",
                        subtitle: "Posts the filter hides from Home show up here.", showRetry: false)

        let reg = registration
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { cv, ip, id in
            cv.dequeueConfiguredReusableCell(using: reg, for: ip, item: id)
        }
        cancellable = viewModel.hiddenPosts
            .receive(on: DispatchQueue.main)
            .sink { [weak self] posts in self?.apply(posts) }
        emojiObserver = NotificationCenter.default.publisher(for: TwemojiCache.imagesDidLoad)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.dataSource.reconfigureVisibleItems(of: self.collectionView)
            }
    }

    /// The way from a post hidden by mistake to the rule that hid it.
    private func rulesButton() -> UIBarButtonItem {
        let item = UIBarButtonItem(image: DesignSystem.icon("slider.horizontal.3"), primaryAction: UIAction { [weak self] _ in
            self?.navigationController?.pushViewController(FilterSettingsViewController(), animated: true)
        })
        item.accessibilityLabel = "Filter rules"
        return item
    }

    private func apply(_ posts: [HiddenPost]) {
        let newest = Array(posts.reversed())
        postsByID = Dictionary(newest.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(newest.map(\.id))
        dataSource.apply(snapshot, animatingDifferences: true)
        emptyState.isHidden = !newest.isEmpty
    }

    /// Opens the hidden post. On a pushed list it rides the leftward swipe beside
    /// Show, because the rightward one is the way back.
    private func openAction(for post: HiddenPost) -> UIContextualAction {
        let action = UIContextualAction(style: .normal, title: "Open") { [weak self] _, _, done in
            self?.open(post)
            done(true)
        }
        action.image = DesignSystem.icon("text.bubble")
        action.backgroundColor = DesignSystem.Color.secondaryLabel
        return action
    }

    /// Opens the whole post, so one cut off at five lines, or hidden for its
    /// photo or quote, can be read before deciding to show it.
    private func open(_ post: HiddenPost) {
        navigationController?.pushViewController(ThreadViewController(tweetID: post.id), animated: true)
    }

    private func show(_ post: HiddenPost) {
        guard showing.insert(post.id).inserted else { return }
        Haptics.selection()
        Task {
            defer { showing.remove(post.id) }
            do {
                try await viewModel.showHidden(post)
                Haptics.success()
            } catch {
                AppLogger.shared.warn("show hidden post failed: \(error)", category: .timeline)
                present(AlertFactory.error(error, title: "Couldn't show the post"), animated: true)
            }
        }
    }
}

extension HiddenPostsViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath), let post = postsByID[id] else { return }
        open(post)
    }
}
