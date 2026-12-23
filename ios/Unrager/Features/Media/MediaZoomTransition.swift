import AVFoundation
import UIKit

/// A picture on its way between a tile in the feed and the gallery: a view that
/// scales with its frame, where it is now, and the picture's own shape.
struct MediaFlight {
    let view: UIView
    let frame: CGRect
    let shape: CGSize

    /// `image` filling whatever frame it is given, with `still` (the frame a
    /// clip is on) stretched over it.
    @MainActor
    static func picture(_ image: UIImage?, under still: UIView? = nil) -> UIView {
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.layer.cornerCurve = .continuous
        view.accessibilityIgnoresInvertColors = true
        if let still {
            still.frame = view.bounds
            still.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(still)
        }
        return view
    }
}

/// Zoom between a tile and the gallery: the tapped picture grows out of its
/// tile, corners and all, and the one on show when the gallery closes goes back
/// into its own, from wherever it is at that moment: dragged, shrunk or zoomed
/// in. The tile stays empty for as long as its picture is up. With Reduce Motion
/// on, both directions cross-fade. Held strongly by the presented gallery (the
/// controller's own `transitioningDelegate` is weak).
final class MediaZoomTransition: NSObject, UIViewControllerTransitioningDelegate {
    /// The feed view that shows item `index`, or nil once it has scrolled away.
    typealias SourceProvider = (Int) -> UIView?

    private let sourceProvider: SourceProvider
    private weak var viewer: MediaViewerViewController?

    init(viewer: MediaViewerViewController, sourceProvider: @escaping SourceProvider) {
        self.viewer = viewer
        self.sourceProvider = sourceProvider
    }

    func animationController(
        forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController
    ) -> (any UIViewControllerAnimatedTransitioning)? {
        ZoomAnimator(presenting: true, viewer: viewer, sourceProvider: sourceProvider)
    }

    func animationController(
        forDismissed dismissed: UIViewController
    ) -> (any UIViewControllerAnimatedTransitioning)? {
        ZoomAnimator(presenting: false, viewer: viewer, sourceProvider: sourceProvider)
    }
}

private final class ZoomAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let presenting: Bool
    private weak var viewer: MediaViewerViewController?
    private let sourceProvider: MediaZoomTransition.SourceProvider

    init(presenting: Bool, viewer: MediaViewerViewController?, sourceProvider: @escaping MediaZoomTransition.SourceProvider) {
        self.presenting = presenting
        self.viewer = viewer
        self.sourceProvider = sourceProvider
    }

    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    func transitionDuration(using context: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        if reduceMotion { return 0.2 }
        return presenting ? 0.42 : 0.36
    }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        presenting ? present(context) : dismiss(context)
    }

    private func present(_ context: any UIViewControllerContextTransitioning) {
        let container = context.containerView
        guard let toView = context.view(forKey: .to) else { context.completeTransition(false); return }
        let tile = tile(forPage: viewer?.startPage ?? 0, in: container)
        toView.frame = container.bounds
        container.addSubview(toView)
        toView.layoutIfNeeded()
        toView.alpha = 0

        guard !reduceMotion, let viewer, let tile, let image = tile.image else {
            fade(toView, to: 1, context)
            return
        }

        let picture = MediaFlight.picture(image, under: viewer.takeStartStill())
        picture.frame = tile.pictureFrame(of: image.size)
        tile.corners.apply(to: picture)
        container.addSubview(picture)
        viewer.setPagesHidden(true)
        viewer.hideTile(forPage: viewer.startPage)

        UIView.animate(withDuration: transitionDuration(using: context), delay: 0,
                       usingSpringWithDamping: 0.86, initialSpringVelocity: 0) {
            picture.frame = AVMakeRect(aspectRatio: image.size, insideRect: container.bounds)
            picture.layer.cornerRadius = 0
            toView.alpha = 1
        } completion: { _ in
            viewer.setPagesHidden(false)
            picture.removeFromSuperview()
            context.completeTransition(!context.transitionWasCancelled)
        }
    }

    private func dismiss(_ context: any UIViewControllerContextTransitioning) {
        let container = context.containerView
        guard let fromView = context.view(forKey: .from) else { context.completeTransition(false); return }
        guard !reduceMotion, let viewer, let flight = viewer.flight(in: container) else {
            viewer?.showTile()
            fade(fromView, to: 0, context)
            return
        }

        let tile = tile(forPage: viewer.page, in: container)
        flight.view.frame = flight.frame
        container.addSubview(flight.view)
        viewer.setPagesHidden(true)
        viewer.finishClips()
        if let tile { flight.view.layer.maskedCorners = tile.corners.mask }

        UIView.animate(withDuration: transitionDuration(using: context), delay: 0,
                       usingSpringWithDamping: 0.9, initialSpringVelocity: 0) {
            if let tile {
                flight.view.frame = tile.pictureFrame(of: flight.shape)
                flight.view.layer.cornerRadius = tile.corners.radius
            } else {
                flight.view.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
                flight.view.alpha = 0
            }
            fromView.alpha = 0
        } completion: { _ in
            viewer.showTile()
            flight.view.removeFromSuperview()
            context.completeTransition(!context.transitionWasCancelled)
        }
    }

    private func fade(_ view: UIView, to alpha: CGFloat, _ context: any UIViewControllerContextTransitioning) {
        UIView.animate(withDuration: transitionDuration(using: context)) {
            view.alpha = alpha
        } completion: { _ in
            context.completeTransition(!context.transitionWasCancelled)
        }
    }

    private func tile(forPage page: Int, in container: UIView) -> Tile? {
        sourceProvider(page).flatMap { Tile($0, in: container) }
    }
}

/// A tile in the feed as the zoom sees it: where it is, how it draws its
/// picture, and which of its corners are rounded.
@MainActor
private struct Tile {
    let frame: CGRect
    let image: UIImage?
    let showsWhole: Bool
    let corners: TileCorners

    init?(_ view: UIView, in container: UIView) {
        guard view.window != nil, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        frame = view.convert(view.bounds, to: container)
        image = (view as? UIImageView)?.image
        showsWhole = view.contentMode == .scaleAspectFit
        corners = TileCorners(of: view)
    }

    /// Where the picture itself is drawn: the whole tile when it fills it, or
    /// its own shape in the middle of one that shows it whole.
    func pictureFrame(of shape: CGSize) -> CGRect {
        guard showsWhole, shape.width > 0, shape.height > 0 else { return frame }
        return AVMakeRect(aspectRatio: shape, insideRect: frame)
    }
}

/// The corners a tile is cut by: its own, or those of the grid around it that it
/// reaches into. The second of two photos side by side is round on the right
/// and square where it meets the first.
@MainActor
struct TileCorners {
    let radius: CGFloat
    let mask: CACornerMask

    private static let all: CACornerMask = [
        .layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner,
    ]

    init(of view: UIView) {
        var candidate: UIView? = view
        for _ in 0..<3 {
            guard let clip = candidate else { break }
            if clip.layer.cornerRadius > 0 {
                let mask = Self.shared(view.convert(view.bounds, to: clip), with: clip.bounds)
                self.init(radius: mask.isEmpty ? 0 : clip.layer.cornerRadius, mask: mask.isEmpty ? Self.all : mask)
                return
            }
            candidate = clip.superview
        }
        self.init(radius: 0, mask: Self.all)
    }

    private init(radius: CGFloat, mask: CACornerMask) {
        self.radius = radius
        self.mask = mask
    }

    func apply(to view: UIView) {
        view.layer.cornerRadius = radius
        view.layer.maskedCorners = mask
    }

    /// The corners `inner` has in common with `outer`, to within a point.
    static func shared(_ inner: CGRect, with outer: CGRect) -> CACornerMask {
        let left = abs(inner.minX - outer.minX) < 1, right = abs(inner.maxX - outer.maxX) < 1
        let top = abs(inner.minY - outer.minY) < 1, bottom = abs(inner.maxY - outer.maxY) < 1
        var mask: CACornerMask = []
        if left, top { mask.insert(.layerMinXMinYCorner) }
        if right, top { mask.insert(.layerMaxXMinYCorner) }
        if left, bottom { mask.insert(.layerMinXMaxYCorner) }
        if right, bottom { mask.insert(.layerMaxXMaxYCorner) }
        return mask
    }
}
