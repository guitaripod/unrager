import UIKit
import UnragerKit

/// A few overlapping faces, the first on top, each ringed in the page colour so
/// they stay apart where they meet.
final class FacePileView: UIView {
    static let diameter: CGFloat = 22
    private static let step: CGFloat = 15
    private static let border: CGFloat = 1.5

    /// The colour the faces are ringed in. A card on a surface of its own sets
    /// this; the page colour is the default.
    var ringColor: UIColor? {
        didSet { paintRings() }
    }

    private var key = ""
    private var faces: [AsyncImageView] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
            (view: FacePileView, _) in view.paintRings()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        guard !faces.isEmpty else { return CGSize(width: 0, height: Self.diameter) }
        return CGSize(width: Self.step * CGFloat(faces.count - 1) + Self.diameter, height: Self.diameter)
    }

    /// Shows `people`. The same people again leave the faces as they are, so a
    /// refresh that only moved a count never reloads a picture.
    func configure(people: [UserRow], tint: UIColor) {
        configure(urls: people.map(\.avatarURL), tint: tint)
    }

    /// The same pile from bare URLs, for a card that only carries what a peek
    /// person knows.
    func configure(urls: [URL?], tint: UIColor) {
        let newKey = urls.map { $0?.absoluteString ?? "-" }.joined(separator: ",")
            + "|\(AppSettings.imagesEnabled)|\(ring.hashValue)|\(tint.hashValue)"
        guard newKey != key else { return }
        key = newKey
        faces.forEach { $0.removeFromSuperview() }
        faces = urls.map { makeFace(url: $0, tint: tint) }
        for (index, face) in faces.enumerated().reversed() {
            face.frame = CGRect(x: CGFloat(index) * Self.step, y: 0, width: Self.diameter, height: Self.diameter)
            addSubview(face)
        }
        invalidateIntrinsicContentSize()
    }

    private var ring: UIColor {
        ringColor ?? DesignSystem.Color.background
    }

    private func makeFace(url: URL?, tint: UIColor) -> AsyncImageView {
        let face = AsyncImageView(frame: .zero)
        face.placeholderColor = tint.withAlphaComponent(0.3)
        face.backgroundColor = face.placeholderColor
        face.setRounded(Self.diameter / 2)
        face.layer.borderWidth = Self.border
        face.layer.borderColor = ring.resolvedColor(with: traitCollection).cgColor
        if AppSettings.imagesEnabled {
            face.load(url: url, targetSize: CGSize(width: Self.diameter, height: Self.diameter))
        }
        return face
    }

    private func paintRings() {
        let border = ring.resolvedColor(with: traitCollection).cgColor
        faces.forEach { $0.layer.borderColor = border }
    }
}
