import UIKit
import UnragerKit

/// The single attachment surface for a tweet. Inspects the tweet's `media` and
/// renders exactly one of: a grid of the post's photos and clips, an inline
/// player for a lone video or GIF, a poll, or a preview card (link / article /
/// broadcast / YouTube / Space). Subviews are created
/// lazily and toggled on reuse so a recycled cell never shows the wrong kind.
/// `compact` shrinks everything for quoted-tweet contexts. Photos and video run
/// edge to edge when `bleedsEdgeToEdge` is set; cards and polls always keep the
/// side margin.
final class MediaContentView: UIView {
    /// Open the photo, clip or GIF at a position among the post's
    /// `PostMediaItem`s.
    var onTapItem: ((Int) -> Void)?
    /// Open a card's external target (link, article, broadcast, YouTube).
    var onTapCard: ((URL) -> Void)?

    /// Whether photos and video use the whole width of the row, square-cornered,
    /// instead of sitting inside the side margin with rounded corners.
    var bleedsEdgeToEdge = false

    private let compact: Bool
    private var grid: PhotoGridView?
    private var player: MediaPlayerView?
    private var poll: PollView?
    private var card: MediaCardView?
    private var space: SpaceCardView?
    private var activeView: UIView?
    /// Each surface's pins to this view, made once when the surface is first
    /// shown and switched on and off from then on.
    private var pins: [ObjectIdentifier: [NSLayoutConstraint]] = [:]

    init(compact: Bool = false) {
        self.compact = compact
        super.init(frame: .zero)
        insetsLayoutMarginsFromSafeArea = false
        directionalLayoutMargins = .zero
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Where the card or Space on show leads, so VoiceOver can offer to open
    /// it from a row that reads as one element; nil for other surfaces.
    private(set) var linkTarget: URL?

    func prepareForReuse() {
        linkTarget = nil
        player?.tearDown()
        grid?.prepareForReuse()
        card?.prepareForReuse()
        space?.prepareForReuse()
        onTapItem = nil
        onTapCard = nil
    }

    /// Whether something here can play inline, a lone clip or one in the grid,
    /// so the feed can decide which post to autoplay at rest.
    var hasVideo: Bool { showsPlayer || (showsGrid && grid?.hasClips == true) }

    private var showsPlayer: Bool { player != nil && activeView === player }
    private var showsGrid: Bool { grid != nil && activeView === grid }

    /// The inline player showing the clip at `index`, for full screen to borrow
    /// from; nil for a photo, or a clip that hasn't had its turn.
    func clipView(at index: Int) -> MediaPlayerView? {
        showsPlayer ? player : (showsGrid ? grid?.clipView(at: index) : nil)
    }

    func playVideo() {
        if showsPlayer { player?.play() }
        if showsGrid { grid?.play() }
    }

    func pauseVideo() {
        player?.pause()
        grid?.pause()
    }

    /// Frees the inline players' decoders and buffers once the row leaves the
    /// screen; the posters stay, and playback starts afresh at the next rest.
    func releaseVideo() {
        player?.releasePlayer()
        grid?.stopClips()
    }

    /// The view to zoom from for the item at `index` — the exact grid tile, so a
    /// post with several pictures grows from the tapped one rather than the
    /// whole grid.
    func sourceView(at index: Int) -> UIView? {
        (showsGrid ? grid?.tileView(at: index) : nil) ?? activeView
    }

    /// Shows nothing, for a row with no post to draw media for.
    func clear() {
        linkTarget = nil
        hideAll()
        isHidden = true
    }

    /// Configures (and shows) whichever surface the tweet's media calls for, or
    /// hides itself entirely when there is nothing to render. Returns whether
    /// any media was shown so the cell can collapse the slot.
    @discardableResult
    func configure(with tweet: Tweet, imagesEnabled: Bool, contentWidth: CGFloat) -> Bool {
        linkTarget = nil
        guard let rich = Self.pickRich(tweet.media) else {
            hideAll()
            isHidden = true
            return false
        }
        isHidden = false
        switch rich.kind {
        case .poll(let options, let endsAt, let countsFinal):
            showPoll(options: options, endsAt: endsAt, countsFinal: countsFinal)
        case .linkCard(let title, let description, let domain, let target):
            showCard(.init(domain: domain, title: title, detail: description,
                           coverURL: imagesEnabled ? URL(string: rich.url) : nil,
                           isLive: false, isPlayable: false),
                     target: URL(string: target).flatMap { $0.host == nil ? nil : $0 },
                     contentWidth: contentWidth, imagesEnabled: imagesEnabled)
        case .article(_, let title, let preview):
            ArticleViewController.rememberPreview(tweet)
            showCard(.init(domain: "Article", title: title, detail: preview,
                           coverURL: imagesEnabled ? URL(string: rich.url) : nil,
                           isLive: false, isPlayable: false),
                     target: ArticleViewController.articleURL(for: tweet),
                     contentWidth: contentWidth, imagesEnabled: imagesEnabled)
        case .broadcast(let broadcastID, let title, let broadcaster, let isLive):
            showCard(.init(domain: broadcaster, title: title, detail: isLive ? nil : "Broadcast",
                           coverURL: imagesEnabled ? URL(string: rich.url) : nil,
                           isLive: isLive, isPlayable: !isLive, coverRatio: MediaShape.videoCover),
                     target: URL(string: "https://x.com/i/broadcasts/\(broadcastID)"),
                     contentWidth: contentWidth, imagesEnabled: imagesEnabled)
        case .space(let spaceID):
            showSpace(spaceID: spaceID)
        case .youTube(let videoID):
            showCard(.init(domain: "YouTube", title: "Watch on YouTube",
                           detail: nil, coverURL: imagesEnabled ? URL(string: rich.url) : nil,
                           isLive: false, isPlayable: true, coverRatio: MediaShape.videoCover),
                     target: URL(string: "https://www.youtube.com/watch?v=\(videoID)"),
                     contentWidth: contentWidth, imagesEnabled: imagesEnabled)
        case .video, .animatedGif, .photo:
            showPictures(PostMediaItem.items(of: tweet), contentWidth: contentWidth, imagesEnabled: imagesEnabled)
        }
        return !isHidden
    }

    /// The images a full-size (not compact) surface asks for when configured
    /// with `tweet`, at the very sizes it asks for them: a prefetch at any
    /// other size is a separate decode the row can't use or join.
    static func imageRequests(for tweet: Tweet, contentWidth: CGFloat, bleedsEdgeToEdge: Bool) -> [(url: URL, size: CGSize)] {
        guard let rich = pickRich(tweet.media) else { return [] }
        let pictureWidth = contentWidth - (bleedsEdgeToEdge ? 0 : 2 * DesignSystem.Spacing.l)
        switch rich.kind {
        case .poll, .space:
            return []
        case .linkCard, .article, .broadcast, .youTube:
            let width = contentWidth - 2 * DesignSystem.Spacing.l
            guard let url = URL(string: rich.url) else { return [] }
            let ratio: CGFloat
            switch rich.kind {
            case .broadcast, .youTube: ratio = MediaShape.videoCover
            default: ratio = MediaShape.largeCover
            }
            return [(url, MediaCardView.coverSize(contentWidth: width, ratio: ratio))]
        case .video, .animatedGif, .photo:
            let items = PostMediaItem.items(of: tweet)
            if let clip = loneClip(in: items) {
                return [(clip.pictureURL, posterSize(for: clip, width: pictureWidth))]
            }
            let mosaic = PhotoMosaic.make(ratios: items.map(\.aspectRatio), width: pictureWidth)
            return zip(items, mosaic.tiles).map { ($0.pictureURL, $1.size) }
        }
    }

    /// The clip or GIF of a post that carries nothing else, which gets a player
    /// of its own instead of a tile.
    private static func loneClip(in items: [PostMediaItem]) -> PostMediaItem? {
        items.count == 1 ? items.first { $0.isPlayable } : nil
    }

    /// How tall a post's photos and clips are when drawn `width` wide.
    static func pictureHeight(of items: [PostMediaItem], width: CGFloat) -> CGFloat {
        guard let clip = loneClip(in: items) else {
            return PhotoMosaic.make(ratios: items.map(\.aspectRatio), width: width).height
        }
        return width / playerFrame(for: clip).ratio
    }

    /// The frame an inline clip is drawn in, from its own shape.
    private static func playerFrame(for clip: PostMediaItem) -> MediaShape.Frame {
        MediaShape.frame(source: clip.aspectRatio, fallback: 16.0 / 9.0)
    }

    private static func posterSize(for clip: PostMediaItem, width: CGFloat) -> CGSize {
        CGSize(width: width, height: (width / playerFrame(for: clip).ratio).rounded())
    }

    /// The attachment that decides which surface a post gets: a poll, card,
    /// broadcast or YouTube link trumps bare pictures, which are drawn together.
    static func pickRich(_ media: [Media]) -> Media? {
        media.first(where: { $0.isNonImageCard }) ?? media.first
    }

    /// The side margin around a surface: none for compact (quoted) media or for
    /// photos and video that bleed, the row's margin for everything else.
    private func sideInset(isPicture: Bool) -> CGFloat {
        if compact || (bleedsEdgeToEdge && isPicture) { return 0 }
        return DesignSystem.Spacing.l
    }

    /// Corner radius for a picture surface: square when it runs edge to edge.
    private func pictureRadius(inset: CGFloat) -> CGFloat {
        if compact { return DesignSystem.Radius.control }
        return inset == 0 ? 0 : DesignSystem.Radius.media
    }

    // MARK: - Surfaces

    private func showPictures(_ items: [PostMediaItem], contentWidth: CGFloat, imagesEnabled: Bool) {
        guard !items.isEmpty else {
            hideAll()
            isHidden = true
            return
        }
        if let clip = Self.loneClip(in: items) {
            showPlayer(clip, contentWidth: contentWidth, imagesEnabled: imagesEnabled)
        } else {
            showGrid(items, contentWidth: contentWidth, imagesEnabled: imagesEnabled)
        }
    }

    private func showGrid(_ items: [PostMediaItem], contentWidth: CGFloat, imagesEnabled: Bool) {
        let view = grid ?? {
            let made = PhotoGridView(frame: .zero)
            grid = made
            return made
        }()
        let inset = sideInset(isPicture: true)
        view.setRounded(pictureRadius(inset: inset))
        view.onTapItem = { [weak self] index in self?.onTapItem?(index) }
        view.configure(items: items, width: contentWidth - 2 * inset, imagesEnabled: imagesEnabled)
        swap(to: view, inset: inset)
    }

    private func showPlayer(_ clip: PostMediaItem, contentWidth: CGFloat, imagesEnabled: Bool) {
        let view = player ?? {
            let made = MediaPlayerView(frame: .zero)
            made.translatesAutoresizingMaskIntoConstraints = false
            made.isUserInteractionEnabled = true
            let tap = UITapGestureRecognizer(target: self, action: #selector(playerTapped))
            tap.delegate = self
            made.addGestureRecognizer(tap)
            player = made
            return made
        }()
        let inset = sideInset(isPicture: true)
        let frame = Self.playerFrame(for: clip)
        view.setRounded(pictureRadius(inset: inset))
        view.configure(posterURL: imagesEnabled ? clip.pictureURL : nil, videoURL: clip.playbackURL,
                       isGIF: clip.kind == .gif, aspectRatio: frame.ratio, fills: frame.fills,
                       posterSize: Self.posterSize(for: clip, width: contentWidth - 2 * inset),
                       imagesEnabled: imagesEnabled)
        swap(to: view, inset: inset)
    }

    private func showPoll(options: [PollOption], endsAt: Date?, countsFinal: Bool) {
        let view = poll ?? { let made = PollView(frame: .zero); poll = made; return made }()
        view.configure(options: options, endsAt: endsAt, countsFinal: countsFinal)
        swap(to: view, inset: sideInset(isPicture: false))
    }

    private func showCard(_ model: MediaCardView.Model, target: URL?, contentWidth: CGFloat, imagesEnabled: Bool) {
        let view = card ?? { let made = MediaCardView(frame: .zero); card = made; return made }()
        view.onTap = { [weak self] in if let target { self?.onTapCard?(target) } }
        linkTarget = target
        let inset = sideInset(isPicture: false)
        view.configure(model, contentWidth: contentWidth - 2 * inset, imagesEnabled: imagesEnabled)
        view.setOpensLink(target != nil)
        swap(to: view, inset: inset)
    }

    private func showSpace(spaceID: String) {
        let view = space ?? { let made = SpaceCardView(frame: .zero); space = made; return made }()
        view.configure(spaceID: spaceID)
        let target = URL(string: "https://x.com/i/spaces/\(spaceID)")
        view.onTap = { [weak self] in if let target { self?.onTapCard?(target) } }
        linkTarget = target
        swap(to: view, inset: sideInset(isPicture: false))
    }

    // MARK: - View swapping

    /// Shows `view` and stands the previous surface down. A hidden view still
    /// counts in layout: a photo grid or player left behind by the row's last
    /// post kept its own height wanted (its constraints stay pinned top to
    /// bottom), and the card was stretched to it, leaving a gap between its
    /// cover and its labels. So a surface that is not shown has its pins
    /// switched off as well as being hidden; it stays in the hierarchy, because
    /// taking it out and putting it back for every post that changed kind moved
    /// it between windows and rebuilt its constraints, a fifth of binding a post
    /// while the board scrolled.
    private func swap(to view: UIView, inset: CGFloat) {
        directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: inset, bottom: 0, trailing: inset)
        if activeView === view {
            view.isHidden = false
            return
        }
        if let activeView { standDown(activeView) }
        if view.superview !== self { addManaged(view) }
        NSLayoutConstraint.activate(pins(for: view))
        view.isHidden = false
        activeView = view
    }

    private func pins(for view: UIView) -> [NSLayoutConstraint] {
        if let made = pins[ObjectIdentifier(view)] { return made }
        let made = [
            view.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        pins[ObjectIdentifier(view)] = made
        return made
    }

    private func standDown(_ view: UIView) {
        if let made = pins[ObjectIdentifier(view)] { NSLayoutConstraint.deactivate(made) }
        if view === grid { grid?.stopClips() }
        view.isHidden = true
    }

    private func hideAll() {
        player?.tearDown()
        if let activeView { standDown(activeView) }
        activeView = nil
    }

    @objc private func playerTapped() { onTapItem?(0) }
}

extension MediaContentView: UIGestureRecognizerDelegate {
    /// Lets the inline player's own controls (the mute button) handle their taps
    /// instead of the open-the-viewer tap gesture swallowing them.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !(touch.view is UIControl)
    }
}

private extension Media {
    /// True for the rich preview kinds that get a card surface (poll, link,
    /// article, broadcast, YouTube) rather than an image or inline player.
    var isNonImageCard: Bool {
        switch kind {
        case .photo, .video, .animatedGif: return false
        default: return true
        }
    }
}
