import AVFoundation
import UIKit
import UnragerKit

/// A page of the gallery. What it shows sits on `stage`, which is as large as
/// the screen and follows a finger dragging the page away; the cell itself is
/// `gap` wider, so two pages passing each other never touch.
class GalleryPageCell: UICollectionViewCell {
    static let gap: CGFloat = 20

    let stage = UIView()
    var onSingleTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(stage)
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let transform = stage.transform
        stage.transform = .identity
        stage.frame = contentView.bounds.insetBy(dx: Self.gap / 2, dy: 0)
        stage.transform = transform
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        stage.transform = .identity
        onSingleTap = nil
    }

    /// Whether a drag may move the whole page rather than a zoomed picture.
    var isAtRest: Bool { true }

    /// The picture on show, ready to fly back to its tile from where it is now:
    /// dragged, shrunk or zoomed in. Nil while there is nothing to show.
    func flight(in container: UIView) -> MediaFlight? { nil }
}

/// A photo: pinch or double-tap to zoom, tap for the controls. The picture's own
/// edges are the edges of the scroll, so a zoomed photo never pans over empty
/// black. It opens on the feed's copy and swaps in the full one when it lands.
final class GalleryPhotoCell: GalleryPageCell, UIScrollViewDelegate {
    static let reuseID = "GalleryPhotoCell"

    /// Called when a pinch or double-tap zooms in from the whole photo (true),
    /// or returns to it (false).
    var onZoom: ((Bool) -> Void)?
    /// Called when a pinch closes the photo to well under its whole size.
    var onPinchedAway: (() -> Void)?

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = DelayedSpinner()
    private let failure = GalleryRetryButton(title: "Couldn't load. Tap to try again")
    private var task: Task<Void, Never>?
    private var laidOutSize = CGSize.zero
    private var pinchStartedAtRest = false

    /// How far under its whole size a pinch must leave the photo to close it.
    private static let pinchedAwayScale: CGFloat = 0.8

    override var isAtRest: Bool { scrollView.zoomScale <= 1.01 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.clipsToBounds = false
        scrollView.decelerationRate = .fast
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stage.addSubview(scrollView)
        scrollView.pinchGestureRecognizer?.addTarget(self, action: #selector(pinched(_:)))

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.accessibilityIgnoresInvertColors = true
        scrollView.addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(singleTapped))
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        stage.addManaged(spinner)
        stage.addManaged(failure)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            failure.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            failure.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
        ])
        accessibilityTraits = .image
    }

    func load(_ url: URL, maxPixel: CGFloat, placeholder: UIImage?, label: String) {
        accessibilityLabel = label
        failure.onTap = { [weak self] in self?.load(url, maxPixel: maxPixel, placeholder: placeholder, label: label) }
        showFailure(false)
        scrollView.setZoomScale(1, animated: false)
        show(placeholder)
        spinner.start()
        task?.cancel()
        task = Task { [weak self] in
            let loaded = await ImageLoader.image(for: url, maxPixel: maxPixel)
            guard let self, !Task.isCancelled else { return }
            self.spinner.stop()
            guard let loaded else {
                AppLogger.shared.warn("full-size photo failed to load: \(url.lastPathComponent)", category: .media)
                self.showFailure(true)
                return
            }
            self.show(loaded)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        task?.cancel()
        onZoom = nil
        onPinchedAway = nil
        scrollView.setZoomScale(1, animated: false)
        imageView.image = nil
        spinner.stop()
        showFailure(false)
    }

    override func flight(in container: UIView) -> MediaFlight? {
        guard let image = imageView.image else { return nil }
        return MediaFlight(view: MediaFlight.picture(image), frame: imageView.convert(imageView.bounds, to: container),
                           shape: image.size)
    }

    // MARK: - Zoom

    /// The zoom a double-tap goes to: whatever makes the photo fill the screen
    /// when the whole of it leaves a good part empty, so a long screenshot opens
    /// to a readable width, and 2.5 times for one that nearly fills it already.
    static func doubleTapScale(for image: CGSize, in screen: CGSize) -> CGFloat {
        guard image.width > 0, image.height > 0, screen.width > 0, screen.height > 0 else { return 2.5 }
        let fitted = AVMakeRect(aspectRatio: image, insideRect: CGRect(origin: .zero, size: screen)).size
        let fill = max(screen.width / fitted.width, screen.height / fitted.height)
        return fill > 1.4 ? min(fill, 5) : 2.5
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard scrollView.bounds.size != laidOutSize else { return }
        scrollView.setZoomScale(1, animated: false)
        layoutImage()
    }

    private func show(_ image: UIImage?) {
        imageView.image = image
        if isAtRest { layoutImage() }
    }

    private func layoutImage() {
        laidOutSize = scrollView.bounds.size
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0,
              laidOutSize.width > 0, laidOutSize.height > 0 else { return }
        let size = AVMakeRect(aspectRatio: image.size, insideRect: CGRect(origin: .zero, size: laidOutSize)).size
        let doubleTap = Self.doubleTapScale(for: image.size, in: laidOutSize)
        scrollView.maximumZoomScale = max(6, doubleTap * 2)
        imageView.frame = CGRect(origin: .zero, size: size)
        scrollView.contentSize = size
        center()
        scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
    }

    /// Keeps a photo smaller than the screen in the middle of it.
    private func center() {
        let content = scrollView.contentSize
        let horizontal = max(0, (scrollView.bounds.width - content.width) / 2)
        let vertical = max(0, (scrollView.bounds.height - content.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        if isAtRest { onZoom?(true) }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if isAtRest { onZoom?(false) }
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began: pinchStartedAtRest = isAtRest
        case .ended where pinchStartedAtRest && scrollView.zoomScale < Self.pinchedAwayScale: onPinchedAway?()
        default: break
        }
    }

    /// Where the photo is drawn on the page.
    var pictureFrame: CGRect { imageView.convert(imageView.bounds, to: stage) }

    #if DEBUG
    /// Screenshot router entry point: a double-tap a quarter of the way into
    /// the photo.
    func debugZoom() {
        zoomIn(at: CGPoint(x: imageView.bounds.width / 4, y: imageView.bounds.height / 4))
    }
    #endif

    @objc private func singleTapped() { onSingleTap?() }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        isAtRest ? zoomIn(at: gesture.location(in: imageView)) : scrollView.setZoomScale(1, animated: true)
    }

    /// Zooms in on `point` of the photo as drawn when all of it shows.
    private func zoomIn(at point: CGPoint) {
        guard let image = imageView.image else { return }
        let scale = Self.doubleTapScale(for: image.size, in: scrollView.bounds.size)
        let size = CGSize(width: scrollView.bounds.width / scale, height: scrollView.bounds.height / scale)
        scrollView.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
    }

    /// Shows or hides the retry, and offers it to VoiceOver, which reads the
    /// page as one picture and so never reaches the button itself.
    private func showFailure(_ failed: Bool) {
        failure.isHidden = !failed
        accessibilityValue = failed ? "Couldn't load" : nil
        accessibilityCustomActions = failed ? [failure.accessibilityAction] : nil
    }
}

/// A clip or GIF, whole, over its poster until the first frame is there. Its
/// controls belong to the gallery, so they stay put while pages move.
final class GalleryClipCell: GalleryPageCell {
    static let reuseID = "GalleryClipCell"

    var onActivate: (() -> Void)?
    var onRetry: (() -> Void)?

    private let poster = UIImageView()
    private let host = PlayerHostView()
    private let spinner = DelayedSpinner()
    private let failure = GalleryRetryButton(title: "Couldn't play. Tap to try again")
    private var aspectRatio: CGFloat?
    private var posterTask: Task<Void, Never>?
    private var displayObservation: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        poster.contentMode = .scaleAspectFit
        poster.accessibilityIgnoresInvertColors = true
        host.playerLayer.videoGravity = .resizeAspect
        host.accessibilityIgnoresInvertColors = true
        for view in [poster, host] {
            stage.addManaged(view)
            view.pinEdges(to: stage)
        }
        stage.addManaged(spinner)
        stage.addManaged(failure)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            failure.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            failure.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
        ])
        stage.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(singleTapped)))
        failure.onTap = { [weak self] in self?.onRetry?() }
        accessibilityTraits = [.image, .startsMediaSession]
    }

    func show(_ item: PostMediaItem, placeholder: UIImage?, label: String) {
        accessibilityLabel = label
        aspectRatio = item.aspectRatio
        poster.image = placeholder
        poster.isHidden = false
        failure.isHidden = true
        posterTask?.cancel()
        posterTask = Task { [weak self] in
            let loaded = await ImageLoader.image(for: item.pictureURL, maxPixel: 1600)
            guard let self, let loaded, !Task.isCancelled else { return }
            self.poster.image = loaded
        }
    }

    /// Draws `clip` and follows what it is doing.
    func follow(_ clip: GalleryClip) {
        if host.playerLayer.player !== clip.player {
            host.playerLayer.player = clip.player
            displayObservation = host.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                Task { @MainActor in self?.firstFrameReady() }
            }
        }
        failure.isHidden = !clip.hasFailed
        accessibilityValue = clip.hasFailed ? "Couldn't play" : (clip.isPlaying ? "Playing" : "Paused")
        accessibilityCustomActions = clip.hasFailed ? [failure.accessibilityAction] : nil
        if clip.isPlaying, clip.player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            spinner.start()
        } else {
            spinner.stop()
        }
    }

    /// Lets go of the player, which goes back to its row or away.
    func letGo() {
        displayObservation?.invalidate()
        displayObservation = nil
        host.playerLayer.player = nil
        spinner.stop()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        posterTask?.cancel()
        letGo()
        poster.image = nil
        poster.isHidden = false
        onActivate = nil
        onRetry = nil
    }

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }

    /// The frame on show laid over the poster, so there is a picture to fly
    /// even when the system hands back an empty copy of the video.
    override func flight(in container: UIView) -> MediaFlight? {
        guard let shape else { return nil }
        let whole = AVMakeRect(aspectRatio: shape, insideRect: stage.bounds)
        let still = host.playerLayer.isReadyForDisplay
            ? host.resizableSnapshotView(from: whole, afterScreenUpdates: false, withCapInsets: .zero) : nil
        guard poster.image != nil || still != nil else { return nil }
        return MediaFlight(view: MediaFlight.picture(poster.image, under: still),
                           frame: stage.convert(whole, to: container), shape: shape)
    }

    private var shape: CGSize? {
        if let size = poster.image?.size, size.width > 0, size.height > 0 { return size }
        if let size = host.playerLayer.player?.currentItem?.presentationSize, size.width > 0, size.height > 0 { return size }
        return aspectRatio.map { CGSize(width: $0, height: 1) }
    }

    private func firstFrameReady() {
        guard host.playerLayer.player != nil else { return }
        poster.isHidden = true
        spinner.stop()
    }

    @objc private func singleTapped() { onSingleTap?() }
}

/// A spinner that shows only once the wait has become a wait: a picture that
/// lands within a moment never flashes one.
final class DelayedSpinner: UIActivityIndicatorView {
    private var waiting: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        style = .large
        color = .white
        hidesWhenStopped = true
        layer.shadowOpacity = 0.5
        layer.shadowRadius = 4
        layer.shadowOffset = .zero
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    func start() {
        guard waiting == nil, !isAnimating else { return }
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            self?.waiting = nil
            self?.startAnimating()
        }
    }

    func stop() {
        waiting?.cancel()
        waiting = nil
        stopAnimating()
    }
}

/// What a page that couldn't load says, and the way to try once more.
final class GalleryRetryButton: UIButton {
    var onTap: (() -> Void)?

    init(title: String) {
        super.init(frame: .zero)
        var look = UIButton.Configuration.unragerGlass()
        look.title = title
        look.image = DesignSystem.icon("arrow.clockwise", pointSize: 14)
        look.imagePadding = 6
        look.cornerStyle = .capsule
        look.baseForegroundColor = .white
        look.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 18, bottom: 12, trailing: 18)
        configuration = look
        isHidden = true
        addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var accessibilityAction: UIAccessibilityCustomAction {
        UIAccessibilityCustomAction(name: "Try again") { [weak self] _ in
            self?.onTap?()
            return true
        }
    }
}
