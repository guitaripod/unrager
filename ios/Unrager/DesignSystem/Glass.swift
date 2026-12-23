import UIKit

/// iOS 26 Liquid Glass helpers. Deployment target is 26.0, so glass is the
/// baseline; these keep adoption consistent and in one place.
///
/// Rules followed throughout the app (from the WWDC 25 sessions):
/// glass lives on the *navigation layer* only — never inside collection-view
/// cells (off-screen render passes would wreck scroll performance). System
/// bars get glass automatically by leaving their backgrounds untouched.
extension UIVisualEffectView {
    static func glass(_ style: UIGlassEffect.Style = .regular,
                      tint: UIColor? = nil,
                      interactive: Bool = false) -> UIVisualEffectView {
        let view = UIVisualEffectView()
        let effect = UIGlassEffect(style: style)
        effect.isInteractive = interactive
        if let tint { effect.tintColor = tint }
        view.effect = effect
        return view
    }
}

/// Glass for a notice that lands over a post's words: enough of the page's own
/// colour in it that the text underneath doesn't read through, and a hairline
/// and a soft shadow so it still stands off a page of that same colour.
final class NoticeGlassView: UIView {
    var contentView: UIView { glass.contentView }

    private let glass = UIVisualEffectView.glass(tint: DesignSystem.Color.background.withAlphaComponent(0.72))
    private let edge = UIView()
    private let radius: CGFloat

    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 4)
        glass.setFixedCorners(radius)
        glass.clipsToBounds = true
        edge.isUserInteractionEnabled = false
        edge.layer.cornerRadius = radius
        edge.layer.cornerCurve = .continuous
        edge.layer.borderWidth = 0.5
        for part in [glass, edge] {
            addManaged(part)
            part.pinEdges(to: self)
        }
        colourEdge()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: NoticeGlassView, _) in view.colourEdge() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
    }

    /// A layer's colour doesn't follow the appearance by itself.
    private func colourEdge() {
        edge.layer.borderColor = UIColor.label.withAlphaComponent(0.14).resolvedColor(with: traitCollection).cgColor
    }
}

extension UIView {
    /// Concentric corners so nested glass stays parallel to its container.
    func setConcentricCorners(minimum: CGFloat) {
        cornerConfiguration = .corners(radius: .containerConcentric(minimum: minimum))
    }

    func setCapsuleCorners() {
        cornerConfiguration = .capsule()
    }

    func setFixedCorners(_ radius: CGFloat) {
        cornerConfiguration = .corners(radius: .fixed(radius))
    }
}

extension UIButton.Configuration {
    /// Standard glass control.
    static func unragerGlass() -> UIButton.Configuration { .glass() }
    /// App-tinted prominent glass — reserved for the floating compose button.
    static func unragerProminentGlass() -> UIButton.Configuration { .prominentGlass() }
}
