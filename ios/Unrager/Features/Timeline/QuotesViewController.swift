import UIKit
import UnragerKit

/// The posts quoting one post, as an ordinary feed: paging, pull to refresh,
/// the empty and error states and every row action come from
/// `FeedViewController`. The post they all quote is shown once at the top, so
/// the rows leave it out and read as what people had to say about it.
final class QuotesViewController: FeedViewController {
    private let tweetID: String
    private var tweet: Tweet?
    private let header = QuotesHeaderView()
    private var headerWidth: CGFloat = 0

    init(tweetID: String, tweet: Tweet? = nil) {
        self.tweetID = tweetID
        self.tweet = tweet
        super.init(viewModel: TimelineViewModel(source: .quotes(tweetID: tweetID)))
        headerView = header
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var showsAuthorStanding: Bool { true }
    override var impliedQuoteID: String? { tweet == nil ? nil : tweetID }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Quotes"
        navigationItem.largeTitleDisplayMode = .never
        header.onOpen = { [weak self] in self?.openPost() }
        if tweet == nil { loadPost() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard collectionView.bounds.width != headerWidth else { return }
        headerWidth = collectionView.bounds.width
        showHeader()
    }

    private func showHeader() {
        guard let tweet, headerWidth > 0 else { return }
        header.show(tweet, width: headerWidth)
        refreshBoardHeader()
    }

    /// Opened from a link the post itself isn't in hand yet. Until it is, the
    /// rows keep showing what they quote.
    private func loadPost() {
        Task { [weak self, tweetID] in
            do {
                let loaded = try await AppEnvironment.shared.api.tweet(id: tweetID)
                guard let self else { return }
                self.tweet = loaded
                self.showHeader()
                self.redrawRows()
            } catch {
                AppLogger.shared.warn("quoted post \(tweetID) failed: \(error)", category: .timeline)
            }
        }
    }

    /// Goes back to the post's thread when that is where the list was opened
    /// from, or opens it.
    private func openPost() {
        guard let navigationController else { return }
        let stack = navigationController.viewControllers
        if stack.count >= 2, let thread = stack[stack.count - 2] as? ThreadViewController, thread.tweetID == tweetID {
            navigationController.popViewController(animated: true)
            return
        }
        let thread = tweet.map(ThreadViewController.init(tweet:)) ?? ThreadViewController(tweetID: tweetID)
        navigationController.pushViewController(thread, animated: true)
    }
}
