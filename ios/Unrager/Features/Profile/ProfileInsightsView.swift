import UIKit
import UnragerKit

/// The Recent posts card in the viewer's own profile header: the last posts'
/// reach as one figure beside a bar for each of them, the likes, reposts and
/// replies they drew with the share of viewers who acted, and the best one in a
/// row that opens it. Picking a bar turns the whole card to that post; picking
/// it again turns it back.
final class ProfileInsightsView: UIView {
    var onTapTop: ((String) -> Void)?

    /// The card's height at the usual text sizes, for its stand-in.
    static let usualHeight: CGFloat = 137

    private let headline = CountingLabel()
    private let caption = UILabel()
    private let chart = RecentPostsChart()
    private let likes = InsightCount(symbol: "heart.fill", tint: DesignSystem.Color.like, name: "Likes")
    private let reposts = InsightCount(symbol: "arrow.2.squarepath", tint: DesignSystem.Color.retweet, name: "Reposts")
    private let replies = InsightCount(symbol: "bubble.left.fill", tint: DesignSystem.Color.accent, name: "Replies")
    private let engagement = UILabel()
    private let summaryRow = UIStackView()
    private let countsRow = UIStackView()
    private let responseRow = UIStackView()
    private let postButton = UIControl()
    private let postIcon = UIImageView()
    private let postLabel = UILabel()
    private let postMetric = UILabel()
    private let chevron = UIImageView()

    private var insights: ProfileInsights?
    private var picked: Int?
    private lazy var captionWidth = caption.widthAnchor.constraint(equalToConstant: 0)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = DesignSystem.Color.surface
        layer.cornerRadius = DesignSystem.Radius.card
        layer.cornerCurve = .continuous

        headline.textColor = DesignSystem.Color.label
        headline.format = { Format.count($0) }
        caption.textColor = DesignSystem.Color.secondaryLabel
        engagement.textColor = DesignSystem.Color.secondaryLabel
        let figure = UIStackView(arrangedSubviews: [headline, caption])
        figure.axis = .vertical
        [figure, chart].forEach(summaryRow.addArrangedSubview)
        summaryRow.spacing = DesignSystem.Spacing.l
        let spacer = UIView()
        spacer.setContentHuggingPriority(UILayoutPriority(1), for: .horizontal)
        [likes, reposts, replies, spacer].forEach(countsRow.addArrangedSubview)
        countsRow.spacing = DesignSystem.Spacing.l
        [countsRow, engagement].forEach(responseRow.addArrangedSubview)

        let rule = HairlineView()
        let column = UIStackView(arrangedSubviews: [summaryRow, responseRow, rule, makePostRow()])
        column.axis = .vertical
        column.spacing = 10
        column.setCustomSpacing(0, after: rule)
        addManaged(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor, constant: DesignSystem.Spacing.m),
            column.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            chart.heightAnchor.constraint(equalToConstant: RecentPostsChart.height),
        ])
        chart.onPick = { [weak self] index in self?.pick(index) }
        isAccessibilityElement = false
        applyFonts()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The row that names a post and opens it.
    private func makePostRow() -> UIView {
        postIcon.contentMode = .center
        postLabel.textColor = DesignSystem.Color.label
        postMetric.textColor = DesignSystem.Color.secondaryLabel
        chevron.tintColor = DesignSystem.Color.tertiaryLabel
        for view in [postIcon, postMetric, chevron] {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let row = UIStackView(arrangedSubviews: [postIcon, postLabel, postMetric, chevron])
        row.alignment = .center
        row.spacing = DesignSystem.Spacing.s
        row.isUserInteractionEnabled = false
        postButton.addManaged(row)
        row.pinEdges(to: postButton)
        postButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        postButton.addPointerHighlight(shape: .rect(cornerRadius: DesignSystem.Radius.control))
        postButton.addAction(UIAction { [weak self] _ in self?.openPost() }, for: .touchUpInside)
        postButton.isAccessibilityElement = true
        postButton.accessibilityTraits = .button
        postButton.accessibilityHint = "Opens the post"
        return postButton
    }

    /// Re-resolves the card's fonts after a change of text size. At the
    /// accessibility sizes the figure goes over the chart instead of beside it.
    func applyFonts() {
        headline.font = DesignSystem.Typography.figure()
        caption.font = DesignSystem.Typography.caption()
        engagement.font = DesignSystem.Typography.metric()
        postLabel.font = DesignSystem.Typography.handle()
        postMetric.font = DesignSystem.Typography.metric()
        chevron.image = DesignSystem.icon("chevron.right", pointSize: 11, weight: .semibold)
        [likes, reposts, replies].forEach { $0.applyFonts() }
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        summaryRow.axis = large ? .vertical : .horizontal
        summaryRow.alignment = large ? .fill : .center
        responseRow.axis = large ? .vertical : .horizontal
        responseRow.spacing = large ? DesignSystem.Spacing.xs : DesignSystem.Spacing.s
        chart.widestSlot = large ? 44 : 20
        postLabel.numberOfLines = large ? 2 : 1
        reserveCaption()
    }

    /// Holds the figure's column at the width of its longest caption, so the
    /// bars stay where they are under a finger running along them.
    private func reserveCaption() {
        captionWidth.isActive = false
        guard let insights, summaryRow.axis == .horizontal else { return }
        let captions = [captionText(insights, post: nil)] + insights.posts.map { captionText(insights, post: $0) }
        let widest = captions.map { ($0 as NSString).size(withAttributes: [.font: caption.font as Any]).width }.max() ?? 0
        captionWidth.constant = widest.rounded(.up) + 1
        captionWidth.isActive = true
    }

    /// What the figure counts and over which posts: "views · last 17 posts",
    /// "likes · 6h ago".
    private func captionText(_ insights: ProfileInsights, post: ProfileInsights.Post?) -> String {
        let scope = post.map { Self.when($0.createdAt) } ?? "last \(insights.postCount) posts"
        return "\(insights.reachNoun(for: post?.reach ?? insights.reach)) · \(scope)"
    }

    /// When a post went out: "6h ago" this week, its date before that.
    static func when(_ date: Date, now: Date = Date()) -> String {
        let words = Format.relativeTime(date, now: now)
        return now.timeIntervalSince(date) < 604_800 ? "\(words) ago" : words
    }

    func configure(with insights: ProfileInsights) {
        guard insights != self.insights else { return }
        self.insights = insights
        picked = nil
        chart.show(insights)
        reserveCaption()
        render()
    }

    private func pick(_ index: Int?) {
        guard index != picked else { return }
        picked = index
        render()
    }

    private func openPost() {
        guard let insights else { return }
        Haptics.selection()
        onTapTop?(picked.map { insights.posts[$0].tweetID } ?? insights.top.tweetID)
    }

    /// The best post's figure behind the symbol of what it counts, so the post
    /// itself gets the width.
    private func metricText(_ insights: ProfileInsights) -> NSAttributedString {
        let font = DesignSystem.Typography.metric()
        let reach = insights.topIndex.map { insights.posts[$0].reach } ?? 0
        let text = NSMutableAttributedString()
        if let symbol = UIImage(systemName: insights.views == nil ? "heart.fill" : "eye.fill",
                                withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small))?
            .withTintColor(DesignSystem.Color.secondaryLabel, renderingMode: .alwaysOriginal) {
            text.append(NSAttributedString(attachment: NSTextAttachment(image: symbol)))
            text.append(NSAttributedString(string: " "))
        }
        text.append(NSAttributedString(string: Format.count(reach)))
        text.addAttributes([.font: font, .foregroundColor: DesignSystem.Color.secondaryLabel],
                           range: NSRange(location: 0, length: text.length))
        return text
    }

    /// Fills the card in for the picked post, or for all of them.
    private func render() {
        guard let insights else { return }
        let post = picked.map { insights.posts[$0] }
        let reach = post?.reach ?? insights.reach
        headline.setValue(reach, duration: 0.25)
        let words = captionText(insights, post: post)
        caption.text = words
        headline.accessibilityLabel = "\(Format.count(reach)) \(words)"
        caption.isAccessibilityElement = false
        likes.set(post?.likes ?? insights.likes)
        reposts.set(post?.reposts ?? insights.reposts)
        replies.set(post?.replies ?? insights.replies)
        let share = insights.engagement(of: post)
        engagement.isHidden = share == nil
        engagement.text = share.map { "\(PostStatsModel.percent($0)) engaged" }

        let isTop = picked == nil || picked == insights.topIndex
        postIcon.image = DesignSystem.icon(isTop ? "trophy.fill" : "text.bubble.fill", pointSize: 12, weight: .semibold)
        postIcon.tintColor = isTop ? DesignSystem.Color.spark : DesignSystem.Color.accent
        postLabel.text = post?.text ?? insights.top.text
        postMetric.attributedText = metricText(insights)
        postMetric.isHidden = post != nil
        postButton.accessibilityLabel = post.map { "Post: \($0.text)" }
            ?? "Top post: \(insights.top.text). \(insights.top.metric)"
    }
}

/// A coloured symbol with its count.
private final class InsightCount: UIStackView {
    private let icon = UIImageView()
    private let label = UILabel()
    private let symbol: String
    private let name: String

    init(symbol: String, tint: UIColor, name: String) {
        self.symbol = symbol
        self.name = name
        super.init(frame: .zero)
        icon.tintColor = tint
        icon.contentMode = .center
        icon.setContentHuggingPriority(.required, for: .horizontal)
        label.textColor = DesignSystem.Color.label
        [icon, label].forEach(addArrangedSubview)
        spacing = 5
        alignment = .center
        isAccessibilityElement = true
        applyFonts()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    func applyFonts() {
        let font = DesignSystem.Typography.metricEmphasis()
        label.font = font
        icon.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small))
    }

    func set(_ count: Int) {
        label.text = Format.count(count)
        accessibilityLabel = "\(name): \(Format.count(count))"
    }
}

/// A bar for each of the last posts, oldest on the left, the best one in the
/// trophy's colour. A tap picks a post, pressing and dragging runs along them,
/// and VoiceOver steps through them with a swipe up or down.
final class RecentPostsChart: UIView {
    static let height: CGFloat = 46

    /// The most width one post's bar and its gap take, so a handful of posts
    /// stand together at the trailing edge instead of drifting apart.
    var widestSlot: CGFloat = 20 {
        didSet { if widestSlot != oldValue { setNeedsLayout() } }
    }

    var onPick: ((Int?) -> Void)?

    private(set) var picked: Int?
    private var insights: ProfileInsights?
    private var bars: [CALayer] = []
    private var hasPlayed = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        let press = UILongPressGestureRecognizer(target: self, action: #selector(scrubbed(_:)))
        press.minimumPressDuration = 0.12
        press.allowableMovement = .greatestFiniteMagnitude
        addGestureRecognizer(press)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
            (view: RecentPostsChart, _) in view.paint()
        }
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = "Recent posts"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ insights: ProfileInsights) {
        self.insights = insights
        picked = nil
        bars.forEach { $0.removeFromSuperlayer() }
        bars = insights.posts.map { _ in
            let bar = CALayer()
            bar.anchorPoint = CGPoint(x: 0.5, y: 1)
            layer.addSublayer(bar)
            return bar
        }
        paint()
        describe()
        setNeedsLayout()
    }

    /// Which post stands at `x` in a chart `width` wide that gives each at most
    /// `widest`.
    static func index(at x: CGFloat, width: CGFloat, count: Int, widest: CGFloat) -> Int? {
        guard count > 0, width > 0 else { return nil }
        let slot = min(widest, width / CGFloat(count))
        let start = width - slot * CGFloat(count)
        return min(max(0, Int(((x - start) / slot).rounded(.down))), count - 1)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let insights, bounds.width > 0, !bars.isEmpty else { return }
        let slot = min(widestSlot, bounds.width / CGFloat(bars.count))
        let start = bounds.width - slot * CGFloat(bars.count)
        let width = max(2, slot * 0.62)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, share) in insights.barHeights.enumerated() {
            let height = max(3, bounds.height * CGFloat(share))
            bars[index].bounds = CGRect(x: 0, y: 0, width: width, height: height)
            bars[index].position = CGPoint(x: start + (CGFloat(index) + 0.5) * slot, y: bounds.height)
            bars[index].cornerRadius = min(width / 2, height / 2, 3)
        }
        CATransaction.commit()
        rise()
    }

    /// The bars grow from the baseline, left to right, the first time they are
    /// on screen.
    private func rise() {
        guard !hasPlayed, window != nil else { return }
        hasPlayed = true
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let now = CACurrentMediaTime()
        for (index, bar) in bars.enumerated() {
            let grow = CASpringAnimation(keyPath: "transform.scale.y")
            grow.fromValue = 0.001
            grow.toValue = 1
            grow.damping = 14
            grow.stiffness = 170
            grow.mass = 1
            grow.beginTime = now + 0.25 + Double(index) * 0.02
            grow.duration = grow.settlingDuration
            grow.fillMode = .backwards
            bar.add(grow, forKey: "rise")
        }
    }

    private func paint() {
        let accent = DesignSystem.Color.accent.resolvedColor(with: traitCollection)
        let best = DesignSystem.Color.spark.resolvedColor(with: traitCollection)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.15)
        for (index, bar) in bars.enumerated() {
            bar.backgroundColor = (index == insights?.topIndex ? best : accent).cgColor
            bar.opacity = picked.map { $0 == index ? 1 : 0.3 } ?? 0.85
        }
        CATransaction.commit()
    }

    private func pick(_ index: Int?) {
        guard index != picked else { return }
        picked = index
        Haptics.selection()
        paint()
        describe()
        onPick?(index)
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let index = post(at: tap)
        pick(index == picked ? nil : index)
    }

    @objc private func scrubbed(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began || press.state == .changed else { return }
        pick(post(at: press))
    }

    private func post(at touch: UIGestureRecognizer) -> Int? {
        Self.index(at: touch.location(in: self).x, width: bounds.width, count: bars.count, widest: widestSlot)
    }

    // MARK: - VoiceOver

    private func describe() {
        guard let insights else { return }
        accessibilityValue = picked.map { index in
            let post = insights.posts[index]
            return "\(index + 1) of \(insights.posts.count), \(Format.count(post.reach)) "
                + "\(insights.reachNoun(for: post.reach)), \(post.text)"
        } ?? "All \(insights.postCount)"
    }

    override func accessibilityIncrement() {
        guard !bars.isEmpty else { return }
        pick(min((picked ?? -1) + 1, bars.count - 1))
    }

    override func accessibilityDecrement() {
        guard let picked else { return }
        pick(picked > 0 ? picked - 1 : nil)
    }
}
