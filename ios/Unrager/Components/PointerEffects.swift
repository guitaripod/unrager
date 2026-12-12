import UIKit

extension UIView {
    /// The system's quiet platter under a custom control that draws its own
    /// face — a symbol and a count, a glass chip — so a trackpad says it can be
    /// pressed. Standard UIKit controls already carry one and must not be
    /// given a second.
    func addPointerHighlight(shape: UIShape = .rect) {
        hoverStyle = UIHoverStyle(effect: .highlight, shape: shape)
    }

    /// The system's lift for a card or a picture a tap opens: it floats over
    /// the page instead of tinting, the way a thumbnail does.
    func addPointerLift(cornerRadius: CGFloat) {
        hoverStyle = UIHoverStyle(
            effect: .lift, shape: .rect(cornerRadius: cornerRadius, cornerCurve: .continuous))
    }
}
