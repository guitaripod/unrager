import UIKit
import UnragerKit

/// The scrolling profile header, shared (as independent copies) by the Posts,
/// Replies and Media tabs: the picture ringed in how the person stands with the
/// viewer, the name and handle with a "Follows you" or "Mutual" capsule, the bio,
/// the account's facts as capsules, the followers, following and account-age
/// figures as tiles, and the tab strip. Every line an account may not have is
/// hidden rather than left empty, so it takes no space. The first time an
/// account appears on screen its pieces rise in one after another.
///
/// The viewer's own profile is the compact one: the name stands beside the
/// picture, the facts and figures are plain lines instead of capsules and
/// tiles, and the room goes to the Recent posts card.
final class ProfileHeaderView: UIView {
    /// How much of the header image shows below the navigation bar at rest.
    static let bannerHeight: CGFloat = 112
    /// How far the panel rides up over the header image.
    private static let sheetOverlap: CGFloat = 26
    private static let sheetRadius: CGFloat = 28

    private let avatar = ProfileAvatarView()
    private let panel = UIView()
    private let column = UIStackView()
    /// The name, bio, facts and stats keep a readable measure on a wide iPad
    /// board: the banner runs the window, the writing inside it does not.
    static let readingWidth: CGFloat = 680
    private let topRow = UIStackView()
    private let topRowSpacer = UIView()
    private let actions = UIStackView()
    private let nameLabel = UILabel()
    private let handleRow = UIStackView()
    private let handleLabel = UILabel()
    private let standingCapsule = StandingCapsule()
    private let badges = UIStackView()
    private let mutedBadge = ProfileBadge(text: "Muted", symbol: "speaker.slash.fill")
    private let blockedBadge = ProfileBadge(text: "Blocked", symbol: "hand.raised.fill")
    private let bioLabel = LinkLabel(frame: .zero)
    private let factsView = ProfileFactsView()
    private let statusLabel = UILabel()
    private let lockedNotice = ProfileLockedNotice()
    private let followButton = UIButton(configuration: .filled())
    private let briefButton = UIButton(configuration: .tinted())
    private let strip = ProfileTabStrip(titles: ["Posts", "Replies", "Media"])
    /// The strip sits on its own row so it can stop short of the full column on a
    /// wide iPad instead of stretching three words across 700 points.
    private let stripRow = UIStackView()
    private let tiles = ProfileStatTiles()
    private let statLine = ProfileStatLine()
    private let websiteCard = WebsiteCardView()
    /// The name, handle and badges with their loading bar, which stand beside
    /// the picture on the viewer's own profile and under it on anyone else's.
    private let identity = UIStackView()
    private let avatarRoom = UIView()
    private let separator = HairlineView()
    private let retryButton = UIButton(configuration: .tinted())
    private let retryRow = UIStackView()
    private let insightsView = ProfileInsightsView()
    private let nameSkeleton = BarsSkeletonView(bars: [(0.5, 24)])
    private let detailSkeleton = BarsSkeletonView(
        bars: [(0.92, 14), (0.7, 14), (0.52, 14)], spacing: 8)
    private let tilesSkeleton = BarsSkeletonView(bars: [(1, 64)])
    /// Holds the Recent posts card's place while the posts load.
    private let insightsSkeleton = BarsSkeletonView(bars: [(1, ProfileInsightsView.usualHeight)])

    var onBrief: (() -> Void)?
    var onFollowToggle: (() -> Void)?
    var onTapFollowers: (() -> Void)?
    var onTapFollowing: (() -> Void)?
    var onSegmentChange: ((Int) -> Void)?
    var onRetry: (() -> Void)?
    var onTapMention: ((String) -> Void)?
    var onTapHashtag: ((String) -> Void)?
    var onTapURL: ((URL) -> Void)?
    var onTapTopPost: ((String) -> Void)?

    private var user: User?
    private var state = ProfileLoadState.loading
    private var basedIn: (flag: String?, country: String?)?
    private var websitePreview: LinkPreview?
    private var followingState: Bool?
    private var ownProfile = false
    private var hasShownAccount = false

    /// Where the Follow and Brief buttons sit: beside the avatar while they
    /// fit there, otherwise in a row of their own under the tiles, one above
    /// the other when even a full row is too narrow.
    private enum ActionsPlacement {
        case beside
        case belowInRow
        case belowStacked
    }

    private var actionsPlacement = ActionsPlacement.beside
    private var identityBesideAvatar = false
    private lazy var topRowHeight = topRow.heightAnchor.constraint(
        greaterThanOrEqualToConstant: ProfileAvatarView.total / 2 + 8)
    /// How far the picture reaches into the column, with a gap after it.
    private static let avatarReach: CGFloat = 80

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        panel.backgroundColor = DesignSystem.Color.background
        panel.layer.cornerRadius = Self.sheetRadius
        panel.layer.cornerCurve = .continuous
        panel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        panel.layer.shadowColor = UIColor.black.cgColor
        panel.layer.shadowOpacity = 0.08
        panel.layer.shadowRadius = 9
        panel.layer.shadowOffset = CGSize(width: 0, height: -2)
        avatar.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.textColor = DesignSystem.Color.label
        nameLabel.numberOfLines = 0
        nameLabel.accessibilityTraits = .header
        handleLabel.textColor = DesignSystem.Color.secondaryLabel
        standingCapsule.isHidden = true
        let handleSpacer = UIView()
        handleSpacer.setContentHuggingPriority(UILayoutPriority(1), for: .horizontal)
        [handleLabel, standingCapsule, handleSpacer].forEach(handleRow.addArrangedSubview)
        handleRow.spacing = DesignSystem.Spacing.s
        handleRow.alignment = .center

        configureBadges()
        configureTextLinks()
        factsView.isHidden = true
        factsView.onTapURL = { [weak self] url in self?.onTapURL?(url) }

        statusLabel.textColor = DesignSystem.Color.label
        statusLabel.numberOfLines = 0
        statusLabel.isHidden = true
        lockedNotice.isHidden = true

        tiles.isHidden = true
        tiles.onTapFollowers = { [weak self] in self?.onTapFollowers?() }
        tiles.onTapFollowing = { [weak self] in self?.onTapFollowing?() }
        tilesSkeleton.isHidden = true
        statLine.isHidden = true
        statLine.onTapFollowers = { [weak self] in self?.onTapFollowers?() }
        statLine.onTapFollowing = { [weak self] in self?.onTapFollowing?() }
        websiteCard.isHidden = true
        websiteCard.onOpen = { [weak self] url in self?.onTapURL?(url) }
        insightsSkeleton.isHidden = true

        followButton.isHidden = true
        followButton.configuration?.cornerStyle = .capsule
        followButton.configuration?.titleLineBreakMode = .byTruncatingTail
        followButton.addAction(UIAction { [weak self] _ in self?.onFollowToggle?() }, for: .touchUpInside)

        var config = UIButton.Configuration.tinted()
        config.title = "Brief"
        config.image = DesignSystem.icon("sparkles", pointSize: 14)
        config.imagePadding = 6
        config.cornerStyle = .capsule
        config.titleLineBreakMode = .byTruncatingTail
        briefButton.configuration = config
        briefButton.addAction(UIAction { [weak self] _ in self?.onBrief?() }, for: .touchUpInside)

        strip.onChange = { [weak self] index in self?.onSegmentChange?(index) }
        strip.accessibilityLabel = "Timeline mode"

        let text = UIStackView(arrangedSubviews: [nameLabel, handleRow, badges])
        text.axis = .vertical
        text.spacing = 2
        text.setCustomSpacing(DesignSystem.Spacing.s, after: handleRow)
        identity.axis = .vertical
        identity.spacing = DesignSystem.Spacing.m
        [nameSkeleton, text].forEach(identity.addArrangedSubview)
        avatarRoom.widthAnchor.constraint(equalToConstant: Self.avatarReach).isActive = true

        actions.axis = .horizontal
        actions.spacing = DesignSystem.Spacing.s
        actions.alignment = .center
        [followButton, briefButton].forEach(actions.addArrangedSubview)
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.addArrangedSubview(topRowSpacer)
        topRow.addArrangedSubview(actions)

        var retryConfig = UIButton.Configuration.tinted()
        retryConfig.title = "Retry"
        retryConfig.image = DesignSystem.icon("arrow.clockwise", pointSize: 13)
        retryConfig.imagePadding = 6
        retryConfig.cornerStyle = .capsule
        retryButton.configuration = retryConfig
        retryButton.isHidden = true
        retryButton.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)
        [retryButton, UIView()].forEach(retryRow.addArrangedSubview)

        for button in [followButton, briefButton, retryButton] {
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        for button in [followButton, briefButton] {
            button.setContentHuggingPriority(UILayoutPriority(800), for: .horizontal)
            button.setContentCompressionResistancePriority(UILayoutPriority(900), for: .horizontal)
        }
        topRowHeight.isActive = true

        stripRow.axis = .horizontal
        stripRow.alignment = .fill
        stripRow.addArrangedSubview(strip)
        stripRow.addArrangedSubview(UIView())
        let stripWidth = strip.widthAnchor.constraint(equalToConstant: 460)
        stripWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stripWidth,
            strip.trailingAnchor.constraint(lessThanOrEqualTo: stripRow.trailingAnchor),
        ])

        [topRow, identity, detailSkeleton, statusLabel, retryRow, bioLabel, factsView, statLine, tiles, tilesSkeleton,
         websiteCard, insightsView, insightsSkeleton, stripRow, lockedNotice].forEach(column.addArrangedSubview)
        column.axis = .vertical
        column.spacing = DesignSystem.Spacing.m
        column.alignment = .fill
        applySpacing()
        retryRow.isHidden = true
        insightsView.isHidden = true
        insightsView.onTapTop = { [weak self] id in self?.onTapTopPost?(id) }

        addManaged(panel)
        panel.addManaged(column)
        panel.addManaged(separator)
        addManaged(avatar)
        applyFonts()
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: topAnchor, constant: Self.bannerHeight - Self.sheetOverlap),
            panel.leadingAnchor.constraint(equalTo: leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.topAnchor.constraint(equalTo: panel.topAnchor, constant: DesignSystem.Spacing.s),
            column.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16),
            column.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -12),
            column.trailingAnchor.constraint(lessThanOrEqualTo: panel.trailingAnchor, constant: -16),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: Self.readingWidth),
            avatar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            avatar.centerYAnchor.constraint(equalTo: panel.topAnchor, constant: 8),
            separator.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        panel.layer.shadowPath = UIBezierPath(
            roundedRect: panel.bounds, byRoundingCorners: [.topLeft, .topRight],
            cornerRadii: CGSize(width: Self.sheetRadius, height: Self.sheetRadius)).cgPath
    }

    /// The compact profile's lines sit close together, and its cards and the
    /// tab strip closer still to each other than to the lines.
    private func applySpacing() {
        column.setCustomSpacing(identityBesideAvatar ? DesignSystem.Spacing.s : DesignSystem.Spacing.xs, after: topRow)
        column.setCustomSpacing(ownProfile ? DesignSystem.Spacing.s : DesignSystem.Spacing.m + 2, after: bioLabel)
        column.setCustomSpacing(ownProfile ? DesignSystem.Spacing.s : DesignSystem.Spacing.m + 2, after: factsView)
        for card in [websiteCard, insightsView, insightsSkeleton] {
            column.setCustomSpacing(DesignSystem.Spacing.s, after: card)
        }
    }

    private func configureBadges() {
        badges.axis = .horizontal
        badges.spacing = DesignSystem.Spacing.xs
        badges.alignment = .center
        [mutedBadge, blockedBadge, UIView()].forEach(badges.addArrangedSubview)
        mutedBadge.isHidden = true
        blockedBadge.isHidden = true
        badges.isHidden = true
    }

    /// The bio hands its taps to the screen.
    private func configureTextLinks() {
        bioLabel.numberOfLines = 0
        bioLabel.isHidden = true
        bioLabel.onTapMention = { [weak self] handle in self?.onTapMention?(handle) }
        bioLabel.onTapHashtag = { [weak self] query in self?.onTapHashtag?(query) }
        bioLabel.onTapURL = { [weak self] url in self?.onTapURL?(url) }
    }

    /// Re-resolves every font from the current text size; the caller then
    /// redraws the user's details (`configure`, `setBasedIn`) and re-measures.
    func applyFonts() {
        nameLabel.font = DesignSystem.Typography.title()
        handleLabel.font = DesignSystem.Typography.handle()
        statusLabel.font = DesignSystem.Typography.body()
        mutedBadge.applyFonts()
        blockedBadge.applyFonts()
        lockedNotice.applyFonts()
        tiles.applyFonts()
        statLine.applyFonts()
        websiteCard.applyFonts()
        insightsView.applyFonts()
        strip.applyFonts()
        if let user {
            configure(with: user)
            factsView.configure(facts(for: user), force: true)
        }
    }

    /// Where the name ends, measured from the top of the header: the scroll
    /// distance at which it slides under the navigation bar.
    var nameBottom: CGFloat {
        layoutIfNeeded()
        return nameLabel.convert(nameLabel.bounds, to: self).maxY
    }

    /// Shrinks the avatar toward its bottom-left as the profile scrolls, so it
    /// settles into the header instead of sliding under the bar at full size.
    func setAvatar(scale: CGFloat, alpha: CGFloat) {
        let half = ProfileAvatarView.total / 2
        avatar.transform = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: -half * (1 - scale), y: half * (1 - scale)))
        avatar.alpha = alpha
    }

    /// The name on screen, nil until the account is.
    var shownName: String? { nameLabel.isHidden ? nil : nameLabel.text }

    /// Shows the handle straight away, before the profile request lands.
    func setHandle(_ handle: String) {
        handleLabel.text = "@\(handle)"
    }

    /// Shows the account, or in its place why it can't be shown: a final
    /// state hides everything that belongs to an account (tiles, bio, buttons,
    /// the tab strip); a failure that may clear adds a Retry.
    func setState(_ state: ProfileLoadState) {
        self.state = state
        let loaded = state == .loaded
        if !loaded {
            user = nil
            nameLabel.attributedText = nil
            nameLabel.accessibilityLabel = nil
            avatar.load(url: nil)
            avatar.setStanding(nil)
            standingCapsule.configure(nil)
        }
        nameLabel.isHidden = !loaded
        nameSkeleton.isHidden = state != .loading
        detailSkeleton.isHidden = state != .loading
        tilesSkeleton.isHidden = state != .loading || ownProfile
        statusLabel.text = state.message
        statusLabel.isHidden = state.message == nil
        retryRow.isHidden = !state.offersRetry
        retryButton.isHidden = !state.offersRetry
        showFigures()
        briefButton.isHidden = state.isFinal
        stripRow.isHidden = state.isFinal
        if !loaded {
            bioLabel.isHidden = true
            factsView.configure([])
        }
    }

    func configure(with user: User) {
        let revealing = !hasShownAccount && window != nil && !UIAccessibility.isReduceMotionEnabled
        hasShownAccount = true
        self.user = user
        nameLabel.attributedText = Self.nameText(for: user)
        nameLabel.accessibilityLabel = [user.name, user.verified ? "verified" : nil,
                                        user.isProtected ? "protected account" : nil]
            .compactMap { $0 }.joined(separator: ", ")
        handleLabel.text = "@\(user.handle)"
        tiles.configure(followers: user.followers, following: user.following, joinedAt: user.joinedAt,
                        reveal: revealing)
        statLine.configure(followers: user.followers, following: user.following, joinedAt: user.joinedAt,
                           reveal: revealing)
        let url = AppSettings.imagesEnabled ? user.avatarURL.flatMap(URL.init) : nil
        avatar.load(url: url)
        configureBio(user.bio)
        factsView.configure(facts(for: user))
        showWebsite()
        refreshStanding()
        if revealing { playReveal() }
    }

    /// The account's facts with where X says it is based. The compact profile
    /// leaves the join date to the figures, which give the account's age, and
    /// the website to its card.
    private func facts(for user: User) -> [ProfileFact] {
        ProfileText.facts(location: user.location, website: ownProfile ? nil : user.website,
                          joinedAt: ownProfile ? nil : user.joinedAt, basedIn: basedIn)
    }

    /// The followers, following and age: a line on the viewer's own profile,
    /// tiles on anyone else's.
    private func showFigures() {
        statLine.isHidden = !(state == .loaded && ownProfile)
        tiles.isHidden = !(state == .loaded && !ownProfile)
    }

    /// The viewer's own website as a card; anyone else's is one of the facts.
    private func showWebsite() {
        let shown = ownProfile && state == .loaded
        websiteCard.configure(url: shown ? user?.website.flatMap(ProfileText.websiteURL) : nil, preview: websitePreview)
    }

    /// What the website's own page says it is, once it has been read.
    func setWebsitePreview(_ preview: LinkPreview?) {
        websitePreview = preview
        showWebsite()
    }

    /// Turns the compact look of the viewer's own profile on or off. Call it
    /// before the account is configured, so nothing is drawn twice.
    func setOwnProfile(_ own: Bool) {
        guard own != ownProfile else { return }
        ownProfile = own
        factsView.isPlain = own
        briefButton.configuration?.background.backgroundInsets = own
            ? NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0) : .zero
        showFigures()
        applySpacing()
        if let user { factsView.configure(facts(for: user)) }
    }

    /// The avatar's ring and the capsule after the handle, from how this
    /// person and the viewer follow each other.
    private func refreshStanding() {
        let standing = ownProfile || state != .loaded ? nil : Standing(following: followingState, followsMe: user?.followsMe)
        avatar.setStanding(standing)
        standingCapsule.configure(standing)
    }

    /// The first time an account is on screen: the picture settles in with its
    /// ring drawing round it, and each piece under it rises a beat after the
    /// one above.
    private func playReveal() {
        avatar.reveal()
        let pieces: [UIView] = [nameLabel, handleRow, bioLabel, factsView, statLine, tiles, websiteCard, insightsView, strip]
            .filter { !$0.isHidden }
        for (index, piece) in pieces.enumerated() {
            piece.alpha = 0
            piece.transform = CGAffineTransform(translationX: 0, y: 12)
            UIView.animate(withDuration: 0.5, delay: 0.08 + Double(index) * 0.05, usingSpringWithDamping: 0.88,
                           initialSpringVelocity: 0, options: [.allowUserInteraction]) {
                piece.alpha = 1
                piece.transform = .identity
            }
        }
    }

    /// The bio at the body text size, every line of it, with its mentions,
    /// tags and links tappable (and reachable as VoiceOver actions).
    private func configureBio(_ bio: String?) {
        let text = bio?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else {
            bioLabel.isHidden = true
            bioLabel.attributedText = nil
            return
        }
        let attributed = ProfileText.bio(text, font: DesignSystem.Typography.body())
        bioLabel.attributedText = attributed
        bioLabel.accessibilityLabel = attributed.string
        bioLabel.accessibilityCustomActions = ProfileText.links(in: attributed).map { link in
            UIAccessibilityCustomAction(name: "Open \(link.name)") { [weak self] _ in
                self?.route(link.url)
                return true
            }
        }
        bioLabel.isHidden = false
    }

    /// Sends a tapped link's target to the matching handler, as a tap would.
    private func route(_ url: URL) {
        switch TweetText.Route.from(url) {
        case let .profile(handle): onTapMention?(handle)
        case let .hashtag(query): onTapHashtag?(query)
        case let .url(target): onTapURL?(target)
        case nil: break
        }
    }

    /// The name in Twemoji art, followed by the verified seal for a verified
    /// account and a lock for a protected one — inline attachments, so they
    /// wrap with the name.
    private static func nameText(for user: User) -> NSAttributedString {
        let font = DesignSystem.Typography.title()
        let text = NSMutableAttributedString(attributedString: TwemojiText.attributed(
            user.name, font: font, color: DesignSystem.Color.label))
        let symbol = UIImage.SymbolConfiguration(font: font, scale: .small)
        if user.verified,
           let seal = UIImage(systemName: "checkmark.seal.fill", withConfiguration: symbol)?
               .withTintColor(DesignSystem.Color.verified, renderingMode: .alwaysOriginal) {
            text.append(NSAttributedString(string: " "))
            text.append(NSAttributedString(attachment: NSTextAttachment(image: seal)))
        }
        if user.isProtected,
           let lock = UIImage(systemName: "lock.fill", withConfiguration: symbol)?
               .withTintColor(DesignSystem.Color.secondaryLabel, renderingMode: .alwaysOriginal) {
            text.append(NSAttributedString(string: " "))
            text.append(NSAttributedString(attachment: NSTextAttachment(image: lock)))
        }
        return text
    }

    /// Shows the Follow/Following button once the relationship is known: a
    /// follower the viewer hasn't followed back is offered Follow back. Hidden
    /// on the viewer's own profile, on servers that don't report the
    /// relationship (never guess) and on an account that can't be shown.
    func setFollowState(following: Bool?) {
        followingState = following
        refreshStanding()
        guard !ownProfile, state == .loaded, let following else {
            followButton.isHidden = true
            return
        }
        followButton.isHidden = false
        let title = following ? "Following" : (user?.followsMe == true ? "Follow back" : "Follow")
        var config = followButton.configuration ?? .filled()
        config.cornerStyle = .capsule
        config.titleLineBreakMode = .byTruncatingTail
        config.title = title
        config.baseBackgroundColor = following
            ? DesignSystem.Color.elevatedBackground
            : DesignSystem.Color.accent
        config.baseForegroundColor = following ? DesignSystem.Color.label : .white
        followButton.configuration = config
        followButton.accessibilityLabel = following ? "Following, tap to unfollow" : title
    }

    /// The small "Muted" / "Blocked" capsules under the handle, while true.
    func setModeration(muting: Bool, blocking: Bool) {
        let loaded = state == .loaded
        mutedBadge.isHidden = !(loaded && muting)
        blockedBadge.isHidden = !(loaded && blocking)
        badges.isHidden = mutedBadge.isHidden && blockedBadge.isHidden
    }

    /// The navigation menu's mute and block, offered on the name, where
    /// VoiceOver lands first.
    func setModerationActions(_ actions: [UIAccessibilityCustomAction]) {
        nameLabel.accessibilityCustomActions = actions
    }

    /// Says a protected account's posts are out of reach in place of the tab
    /// strip, which would only lead to nothing.
    func setPostsLocked(_ locked: Bool, handle: String) {
        let shown = locked && state == .loaded
        lockedNotice.isHidden = !shown
        if shown {
            lockedNotice.configure(handle: handle)
            stripRow.isHidden = true
        } else if !state.isFinal {
            stripRow.isHidden = false
        }
    }

    /// Puts the Follow and Brief buttons beside the avatar while they fit in
    /// the room it leaves in a column `width` wide, else under the tiles, so a
    /// large text size never squeezes a title into hyphenated lines. Also tells
    /// the facts how wide a line is, and puts the viewer's own name beside the
    /// picture while it fits.
    func placeActions(width: CGFloat) {
        guard width > 0 else { return }
        factsView.preferredWidth = width
        statLine.fit(width: width)
        placeIdentity(beside: ownProfile && identityFits(columnWidth: width))
        let placement = identityBesideAvatar
            ? .beside : Self.placement(neededWidth: actionsWidth(), columnWidth: width)
        guard placement != actionsPlacement else { return }
        actionsPlacement = placement
        actions.removeFromSuperview()
        switch placement {
        case .beside:
            actions.axis = .horizontal
            actions.alignment = .center
            topRow.addArrangedSubview(actions)
        case .belowInRow, .belowStacked:
            actions.axis = placement == .belowInRow ? .horizontal : .vertical
            actions.alignment = placement == .belowInRow ? .center : .leading
            let index = column.arrangedSubviews.firstIndex(of: tiles).map { $0 + 1 } ?? column.arrangedSubviews.count
            column.insertArrangedSubview(actions, at: index)
        }
    }

    /// Whether the name fits between the picture and the buttons on two lines
    /// at most, and the handle on one.
    private func identityFits(columnWidth: CGFloat) -> Bool {
        let room = columnWidth - Self.avatarReach - actionsWidth() - 2 * DesignSystem.Spacing.s
        guard room > 0, !traitCollection.preferredContentSizeCategory.isAccessibilityCategory,
              handleLabel.intrinsicContentSize.width <= room else { return false }
        guard let name = nameLabel.attributedText, name.length > 0 else { return true }
        let height = name.boundingRect(with: CGSize(width: room, height: .greatestFiniteMagnitude),
                                       options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height
        return height <= nameLabel.font.lineHeight * 2.4
    }

    /// Moves the name and handle between the picture's row and a row of their
    /// own under it.
    private func placeIdentity(beside: Bool) {
        guard beside != identityBesideAvatar else { return }
        identityBesideAvatar = beside
        identity.removeFromSuperview()
        if beside {
            topRow.insertArrangedSubview(avatarRoom, at: 0)
            topRow.insertArrangedSubview(identity, at: 1)
        } else {
            avatarRoom.removeFromSuperview()
            column.insertArrangedSubview(identity, at: 1)
        }
        topRowSpacer.isHidden = beside
        topRow.spacing = beside ? DesignSystem.Spacing.s : 0
        topRowHeight.constant = beside ? ProfileAvatarView.total / 2 : ProfileAvatarView.total / 2 + 8
        applySpacing()
    }

    /// The width the visible buttons need side by side, on one line each.
    private func actionsWidth() -> CGFloat {
        let visible = [followButton, briefButton].filter { !$0.isHidden }
        guard !visible.isEmpty else { return 0 }
        let widths = visible.map { $0.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width }
        return widths.reduce(0, +) + actions.spacing * CGFloat(visible.count - 1)
    }

    private static func placement(neededWidth: CGFloat, columnWidth: CGFloat) -> ActionsPlacement {
        let besideAvatar = columnWidth - ProfileAvatarView.total - DesignSystem.Spacing.m
        if neededWidth <= besideAvatar { return .beside }
        return neededWidth <= columnWidth ? .belowInRow : .belowStacked
    }

    /// The tab strip's frame in `view`'s coordinates, or nil while it isn't
    /// shown.
    func stripFrame(in view: UIView) -> CGRect? {
        guard !stripRow.isHidden, strip.window != nil else { return nil }
        return strip.convert(strip.bounds, to: view)
    }

    /// The height of the tab strip and the margin under it: the part of the
    /// header that stays visible when switching tabs.
    var segmentHeight: CGFloat {
        strip.bounds.height + 12
    }

    /// Shows the Recent posts card, or takes it away when there is nothing to
    /// say or the account isn't the viewer's own. `pending` keeps its place
    /// while the posts it sums up are still loading.
    func setInsights(_ insights: ProfileInsights?, pending: Bool = false) {
        insightsSkeleton.isHidden = insights != nil || !pending
        guard let insights else {
            insightsView.isHidden = true
            return
        }
        insightsView.configure(with: insights)
        insightsView.isHidden = false
    }

    func setSegment(_ index: Int) {
        strip.select(index, animated: true)
    }

    /// Records where X says the account is based, as a fact beside its
    /// location, once the about-account lookup resolves; none when X carries
    /// no country.
    func setBasedIn(flag: String?, country: String?) {
        basedIn = (flag, country)
        guard state == .loaded, let user else { return }
        factsView.configure(facts(for: user))
    }
}

/// A small tinted capsule with a symbol and a word ("Muted", "Blocked").
private final class ProfileBadge: UIView {
    private let label = UILabel()
    private let symbol: String
    private let text: String

    init(text: String, symbol: String) {
        self.text = text
        self.symbol = symbol
        super.init(frame: .zero)
        backgroundColor = DesignSystem.Color.elevatedBackground
        layer.cornerCurve = .continuous
        label.textColor = DesignSystem.Color.secondaryLabel
        label.numberOfLines = 0
        addManaged(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DesignSystem.Spacing.s),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DesignSystem.Spacing.s),
        ])
        isAccessibilityElement = true
        accessibilityLabel = text
        applyFonts()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func applyFonts() {
        let font = DesignSystem.Typography.caption().withWeight(.semibold)
        let line = NSMutableAttributedString()
        if let image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small))?
            .withTintColor(DesignSystem.Color.secondaryLabel, renderingMode: .alwaysOriginal) {
            line.append(NSAttributedString(attachment: NSTextAttachment(image: image)))
            line.append(NSAttributedString(string: " "))
        }
        line.append(NSAttributedString(string: text))
        line.addAttributes([.font: font, .foregroundColor: DesignSystem.Color.secondaryLabel],
                           range: NSRange(location: 0, length: line.length))
        label.attributedText = line
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.height / 2, 14)
    }
}

/// "These posts are protected": what a protected account's profile says to a
/// viewer it hasn't approved, in place of an empty timeline.
private final class ProfileLockedNotice: UIView {
    private let icon = UIImageView()
    private let title = UILabel()
    private let detail = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.tintColor = DesignSystem.Color.tertiaryLabel
        icon.contentMode = .scaleAspectFit
        icon.setContentHuggingPriority(.required, for: .vertical)
        title.text = "These posts are protected"
        title.textColor = DesignSystem.Color.label
        title.textAlignment = .center
        title.numberOfLines = 0
        detail.textColor = DesignSystem.Color.secondaryLabel
        detail.textAlignment = .center
        detail.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [icon, title, detail])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = DesignSystem.Spacing.s
        addManaged(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: DesignSystem.Spacing.xl),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DesignSystem.Spacing.l),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        shouldGroupAccessibilityChildren = true
        applyFonts()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func applyFonts() {
        icon.image = DesignSystem.icon("lock.fill", pointSize: 30)
        title.font = DesignSystem.Typography.name()
        detail.font = DesignSystem.Typography.metric()
    }

    func configure(handle: String) {
        detail.text = "Only people @\(handle) approves can see their posts. Follow to ask for access."
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        UIFont.systemFont(ofSize: pointSize, weight: weight)
    }
}
