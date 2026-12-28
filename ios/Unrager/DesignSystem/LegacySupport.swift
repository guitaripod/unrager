import UIKit

/// Keeps a view a capsule at any size on iOS 18, where corners are a fixed
/// number: it fills the view, draws nothing and follows its height.
final class CapsuleCornerView: UIView {
    static func install(in view: UIView) {
        let host = (view as? UIVisualEffectView)?.contentView ?? view
        guard !host.subviews.contains(where: { $0 is CapsuleCornerView }) else { return }
        let follower = CapsuleCornerView(target: view)
        follower.frame = host.bounds
        follower.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.insertSubview(follower, at: 0)
    }

    private weak var target: UIView?

    private init(target: UIView) {
        self.target = target
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        if target is UIVisualEffectView { target.clipsToBounds = true }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        target?.layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }
}

extension UIView {
    /// The safe area, clear of a floating window's controls where they exist.
    var cornerSafeAreaGuide: UILayoutGuide {
        if #available(iOS 26.0, *) { return layoutGuide(for: .safeArea(cornerAdaptation: .horizontal)) }
        return safeAreaLayoutGuide
    }

    /// The margins, clear of a floating window's controls where they exist.
    var cornerMarginsGuide: UILayoutGuide {
        if #available(iOS 26.0, *) { return layoutGuide(for: .margins(cornerAdaptation: .horizontal)) }
        return layoutMarginsGuide
    }

    /// Fades a list out under a bar that floats over its top edge.
    func softenTopEdge(of scrollView: UIScrollView) {
        guard #available(iOS 26.0, *) else { return }
        let edge = UIScrollEdgeElementContainerInteraction()
        edge.scrollView = scrollView
        edge.edge = .top
        addInteraction(edge)
    }
}

extension UIBarButtonItem.Style {
    static var unragerProminent: UIBarButtonItem.Style {
        if #available(iOS 26.0, *) { return .prominent }
        return .done
    }
}

extension UIButton.Configuration {
    /// Morphs one symbol into the next when the image changes.
    mutating func replaceSymbolsInPlace() {
        guard #available(iOS 26.0, *) else { return }
        symbolContentTransition = UISymbolContentTransition(.replace)
    }
}

extension UINavigationItem {
    /// The bar's subtitle, or on iOS 18 a second line under the title. Set the
    /// title first: the two lines are drawn together there.
    var secondLine: String? {
        get {
            if #available(iOS 26.0, *) { return subtitle }
            return (titleView as? TwoLineTitleLabel)?.secondLine
        }
        set {
            if #available(iOS 26.0, *) {
                subtitle = newValue
            } else {
                titleView = newValue.map { TwoLineTitleLabel(title: title ?? "", secondLine: $0) }
            }
        }
    }
}

private final class TwoLineTitleLabel: UILabel {
    let secondLine: String

    init(title: String, secondLine: String) {
        self.secondLine = secondLine
        super.init(frame: .zero)
        numberOfLines = 2
        let text = NSMutableAttributedString(string: title + "\n", attributes: [
            .font: UIFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: UIColor.label,
        ])
        text.append(NSAttributedString(string: secondLine, attributes: [
            .font: UIFont.systemFont(ofSize: 12), .foregroundColor: UIColor.secondaryLabel,
        ]))
        attributedText = text
        textAlignment = .center
        lineBreakMode = .byTruncatingTail
        sizeToFit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
