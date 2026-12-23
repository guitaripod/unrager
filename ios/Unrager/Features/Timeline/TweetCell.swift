import UIKit
import UnragerKit

/// The leading nesting guides for a thread reply: one rounded vertical rail per
/// depth level, so a reply-to-a-reply shows two aligned rails where a
/// reply-to-the-root shows one. Consecutive same-depth replies share rail
/// positions, reading as continuous thread lines. Drawn (not subviews) so the
/// count is cheap to change on reuse.
final class ThreadRailView: UIView {
    static let step: CGFloat = 16

    var level = 0 {
        didSet { if level != oldValue { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: ThreadRailView, _) in
            view.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard level > 0, let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.setStrokeColor(DesignSystem.Color.separator.cgColor)
        ctx.setLineWidth(2)
        ctx.setLineCap(.round)
        for index in 0..<level {
            let x = CGFloat(index) * Self.step + Self.step / 2
            ctx.move(to: CGPoint(x: x, y: 3))
            ctx.addLine(to: CGPoint(x: x, y: rect.height - 3))
        }
        ctx.strokePath()
    }
}

/// The feed's tweet card. Custom cell (not list configuration), opaque
/// background, rounded corners on the image views themselves, no shadows or
/// sublayer masks — so it scrolls without off-screen render passes. Images
/// decode off-main via `AsyncImageView`; rich media (polls, cards, video,
/// photo grids) lives in `MediaContentView`, which is torn down on reuse.
final class TweetCell: UICollectionViewCell {
    static let reuseID = "TweetCell"

    var onTapAuthor: (() -> Void)?
    var onTapPhoto: ((Int) -> Void)?
    var onTapCard: ((URL) -> Void)?
    var onLike: (() -> Void)?
    var onReply: (() -> Void)?
    /// Fired by the repost menu's Repost / Undo repost item; the host flips
    /// the state optimistically via `applyRetweet` and confirms server-side.
    var onToggleRetweet: (() -> Void)?
    /// Fired by the repost menu's Quote item; opens the compose screen with a
    /// quote preview.
    var onQuote: (() -> Void)?
    var onToggleBookmark: (() -> Void)?
    var onShare: (() -> Void)?
    /// Fired by a press-and-hold on the like button. Enabled per-config via
    /// `enableLikers(_:)` — only where the viewer can actually see the likers
    /// (their own tweets), so a long-hold elsewhere leaves the tap-to-like intact.
    var onShowLikers: (() -> Void)?
    /// Fired with the post of whichever quoted card was tapped.
    var onTapQuoted: ((Tweet) -> Void)?
    /// A quoted post the server couldn't send was tapped; carries its id.
    var onTapMissingQuote: ((String) -> Void)?
    /// Routes a tapped `@mention` to a profile, or `#hashtag` to search.
    var onTapMention: ((String) -> Void)?
    var onTapHashtag: ((String) -> Void)?
    /// Fired by the "Show more" affordance under a truncated feed body; the
    /// feed re-renders this row with the full text.
    var onShowMore: (() -> Void)?
    /// Fired by a tap on the views count: shows or hides the post's stats.
    var onToggleStats: (() -> Void)?
    /// Fired by a tap on the "Replying to" caption: opens the post being answered.
    var onTapReplyCaption: (() -> Void)?
    /// Fired by a tap on the "reposted" line above a repost: opens the
    /// reposter's profile.
    var onTapReposter: (() -> Void)?
    /// Set only on the signed-in account's own posts: VoiceOver's "Delete".
    var onDelete: (() -> Void)?
    /// Opens the list of posts quoting this one, offered from the repost menu
    /// and the stats strip's "Quotes" figure when the post has any.
    var onViewQuotes: (() -> Void)?

    private let repostRow = UIStackView()
    private let repostLabel = UILabel()
    /// The repost line the row shows ("Kit Wren reposted"), nil for a post
    /// that isn't a repost; VoiceOver reads it first.
    private var repostText: String?
    private let avatar = AsyncImageView(frame: .zero)
    private let avatarRing = AvatarRingView(lineWidth: TweetCell.ringWidth)
    private var standing: Standing?
    private let nameLabel = UILabel()
    private let flagLabel = UILabel()
    private let verifiedBadge = UIImageView()
    private let replyCaption = LinkLabel()
    private let handleTimeLabel = UILabel()
    private let bodyView = LinkLabel()
    private let mediaContent = MediaContentView(compact: false)
    private let quotedWrap = UIView()
    private let quotedPost = QuotedPostView()
    private let actionBar = UIStackView()
    private let separator = HairlineView()
    /// The card a board lays a post on: a rounded surface behind the row, shown
    /// only where posts are cards. It sits inside the cell, so the list keeps
    /// its opaque full-bleed rows and the swipe reveal keeps working.
    private let cardSurface = UIView()
    private let threadRail = ThreadRailView()
    private var columnLeading: NSLayoutConstraint!
    private var railWidth: NSLayoutConstraint!

    private static let maxIndent = 3

    private let replyButton = ActionButton(symbol: "bubble.left")
    private let retweetButton = ActionButton(symbol: "arrow.2.squarepath")
    private let likeButton = ActionButton(symbol: "heart")
    private let bookmarkButton = ActionButton(symbol: "bookmark")
    private let shareButton = ActionButton(symbol: "square.and.arrow.up")
    private let viewsLabel = UILabel()
    private let viewsTap = UITapGestureRecognizer()
    /// The stats strip, built the first time a post in this cell opens it: most
    /// rows never do, and building it was a fifth of making a cell, which the
    /// board does a dozen times as it first fills its columns.
    private var statsView: PostStatsView?
    private weak var columnStack: UIStackView?
    private var statsShown = false
    private let showMoreButton = TweetCell.makeShowMoreButton()
    private let likeLongPress = UILongPressGestureRecognizer()
    /// Live engagement state — the optimistic truth the cell currently shows,
    /// updated by `configure` and the `apply*` calls. Toggle handlers read
    /// these instead of the tweet captured at bind time, so tapping a menu
    /// item (e.g. "Undo repost") before the confirmed write-back reconfigures
    /// the row acts on what the user sees, not a stale snapshot.
    private(set) var isRetweeted = false
    private(set) var isLiked = false
    private(set) var isBookmarked = false
    /// The tweet this cell currently shows, so asynchronous results (a rollback
    /// after a slow failure) can tell whether the cell has since been reused.
    private(set) var tweetID: String?
    private var boundTweet: Tweet?
    private var shownLikeCount = 0
    private var shownRetweetCount = 0
    private var shownBookmarkCount = 0

    /// Feed-context body cap (v. the unlimited focal/thread rendering).
    static let feedBodyLineLimit = 10
    /// A card on a board shows a little more before it asks for a tap.
    static let cardBodyLineLimit = 4

    /// Whether the post is drawn as a card on a surface, the way the iPad board
    /// shows it, rather than as a full-bleed row in a list.
    var showsCardSurface = false {
        didSet { applyCardSurface() }
    }

    /// The card's pointer lift, worn only while the row is a card: a list row
    /// is full-bleed and gets nothing, a board card floats under the pointer.
    private lazy var cardPointerStyle = UIHoverStyle(
        effect: .lift, shape: .rect(cornerRadius: 18, cornerCurve: .continuous))

    static let avatarSize: CGFloat = 36
    private static let sideMargin = DesignSystem.Spacing.l
    private static let sideInsets = NSDirectionalEdgeInsets(
        top: 0, leading: sideMargin, bottom: 0, trailing: sideMargin)

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = DesignSystem.Color.background
        contentView.isOpaque = true
        contentView.addManaged(cardSurface)
        cardSurface.pinEdges(to: contentView)
        cardSurface.isUserInteractionEnabled = false
        cardSurface.isHidden = true
        cardSurface.setFixedCorners(18)
        cardSurface.backgroundColor = DesignSystem.Color.elevatedBackground
        buildHierarchy()
    }

    /// Trades the list's full-bleed row for a card: a page-coloured gap around a
    /// rounded surface, no separator, and a press that lifts the card.
    private func applyCardSurface() {
        hoverStyle = showsCardSurface ? cardPointerStyle : nil
        cardSurface.isHidden = !showsCardSurface
        separator.isHidden = showsCardSurface
        contentView.backgroundColor = showsCardSurface ? .clear : DesignSystem.Color.background
        contentView.isOpaque = !showsCardSurface
        applyCardActions()
    }

    /// A card carries the three things a reader does from a board — reply,
    /// repost, like — and the views count; bookmarking and sharing live in the
    /// post's menu and in the thread, where a tap has already said "this one".
    private func applyCardActions() {
        bookmarkButton.isHidden = showsCardSurface
        shareButton.isHidden = showsCardSurface
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A card answers a touch: it presses in and eases back out, so the board
    /// says what is tappable before the detail slides in.
    override var isHighlighted: Bool {
        didSet {
            guard oldValue != isHighlighted, showsCardSurface else { return }
            UIView.animate(
                withDuration: isHighlighted ? 0.12 : 0.26, delay: 0,
                usingSpringWithDamping: isHighlighted ? 1 : 0.8, initialSpringVelocity: 0,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                self.contentView.transform = self.isHighlighted
                    ? CGAffineTransform(scaleX: 0.984, y: 0.984) : .identity
                self.cardSurface.backgroundColor = self.isHighlighted
                    ? DesignSystem.Color.background : DesignSystem.Color.elevatedBackground
            }
        }
    }

    /// One row's height is asked for on every diffable pass — UIKit re-checks
    /// every visible cell's preferred layout after any update, not just the ones
    /// it bound again — and measuring a long post's text again for a height the
    /// row already has is most of what a thread's own updates cost. So the
    /// answer is kept until something that can change it does.
    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        guard !showsCardSurface else { return layoutAttributes }
        return PerfProbe.time("sizing") {
            layoutAttributes.size.height = fittedHeight(forWidth: layoutAttributes.size.width)
            return layoutAttributes
        }
    }

    /// The height the cell's content needs at `width` — what a list asks for
    /// through `preferredLayoutAttributesFitting`, and what the board measures
    /// its columns with, from a stand-in cell. Measured from the content view
    /// alone, once per width, and kept until the row's content, indentation or
    /// text size changes (each of which clears ``measuredHeight``). The cell's
    /// own fitting answer is not used: it keeps the height the frame already
    /// has, so a row whose content got shorter (a stats card whose chart gave
    /// way to a bar, a strip closing) would keep its old height with the slack
    /// stretched into the content.
    func fittedHeight(forWidth width: CGFloat) -> CGFloat {
        if let measuredHeight, measuredHeight.width == width { return measuredHeight.height }
        if let known = heightKey.flatMap({ Self.knownHeights[KnownHeight(content: $0, width: width)] }) {
            measuredHeight = (width, known)
            return known
        }
        let target = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        return PerfProbe.time("measure") {
            let height = ceil(contentView.systemLayoutSizeFitting(
                target, withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel).height)
            measuredHeight = (width, height)
            rememberHeight(height, forWidth: width)
            return height
        }
    }

    /// What the row's height depends on, or nil for a row whose height other
    /// things decide (open stats, a poll or a Space).
    private var heightKey: TweetRowHeightKey?

    private struct KnownHeight: Hashable {
        let content: TweetRowHeightKey
        let width: CGFloat
    }

    /// Heights measured by any row, so a post that comes back (scrolled to
    /// again, or carried over by a refresh) takes its height from here instead
    /// of having its constraints solved once more: that solve was the larger
    /// half of what a refresh landing in the feed held the main thread for.
    private static var knownHeights: [KnownHeight: CGFloat] = [:]
    private static let knownHeightsLimit = 4000

    private func rememberHeight(_ height: CGFloat, forWidth width: CGFloat) {
        guard let heightKey else { return }
        if Self.knownHeights.count >= Self.knownHeightsLimit { Self.knownHeights.removeAll(keepingCapacity: true) }
        Self.knownHeights[KnownHeight(content: heightKey, width: width)] = height
    }

    /// Forgets every remembered height, for a test that times a fresh measure.
    static func forgetKnownHeights() { knownHeights.removeAll() }

    /// The height this row last measured, and the width it measured at.
    private var measuredHeight: (width: CGFloat, height: CGFloat)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        measuredHeight = nil
        heightKey = nil
    }

    override func layoutSubviews() {
        PerfProbe.time("layout") { super.layoutSubviews() }
    }

    private static let ringWidth: CGFloat = 2
    private static let ringGap: CGFloat = 3

    /// Rings the author's picture for how they stand with the viewer, when that
    /// is worth a mark: amber for someone who follows you and you don't follow
    /// back, teal for a mutual. Nothing for anyone else, or where the list is
    /// all one author.
    private func applyStanding(_ newStanding: Standing?) {
        standing = newStanding?.drawsRing == true ? newStanding : nil
        avatarRing.tint = standing?.tint
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        measuredHeight = nil
        heightKey = nil
        tweetID = nil
        boundTweet = nil
        avatar.cancel()
        applyStanding(nil)
        mediaContent.prepareForReuse()
        quotedPost.prepareForReuse()
        contentView.alpha = 1
        setIndent(0)
        onTapAuthor = nil
        onTapPhoto = nil
        onTapCard = nil
        onLike = nil
        onReply = nil
        onToggleRetweet = nil
        onQuote = nil
        onToggleBookmark = nil
        onShare = nil
        onShowLikers = nil
        likeLongPress.isEnabled = false
        onTapQuoted = nil
        onTapMissingQuote = nil
        onTapMention = nil
        onTapHashtag = nil
        onShowMore = nil
        onToggleStats = nil
        statsView?.isHidden = true
        statsView?.reset()
        statsShown = false
        onTapReplyCaption = nil
        replyCaption.capturesPlainTaps = false
        onTapReposter = nil
        onDelete = nil
        onViewQuotes = nil
        repostText = nil
        repostRow.isHidden = true
    }

    /// The clips this row is showing, the post's own and those of the posts it
    /// quotes, for the list to choose between: the most visible one plays while
    /// at rest.
    var videoSurfaces: [MediaContentView] {
        let surfaces = quotedWrap.isHidden ? [mediaContent] : [mediaContent] + quotedPost.videoSurfaces
        return surfaces.filter { $0.hasVideo && !$0.isHidden }
    }
    /// The media surface, used as the source for the App Store–style zoom into
    /// the full-screen viewer.
    var mediaSourceView: UIView { mediaContent }
    /// The exact tapped photo tile, so the zoom grows from that image (not the
    /// whole grid) when a tweet has several pictures.
    func mediaSourceView(at index: Int) -> UIView? { mediaContent.photoSourceView(at: index) }
    /// The post's own inline clip, when it has one on show.
    var videoView: MediaPlayerView? { mediaContent.videoView }
    func pauseVideo() {
        mediaContent.pauseVideo()
        quotedPost.pauseVideo()
    }
    func releaseVideo() {
        mediaContent.releaseVideo()
        quotedPost.releaseVideo()
    }

    /// A reply's leading `@mentions` are taken out of its text and summed up in
    /// a caption (see `ReplyContext`): `impliedReplyHandles` holds the accounts
    /// whose posts the layout already shows it under, so it names only others,
    /// and is nil for a reply that stands alone, which names them all.
    /// `focal` switches the timestamp to an absolute one, the same emphasis the
    /// TUI gives the open tweet. `stats` opens the strip of figures under the
    /// action bar (nil keeps it closed). `bodyLineLimit` caps a
    /// note-length feed body behind a "Show more" affordance (0 = unlimited,
    /// the focal/thread rendering). `viewerHandle` is the signed-in account, so
    /// its own repost reads "You reposted".
    func configure(
        with tweet: Tweet, imagesEnabled: Bool, contentWidth: CGFloat,
        seen: Bool = false, impliedReplyHandles: Set<String>? = nil,
        focal: Bool = false, indentLevel: Int = 0,
        bodyLineLimit: Int = 0, stats: PostStatsContent? = nil,
        viewerHandle: String? = nil, pinned: Bool = false, showsStanding: Bool = true,
        impliedQuoteID: String? = nil
    ) {
        let sameTweet = boundTweet?.restID == tweet.restID
        measuredHeight = nil
        tweetID = tweet.restID
        boundTweet = tweet
        statsShown = stats != nil
        applyFonts()
        setIndent(indentLevel)
        PerfProbe.time("cfg.name") {
            nameLabel.attributedText = TwemojiText.attributed(
                tweet.author.name, font: DesignSystem.Typography.name(), color: DesignSystem.Color.label)
        }
        setFlag(nil)
        verifiedBadge.isHidden = !tweet.author.verified
        configureRepost(for: tweet, viewerHandle: viewerHandle, pinned: pinned)
        configureReplyCaption(for: tweet, implied: impliedReplyHandles)
        handleTimeLabel.attributedText = Self.handleTime(tweet, absolute: focal)
        let body = PerfProbe.time("cfg.text") {
            TweetText.attributed(for: tweet, seen: seen, font: DesignSystem.Typography.body())
        }
        PerfProbe.time("cfg.limit") {
            applyBodyLimit(body, limit: bodyLineLimit, contentWidth: contentWidth - 2 * Self.sideMargin)
        }
        PerfProbe.time("cfg.body") { bodyView.attributedText = body }
        bodyView.isHidden = body.length == 0
        bodyView.onTapMention = { [weak self] in self?.onTapMention?($0) }
        bodyView.onTapHashtag = { [weak self] in self?.onTapHashtag?($0) }
        bodyView.onTapURL = { [weak self] in self?.onTapCard?($0) }
        contentView.alpha = seen ? 0.85 : 1

        PerfProbe.time("cfg.avatar") {
            loadAvatar(into: avatar, url: tweet.author.avatarURL, size: Self.avatarSize, fallbackPoint: 30,
                       enabled: imagesEnabled)
        }
        applyStanding(showsStanding ? tweet.author.standing(viewerHandle: viewerHandle) : nil)

        mediaContent.onTapPhoto = { [weak self] index in self?.onTapPhoto?(index) }
        mediaContent.onTapCard = { [weak self] url in self?.onTapCard?(url) }
        mediaContent.bleedsEdgeToEdge = indentLevel == 0
        PerfProbe.time("cfg.media") {
            mediaContent.configure(with: tweet, imagesEnabled: imagesEnabled, contentWidth: contentWidth)
        }

        PerfProbe.time("cfg.quote") {
            configureQuoted(of: tweet, impliedID: impliedQuoteID, imagesEnabled: imagesEnabled,
                            contentWidth: contentWidth - 2 * Self.sideMargin - QuotedPostView.nestingInset)
        }
        PerfProbe.time("cfg.actions") { configureActions(tweet) }
        configureStats(tweet, content: stats, animate: sameTweet)
        pendingEmoji = TwemojiText.uncachedEmoji(
            in: [tweet.author.name, body.string] + tweet.quoteChain.flatMap { [$0.author.name, $0.text] })
        boundSeen = seen
        heightKey = stats != nil ? nil : TweetRowHeightKey(
            tweet: tweet, body: body.string, caption: replyCaption.isHidden ? nil : replyCaption.attributedText?.string,
            repost: repostText, bodyLines: bodyView.numberOfLines, indent: indentLevel, contentWidth: contentWidth,
            imagesEnabled: imagesEnabled, card: showsCardSurface, quoteLeftOut: quotedWrap.isHidden,
            awaitedEmoji: pendingEmoji.count,
            category: traitCollection.preferredContentSizeCategory)
        isAccessibilityElement = true
    }

    private func madeStatsView() -> PostStatsView {
        if let statsView { return statsView }
        let made = PostStatsView()
        made.isHidden = true
        made.onTapQuotes = { [weak self] in self?.onViewQuotes?() }
        columnStack?.addArrangedSubview(made)
        statsView = made
        return made
    }

    /// Shows or hides the stats strip under the action bar, and makes the views
    /// count tappable when a tap is how the strip opens.
    private func configureStats(_ tweet: Tweet, content: PostStatsContent?, animate: Bool) {
        if let content {
            let strip = madeStatsView()
            let reshaped = strip.configure(tweet: tweet, content: content, animate: animate)
            strip.isHidden = false
            if reshaped { invalidateIntrinsicContentSize() }
        } else {
            statsView?.isHidden = true
            statsView?.reset()
        }
        viewsTap.isEnabled = AppSettings.postStatsMode == .onTap && (tweet.viewCount ?? 0) > 0
        viewsLabel.isUserInteractionEnabled = viewsTap.isEnabled
    }

    /// Shows the "reposted" line above the author of a repost, or takes it out
    /// of the column (no gap) for any other post.
    private func configureRepost(for tweet: Tweet, viewerHandle: String?, pinned: Bool) {
        repostText = RepostLine.text(for: tweet, viewerHandle: viewerHandle) ?? (pinned ? "Pinned" : nil)
        guard let repostText else {
            repostRow.isHidden = true
            return
        }
        let line = Self.repostLineText(repostText, symbol: tweet.retweetedBy == nil ? "pin.fill" : "arrow.2.squarepath")
        repostLabel.attributedText = line.text
        repostRow.directionalLayoutMargins.leading = max(
            Self.sideMargin, Self.sideMargin + Self.avatarSize + DesignSystem.Spacing.m - line.leadWidth)
        repostRow.isHidden = false
    }

    /// The repost line's font: a small caption that follows Dynamic Type but,
    /// like the action bar's counts, stops at 20 pt.
    static func repostFont() -> UIFont {
        UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: DesignSystem.Typography.system(13, weight: .semibold), maximumPointSize: 20)
    }

    /// The repost symbol and `text` in the muted caption colour, and how wide
    /// the symbol and its gap are, so the words line up with the author's name
    /// while the symbol hangs to their left.
    private static func repostLineText(_ text: String, symbol: String) -> (text: NSAttributedString, leadWidth: CGFloat) {
        let font = repostFont()
        let color = DesignSystem.Color.secondaryLabel
        let result = NSMutableAttributedString()
        var leadWidth: CGFloat = 0
        if let glyph = UIImage(systemName: symbol,
                               withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small))?
            .withTintColor(color, renderingMode: .alwaysOriginal) {
            result.append(NSAttributedString(attachment: NSTextAttachment(image: glyph)))
            let gap = NSAttributedString(string: "  ", attributes: [.font: font])
            result.append(gap)
            leadWidth = ceil(glyph.size.width + gap.size().width)
        }
        result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        return (result, leadWidth)
    }

    /// Shows the small "Replying to @a" line above a reply's text, or hides it
    /// when the layout already says whom the reply is to.
    private func configureReplyCaption(for tweet: Tweet, implied: Set<String>?) {
        guard let caption = ReplyContext.caption(for: tweet, implied: implied) else {
            replyCaption.isHidden = true
            replyCaption.capturesPlainTaps = false
            return
        }
        replyCaption.attributedText = Self.captionText(for: caption)
        replyCaption.capturesPlainTaps = implied == nil && tweet.inReplyToTweetID != nil
        replyCaption.isHidden = false
    }

    /// The caption in the muted caption style, led by a small turn arrow, with
    /// each named account tinted and tappable like any other mention.
    private static func captionText(for caption: ReplyContext.Caption) -> NSAttributedString {
        let font = DesignSystem.Typography.caption()
        let result = NSMutableAttributedString()
        if let arrow = UIImage(systemName: "arrow.turn.up.left",
                               withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small))?
            .withTintColor(DesignSystem.Color.secondaryLabel, renderingMode: .alwaysOriginal) {
            result.append(NSAttributedString(attachment: NSTextAttachment(image: arrow)))
            result.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        result.append(TweetText.attributed(
            for: ReplyContext.sentence(for: caption), urls: [], seen: true, font: font))
        return result
    }

    /// Re-resolves the fonts that were set once at build time, so a change of
    /// the app's text size reaches the name, flag and quote on rows that were
    /// already built rather than waiting for a relaunch.
    private func applyFonts() {
        quotedPost.refreshFonts()
        [replyButton, retweetButton, likeButton, bookmarkButton].forEach { $0.refreshFont() }
    }

    /// Dims or restores the row for a changed read state without rebuilding it:
    /// only the body text and the row's opacity depend on it, and a full
    /// reconfigure would also tear down the photo grid and any playing video.
    func setSeen(_ seen: Bool) {
        guard let tweet = boundTweet else { return }
        let body = TweetText.attributed(
            for: tweet, seen: seen, font: DesignSystem.Typography.body())
        bodyView.attributedText = body
        contentView.alpha = seen ? 0.85 : 1
        boundSeen = seen
    }

    /// Collapses a note-length body to `limit` lines behind a tappable
    /// "Show more" (X's feed truncation). Only kicks in when the full text
    /// meaningfully exceeds the cap — truncating to reclaim a line or two
    /// would make "Show more" feel like a cheat — and measures against the
    /// row's real text width so the decision matches what renders.
    private func applyBodyLimit(_ body: NSAttributedString, limit: Int, contentWidth: CGFloat) {
        guard limit > 0, Self.mayExceedLimit(body.string, limit: limit),
              exceedsLimit(body, limit: limit, contentWidth: contentWidth) else {
            setBodyLines(0, truncating: false)
            showMoreButton.isHidden = true
            return
        }
        setBodyLines(limit, truncating: true)
        showMoreButton.isHidden = false
    }

    /// Whether this post's body runs past `limit` lines at `contentWidth`,
    /// measured once per post, width, limit and text size. The board binds every
    /// post twice — a stand-in cell to measure its height, then the cell that
    /// shows it — and typesetting the body for this answer was the costliest
    /// step of binding a long post both times.
    private func exceedsLimit(_ body: NSAttributedString, limit: Int, contentWidth: CGFloat) -> Bool {
        guard let tweetID else { return Self.bodyExceedsLimit(body, limit: limit, contentWidth: contentWidth) }
        let key = LimitKey(
            post: tweetID, length: body.length, width: contentWidth, limit: limit,
            textSize: DesignSystem.Typography.body().pointSize)
        if let known = Self.limitAnswers[key] { return known }
        let answer = Self.bodyExceedsLimit(body, limit: limit, contentWidth: contentWidth)
        if Self.limitAnswers.count >= 4000 { Self.limitAnswers.removeAll(keepingCapacity: true) }
        Self.limitAnswers[key] = answer
        return answer
    }

    private struct LimitKey: Hashable {
        let post: String
        let length: Int
        let width: CGFloat
        let limit: Int
        let textSize: CGFloat
    }

    private nonisolated(unsafe) static var limitAnswers: [LimitKey: Bool] = [:]

    /// Caps the body at `lines` (0 = unlimited) and makes it measure again, so
    /// "Show more" reveals the rest of the text.
    private func setBodyLines(_ lines: Int, truncating: Bool) {
        bodyView.numberOfLines = lines
        bodyView.lineBreakMode = truncating ? .byTruncatingTail : .byWordWrapping
        bodyView.invalidateIntrinsicContentSize()
    }

    /// A cheap test that rules out the many posts too short to reach `limit`
    /// lines, so only long ones pay for measuring the text.
    static func mayExceedLimit(_ text: String, limit: Int) -> Bool {
        guard !text.isEmpty else { return false }
        let characters = text.utf16.count
        guard characters > limit * 20 else {
            return text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 } >= limit / 2
        }
        return true
    }

    /// Whether `body` renders meaningfully past `limit` lines at `contentWidth`
    /// — the +2 slack keeps "Show more" from hiding a mere line or two. Line
    /// count divides the measured height by the full per-line advance
    /// (lineHeight + leading, matching `.usesFontLeading`).
    static func bodyExceedsLimit(_ body: NSAttributedString, limit: Int, contentWidth: CGFloat) -> Bool {
        let prefix = measuredPrefix(of: body, limit: limit)
        if linesNeeded(by: prefix, contentWidth: contentWidth) > limit + 2 { return true }
        guard prefix.length < body.length else { return false }
        return linesNeeded(by: body, contentWidth: contentWidth) > limit + 2
    }

    /// The start of `body` long enough to fill `limit` + 3 lines at any width
    /// a phone shows, so a long Note is measured by its head instead of all of
    /// it on the main thread; the cut never splits a character.
    private static func measuredPrefix(of body: NSAttributedString, limit: Int) -> NSAttributedString {
        let budget = (limit + 3) * 120
        guard body.length > budget else { return body }
        let cut = (body.string as NSString).rangeOfComposedCharacterSequence(at: budget).location
        return body.attributedSubstring(from: NSRange(location: 0, length: cut))
    }

    private static func linesNeeded(by text: NSAttributedString, contentWidth: CGFloat) -> Int {
        let bounds = text.boundingRect(
            with: CGSize(width: contentWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let font = DesignSystem.Typography.body()
        let lineAdvance = max(1, font.lineHeight + max(0, font.leading))
        return Int((bounds.height / lineAdvance).rounded())
    }

    /// Shows (or clears) the author's country flag directly after the display
    /// name, mirroring the TUI's name-line flag. Safe to call on a visible
    /// cell — the header is a fixed single line, so no height change and no
    /// snapshot churn.
    func setFlag(_ flag: String?) {
        flagLabel.attributedText = flag.map {
            TwemojiText.attributed($0, font: DesignSystem.Typography.name(), color: DesignSystem.Color.label)
        }
        flagLabel.isHidden = (flag ?? "").isEmpty
        if let flag { pendingEmoji.formUnion(TwemojiText.uncachedEmoji(in: [flag])) }
    }

    /// Emoji the row shows as system glyphs because their Twemoji art was not
    /// in memory when it was built.
    private var pendingEmoji: Set<String> = []

    /// Whether Twemoji art that arrived since the row was built would change
    /// it, so a feed re-renders only those rows (a re-render elsewhere would
    /// rebuild photos for nothing).
    var awaitsLoadedEmoji: Bool { TwemojiText.anyCached(pendingEmoji) }

    /// Indents the card by reply depth so a reply-to-a-reply sits further right
    /// than a reply-to-the-root; level 0 (feed / root / focal) is flush. A thin
    /// gutter spine ties consecutive nested replies together. Threads pass a
    /// depth; the postcard renders flat and never calls this.
    func setIndent(_ level: Int) {
        let clamped = min(max(0, level), Self.maxIndent)
        guard threadRail.level != clamped || columnLeading.constant != CGFloat(clamped) * ThreadRailView.step else {
            return
        }
        columnLeading.constant = CGFloat(clamped) * ThreadRailView.step
        railWidth.constant = CGFloat(clamped) * ThreadRailView.step
        threadRail.level = clamped
        threadRail.isHidden = clamped == 0
    }

    /// `@handle` color-hashed + a separator + the relative (feed) or absolute
    /// (focal) timestamp in muted gray.
    private static func handleTime(_ tweet: Tweet, absolute: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "@\(tweet.author.handle)", attributes: [
            .font: DesignSystem.Typography.handle(),
            .foregroundColor: DesignSystem.handleColor(tweet.author.handle),
        ])
        let time = absolute ? Format.absoluteTime(tweet.createdAt) : Format.relativeTime(tweet.createdAt)
        result.append(NSAttributedString(string: " · \(time)", attributes: [
            .font: DesignSystem.Typography.handle(),
            .foregroundColor: DesignSystem.Color.secondaryLabel,
        ]))
        return result
    }

    private func loadAvatar(into view: AsyncImageView, url: String?, size: CGFloat, fallbackPoint: CGFloat, enabled: Bool) {
        if enabled, let url = url.flatMap(URL.init) {
            view.load(url: url, targetSize: CGSize(width: size, height: size))
        } else {
            view.cancel()
            view.image = DesignSystem.icon("person.crop.circle.fill", pointSize: fallbackPoint)
            view.tintColor = DesignSystem.Color.tertiaryLabel
        }
    }

    /// Shows the post `tweet` quotes under it, or, when the server named one
    /// it couldn't send, a line that opens it. A screen listing the quotes of one
    /// post already shows that post, so `impliedID` is left out of every row.
    private func configureQuoted(of tweet: Tweet, impliedID: String?, imagesEnabled: Bool, contentWidth: CGFloat) {
        let quotedID = tweet.quotedTweet?.restID ?? tweet.quotedTweetID
        guard let quotedID, quotedID != impliedID else {
            quotedWrap.isHidden = true
            quotedPost.prepareForReuse()
            return
        }
        quotedWrap.isHidden = false
        quotedPost.onTap = { [weak self] tapped in self?.onTapQuoted?(tapped) }
        quotedPost.onTapMissing = { [weak self] id in self?.onTapMissingQuote?(id) }
        if let quoted = tweet.quotedTweet {
            quotedPost.configure(with: quoted, imagesEnabled: imagesEnabled, contentWidth: contentWidth)
        } else if let id = tweet.quotedTweetID {
            quotedPost.configureMissing(id: id)
        }
    }

    private func configureActions(_ tweet: Tweet) {
        PerfProbe.time("act.reply") { replyButton.set(title: label(tweet.replyCount)) }
        PerfProbe.time("act.views") {
            viewsLabel.attributedText = Self.viewsText(tweet.viewCount, active: statsShown)
        }
        PerfProbe.time("act.like") { applyLike(favorited: tweet.favorited, count: tweet.likeCount) }
        PerfProbe.time("act.rt") { applyRetweet(retweeted: tweet.retweeted, count: tweet.retweetCount) }
        PerfProbe.time("act.bm") { applyBookmark(bookmarked: tweet.bookmarked, count: tweet.bookmarkCount) }
    }

    private nonisolated(unsafe) static var glyphs: [String: UIImage] = [:]

    /// The action bar's 15 pt glyph for `name`, built once: a symbol image is
    /// rebuilt from its configuration every time otherwise, for every button of
    /// every row that scrolls into view.
    private static func glyph(_ name: String) -> UIImage? {
        if let cached = glyphs[name] { return cached }
        let made = DesignSystem.icon(name, pointSize: 15)
        glyphs[name] = made
        return made
    }

    /// The passive views metric — a glyph + count rendered as plain text, so it
    /// doesn't masquerade as a tappable button in the action row.
    private static func viewsText(_ count: Int?, active: Bool) -> NSAttributedString? {
        guard let count, count > 0 else { return nil }
        let result = NSMutableAttributedString()
        let tint = active ? DesignSystem.Color.accent : DesignSystem.Color.secondaryLabel
        if let glyph = DesignSystem.icon("chart.bar", pointSize: 12)?
            .withTintColor(tint, renderingMode: .alwaysOriginal) {
            let attachment = NSTextAttachment(image: glyph)
            attachment.bounds = CGRect(x: 0, y: -1.5, width: glyph.size.width, height: glyph.size.height)
            result.append(NSAttributedString(attachment: attachment))
            result.append(NSAttributedString(string: " "))
        }
        result.append(NSAttributedString(string: Format.count(count), attributes: [
            .font: DesignSystem.Typography.actionMetric(),
            .foregroundColor: tint,
        ]))
        return result
    }

    /// Whether `kind` is on for the post as the row shows it now, and its count.
    func engagement(_ kind: Engagement.Kind) -> (on: Bool, count: Int) {
        switch kind {
        case .like: return (isLiked, shownLikeCount)
        case .repost: return (isRetweeted, shownRetweetCount)
        case .bookmark: return (isBookmarked, shownBookmarkCount)
        }
    }

    /// Animates the control for `kind` for a toggle the user just made.
    func reactToEngagement(_ kind: Engagement.Kind, on: Bool) {
        switch kind {
        case .like: likeButton.react(turningOn: on)
        case .repost: retweetButton.react(turningOn: on)
        case .bookmark: bookmarkButton.react(turningOn: on)
        }
    }

    func applyEngagement(_ kind: Engagement.Kind, on: Bool, count: Int) {
        switch kind {
        case .like: applyLike(favorited: on, count: count)
        case .repost: applyRetweet(retweeted: on, count: count)
        case .bookmark: applyBookmark(bookmarked: on, count: count)
        }
    }

    /// Reflects an optimistic like toggle without re-running the full config —
    /// the feed calls this the instant the user taps so the heart fills before
    /// the network confirms.
    func applyLike(favorited: Bool, count: Int) {
        isLiked = favorited
        shownLikeCount = count
        likeButton.set(title: label(count), image: Self.glyph(favorited ? "heart.fill" : "heart"),
                       tint: favorited ? DesignSystem.Color.like : DesignSystem.Color.secondaryLabel)
    }

    /// Reflects an optimistic repost toggle: green tint while reposted (X's
    /// repost affordance), and keeps the deferred menu's Repost / Undo repost
    /// title in step. Called by `configure` and the instant the user picks the
    /// menu item, before the network confirms.
    func applyRetweet(retweeted: Bool, count: Int) {
        isRetweeted = retweeted
        shownRetweetCount = count
        retweetButton.set(title: label(count),
                          tint: retweeted ? DesignSystem.Color.retweet : DesignSystem.Color.secondaryLabel)
    }

    /// Reflects an optimistic bookmark toggle — filled accent glyph while
    /// bookmarked, matching the like/repost treatment.
    func applyBookmark(bookmarked: Bool, count: Int) {
        isBookmarked = bookmarked
        shownBookmarkCount = count
        bookmarkButton.set(title: label(count), image: Self.glyph(bookmarked ? "bookmark.fill" : "bookmark"),
                           tint: bookmarked ? DesignSystem.Color.accent : DesignSystem.Color.secondaryLabel)
    }

    /// ", replying to @a and @b" for a reply, whether or not the row shows the
    /// caption: VoiceOver has no thread layout to read it from.
    private func spokenReply(for tweet: Tweet) -> String {
        guard let caption = ReplyContext.caption(for: tweet, implied: nil) else { return "" }
        guard !caption.handles.isEmpty else { return ", replying" }
        let sentence = ReplyContext.sentence(for: caption)
        return ", " + sentence.prefix(1).lowercased() + sentence.dropFirst()
    }

    private func label(_ count: Int) -> String { count > 0 ? Format.count(count) : "" }

    nonisolated(unsafe) private static let spokenTime: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private var boundSeen = false

    /// The row as one VoiceOver element — author, text, media, quote, counts and
    /// time read as a single utterance — built when an assistive technology
    /// asks, from what the row shows at that moment, so binding a row with
    /// VoiceOver off does none of this work.
    override var accessibilityLabel: String? {
        get { boundTweet.map(spokenSummary) }
        set {}
    }

    /// Every action a sighted user has on the row, offered as a custom action
    /// instead of ten separate stops with the author's name read three times.
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get { boundTweet.map(customActions) }
        set {}
    }

    private func spokenSummary(of tweet: Tweet) -> String {
        let verified = tweet.author.verified ? ", verified" : ""
        let replying = spokenReply(for: tweet)
        let when = Self.spokenTime.localizedString(for: tweet.createdAt, relativeTo: Date())
        var parts = repostText.map { [$0] } ?? []
        let relation = standing?.phrase.map { ", \($0.lowercased())" } ?? ""
        parts.append("\(tweet.author.name)\(verified), @\(tweet.author.handle)\(relation)\(replying), \(when)")
        let body = ReplyContext.body(of: tweet)
        if !body.isEmpty { parts.append(body) }
        if let media = Self.mediaSummary(tweet.media) { parts.append(media) }
        for (layer, quoted) in tweet.quoteChain.enumerated() {
            let lead = layer == 0 ? "Quoting" : "Which quotes"
            parts.append("\(lead) \(quoted.author.name): \(ReplyContext.body(of: quoted))")
        }
        var counts = ["\(tweet.replyCount) replies", "\(shownRetweetCount) reposts", "\(shownLikeCount) likes"]
        if let views = tweet.viewCount, views > 0 { counts.append("\(Format.count(views)) views") }
        parts.append(counts.joined(separator: ", "))
        var state: [String] = []
        if isLiked { state.append("liked") }
        if isRetweeted { state.append("reposted") }
        if isBookmarked { state.append("bookmarked") }
        if boundSeen { state.append("already seen") }
        if !state.isEmpty { parts.append(state.joined(separator: ", ")) }
        return parts.joined(separator: ". ")
    }

    private static func mediaSummary(_ media: [Media]) -> String? {
        let photos = media.filter { if case .photo = $0.kind { return true } else { return false } }
        if !photos.isEmpty {
            let described = photos.enumerated().compactMap { index, photo in
                photo.altText.flatMap { $0.isEmpty ? nil : "Photo \(index + 1): \($0)" }
            }
            let head = photos.count == 1 ? "1 photo" : "\(photos.count) photos"
            return ([head] + described).joined(separator: ". ")
        }
        guard let first = media.first else { return nil }
        switch first.kind {
        case .video: return "Video"
        case .animatedGif: return "GIF"
        case .poll(let options, _, _): return "Poll with \(options.count) options"
        case .linkCard(let title, _, let domain, _): return "Link from \(domain): \(title)"
        case .article(_, let title, _): return "Article: \(title)"
        case .broadcast(_, let title, _, _): return "Broadcast: \(title)"
        case .space: return "X Space"
        case .youTube: return "YouTube video"
        case .photo: return nil
        }
    }

    private func customActions(for tweet: Tweet) -> [UIAccessibilityCustomAction] {
        func action(_ name: String, _ run: @escaping () -> Void) -> UIAccessibilityCustomAction {
            UIAccessibilityCustomAction(name: name) { _ in run(); return true }
        }
        var actions = [
            action("Reply") { [weak self] in self?.onReply?() },
            action(isLiked ? "Unlike" : "Like") { [weak self] in self?.onLike?() },
            action(isRetweeted ? "Undo repost" : "Repost") { [weak self] in self?.onToggleRetweet?() },
            action("Quote") { [weak self] in self?.onQuote?() },
            action(isBookmarked ? "Remove bookmark" : "Bookmark") { [weak self] in self?.onToggleBookmark?() },
            action("Share") { [weak self] in self?.onShare?() },
            action("Open \(tweet.author.name)'s profile") { [weak self] in self?.onTapAuthor?() },
        ]
        if let reposter = tweet.retweetedBy {
            actions.append(action("Open \(reposter.name)'s profile") { [weak self] in self?.onTapReposter?() })
        }
        if !replyCaption.isHidden, onTapReplyCaption != nil {
            actions.append(action("Open the post it replies to") { [weak self] in self?.onTapReplyCaption?() })
        }
        actions += linkActions(action)
        let photoCount = tweet.media.filter { if case .photo = $0.kind { return true } else { return false } }.count
        for index in 0..<min(photoCount, 4) {
            actions.append(action(photoCount == 1 ? "View photo" : "View photo \(index + 1)") { [weak self] in
                self?.onTapPhoto?(index)
            })
        }
        if tweet.media.contains(where: { $0.isVideo }) {
            actions.append(action("Play video") { [weak self] in self?.onTapPhoto?(0) })
        }
        if onViewQuotes != nil, tweet.quoteCount > 0 {
            actions.append(action("View quotes") { [weak self] in self?.onViewQuotes?() })
        }
        for (layer, quoted) in tweet.quoteChain.enumerated() {
            let name = layer == 0 ? "Open quoted post" : "Open post quoted by \(tweet.quoteChain[layer - 1].author.name)"
            actions.append(action(name) { [weak self] in self?.onTapQuoted?(quoted) })
        }
        if !showMoreButton.isHidden {
            actions.append(action("Show more") { [weak self] in self?.onShowMore?() })
        }
        if viewsTap.isEnabled {
            actions.append(action(statsShown ? "Hide stats" : "Show stats") { [weak self] in self?.onToggleStats?() })
        }
        if onDelete != nil {
            actions.append(action("Delete") { [weak self] in self?.onDelete?() })
        }
        return actions
    }

    /// The body's mentions, hashtags and links, then the card's address when
    /// the body doesn't already carry it, as actions: a row read as one
    /// element has no other way to reach them.
    private func linkActions(
        _ action: (String, @escaping () -> Void) -> UIAccessibilityCustomAction
    ) -> [UIAccessibilityCustomAction] {
        var actions: [UIAccessibilityCustomAction] = []
        var linked = Set<URL>()
        for route in bodyView.routes.prefix(Self.maxLinkActions) {
            switch route {
            case let .profile(handle):
                actions.append(action("Open @\(handle)'s profile") { [weak self] in self?.onTapMention?(handle) })
            case let .hashtag(query):
                actions.append(action("Search \(query)") { [weak self] in self?.onTapHashtag?(query) })
            case let .url(target):
                linked.insert(target)
                actions.append(action("Open link to \(Self.spokenHost(of: target))") { [weak self] in
                    self?.onTapCard?(target)
                })
            }
        }
        if let card = mediaContent.linkTarget, !linked.contains(card) {
            actions.append(action("Open link to \(Self.spokenHost(of: card))") { [weak self] in self?.onTapCard?(card) })
        }
        return actions
    }

    private static let maxLinkActions = 8

    private static func spokenHost(of url: URL) -> String {
        guard let host = url.host() else { return url.absoluteString }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    // MARK: - Hierarchy

    /// The "reposted" line: muted, one line, tappable on its words only.
    private func buildRepostRow() {
        repostLabel.numberOfLines = 1
        repostLabel.lineBreakMode = .byTruncatingTail
        repostLabel.isUserInteractionEnabled = true
        repostLabel.isAccessibilityElement = false
        repostLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(reposterTapped)))
        repostRow.addArrangedSubview(repostLabel)
        repostRow.addArrangedSubview(UIView())
        repostRow.axis = .horizontal
        repostRow.isLayoutMarginsRelativeArrangement = true
        repostRow.directionalLayoutMargins = Self.sideInsets
        repostRow.isHidden = true
    }

    private func buildHierarchy() {
        buildRepostRow()
        avatar.translatesAutoresizingMaskIntoConstraints = false
        avatar.setRounded(Self.avatarSize / 2)
        avatar.isUserInteractionEnabled = true
        avatar.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(authorTapped)))

        nameLabel.font = DesignSystem.Typography.name()
        nameLabel.textColor = DesignSystem.Color.label
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        flagLabel.font = DesignSystem.Typography.name()
        flagLabel.setContentHuggingPriority(.required, for: .horizontal)
        flagLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        flagLabel.isHidden = true
        flagLabel.isAccessibilityElement = false

        verifiedBadge.image = DesignSystem.icon("checkmark.seal.fill", pointSize: 13)
        verifiedBadge.tintColor = DesignSystem.Color.verified
        verifiedBadge.setContentHuggingPriority(.required, for: .horizontal)
        verifiedBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        verifiedBadge.isAccessibilityElement = false

        replyCaption.isHidden = true
        replyCaption.textInsets = UIEdgeInsets(top: 0, left: Self.sideMargin, bottom: 0, right: Self.sideMargin)
        replyCaption.onTapPlain = { [weak self] in self?.onTapReplyCaption?() }
        replyCaption.onTapMention = { [weak self] in self?.onTapMention?($0) }

        handleTimeLabel.font = DesignSystem.Typography.handle()
        handleTimeLabel.textColor = DesignSystem.Color.secondaryLabel
        handleTimeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let nameRow = UIStackView(arrangedSubviews: [nameLabel, flagLabel, verifiedBadge, UIView()])
        nameRow.axis = .horizontal
        nameRow.spacing = 4
        nameRow.alignment = .center

        let identity = UIStackView(arrangedSubviews: [nameRow, handleTimeLabel])
        identity.axis = .vertical
        identity.spacing = 1

        let header = UIStackView(arrangedSubviews: [avatar, identity])
        header.axis = .horizontal
        header.spacing = DesignSystem.Spacing.m
        header.alignment = .center
        header.isLayoutMarginsRelativeArrangement = true
        header.directionalLayoutMargins = Self.sideInsets
        header.isAccessibilityElement = false

        mediaContent.translatesAutoresizingMaskIntoConstraints = false

        viewsLabel.font = DesignSystem.Typography.actionMetric()
        viewsLabel.textColor = DesignSystem.Color.secondaryLabel
        viewsLabel.lineBreakMode = .byTruncatingTail
        viewsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        actionBar.axis = .horizontal
        actionBar.distribution = .equalSpacing
        actionBar.isLayoutMarginsRelativeArrangement = true
        actionBar.directionalLayoutMargins = Self.sideInsets
        actionBar.addArrangedSubview(replyButton)
        actionBar.addArrangedSubview(retweetButton)
        actionBar.addArrangedSubview(likeButton)
        actionBar.addArrangedSubview(bookmarkButton)
        actionBar.addArrangedSubview(shareButton)
        actionBar.addArrangedSubview(viewsLabel)
        likeButton.addTarget(self, action: #selector(likeTapped), for: .touchUpInside)
        likeLongPress.addTarget(self, action: #selector(likeLongPressed))
        likeLongPress.isEnabled = false
        likeButton.addGestureRecognizer(likeLongPress)
        replyButton.addTarget(self, action: #selector(replyTapped), for: .touchUpInside)
        replyButton.accessibilityHint = "Reply to this post"
        bookmarkButton.addTarget(self, action: #selector(bookmarkTapped), for: .touchUpInside)
        shareButton.addTarget(self, action: #selector(shareTapped), for: .touchUpInside)
        configureRetweetMenu()

        showMoreButton.isHidden = true
        showMoreButton.addTarget(self, action: #selector(showMoreTapped), for: .touchUpInside)

        bodyView.textInsets = UIEdgeInsets(top: 0, left: Self.sideMargin, bottom: 0, right: Self.sideMargin)
        showMoreButton.configuration?.contentInsets = NSDirectionalEdgeInsets(
            top: 2, leading: Self.sideMargin, bottom: 2, trailing: Self.sideMargin)
        quotedWrap.addManaged(quotedPost)
        quotedPost.pinEdges(to: quotedWrap, insets: UIEdgeInsets(
            top: 0, left: Self.sideMargin, bottom: 0, right: Self.sideMargin))
        quotedWrap.isHidden = true

        viewsLabel.isUserInteractionEnabled = true
        viewsTap.addTarget(self, action: #selector(viewsTapped))
        viewsLabel.addGestureRecognizer(viewsTap)
        let column = UIStackView(arrangedSubviews: [repostRow, header, replyCaption, bodyView, showMoreButton, mediaContent, quotedWrap, actionBar])
        columnStack = column
        column.axis = .vertical
        column.spacing = DesignSystem.Spacing.s
        column.setCustomSpacing(DesignSystem.Spacing.xs, after: repostRow)
        column.setCustomSpacing(DesignSystem.Spacing.xs, after: replyCaption)
        column.setCustomSpacing(DesignSystem.Spacing.xs, after: actionBar)

        contentView.addManaged(column)
        threadRail.isHidden = true
        contentView.addManaged(threadRail)
        contentView.addManaged(separator)
        contentView.addSubview(avatarRing)

        let columnLeading = column.leadingAnchor.constraint(equalTo: contentView.leadingAnchor)
        self.columnLeading = columnLeading
        let railWidth = threadRail.widthAnchor.constraint(equalToConstant: 0)
        self.railWidth = railWidth

        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: Self.avatarSize),
            avatar.heightAnchor.constraint(equalToConstant: Self.avatarSize),
        ] + avatarRing.surrounding(avatar, gap: Self.ringGap) + [
            threadRail.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: DesignSystem.Spacing.s),
            railWidth,
            threadRail.topAnchor.constraint(equalTo: contentView.topAnchor),
            threadRail.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            column.topAnchor.constraint(equalTo: contentView.topAnchor, constant: DesignSystem.Spacing.m),
            columnLeading,
            column.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            column.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -DesignSystem.Spacing.s),

            separator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    private static func makeShowMoreButton() -> UIButton {
        var config = UIButton.Configuration.plain()
        config.title = "Show more"
        config.baseForegroundColor = DesignSystem.Color.accent
        config.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = DesignSystem.Typography.metric()
            return out
        }
        let button = UIButton(configuration: config)
        button.contentHorizontalAlignment = .leading
        button.accessibilityHint = "Shows the full post text"
        return button
    }

    /// The repost affordance: a tap opens Repost / Undo repost / Quote (X's
    /// repost sheet), never fires a blind toggle. Deferred + uncached so the
    /// first item's title always reflects the current repost state, including
    /// an optimistic flip made moments earlier.
    private func configureRetweetMenu() {
        retweetButton.accessibilityHint = "Shows repost and quote options"
        retweetButton.menuProvider = { [weak self] in
            guard let self else { return UIMenu() }
            let toggle = UIAction(
                title: self.isRetweeted ? "Undo repost" : "Repost",
                image: DesignSystem.icon("arrow.2.squarepath"),
                attributes: self.isRetweeted ? [.destructive] : []
            ) { [weak self] _ in
                Haptics.tap()
                self?.onToggleRetweet?()
            }
            let quote = UIAction(title: "Quote", image: DesignSystem.icon("quote.bubble")) { [weak self] _ in
                Haptics.tap()
                self?.onQuote?()
            }
            var items = [toggle, quote]
            if self.onViewQuotes != nil, let quotes = self.boundTweet?.quoteCount, quotes > 0 {
                items.append(UIAction(title: "View quotes", image: DesignSystem.icon("text.quote")) { [weak self] _ in
                    Haptics.tap()
                    self?.onViewQuotes?()
                })
            }
            return UIMenu(children: items)
        }
    }

    /// Expands the action buttons' effective touch target to the HIG's
    /// 44pt minimum without growing the visible row: a near-miss around the
    /// action bar routes to the button instead of falling through to the row
    /// (which would push the thread).
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let targets: [UIView] = [replyButton, retweetButton, likeButton, bookmarkButton, shareButton, viewsLabel,
                                 showMoreButton]
        for button in targets where !button.isHidden && button.window != nil && button.isUserInteractionEnabled {
            let local = button.convert(point, from: self)
            if button.point(inside: local, with: event) { break }
            let dx = max(0, (44 - button.bounds.width) / 2)
            let dy = max(0, (44 - button.bounds.height) / 2)
            if button.bounds.insetBy(dx: -dx, dy: -dy).contains(local) { return button }
        }
        return super.hitTest(point, with: event)
    }

    @objc private func viewsTapped() {
        Haptics.selection()
        onToggleStats?()
    }

    @objc private func authorTapped() { onTapAuthor?() }
    @objc private func reposterTapped() {
        guard let open = onTapReposter else { return }
        Haptics.selection()
        open()
    }
    @objc private func showMoreTapped() {
        Haptics.tap()
        onShowMore?()
    }
    @objc private func replyTapped() {
        Haptics.tap()
        onReply?()
    }
    @objc private func likeTapped() {
        Haptics.tap()
        onLike?()
    }
    @objc private func bookmarkTapped() {
        Haptics.tap()
        onToggleBookmark?()
    }
    @objc private func shareTapped() {
        Haptics.tap()
        onShare?()
    }
    @objc private func likeLongPressed(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        Haptics.tap()
        onShowLikers?()
    }

    /// Turns on the press-and-hold-for-likers gesture and installs its handler.
    /// Left off otherwise, so the like button's tap-to-like is untouched on
    /// tweets whose likers can't be shown.
    func enableLikers(_ handler: @escaping () -> Void) {
        onShowLikers = handler
        likeLongPress.isEnabled = true
    }

}
