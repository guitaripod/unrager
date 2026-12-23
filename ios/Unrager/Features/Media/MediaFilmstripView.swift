import UIKit
import UnragerKit

/// The row of small pictures under the gallery: which photos and clips the post
/// has and which one is open. Tapping one goes to it, and a finger drawn along
/// the row runs through them.
final class MediaFilmstripView: UIView {
    /// Called with the page a finger lands on, and whether it is running along
    /// the row (which should follow at once) rather than tapping.
    var onSelect: ((Int, Bool) -> Void)?

    private let items: [PostMediaItem]
    private var thumbnails: [AsyncImageView] = []
    private(set) var page = 0

    static let thumbnailSize = CGSize(width: 38, height: 50)
    private static let gap: CGFloat = 6
    private static let dimmed: CGFloat = 0.5

    init(items: [PostMediaItem]) {
        self.items = items
        super.init(frame: .zero)
        for item in items {
            let thumbnail = Self.makeThumbnail(for: item)
            thumbnails.append(thumbnail)
            addSubview(thumbnail)
        }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged(_:))))
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = "Photos and videos in this post"
        show(page: 0, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        let count = CGFloat(items.count)
        return CGSize(width: count * Self.thumbnailSize.width + max(0, count - 1) * Self.gap,
                      height: Self.thumbnailSize.height)
    }

    /// The small picture of `page`, to stand in for it until the real one loads.
    func thumbnail(at page: Int) -> UIImage? {
        thumbnails.indices.contains(page) ? thumbnails[page].image : nil
    }

    /// Marks `page` as the open one.
    func show(page: Int, animated: Bool) {
        self.page = page
        accessibilityValue = PostMediaItem.position(page, in: items)
        let apply = {
            for (index, thumbnail) in self.thumbnails.enumerated() {
                let isOpen = index == page
                thumbnail.alpha = isOpen ? 1 : Self.dimmed
                thumbnail.layer.borderWidth = isOpen ? 2 : 0
                thumbnail.transform = isOpen ? .identity : CGAffineTransform(scaleX: 0.88, y: 0.88)
            }
        }
        guard animated, !UIAccessibility.isReduceMotionEnabled else { return apply() }
        UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: apply)
    }

    override func accessibilityIncrement() { step(by: 1) }
    override func accessibilityDecrement() { step(by: -1) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let slot = slotWidth
        for (index, thumbnail) in thumbnails.enumerated() {
            thumbnail.bounds = CGRect(x: 0, y: 0, width: max(1, slot - Self.gap), height: bounds.height)
            thumbnail.center = CGPoint(x: slot * (CGFloat(index) + 0.5) - Self.gap / 2, y: bounds.midY)
        }
    }

    /// Reaches a little above and below the pictures, so they are easy to hit.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -8, dy: -8).contains(point)
    }

    /// The width one picture and its gap take: narrower when a post has more
    /// than fit.
    private var slotWidth: CGFloat {
        (bounds.width + Self.gap) / CGFloat(max(1, items.count))
    }

    /// Which page a touch `x` points along a row `width` wide lands on.
    static func page(at x: CGFloat, width: CGFloat, count: Int) -> Int {
        guard width > 0, count > 0 else { return 0 }
        return min(max(0, Int(x / width * CGFloat(count))), count - 1)
    }

    private func step(by delta: Int) {
        let next = min(max(0, page + delta), items.count - 1)
        if next != page { onSelect?(next, false) }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        select(at: gesture.location(in: self), running: false)
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .began || gesture.state == .changed else { return }
        select(at: gesture.location(in: self), running: true)
    }

    private func select(at point: CGPoint, running: Bool) {
        let next = Self.page(at: point.x, width: bounds.width, count: items.count)
        guard next != page else { return }
        Haptics.selection()
        onSelect?(next, running)
    }

    private static func makeThumbnail(for item: PostMediaItem) -> AsyncImageView {
        let view = AsyncImageView(frame: .zero)
        view.placeholderColor = UIColor(white: 0.2, alpha: 1)
        view.setRounded(7)
        view.layer.borderColor = UIColor.white.cgColor
        view.load(url: ImageRendition.small(item.pictureURL), targetSize: thumbnailSize)
        if item.isPlayable {
            let glyph = UIImageView(image: DesignSystem.icon("play.fill", pointSize: 13, weight: .bold))
            glyph.tintColor = .white
            glyph.layer.shadowOpacity = 0.6
            glyph.layer.shadowRadius = 3
            glyph.layer.shadowOffset = .zero
            view.addManaged(glyph)
            NSLayoutConstraint.activate([
                glyph.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                glyph.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            ])
        }
        return view
    }
}
