import UIKit
import UnragerKit

/// One of an article's pictures, full screen: pinch or double-tap to zoom,
/// drag down to close, share from the corner.
final class ArticleImageViewer: UIViewController, UIScrollViewDelegate {
    private let media: ArticleMedia
    private let placeholder: UIImage?
    private let scroll = UIScrollView()
    private let imageView = UIImageView()
    private let closeButton = UIButton(configuration: .unragerGlass())
    private let shareButton = UIButton(configuration: .unragerGlass())
    private var loadTask: Task<Void, Never>?

    /// The largest a picture is decoded at, in pixels on its long side.
    private static let maxPixel: CGFloat = 4096

    init(media: ArticleMedia, placeholder: UIImage?) {
        self.media = media
        self.placeholder = placeholder
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
        modalPresentationCapturesStatusBarAppearance = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.panGestureRecognizer.isEnabled = false
        view.addManaged(scroll)
        scroll.pinEdges(to: view)
        imageView.contentMode = .scaleAspectFit
        imageView.image = placeholder
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        imageView.accessibilityLabel = "Picture"
        scroll.addManaged(imageView)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            imageView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        ])

        configure(closeButton, symbol: "xmark", label: "Close") { [weak self] in self?.dismiss(animated: true) }
        configure(shareButton, symbol: "square.and.arrow.up", label: "Share") { [weak self] in self?.share() }
        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            closeButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            shareButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            shareButton.topAnchor.constraint(equalTo: closeButton.topAnchor),
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.delegate = self
        scroll.addGestureRecognizer(drag)
        loadFullSize()
    }

    private func configure(_ button: UIButton, symbol: String, label: String, action: @escaping () -> Void) {
        var config = UIButton.Configuration.unragerGlass()
        config.image = DesignSystem.icon(symbol, pointSize: 16, weight: .semibold)
        config.cornerStyle = .capsule
        config.baseForegroundColor = .white
        button.configuration = config
        button.accessibilityLabel = label
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        view.addManaged(button)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    private func loadFullSize() {
        guard let url = URL(string: media.url) else { return }
        let long = max(CGFloat(media.width ?? 2048), CGFloat(media.height ?? 2048))
        let fit = min(1, Self.maxPixel / max(long, 1))
        let size = CGSize(width: CGFloat(media.width ?? 2048) * fit, height: CGFloat(media.height ?? 2048) * fit)
        loadTask = Task { [weak self] in
            let image = await ImageLoader.image(for: url, pointSize: size, scale: 1)
            guard let self, !Task.isCancelled, let image else { return }
            self.imageView.image = image
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    /// The scroll view pans only a zoomed picture; at fitted size a drag is
    /// the close gesture's.
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        scroll.panGestureRecognizer.isEnabled = scrollView.zoomScale > 1
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        if scroll.zoomScale > 1 {
            scroll.setZoomScale(1, animated: true)
            return
        }
        let point = gesture.location(in: imageView)
        let scale: CGFloat = 2.5
        let size = CGSize(width: scroll.bounds.width / scale, height: scroll.bounds.height / scale)
        scroll.zoom(to: CGRect(origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), size: size),
                    animated: true)
    }

    /// Drags the picture with the finger while it isn't zoomed; far or fast
    /// enough downward closes the viewer, anything less springs back.
    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        let move = gesture.translation(in: view)
        let progress = min(1, abs(move.y) / 300)
        switch gesture.state {
        case .changed:
            imageView.transform = CGAffineTransform(translationX: move.x * 0.4, y: move.y)
                .scaledBy(x: 1 - progress * 0.2, y: 1 - progress * 0.2)
            view.backgroundColor = UIColor.black.withAlphaComponent(1 - progress * 0.8)
            closeButton.alpha = 1 - progress * 2
            shareButton.alpha = closeButton.alpha
        case .ended, .cancelled:
            let velocity = gesture.velocity(in: view).y
            if abs(move.y) > 120 || abs(velocity) > 900 {
                dismiss(animated: true)
            } else {
                UIView.animate(springDuration: 0.35, bounce: 0.2) {
                    self.imageView.transform = .identity
                    self.view.backgroundColor = .black
                    self.closeButton.alpha = 1
                    self.shareButton.alpha = 1
                }
            }
        default:
            break
        }
    }

    private func share() {
        let items: [Any] = imageView.image.map { [$0] } ?? [URL(string: media.url) as Any]
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        activity.popoverPresentationController?.sourceView = shareButton
        present(activity, animated: true)
    }
}

extension ArticleImageViewer: UIGestureRecognizerDelegate {
    /// The drag-to-close only starts on a picture at its fitted size, and only
    /// for a mostly vertical drag, so a zoomed picture still pans.
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, pan.view === scroll else { return true }
        let velocity = pan.velocity(in: view)
        return scroll.zoomScale <= 1 && abs(velocity.y) > abs(velocity.x)
    }
}
