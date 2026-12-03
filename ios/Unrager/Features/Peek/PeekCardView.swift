import UIKit
import UnragerKit

/// The card's own colours: a lifted sheet on the blurred page, white in light
/// mode and a step above the dark backdrop at night.
enum PeekPalette {
    static var surface: UIColor {
        UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 0.11, alpha: 1) : .white
        }
    }

    static var border: UIColor {
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.09)
                : UIColor.black.withAlphaComponent(0.06)
        }
    }

    static var shadow: UIColor {
        UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor.black.withAlphaComponent(0.55)
                : UIColor.black.withAlphaComponent(0.18)
        }
    }

    @MainActor
    static func wash(_ handle: String) -> [CGColor] {
        let base = DesignSystem.handleColor(handle)
        return [base.withAlphaComponent(0.95).cgColor, base.cgColor, base.deepened(by: 0.38).cgColor]
    }
}

private extension UIColor {
    func deepened(by amount: CGFloat) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        guard getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else { return self }
        return UIColor(hue: hue, saturation: saturation, brightness: brightness * (1 - amount), alpha: alpha)
    }
}

/// A gradient that draws its layer: the banner's colour wash under the picture,
/// or behind a card that has none.
final class PeekWashView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    var gradient: CAGradientLayer { layer as! CAGradientLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        gradient.startPoint = CGPoint(x: 0.15, y: 0)
        gradient.endPoint = CGPoint(x: 0.9, y: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// The shared shell of a peek card: rounded surface, hairline, and the one soft
/// shadow the floating stack casts over the blurred page. The shadow path is
/// set whenever the card is laid out, never during the carousel's scroll.
class PeekCardChrome: UIControl {
    let surface = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        surface.translatesAutoresizingMaskIntoConstraints = false
        surface.clipsToBounds = true
        surface.layer.cornerRadius = 26
        surface.layer.cornerCurve = .continuous
        addSubview(surface)
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOffset = CGSize(width: 0, height: 12)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
            (card: PeekCardChrome, _) in card.paintChrome()
        }
        paintChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet {
            let transform = isHighlighted
                ? CGAffineTransform(scaleX: 0.984, y: 0.984)
                : .identity
            guard !UIAccessibility.isReduceMotionEnabled else {
                surface.transform = transform
                return
            }
            UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.surface.transform = transform
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 26).cgPath
    }

    func prepareForReuse() {}

    func paintChrome() {
        surface.backgroundColor = PeekPalette.surface
        surface.layer.borderWidth = 0.5
        surface.layer.borderColor = PeekPalette.border.resolvedColor(with: traitCollection).cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = traitCollection.userInterfaceStyle == .dark ? 28 : 24
        layer.shadowColor = PeekPalette.shadow.resolvedColor(with: traitCollection).cgColor
    }
}

/// One person's card: their banner and face, their name and how they stand with
/// the viewer, what they say about themselves, their counts, and the action the
/// group calls for. Every measure comes from the card's density, so a short
/// window gets a shorter card instead of a clipped one.
final class PeekCardView: PeekCardChrome {
    var onOpen: (() -> Void)?
    var onFollow: (() -> Void)?

    private var person: PeekPerson?
    private var group: PeekGroup?
    private var density: PeekMetrics.Density = .regular
    private var densityApplied = false

    private let bannerHost = UIView()
    private let wash = PeekWashView()
    private let banner = AsyncImageView(frame: .zero)
    private let avatar = AsyncImageView(frame: .zero)
    private let nameLabel = UILabel()
    private let seal = UIImageView()
    private let nameRow = UIStackView()
    private let handleLabel = UILabel()
    private let standing = StandingCapsule()
    private let handleRow = UIStackView()
    private let bioLabel = UILabel()
    private let statsLabel = UILabel()
    private let footer = UIView()
    private let faces = FacePileView()
    private let contextLabel = UILabel()
    private let actionButton = UIButton(type: .system)

    private var bannerHeight: NSLayoutConstraint!
    private var avatarSide: NSLayoutConstraint!
    private var avatarTop: NSLayoutConstraint!
    private var nameTop: NSLayoutConstraint!
    private var footerBottom: NSLayoutConstraint!
    private var footerHeight: NSLayoutConstraint!
    private var statsTop: NSLayoutConstraint!
    private var statsTopShort: NSLayoutConstraint!
    private var statsBottom: NSLayoutConstraint!
    private var bioTop: NSLayoutConstraint!
    private var actionHeight: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        build()
        addAction(UIAction { [weak self] _ in self?.onOpen?() }, for: .touchUpInside)
    }

    private func build() {
        bannerHost.clipsToBounds = true
        bannerHost.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(bannerHost)

        wash.translatesAutoresizingMaskIntoConstraints = false
        bannerHost.addSubview(wash)
        banner.contentMode = .scaleAspectFill
        banner.clipsToBounds = true
        banner.backgroundColor = .clear
        banner.fadesIn = true
        banner.translatesAutoresizingMaskIntoConstraints = false
        bannerHost.addSubview(banner)

        avatar.backgroundColor = PeekPalette.surface
        avatar.contentMode = .scaleAspectFill
        avatar.clipsToBounds = true
        avatar.layer.cornerRadius = 38
        avatar.layer.cornerCurve = .continuous
        avatar.layer.borderWidth = 4
        avatar.layer.borderColor = PeekPalette.surface.resolvedColor(with: traitCollection).cgColor
        avatar.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(avatar)

        nameLabel.font = DesignSystem.Typography.peekName()
        nameLabel.textColor = DesignSystem.Color.label
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.numberOfLines = 1
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        seal.image = DesignSystem.icon("checkmark.seal.fill", pointSize: 15)
        seal.tintColor = DesignSystem.Color.verified
        seal.contentMode = .center
        seal.setContentHuggingPriority(.required, for: .horizontal)
        nameRow.axis = .horizontal
        nameRow.alignment = .center
        nameRow.spacing = 5
        nameRow.addArrangedSubview(nameLabel)
        nameRow.addArrangedSubview(seal)
        let nameSpacer = UIView()
        nameSpacer.setContentHuggingPriority(UILayoutPriority(1), for: .horizontal)
        nameRow.addArrangedSubview(nameSpacer)
        nameRow.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(nameRow)

        handleLabel.font = DesignSystem.Typography.peekHandle()
        handleLabel.textColor = DesignSystem.Color.secondaryLabel
        handleLabel.lineBreakMode = .byTruncatingTail
        handleLabel.numberOfLines = 1
        handleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        handleRow.axis = .horizontal
        handleRow.alignment = .center
        handleRow.spacing = 8
        handleRow.addArrangedSubview(handleLabel)
        handleRow.addArrangedSubview(standing)
        let handleSpacer = UIView()
        handleSpacer.setContentHuggingPriority(UILayoutPriority(1), for: .horizontal)
        handleRow.addArrangedSubview(handleSpacer)
        handleRow.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(handleRow)

        bioLabel.font = DesignSystem.Typography.peekBody()
        bioLabel.textColor = DesignSystem.Color.label
        bioLabel.numberOfLines = 4
        bioLabel.lineBreakMode = .byTruncatingTail
        bioLabel.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(bioLabel)

        statsLabel.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(statsLabel)

        footer.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(footer)
        faces.isUserInteractionEnabled = false
        faces.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(faces)
        contextLabel.font = DesignSystem.Typography.peekMetric()
        contextLabel.textColor = DesignSystem.Color.secondaryLabel
        contextLabel.numberOfLines = 1
        contextLabel.lineBreakMode = .byTruncatingTail
        contextLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        contextLabel.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(contextLabel)

        actionButton.titleLabel?.numberOfLines = 1
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.addAction(UIAction { [weak self] _ in self?.actionTapped() }, for: .touchUpInside)
        actionButton.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(actionButton)

        bannerHeight = bannerHost.heightAnchor.constraint(equalToConstant: 128)
        avatarSide = avatar.widthAnchor.constraint(equalToConstant: 76)
        avatarTop = avatar.topAnchor.constraint(equalTo: bannerHost.bottomAnchor, constant: -36)
        nameTop = nameRow.topAnchor.constraint(equalTo: avatar.bottomAnchor, constant: 10)
        footerBottom = footer.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -14)
        footerHeight = footer.heightAnchor.constraint(equalToConstant: 30)
        statsTop = statsLabel.topAnchor.constraint(equalTo: bioLabel.bottomAnchor, constant: 8)
        statsTopShort = statsLabel.topAnchor.constraint(equalTo: handleRow.bottomAnchor, constant: 10)
        statsBottom = statsLabel.bottomAnchor.constraint(lessThanOrEqualTo: footer.topAnchor, constant: -12)
        bioTop = bioLabel.topAnchor.constraint(equalTo: handleRow.bottomAnchor, constant: 8)
        actionHeight = actionButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 30)
        bioLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        NSLayoutConstraint.activate([
            bannerHost.topAnchor.constraint(equalTo: surface.topAnchor),
            bannerHost.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            bannerHost.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            bannerHeight,
            wash.topAnchor.constraint(equalTo: bannerHost.topAnchor),
            wash.bottomAnchor.constraint(equalTo: bannerHost.bottomAnchor),
            wash.leadingAnchor.constraint(equalTo: bannerHost.leadingAnchor),
            wash.trailingAnchor.constraint(equalTo: bannerHost.trailingAnchor),
            banner.topAnchor.constraint(equalTo: bannerHost.topAnchor),
            banner.bottomAnchor.constraint(equalTo: bannerHost.bottomAnchor),
            banner.leadingAnchor.constraint(equalTo: bannerHost.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: bannerHost.trailingAnchor),

            avatar.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 18),
            avatarSide,
            avatar.heightAnchor.constraint(equalTo: avatar.widthAnchor),
            avatarTop,

            nameRow.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 18),
            nameRow.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -18),
            nameTop,

            handleRow.leadingAnchor.constraint(equalTo: nameRow.leadingAnchor),
            handleRow.trailingAnchor.constraint(equalTo: nameRow.trailingAnchor),
            handleRow.topAnchor.constraint(equalTo: nameRow.bottomAnchor, constant: 2),
            handleRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 22),

            bioLabel.leadingAnchor.constraint(equalTo: nameRow.leadingAnchor),
            bioLabel.trailingAnchor.constraint(equalTo: nameRow.trailingAnchor),
            bioTop,

            statsLabel.leadingAnchor.constraint(equalTo: nameRow.leadingAnchor),
            statsLabel.trailingAnchor.constraint(equalTo: nameRow.trailingAnchor),
            statsTop,
            statsBottom,

            footer.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -16),
            footerBottom,
            footerHeight,

            faces.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            faces.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            faces.heightAnchor.constraint(equalToConstant: FacePileView.diameter),
            contextLabel.leadingAnchor.constraint(equalTo: faces.trailingAnchor, constant: 8),
            contextLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            contextLabel.trailingAnchor.constraint(lessThanOrEqualTo: actionButton.leadingAnchor, constant: -10),

            actionButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            actionButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            actionHeight,
        ])

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
            (card: PeekCardView, _) in card.paintChrome()
        }
    }

    override func paintChrome() {
        super.paintChrome()
        avatar.layer.borderColor = PeekPalette.surface.resolvedColor(with: traitCollection).cgColor
        faces.ringColor = PeekPalette.surface
        if let person { wash.gradient.colors = PeekPalette.wash(person.handle) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        wash.gradient.frame = wash.bounds
    }

    /// Shows a person, from the little the notification knew to everything the
    /// profile knows. Reconfiguring the same person keeps their pictures.
    func configure(person: PeekPerson, group: PeekGroup, density: PeekMetrics.Density) {
        let key = "\(person.restID)|\(person.bannerURL?.absoluteString ?? "")|\(person.avatarURL?.absoluteString ?? "")"
        let same = key == appliedKey
        let personChanged = self.person != person
        let densityChanged = density != self.density || !densityApplied
        self.person = person
        self.group = group
        self.density = density
        appliedKey = key
        applyDensity(density, force: densityChanged)

        nameLabel.text = person.name
        seal.isHidden = !person.verified
        handleLabel.text = "@\(person.handle)"
        standing.configure(person.standing)
        bioLabel.text = person.bio
        statsLabel.attributedText = Self.stats(followers: person.followers, following: person.following)
        wash.gradient.colors = PeekPalette.wash(person.handle)
        banner.placeholderColor = .clear
        faces.configure(urls: others(of: person).map(\.avatarURL), tint: DesignSystem.handleColor(person.handle))
        contextLabel.text = PeekCopy.contextLine(person, group: group.people, total: group.groupTotal)
        contextLabel.isHidden = contextLabel.text == nil || density != .regular
        faces.isHidden = contextLabel.isHidden
        applyAction(for: person)
        accessibilityLabel = Self.accessibilityLabel(person, context: contextLabel.text)
        accessibilityTraits = .button
        isAccessibilityElement = true
        accessibilityCustomActions = person.offersFollowBack ? [
            UIAccessibilityCustomAction(name: "Follow back") { [weak self] _ in
                self?.onFollow?()
                return true
            },
        ] : nil

        guard !same else {
            if personChanged { setNeedsLayout() }
            return
        }
        banner.load(url: person.bannerURL, targetSize: CGSize(width: 780, height: 260))
        avatar.load(url: person.avatarURL, targetSize: CGSize(width: 76, height: 76))
    }

    private var appliedKey: String?

    /// The named faces this card shares its notification with, for the footer.
    private func others(of person: PeekPerson) -> [PeekPerson] {
        guard let group else { return [] }
        return Array(group.people.filter { $0.restID != person.restID }.prefix(3))
    }

    private func applyDensity(_ density: PeekMetrics.Density, force: Bool) {
        guard force || density != self.density else { return }
        densityApplied = true
        let values: (banner: CGFloat, avatar: CGFloat, overlap: CGFloat, nameGap: CGFloat,
                     footer: CGFloat, footerGap: CGFloat, statsGap: CGFloat, action: CGFloat)
        switch density {
        case .regular: values = (128, 76, 36, 10, 30, 14, 12, 30)
        case .compact: values = (88, 60, 28, 8, 28, 10, 8, 28)
        case .tiny: values = (64, 46, 22, 6, 26, 8, 8, 26)
        }
        bannerHeight.constant = values.banner
        avatarSide.constant = values.avatar
        avatar.layer.cornerRadius = values.avatar / 2
        avatarTop.constant = -values.overlap
        nameTop.constant = values.nameGap
        footerHeight.constant = values.footer
        footerBottom.constant = -values.footerGap
        statsBottom.constant = -values.statsGap
        actionHeight.constant = values.action
        bioTop.isActive = density == .regular
        statsTop.isActive = density == .regular
        statsTopShort.isActive = density == .compact
        statsBottom.isActive = density != .tiny
        bioLabel.isHidden = density != .regular
        statsLabel.isHidden = density == .tiny
        faces.isHidden = density != .regular || contextLabel.text == nil
        contextLabel.isHidden = faces.isHidden
        setNeedsLayout()
    }

    private func applyAction(for person: PeekPerson) {
        var config: UIButton.Configuration
        if person.isFollowedByViewer {
            config = .tinted()
            config.title = "Following"
            config.image = DesignSystem.icon("checkmark", pointSize: 10, weight: .bold)
            config.imagePadding = 3
            config.baseBackgroundColor = DesignSystem.Color.secondaryLabel
            config.baseForegroundColor = DesignSystem.Color.secondaryLabel
        } else if person.offersFollowBack {
            config = .filled()
            config.title = "Follow back"
            config.baseBackgroundColor = DesignSystem.Color.accent
            config.baseForegroundColor = .white
        } else {
            config = .tinted()
            config.title = "View profile"
            config.image = DesignSystem.icon("chevron.right", pointSize: 9, weight: .semibold)
            config.imagePlacement = .trailing
            config.imagePadding = 4
            config.baseBackgroundColor = DesignSystem.Color.secondaryLabel.withAlphaComponent(0.12)
            config.baseForegroundColor = DesignSystem.Color.secondaryLabel
        }
        actionButton.isUserInteractionEnabled = true
        config.cornerStyle = .capsule
        config.buttonSize = .small
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = DesignSystem.Typography.system(12, weight: .semibold)
            return outgoing
        }
        actionButton.configuration = config
        actionButton.accessibilityLabel = person.isFollowedByViewer
            ? "Following \(person.name). Open profile"
            : person.offersFollowBack ? "Follow back \(person.name)" : "Open \(person.name)'s profile"
    }

    private func actionTapped() {
        guard let person else { return }
        if person.offersFollowBack { onFollow?() } else { onOpen?() }
    }

    override func accessibilityActivate() -> Bool {
        onOpen?()
        return true
    }

    private static func accessibilityLabel(_ person: PeekPerson, context: String?) -> String {
        var parts = ["\(person.name), @\(person.handle)"]
        if let phrase = person.standing?.phrase { parts.append(phrase) }
        if let bio = person.bio, !bio.isEmpty { parts.append(bio) }
        var counts: [String] = []
        if let following = person.following { counts.append("\(Format.count(following)) following") }
        if let followers = person.followers { counts.append("\(Format.count(followers)) followers") }
        if !counts.isEmpty { parts.append(counts.joined(separator: ", ")) }
        if let context { parts.append(context) }
        parts.append(person.offersFollowBack ? "Follow back available" : "Open profile")
        return parts.joined(separator: ". ")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        appliedKey = nil
        person = nil
        banner.cancel()
        avatar.cancel()
    }

    /// One line of counts: the numbers stand out, the words stay quiet.
    private static func stats(followers: Int?, following: Int?) -> NSAttributedString? {
        guard followers != nil || following != nil else { return nil }
        let result = NSMutableAttributedString()
        let number: [NSAttributedString.Key: Any] = [
            .font: DesignSystem.Typography.peekNumber(), .foregroundColor: DesignSystem.Color.label,
        ]
        let word: [NSAttributedString.Key: Any] = [
            .font: DesignSystem.Typography.peekMetric(), .foregroundColor: DesignSystem.Color.secondaryLabel,
        ]
        if let following {
            result.append(NSAttributedString(string: Format.count(following), attributes: number))
            result.append(NSAttributedString(string: " Following", attributes: word))
        }
        if let followers {
            if result.length > 0 { result.append(NSAttributedString(string: "    ", attributes: word)) }
            result.append(NSAttributedString(string: Format.count(followers), attributes: number))
            result.append(NSAttributedString(string: " Followers", attributes: word))
        }
        return result
    }
}

/// The last card of a group too big for the carousel: how many people X didn't
/// name, and the way into the full list.
final class PeekMoreCardView: PeekCardChrome {
    var onOpen: (() -> Void)?

    private let faces = FacePileView()
    private let countLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let actionButton = UIButton(type: .system)
    private let stack = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        build()
        addAction(UIAction { [weak self] _ in self?.onOpen?() }, for: .touchUpInside)
    }

    private func build() {
        faces.isUserInteractionEnabled = false
        faces.ringColor = PeekPalette.surface
        faces.translatesAutoresizingMaskIntoConstraints = false
        countLabel.font = DesignSystem.Typography.peekCount()
        countLabel.textColor = DesignSystem.Color.label
        countLabel.textAlignment = .center
        countLabel.adjustsFontSizeToFitWidth = true
        countLabel.minimumScaleFactor = 0.6
        subtitleLabel.font = DesignSystem.Typography.peekBody()
        subtitleLabel.textColor = DesignSystem.Color.secondaryLabel
        subtitleLabel.numberOfLines = 2
        subtitleLabel.textAlignment = .center
        actionButton.addAction(UIAction { [weak self] _ in self?.onOpen?() }, for: .touchUpInside)

        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 6
        stack.addArrangedSubview(faces)
        stack.setCustomSpacing(20, after: faces)
        stack.addArrangedSubview(countLabel)
        stack.addArrangedSubview(subtitleLabel)
        stack.setCustomSpacing(24, after: subtitleLabel)
        stack.addArrangedSubview(actionButton)
        stack.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -24),
            stack.centerYAnchor.constraint(equalTo: surface.centerYAnchor),
            faces.heightAnchor.constraint(equalToConstant: FacePileView.diameter),
        ])
    }

    func configure(group: PeekGroup, remaining: Int, density: PeekMetrics.Density) {
        faces.configure(urls: Array(group.people.prefix(3)).map(\.avatarURL),
                        tint: DesignSystem.handleColor(group.people.first?.handle ?? ""))
        countLabel.text = PeekCopy.moreTitle(remaining)
        subtitleLabel.text = PeekCopy.moreSubtitle(remaining, verb: group.verb)
        countLabel.font = density == .regular ? DesignSystem.Typography.peekCount() : DesignSystem.Typography.title()
        faces.isHidden = density == .tiny
        var config = UIButton.Configuration.filled()
        config.title = PeekCopy.moreAction
        config.baseBackgroundColor = DesignSystem.Color.accent
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        config.buttonSize = .small
        config.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 14)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = DesignSystem.Typography.system(13, weight: .semibold)
            return outgoing
        }
        actionButton.configuration = config
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "\(PeekCopy.moreTitle(remaining)) \(subtitleLabel.text ?? ""). \(PeekCopy.moreAction)"
    }

    override func accessibilityActivate() -> Bool {
        onOpen?()
        return true
    }

    func prepare() {
        faces.configure(urls: [], tint: .clear)
    }
}

/// The person card's collection cell. Its own layer is what the carousel
/// scales and fades as it moves, so the card's shadow travels with it.
final class PeekPersonCell: UICollectionViewCell {
    let card = PeekCardView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        card.pinEdges(to: contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(person: PeekPerson, group: PeekGroup, density: PeekMetrics.Density,
                   onOpen: @escaping () -> Void, onFollow: @escaping () -> Void) {
        card.configure(person: person, group: group, density: density)
        card.onOpen = onOpen
        card.onFollow = onFollow
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        card.onOpen = nil
        card.onFollow = nil
        card.prepareForReuse()
    }
}

/// The last cell of a carousel whose group continues past the people X named.
final class PeekMoreCell: UICollectionViewCell {
    let card = PeekMoreCardView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        card.pinEdges(to: contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(group: PeekGroup, remaining: Int, density: PeekMetrics.Density, onOpen: @escaping () -> Void) {
        card.configure(group: group, remaining: remaining, density: density)
        card.onOpen = onOpen
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        card.onOpen = nil
        card.prepare()
    }
}
