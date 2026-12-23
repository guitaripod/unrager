import UIKit
import UnragerKit

/// Up to four photos and clips laid out by `PhotoMosaic`: each tile has its
/// picture's own shape, so nothing is cropped. A picture whose real shape isn't
/// its tile's (an extreme panorama or a very tall screenshot, or one the server
/// mis-measured) is shown whole over a frosted copy of itself; that is decided
/// by the picture once it lands, never by what was promised before. A fifth and
/// beyond is collapsed into a "+N" overlay on the last tile. The clips take
/// turns: one plays at a time, and the next starts when it ends. Tapping any
/// tile reports its index so the cell can open the gallery there. Reuse-safe:
/// `prepareForReuse()` cancels every load and lets go of every player.
final class PhotoGridView: UIView {
    var onTapItem: ((Int) -> Void)?

    private var tiles: [MediaTile] = []
    private let overflowLabel = UILabel()
    private var items: [PostMediaItem] = []
    private var ratios: [CGFloat?] = []
    private var mosaic = PhotoMosaic(tiles: [], height: 0)
    private var heightConstraint: NSLayoutConstraint?
    private var outlined = false
    /// The clip whose turn it is, once one has started.
    private var playingIndex: Int?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerCurve = .continuous
        accessibilityIgnoresInvertColors = true

        overflowLabel.font = DesignSystem.Typography.system(28, weight: .bold)
        overflowLabel.textColor = .white
        overflowLabel.textAlignment = .center
        overflowLabel.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        overflowLabel.isHidden = true

        let height = heightAnchor.constraint(equalToConstant: 180)
        height.priority = .defaultHigh
        height.isActive = true
        heightConstraint = height
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: PhotoGridView, _) in
            view.layer.borderColor = DesignSystem.Color.separator.cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Rounds the grid's corners and, when rounded, outlines it with a hairline,
    /// so a dark photo still has an edge on a dark page.
    func setRounded(_ radius: CGFloat) {
        layer.cornerRadius = radius
        outlined = radius > 0
        layer.borderColor = DesignSystem.Color.separator.cgColor
        setNeedsLayout()
    }

    /// The image view for a given position, so the gallery zooms from the exact
    /// tapped tile rather than the whole grid. The pictures behind "+N" belong
    /// to the tile that wears it.
    func tileView(at index: Int) -> UIView? {
        guard index >= 0, let last = tiles.last else { return nil }
        return tiles.indices.contains(index) ? tiles[index].picture : last.picture
    }

    /// The live player of the clip at `index`, if it has started one.
    func clipView(at index: Int) -> MediaPlayerView? {
        tiles.indices.contains(index) ? tiles[index].player : nil
    }

    /// Lays the grid out for `items` and starts each tile's load. Reconfiguring a
    /// grid that already has this shape keeps its tiles, so a like or a read
    /// mark never tears the photos down and reloads them.
    func configure(items: [PostMediaItem], width: CGFloat, imagesEnabled: Bool) {
        let shown = Array(items.prefix(PhotoMosaic.maxPhotos))
        if shown != self.items { stopClips() }
        self.items = shown
        ratios = shown.map(\.aspectRatio)
        mosaic = PhotoMosaic.make(ratios: ratios, width: width)
        heightConstraint?.constant = max(1, mosaic.height.rounded())
        if tiles.count != shown.count { rebuild(count: shown.count) }
        setNeedsLayout()
        for (index, tile) in tiles.enumerated() {
            tile.show(shown[index], position: PostMediaItem.position(index, in: items))
        }
        overflowLabel.isHidden = items.count <= PhotoMosaic.maxPhotos
        overflowLabel.text = "+\(items.count - PhotoMosaic.maxPhotos)"
        guard imagesEnabled else {
            stopClips()
            tiles.forEach { $0.cancel() }
            return
        }
        for (index, tile) in tiles.enumerated() where mosaic.tiles.indices.contains(index) {
            tile.picture.load(url: shown[index].pictureURL, targetSize: mosaic.tiles[index].size)
        }
    }

    func prepareForReuse() {
        stopClips()
        tiles.forEach { $0.cancel() }
        onTapItem = nil
    }

    // MARK: - Clips

    var hasClips: Bool { items.contains(where: \.isPlayable) }

    /// Plays the clip whose turn it is, starting with the first.
    func play() {
        guard let index = playingIndex ?? items.firstIndex(where: \.isPlayable), tiles.indices.contains(index),
              mosaic.tiles.indices.contains(index) else { return }
        playingIndex = index
        let player = tiles[index].startClip(items[index], size: mosaic.tiles[index].size)
        player.onReachedEnd = playableCount > 1 ? { [weak self] in self?.passTurn(from: index) } : nil
        player.play()
    }

    func pause() {
        tiles.forEach { $0.player?.pause() }
    }

    /// Lets go of every player and puts the posters back.
    func stopClips() {
        playingIndex = nil
        tiles.forEach { $0.removeClip() }
    }

    private var playableCount: Int { items.filter(\.isPlayable).count }

    /// Rests the clip that just ended on its first frame and starts the next
    /// one, coming round to the first after the last.
    private func passTurn(from index: Int) {
        guard playingIndex == index else { return }
        tiles[index].player?.pause()
        playingIndex = Self.nextClip(after: index, in: items)
        play()
    }

    /// The clip that follows the one at `index`, wrapping round.
    static func nextClip(after index: Int, in items: [PostMediaItem]) -> Int? {
        let playable = items.indices.filter { items[$0].isPlayable }
        return playable.first { $0 > index } ?? playable.first
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        relayoutIfWidthChanged()
        let scale = max(traitCollection.displayScale, 1)
        layer.borderWidth = outlined ? 1 / scale : 0
        for (index, frame) in mosaic.tiles.enumerated() where tiles.indices.contains(index) {
            tiles[index].place(in: frame.aligned(toScale: scale))
        }
    }

    /// Rebuilds the mosaic when the grid ends up a different width than it was
    /// configured for (a rotation or a split view), so tiles still fill it.
    private func relayoutIfWidthChanged() {
        let drawn = PhotoMosaic.make(ratios: ratios, width: bounds.width)
        guard drawn != mosaic else { return }
        mosaic = drawn
        heightConstraint?.constant = max(1, drawn.height.rounded())
    }

    /// Replaces the tiles for a new count.
    private func rebuild(count: Int) {
        tiles.forEach { $0.discard() }
        overflowLabel.removeFromSuperview()
        tiles = (0..<count).map { index in
            MediaTile(in: self) { [weak self] in self?.onTapItem?(index) }
        }
        if let last = tiles.last?.picture {
            last.addManaged(overflowLabel)
            overflowLabel.pinEdges(to: last)
        }
    }
}

/// One tile of a post's media: the photo or a clip's poster, the frosted copy
/// behind one shown whole, its badges, and the player while the clip runs.
@MainActor
private final class MediaTile: NSObject {
    let picture = AsyncImageView(frame: .zero)
    private(set) var player: MediaPlayerView?

    private let backdrop = AmbientBackdropView(frame: .zero)
    private let playBadge = UIImageView(image: DesignSystem.icon("play.circle.fill", pointSize: 44))
    private let gifBadge = MediaTile.makeBadge("GIF")
    private let altBadge = MediaTile.makeBadge("ALT")
    private let onTap: () -> Void
    private var item: PostMediaItem?

    init(in grid: UIView, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init()
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.fadesIn = true
        picture.isUserInteractionEnabled = true
        picture.addPointerLift(cornerRadius: 0)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.delegate = self
        picture.addGestureRecognizer(tap)
        picture.isAccessibilityElement = true
        picture.onLoad = { [weak self] image in self?.fit(to: image) }
        playBadge.tintColor = .white
        playBadge.contentMode = .center
        picture.addSubview(playBadge)
        for view in [backdrop, picture, gifBadge, altBadge] as [UIView] { grid.addSubview(view) }
    }

    /// Takes the tile off its grid. Its load is stopped first: one landing later
    /// would dress a tile that is no longer there.
    func discard() {
        picture.onLoad = nil
        cancel()
        removeClip()
        for view in [backdrop, picture, gifBadge, altBadge] as [UIView] { view.removeFromSuperview() }
    }

    func cancel() {
        picture.cancel()
        backdrop.clear()
    }

    func show(_ item: PostMediaItem, position: String) {
        self.item = item
        picture.accessibilityLabel = item.altText ?? position
        picture.accessibilityTraits = item.isPlayable ? [.image, .startsMediaSession] : .image
        picture.accessibilityHint = "Opens full screen"
        playBadge.isHidden = !item.isPlayable
        showGIFBadge()
        altBadge.isHidden = item.altText == nil
    }

    func place(in frame: CGRect) {
        picture.frame = frame
        backdrop.frame = frame
        playBadge.frame = picture.bounds
        player?.frame = picture.bounds
        gifBadge.frame = CGRect(x: frame.minX + 8, y: frame.maxY - 26, width: 34, height: 18)
        altBadge.frame = item?.kind == .gif ? gifBadge.frame.offsetBy(dx: 40, dy: 0) : gifBadge.frame
        if let image = picture.image { fit(to: image) }
    }

    /// The player over a GIF wears the badge itself.
    private func showGIFBadge() {
        gifBadge.isHidden = item?.kind != .gif || player != nil
    }

    /// Fills the tile with its picture when that is the tile's shape, and
    /// otherwise shows the picture whole over a frosted copy of itself.
    private func fit(to image: UIImage) {
        guard let item, picture.bounds.height > 0 else { return }
        let fills = MediaShape.matches(image.size, in: picture.bounds.size)
        picture.contentMode = fills ? .scaleAspectFill : .scaleAspectFit
        if fills {
            backdrop.clear()
        } else {
            backdrop.show(from: image, key: item.pictureURL.absoluteString)
        }
    }

    /// Puts the clip's player over its poster, or finds the one already there.
    func startClip(_ item: PostMediaItem, size: CGSize) -> MediaPlayerView {
        let view = player ?? {
            let made = MediaPlayerView(frame: picture.bounds)
            made.translatesAutoresizingMaskIntoConstraints = true
            picture.addSubview(made)
            player = made
            showGIFBadge()
            return made
        }()
        let ratio = size.height > 0 ? size.width / size.height : 16.0 / 9.0
        let fills = item.aspectRatio.map { MediaShape.mismatch($0, ratio) <= MediaShape.cropTolerance } ?? false
        view.configure(posterURL: item.pictureURL, videoURL: item.playbackURL, isGIF: item.kind == .gif,
                       aspectRatio: ratio, fills: fills, posterSize: size, imagesEnabled: true)
        return view
    }

    func removeClip() {
        player?.onReachedEnd = nil
        player?.tearDown()
        player?.removeFromSuperview()
        player = nil
        showGIFBadge()
    }

    @objc private func tapped() { onTap() }

    private static func makeBadge(_ text: String) -> UILabel {
        let badge = UILabel()
        badge.text = text
        badge.font = DesignSystem.Typography.system(10, weight: .bold)
        badge.textColor = .white
        badge.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        badge.textAlignment = .center
        badge.layer.cornerRadius = 4
        badge.layer.masksToBounds = true
        badge.isUserInteractionEnabled = false
        badge.isAccessibilityElement = false
        badge.isHidden = true
        return badge
    }
}

extension MediaTile: UIGestureRecognizerDelegate {
    /// Leaves a tap on the clip's mute button to the button.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !(touch.view is UIControl)
    }
}

private extension CGRect {
    /// The rect with every edge on a device pixel, so neighbouring tiles meet
    /// along one line with no hairline gap or overlap between them.
    func aligned(toScale scale: CGFloat) -> CGRect {
        let minX = (self.minX * scale).rounded() / scale
        let minY = (self.minY * scale).rounded() / scale
        let maxX = (self.maxX * scale).rounded() / scale
        let maxY = (self.maxY * scale).rounded() / scale
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
