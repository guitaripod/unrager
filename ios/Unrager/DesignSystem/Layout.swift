import UIKit

extension UIViewController {
    /// A full-height guide centred in the view that never grows past a readable
    /// content width, so feeds, lists and text keep their shape on a wide canvas
    /// (iPad, a resized window) and fill it on a narrow one. Pin a screen's
    /// content to this instead of the view's edges; the page colour still runs
    /// edge to edge behind it, and under a sidebar that stands over the page's
    /// leading edge, which the safe area keeps the column clear of. Filling the view outranks what the content asks
    /// for: a label or a text view that does not scroll asks for its longest
    /// line's width at the default compression resistance, and at a tie one
    /// long rule pushed the Rage filter page past both edges of a phone and cut
    /// the line under its strictness to one.
    func makeContentGuide(maxWidth: CGFloat = 0) -> UILayoutGuide {
        let cap = maxWidth > 0
            ? maxWidth
            : (traitCollection.userInterfaceIdiom == .pad ? DesignSystem.padContentWidth : DesignSystem.maxContentWidth)
        let guide = UILayoutGuide()
        view.addLayoutGuide(guide)
        let fillWidth = guide.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor)
        fillWidth.priority = .required - 1
        NSLayoutConstraint.activate([
            guide.topAnchor.constraint(equalTo: view.topAnchor),
            guide.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            guide.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            guide.widthAnchor.constraint(lessThanOrEqualToConstant: cap),
            fillWidth,
        ])
        return guide
    }
}

extension UIView {
    /// The width a sidebar standing over this page leaves clear.
    var clearWidth: CGFloat { safeAreaLayoutGuide.layoutFrame.width }

    /// Leaves the height of the iPad's floating bar free at the bottom of every
    /// list inside this view: the bar is the app's own, so no scroll view knows
    /// to stop for it.
    func clearBottomBar(_ clearance: CGFloat) {
        for subview in subviews {
            if let scroll = subview as? UIScrollView, scroll.contentInset.bottom != clearance {
                scroll.contentInset.bottom = clearance
                scroll.verticalScrollIndicatorInsets.bottom = clearance
            }
            subview.clearBottomBar(clearance)
        }
    }

    func addManaged(_ subview: UIView) {
        subview.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subview)
    }

    @discardableResult
    func pinEdges(to guide: UILayoutGuide, insets: UIEdgeInsets = .zero) -> [NSLayoutConstraint] {
        let constraints = [
            leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: guide.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -insets.bottom),
        ]
        NSLayoutConstraint.activate(constraints)
        return constraints
    }

    /// Horizontal edges to a centred content guide, vertical edges to a view's
    /// safe area — for chrome that sits between the bars but stays in the column.
    func pinEdges(to guide: UILayoutGuide, safeAreaOf view: UIView, insets: UIEdgeInsets = .zero) {
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: safe.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -insets.bottom),
        ])
    }

    func pinEdges(to other: UIView, insets: UIEdgeInsets = .zero) {
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: other.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: other.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: other.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: other.bottomAnchor, constant: -insets.bottom),
        ])
    }

    func pinEdges(toSafeAreaOf other: UIView, insets: UIEdgeInsets = .zero) {
        let guide = other.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: guide.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -insets.bottom),
        ])
    }
}

extension NSLayoutConstraint {
    /// A priority set inline, for a width that fills until it meets its cap.
    func priority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
