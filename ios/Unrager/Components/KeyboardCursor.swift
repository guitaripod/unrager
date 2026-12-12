import UIKit

extension UIView {
    /// Whether a text field or text view anywhere in this window is being
    /// edited, so a list's own arrow keys must leave the keyboard to it.
    var isEditingText: Bool {
        func holdsTextInput(_ view: UIView) -> Bool {
            if view.isFirstResponder, view is any UITextInput { return true }
            return view.subviews.contains(where: holdsTextInput)
        }
        return window.map(holdsTextInput) ?? false
    }
}

/// A hardware keyboard's cursor through a collection view. Arrow keys step a
/// quiet ring from row to row, down and up within a column and left and right
/// across a board, the list brings the row it lands on into view, and the
/// screen opens whatever the ring sits on. These rows are custom views a tap
/// opens, so iPadOS's focus system leaves them to the pointer; this is the
/// keyboard's way through the same posts.
@MainActor
final class CollectionKeyboardCursor {
    enum Step {
        case up, down, left, right
    }

    private weak var collectionView: UICollectionView?
    private let ring = KeyboardRingView()
    private var observations: [NSKeyValueObservation] = []

    private(set) var indexPath: IndexPath? {
        didSet { placeRing() }
    }

    init(collectionView: UICollectionView) {
        self.collectionView = collectionView
        ring.isHidden = true
        collectionView.addSubview(ring)
        observations = [
            collectionView.observe(\.contentOffset) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.placeRing() }
            },
            collectionView.observe(\.contentSize) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.placeRing() }
            },
        ]
    }

    /// Takes the ring away without touching the list's scroll position.
    func clear() {
        indexPath = nil
    }

    /// Moves to the nearest row in `step`'s direction, from the ring or, with
    /// nothing chosen yet, from the row at the top of the screen. Answers
    /// whether it moved.
    @discardableResult
    func move(_ step: Step) -> Bool {
        guard let collectionView,
              let start = indexPath.flatMap({ isRow($0, of: collectionView) ? $0 : nil })
                ?? rowAtTopOfScreen(of: collectionView),
              let target = nearestRow(to: start, in: step, of: collectionView) else { return false }
        indexPath = target
        reveal(target, in: collectionView)
        return true
    }

    private func isRow(_ indexPath: IndexPath, of collectionView: UICollectionView) -> Bool {
        indexPath.section < collectionView.numberOfSections
            && indexPath.item < collectionView.numberOfItems(inSection: indexPath.section)
    }

    private func rows(of collectionView: UICollectionView) -> [IndexPath] {
        (0..<collectionView.numberOfSections).flatMap { section in
            (0..<collectionView.numberOfItems(inSection: section)).map {
                IndexPath(item: $0, section: section)
            }
        }
    }

    private func frame(of indexPath: IndexPath, in collectionView: UICollectionView) -> CGRect? {
        collectionView.layoutAttributesForItem(at: indexPath)?.frame
            ?? collectionView.cellForItem(at: indexPath)?.frame
    }

    /// The row nearest the screen's top edge, where a first arrow press starts.
    private func rowAtTopOfScreen(of collectionView: UICollectionView) -> IndexPath? {
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        var best: (row: IndexPath, distance: CGFloat)?
        for row in rows(of: collectionView) {
            guard let frame = frame(of: row, in: collectionView), frame.maxY > top else { continue }
            let distance = abs(frame.minY - top)
            if distance < (best?.distance ?? .greatestFiniteMagnitude) { best = (row, distance) }
        }
        return best?.row
    }

    /// The row whose middle is nearest in `step`'s direction: within the same
    /// column for up and down, in the same band for left and right, so a board
    /// walks the way it reads instead of jumping between columns.
    private func nearestRow(
        to current: IndexPath, in step: Step, of collectionView: UICollectionView
    ) -> IndexPath? {
        guard let base = frame(of: current, in: collectionView) else { return nil }
        var best: (row: IndexPath, score: CGFloat)?
        for row in rows(of: collectionView) where row != current {
            guard let frame = frame(of: row, in: collectionView),
                  let score = score(from: base, to: frame, step: step) else { continue }
            if score < (best?.score ?? .greatestFiniteMagnitude) { best = (row, score) }
        }
        return best?.row
    }

    /// How far off `step`'s line `target` sits, or nil when it is not in that
    /// direction at all. A row sharing the current column or band is always
    /// preferred to one that does not, so leaving the bottom of a column still
    /// moves on rather than doing nothing.
    private func score(from base: CGRect, to target: CGRect, step: Step) -> CGFloat? {
        switch step {
        case .down, .up:
            let downward = step == .down
            let travel = downward ? target.midY - base.midY : base.midY - target.midY
            guard travel > 1 else { return nil }
            let across = abs(target.midX - base.midX)
            let sharesColumn = target.minX < base.maxX && target.maxX > base.minX
            return travel + across * 3 + (sharesColumn ? 0 : 100_000)
        case .left, .right:
            let rightward = step == .right
            let travel = rightward ? target.midX - base.midX : base.midX - target.midX
            guard travel > 1 else { return nil }
            let gap = max(0, max(base.minY - target.maxY, target.minY - base.maxY))
            let centred = abs(target.midY - base.midY)
            return travel + gap * 2 + centred * 0.5 + (gap > 0 ? 100_000 : 0)
        }
    }

    /// Brings the row into view, with a little room above it, when it is not
    /// already wholly on screen.
    private func reveal(_ indexPath: IndexPath, in collectionView: UICollectionView) {
        guard let frame = frame(of: indexPath, in: collectionView) else { return }
        let visible = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        guard !visible.contains(frame) else { return }
        let room = frame.insetBy(dx: 0, dy: -24)
        collectionView.scrollRectToVisible(room, animated: true)
    }

    /// Draws the ring round the chosen row, above every cell and out of the
    /// touch path.
    private func placeRing() {
        guard let collectionView,
              let indexPath,
              isRow(indexPath, of: collectionView),
              let frame = frame(of: indexPath, in: collectionView) else {
            ring.isHidden = true
            return
        }
        ring.isHidden = false
        ring.frame = frame.insetBy(dx: 2, dy: 2)
        collectionView.bringSubviewToFront(ring)
    }
}

/// The ring the keyboard cursor draws around the row it sits on.
private final class KeyboardRingView: UIView {
    private static let radius: CGFloat = 16

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.cornerCurve = .continuous
        layer.cornerRadius = Self.radius
        layer.borderWidth = 2
        layer.borderColor = DesignSystem.Color.accent.cgColor
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
            (view: KeyboardRingView, _) in view.paint()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func paint() {
        layer.borderColor = DesignSystem.Color.accent.resolvedColor(with: traitCollection).cgColor
    }
}
