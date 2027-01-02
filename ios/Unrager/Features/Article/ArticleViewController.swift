import UIKit
import UnragerKit

/// An X Article read natively: the cover running to the edges and stretching
/// on a pull, the author, title and reading time, an on-demand summary from
/// the user's own model, then the body set in the reader's own size,
/// typeface and page colour (the AA button), with pictures, clips, embedded
/// posts, code and tables in line. A hairline under the bar fills as the
/// article is read, the bar names the article and the minutes left once its
/// title scrolls away, and reopening an article picks up where it was left.
final class ArticleViewController: UIViewController, UIScrollViewDelegate, TweetActionHandling, DetailDockProviding {
    let tweetID: String
    private var tweet: Tweet?
    private var article: Article?
    private var settings = ArticleReaderSettings.saved
    private var palette: ArticlePalette { ArticlePalette.of(settings.theme) }
    private var typography: ArticleTypography { ArticleTypography(settings: settings, traits: traitCollection) }

    private let scroll = UIScrollView()
    private let column = UIStackView()
    private let cover = AsyncImageView(frame: .zero)
    private var coverHeight: NSLayoutConstraint?
    private var coverTop: NSLayoutConstraint?
    private let header = UIStackView()
    private let authorRow = UIControl()
    private let avatar = AsyncImageView(frame: .zero)
    private let authorName = UILabel()
    private let authorDetail = UILabel()
    private let titleLabel = UILabel()
    private let metaLabel = UILabel()
    private let summaryChip = UIButton(configuration: .plain())
    private let summaryCard = UIView()
    private let summaryText = UILabel()
    private let summaryHeading = UILabel()
    private let body = UIStackView()
    private let footer = UIStackView()
    private let footerNote = UILabel()
    private let engagementRow = UIStackView()
    private let conversationButton = UIButton(configuration: .plain())
    private let progressTrack = UIView()
    private let progressFill = UIView()
    private let backToStart = UIButton(configuration: .unragerGlass())
    private var engagementButtons: [String: UIButton] = [:]

    private var blockViews: [(block: [ArticleBlock], view: UIView)] = []
    private var laidOutWidth: CGFloat = 0
    private var restoredPosition = false
    private var summaryTask: Task<Void, Never>?
    private var summaryState: SummaryState = .closed
    private var pendingEngagement: [Engagement.Kind: Bool] = [:]
    var onDockChange: (() -> Void)?
    #if DEBUG
    /// Screenshot QA steps from `UNRAGER_SCREEN=article:<id>:<step>…`, run
    /// once the article lands: `theme=sepia`, `font=serif`, `size=1.2`,
    /// `summary`, `settings`, `scroll=<points>`.
    var debugSteps: [String] = []
    #endif

    private enum SummaryState: Equatable {
        case closed, streaming(String), done(String), failed(String)
    }

    /// Summaries already written this session, by article, so reopening one
    /// doesn't ask the model again.
    private static var summaries: [String: String] = [:]

    /// The posts carrying articles that a card on screen has shown, so a
    /// reader opened from one draws its cover, title and author before the
    /// body arrives.
    private static var previews: [String: Tweet] = [:]

    static func rememberPreview(_ tweet: Tweet) {
        if previews.count > 64 { previews.removeAll() }
        previews[tweet.restID] = tweet
    }

    init(tweetID: String, tweet: Tweet? = nil) {
        self.tweetID = tweetID
        self.tweet = tweet ?? Self.previews[tweetID]
        super.init(nibName: nil, bundle: nil)
        hidesBottomBarWhenPushed = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        buildScroll()
        buildHeader()
        buildSummaryCard()
        buildFooter()
        buildProgress()
        buildBackToStart()
        configureBarItems()
        applyTheme()
        showPreview()
        showLoading()
        load()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.restyle(keepingPlace: true)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(engagementSettled(_:)),
                                               name: Engagement.didSettle, object: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = column.bounds.width
        if width > 0, abs(width - laidOutWidth) > 0.5 {
            laidOutWidth = width
            applyWidths()
        }
        restorePositionIfNeeded()
        updateScrollEffects()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        savePosition()
    }

    deinit {
        summaryTask?.cancel()
    }

    // MARK: - Building

    private func buildScroll() {
        scroll.delegate = self
        scroll.alwaysBounceVertical = true
        scroll.contentInsetAdjustmentBehavior = .automatic
        view.addManaged(scroll)
        scroll.pinEdges(to: view)
        setContentScrollView(scroll, for: .top)
        setContentScrollView(scroll, for: .bottom)

        let guide = UILayoutGuide()
        view.addLayoutGuide(guide)
        let cap = traitCollection.userInterfaceIdiom == .pad ? DesignSystem.readerWidth : 10_000
        let fill = guide.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor)
        fill.priority = .required - 1
        NSLayoutConstraint.activate([
            guide.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            guide.widthAnchor.constraint(lessThanOrEqualToConstant: cap),
            fill,
        ])

        column.axis = .vertical
        column.alignment = .fill
        scroll.addManaged(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            column.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            column.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -40),
        ])

        cover.fadesIn = true
        cover.isUserInteractionEnabled = true
        cover.isAccessibilityElement = false
        cover.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(coverTapped)))
        let coverHolder = UIView()
        coverHolder.addManaged(cover)
        let top = cover.topAnchor.constraint(equalTo: coverHolder.topAnchor)
        let height = cover.heightAnchor.constraint(equalToConstant: 0)
        coverTop = top
        coverHeight = height
        NSLayoutConstraint.activate([
            top, height,
            cover.leadingAnchor.constraint(equalTo: coverHolder.leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: coverHolder.trailingAnchor),
            cover.bottomAnchor.constraint(equalTo: coverHolder.bottomAnchor),
        ])
        column.addArrangedSubview(coverHolder)

        let padded = UIStackView(arrangedSubviews: [header, body, footer])
        padded.axis = .vertical
        padded.spacing = 28
        padded.isLayoutMarginsRelativeArrangement = true
        padded.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 22, leading: 20, bottom: 0, trailing: 20)
        column.addArrangedSubview(padded)

        body.axis = .vertical
        body.alignment = .fill
    }

    private func buildHeader() {
        header.axis = .vertical
        header.spacing = 14

        avatar.setRounded(20)
        avatar.isUserInteractionEnabled = false
        authorName.numberOfLines = 1
        authorDetail.numberOfLines = 1
        let names = UIStackView(arrangedSubviews: [authorName, authorDetail])
        names.axis = .vertical
        names.spacing = 1
        names.isUserInteractionEnabled = false
        let row = UIStackView(arrangedSubviews: [avatar, names])
        row.spacing = 10
        row.alignment = .center
        row.isUserInteractionEnabled = false
        authorRow.addManaged(row)
        row.pinEdges(to: authorRow)
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 40),
            avatar.heightAnchor.constraint(equalToConstant: 40),
        ])
        authorRow.isAccessibilityElement = true
        authorRow.accessibilityTraits = .button
        authorRow.addAction(UIAction { [weak self] _ in self?.openAuthor() }, for: .touchUpInside)

        titleLabel.numberOfLines = 0
        titleLabel.accessibilityTraits = .header

        metaLabel.numberOfLines = 1
        metaLabel.setContentHuggingPriority(.required, for: .horizontal)
        var chip = UIButton.Configuration.unragerGlass()
        chip.image = DesignSystem.icon("sparkles", pointSize: 12, weight: .semibold)
        chip.imagePadding = 5
        chip.title = "Summary"
        chip.cornerStyle = .capsule
        chip.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 12)
        chip.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = DesignSystem.Typography.metricEmphasis()
            return outgoing
        }
        summaryChip.configuration = chip
        summaryChip.accessibilityHint = "Sums up the article with your model."
        summaryChip.addAction(UIAction { [weak self] _ in self?.toggleSummary() }, for: .touchUpInside)
        let meta = UIStackView(arrangedSubviews: [metaLabel, summaryChip, UIView()])
        meta.spacing = 12
        meta.alignment = .center

        header.addArrangedSubview(authorRow)
        header.addArrangedSubview(titleLabel)
        header.addArrangedSubview(meta)
        header.setCustomSpacing(18, after: authorRow)
    }

    private func buildSummaryCard() {
        summaryCard.layer.cornerRadius = DesignSystem.Radius.card
        summaryCard.layer.cornerCurve = .continuous
        summaryCard.isHidden = true
        summaryHeading.text = "Summary"
        summaryHeading.accessibilityTraits = .header
        let sparkle = UIImageView(image: DesignSystem.icon("sparkles", pointSize: 13, weight: .semibold))
        sparkle.setContentHuggingPriority(.required, for: .horizontal)
        let top = UIStackView(arrangedSubviews: [sparkle, summaryHeading])
        top.spacing = 6
        summaryText.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [top, summaryText])
        stack.axis = .vertical
        stack.spacing = 10
        summaryCard.addManaged(stack)
        stack.pinEdges(to: summaryCard, insets: UIEdgeInsets(top: 14, left: 16, bottom: 16, right: 16))
        header.addArrangedSubview(summaryCard)
    }

    private func buildFooter() {
        footer.axis = .vertical
        footer.spacing = 18
        footerNote.numberOfLines = 0
        engagementRow.distribution = .equalSpacing
        engagementRow.alignment = .center
        let kinds: [(String, String, String)] = [
            ("reply", "bubble.left", "Replies"), ("repost", "arrow.2.squarepath", "Repost"),
            ("like", "heart", "Like"), ("bookmark", "bookmark", "Bookmark"), ("share", "square.and.arrow.up", "Share"),
        ]
        for (id, symbol, label) in kinds {
            var config = UIButton.Configuration.plain()
            config.image = DesignSystem.icon(symbol, pointSize: 17)
            config.imagePadding = 6
            config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 8, bottom: 10, trailing: 8)
            let button = UIButton(configuration: config)
            button.accessibilityLabel = label
            button.addAction(UIAction { [weak self] _ in self?.engagementTapped(id) }, for: .touchUpInside)
            engagementButtons[id] = button
            engagementRow.addArrangedSubview(button)
        }
        var conversation = UIButton.Configuration.unragerGlass()
        conversation.title = "Read the conversation"
        conversation.image = DesignSystem.icon("text.bubble", pointSize: 15)
        conversation.imagePadding = 8
        conversation.cornerStyle = .capsule
        conversationButton.configuration = conversation
        conversationButton.addAction(UIAction { [weak self] _ in self?.openConversation() }, for: .touchUpInside)
        let rule = UIView()
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        rule.tag = Self.ruleTag
        footer.addArrangedSubview(rule)
        footer.addArrangedSubview(footerNote)
        footer.addArrangedSubview(engagementRow)
        footer.addArrangedSubview(conversationButton)
        footer.isHidden = true
    }

    private static let ruleTag = 7_701

    private func buildProgress() {
        progressTrack.isUserInteractionEnabled = false
        progressTrack.isAccessibilityElement = false
        view.addManaged(progressTrack)
        progressTrack.addManaged(progressFill)
        NSLayoutConstraint.activate([
            progressTrack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            progressTrack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progressTrack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progressTrack.heightAnchor.constraint(equalToConstant: 2.5),
            progressFill.leadingAnchor.constraint(equalTo: progressTrack.leadingAnchor),
            progressFill.trailingAnchor.constraint(equalTo: progressTrack.trailingAnchor),
            progressFill.topAnchor.constraint(equalTo: progressTrack.topAnchor),
            progressFill.bottomAnchor.constraint(equalTo: progressTrack.bottomAnchor),
        ])
        progressTrack.alpha = 0
    }

    private func buildBackToStart() {
        var config = UIButton.Configuration.unragerGlass()
        config.title = "Start from the top"
        config.image = DesignSystem.icon("arrow.up", pointSize: 13, weight: .semibold)
        config.imagePadding = 6
        config.cornerStyle = .capsule
        backToStart.configuration = config
        backToStart.alpha = 0
        backToStart.isHidden = true
        backToStart.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.scroll.setContentOffset(CGPoint(x: 0, y: -self.scroll.adjustedContentInset.top), animated: true)
            self.hideBackToStart()
        }, for: .touchUpInside)
        view.addManaged(backToStart)
        NSLayoutConstraint.activate([
            backToStart.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            backToStart.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
        ])
    }

    private func configureBarItems() {
        let text = UIBarButtonItem(image: DesignSystem.icon("textformat.size"), primaryAction: UIAction { [weak self] _ in
            self?.presentTextSettings()
        })
        text.accessibilityLabel = "Text settings"
        let more = UIBarButtonItem(title: nil, image: DesignSystem.icon("ellipsis"), primaryAction: nil, menu: UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.moreMenuItems() ?? [])
            },
        ]))
        more.accessibilityLabel = "More"
        navigationItem.rightBarButtonItems = [text, more]
    }

    private func moreMenuItems() -> [UIMenuElement] {
        guard let tweet else { return [] }
        return [
            UIAction(title: "Summary", image: DesignSystem.icon("sparkles")) { [weak self] _ in
                self?.openSummary()
            },
            UIAction(title: "Read the conversation", image: DesignSystem.icon("text.bubble")) { [weak self] _ in
                self?.openConversation()
            },
            UIMenu(options: .displayInline, children: [
                UIAction(title: "Share…", image: DesignSystem.icon("square.and.arrow.up")) { [weak self] _ in
                    self?.shareTweet(tweet)
                },
                UIAction(title: "Copy link", image: DesignSystem.icon("link")) { _ in
                    UIPasteboard.general.string = Self.articleURL(for: tweet).absoluteString
                },
                UIAction(title: "Open in X", image: DesignSystem.icon("safari")) { _ in
                    UIApplication.shared.open(Self.articleURL(for: tweet))
                },
            ]),
        ]
    }

    /// The article's own address on X: `x.com/<handle>/article/<post id>`.
    static func articleURL(for tweet: Tweet) -> URL {
        URL(string: "https://x.com/\(tweet.author.handle)/article/\(tweet.restID)")
            ?? URL(string: tweet.url) ?? URL(fileURLWithPath: "/")
    }

    // MARK: - Loading

    private func load() {
        Task { [weak self] in
            guard let self else { return }
            do {
                let view = try await AppEnvironment.shared.api.article(tweetID: self.tweetID)
                self.tweet = view.tweet
                self.article = view.article
                self.showArticle()
            } catch {
                AppLogger.shared.warn("article \(self.tweetID) failed: \(error)", category: .timeline)
                self.showFailure(error)
            }
        }
    }

    /// Fills the header from the post in hand (a card's title and cover)
    /// before the body arrives.
    private func showPreview() {
        guard let tweet else { return }
        fillAuthor(tweet)
        if let card = tweet.media.first(where: { if case .article = $0.kind { return true } else { return false } }),
           case let .article(_, title, _) = card.kind {
            setTitle(title)
            setCover(url: URL(string: card.url), ratio: nil)
        }
    }

    private func showLoading() {
        guard article == nil else { return }
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let lines = UIStackView()
        lines.axis = .vertical
        lines.spacing = 12
        for (index, fraction) in [1.0, 0.94, 0.98, 0.6, 0, 1.0, 0.9, 0.96, 0.72].enumerated() {
            let bar = UIView()
            bar.layer.cornerRadius = 6
            bar.backgroundColor = fraction == 0 ? .clear : palette.surface
            bar.heightAnchor.constraint(equalToConstant: 14).isActive = true
            let holder = UIView()
            holder.addManaged(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                bar.topAnchor.constraint(equalTo: holder.topAnchor),
                bar.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
                bar.widthAnchor.constraint(equalTo: holder.widthAnchor, multiplier: max(fraction, 0.01)),
            ])
            holder.tag = index
            lines.addArrangedSubview(holder)
        }
        lines.isAccessibilityElement = true
        lines.accessibilityLabel = "Loading the article"
        body.addArrangedSubview(lines)
        if !UIAccessibility.isReduceMotionEnabled {
            lines.alpha = 0.55
            UIView.animate(withDuration: 0.9, delay: 0, options: [.autoreverse, .repeat, .allowUserInteraction]) {
                lines.alpha = 1
            }
        }
        if tweet == nil { setTitle(" ") }
    }

    private func showFailure(_ error: any Error) {
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let known = article != nil || (tweet?.media.contains { if case .article = $0.kind { true } else { false } } ?? false)
        header.isHidden = !known
        if !known { cover.superview?.isHidden = true }
        let notice = EmptyStateView()
        notice.show(symbol: "exclamationmark.triangle", title: "Couldn't open this article",
                    subtitle: error.localizedDescription, showRetry: true)
        notice.heightAnchor.constraint(greaterThanOrEqualToConstant: 250).isActive = true
        notice.onRetry = { [weak self] in
            self?.header.isHidden = false
            self?.cover.superview?.isHidden = false
            self?.showLoading()
            self?.load()
        }
        var open = UIButton.Configuration.plain()
        open.title = "Open in X"
        let openButton = UIButton(configuration: open)
        openButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let url = self.tweet.map(Self.articleURL(for:)) ?? URL(string: "https://x.com/i/status/\(self.tweetID)")
            if let url { UIApplication.shared.open(url) }
        }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [notice, openButton])
        stack.axis = .vertical
        stack.spacing = DesignSystem.Spacing.xs
        body.addArrangedSubview(stack)
    }

    private func showArticle() {
        guard let tweet, let article else { return }
        fillAuthor(tweet)
        setTitle(article.title)
        setCover(url: article.cover.flatMap { URL(string: $0.url) }, ratio: article.cover?.aspectRatio)
        buildBody(article.blocks)
        footer.isHidden = false
        if let summary = Self.summaries[article.id] { summaryState = .done(summary) }
        restyle(keepingPlace: false)
        renderEngagement()
        onDockChange?()
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .screenChanged, argument: titleLabel)
        }
        #if DEBUG
        runDebugSteps()
        #endif
    }

    #if DEBUG
    private func runDebugSteps() {
        for step in debugSteps {
            let pair = step.split(separator: "=", maxSplits: 1).map(String.init)
            switch (pair.first, pair.count > 1 ? pair[1] : nil) {
            case let ("theme", value?): settings.theme = .init(rawValue: value) ?? settings.theme
            case let ("font", value?): settings.typeface = .init(rawValue: value) ?? settings.typeface
            case let ("size", value?): settings.scale = Double(value) ?? settings.scale
            default: continue
            }
        }
        settings = settings.normalized()
        restyle(keepingPlace: false)
        for step in debugSteps {
            if step == "summary" { openSummary() }
            if step == "settings" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.presentTextSettings() }
            }
            if step.hasPrefix("scroll="), let points = Double(step.dropFirst(7)) {
                restoredPosition = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let end = self.scroll.contentSize.height - self.scroll.bounds.height
                        + self.scroll.adjustedContentInset.bottom
                    self.scroll.contentOffset.y = min(CGFloat(points) - self.scroll.adjustedContentInset.top, end)
                }
            }
        }
    }
    #endif

    private func fillAuthor(_ tweet: Tweet) {
        if let url = tweet.author.avatarURL.flatMap(URL.init(string:)), AppSettings.imagesEnabled {
            avatar.load(url: url, targetSize: CGSize(width: 40, height: 40))
        }
        authorRow.accessibilityLabel = "\(tweet.author.name), @\(tweet.author.handle). Opens the profile."
        restyleAuthor()
    }

    private func setTitle(_ title: String) {
        titleLabel.text = title
        restyleTitle()
    }

    private var coverRatio: CGFloat = 0.5625

    /// Shows the cover at its own shape, kept between a letterbox and a
    /// square so neither a sliver nor a wall greets the reader.
    private func setCover(url: URL?, ratio: Double?) {
        guard AppSettings.imagesEnabled, let url else {
            cover.superview?.isHidden = true
            return
        }
        cover.superview?.isHidden = false
        coverRatio = min(max(CGFloat(ratio ?? 0.5625), 0.4), 0.8)
        let width = max(view.clearWidth, 320)
        cover.load(url: url, targetSize: CGSize(width: width, height: width * coverRatio))
        updateCoverHeight()
    }

    private func updateCoverHeight() {
        coverHeight?.constant = column.bounds.width * coverRatio
    }

    // MARK: - Body

    /// Lays out the blocks: runs of prose share one text view (up to
    /// `flowLimit` blocks, so a very long article isn't one enormous view),
    /// and pictures, posts, quotes, code, tables and breaks get their own.
    private func buildBody(_ blocks: [ArticleBlock]) {
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        blockViews = []
        var run: [ArticleBlock] = []
        let actions = blockActions()
        for block in blocks {
            if !block.isProse { appendFlow(&run) }
            switch block {
            case .paragraph, .heading, .listItem:
                run.append(block)
                if run.count >= Self.flowLimit { appendFlow(&run) }
            case let .quote(text):
                let quote = ArticleQuoteView()
                quote.flow.onLink = { [weak self] url in self?.openLink(url) }
                blockViews.append(([.quote(text)], quote))
            case let .media(items, caption):
                guard !items.isEmpty, AppSettings.imagesEnabled else { continue }
                blockViews.append(([block], ArticleMediaView(items: items, caption: caption, actions: actions)))
            case let .post(id, tweet):
                blockViews.append(([block], ArticlePostView(tweetID: id, tweet: tweet, actions: actions)))
            case let .code(language, code):
                blockViews.append(([block], ArticleCodeView(language: language, code: code)))
            case let .table(header, rows):
                blockViews.append(([block], ArticleTableView(header: header, rows: rows)))
            case .divider:
                blockViews.append(([block], ArticleDividerView()))
            }
        }
        appendFlow(&run)
        blockViews.forEach { body.addArrangedSubview($0.view) }
    }

    /// Ends the current run of prose as one text view.
    private func appendFlow(_ run: inout [ArticleBlock]) {
        guard !run.isEmpty else { return }
        let flow = ArticleFlowView()
        flow.onLink = { [weak self] url in self?.openLink(url) }
        blockViews.append((run, flow))
        run = []
    }

    private static let flowLimit = 40

    private func blockActions() -> ArticleBlockActions {
        ArticleBlockActions(
            openLink: { [weak self] url in self?.openLink(url) },
            openPost: { [weak self] id in
                self?.navigationController?.pushViewController(ThreadViewController(tweetID: id), animated: true)
            },
            openImage: { [weak self] media, source in
                self?.present(ArticleImageViewer(media: media, placeholder: source.image), animated: true)
            },
            playVideo: { [weak self] media in
                guard let url = media.videoURL.flatMap(URL.init(string:)) else { return }
                self?.presentFullScreenVideo(url, isGIF: media.isGIF)
            })
    }

    /// Sets every view in the current size, typeface and colours. With
    /// `keepingPlace`, the line at the top of the screen stays there.
    private func restyle(keepingPlace: Bool) {
        let anchor = keepingPlace ? readingAnchor() : nil
        applyTheme()
        restyleAuthor()
        restyleTitle()
        restyleSummary()
        let body = typography.body
        let spacing = round(body.pointSize * 0.9)
        self.body.spacing = spacing
        for (index, entry) in blockViews.enumerated() {
            switch entry.view {
            case let flow as ArticleFlowView:
                flow.attributedText = flowText(entry.block)
                flow.linkTextAttributes = [.foregroundColor: palette.accent]
                let opensWithHeading = if case .heading = entry.block.first { true } else { false }
                if index > 0, opensWithHeading {
                    self.body.setCustomSpacing(spacing + round(body.pointSize * 0.6), after: blockViews[index - 1].view)
                }
            case let quote as ArticleQuoteView:
                if case let .quote(text) = entry.block.first {
                    let styled = ArticleTextBuilder.styled(text, font: typography.quote, palette: palette)
                    styled.addAttribute(.paragraphStyle, value: bodyParagraph(), range: NSRange(location: 0, length: styled.length))
                    quote.apply(text: styled, palette: palette)
                }
            case let media as ArticleMediaView:
                media.apply(typography: typography, palette: palette, width: laidOutWidth)
            case let code as ArticleCodeView:
                code.apply(typography: typography, palette: palette)
            case let table as ArticleTableView:
                table.apply(typography: typography, palette: palette)
            case let divider as ArticleDividerView:
                divider.apply(palette: palette, typography: typography)
            case let post as ArticlePostView:
                post.refreshFonts()
                post.apply(width: laidOutWidth)
            default:
                break
            }
        }
        restyleFooter()
        view.layoutIfNeeded()
        if let anchor { restore(anchor) }
        updateScrollEffects()
    }

    private func bodyParagraph() -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = ArticleTypography.lineHeightMultiple
        style.paragraphSpacing = round(typography.body.pointSize * 0.9)
        return style
    }

    /// A run of prose as one attributed string: paragraphs with book-like
    /// leading and spacing, headings tighter and set apart above, list
    /// entries with hanging markers and close spacing inside a list.
    private func flowText(_ blocks: [ArticleBlock]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let typography = typography
        let bodyFont = typography.body
        for (index, block) in blocks.enumerated() {
            let isLast = index == blocks.count - 1
            let piece: NSMutableAttributedString
            let style: NSMutableParagraphStyle
            switch block {
            case let .paragraph(text):
                piece = ArticleTextBuilder.styled(text, font: bodyFont, palette: palette)
                style = bodyParagraph()
            case let .heading(level, text):
                let font = typography.heading(level)
                piece = ArticleTextBuilder.styled(text, font: font, palette: palette)
                piece.addAttribute(.accessibilityTextHeadingLevel, value: level, range: NSRange(location: 0, length: piece.length))
                style = NSMutableParagraphStyle()
                style.lineHeightMultiple = 1.1
                style.paragraphSpacingBefore = index == 0 ? 0 : round(font.pointSize * 0.75)
                style.paragraphSpacing = round(font.pointSize * 0.4)
            case let .listItem(ordered, depth, number, text):
                let item = ArticleTextBuilder.styled(text, font: bodyFont, palette: palette)
                let marker = ArticleTextBuilder.listMarker(ordered: ordered, depth: depth, number: number)
                piece = NSMutableAttributedString(string: "\t\(marker)\t", attributes: [
                    .font: ordered ? UIFont.monospacedDigitSystemFont(ofSize: bodyFont.pointSize, weight: .semibold) : bodyFont,
                    .foregroundColor: ordered ? palette.text : palette.secondary,
                ])
                piece.append(item)
                style = ArticleTextBuilder.listParagraph(depth: depth, base: bodyParagraph())
                let nextIsList = !isLast && { if case .listItem = blocks[index + 1] { true } else { false } }()
                style.paragraphSpacing = nextIsList ? round(bodyFont.pointSize * 0.4) : round(bodyFont.pointSize * 0.9)
            default:
                continue
            }
            if isLast { style.paragraphSpacing = 0 }
            if !isLast { piece.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont])) }
            piece.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: piece.length))
            out.append(piece)
        }
        return out
    }

    private func applyWidths() {
        updateCoverHeight()
        for entry in blockViews {
            if let media = entry.view as? ArticleMediaView {
                media.apply(typography: typography, palette: palette, width: laidOutWidth)
            } else if let post = entry.view as? ArticlePostView {
                post.apply(width: laidOutWidth - 40)
            }
        }
    }

    private func applyTheme() {
        let palette = palette
        view.overrideUserInterfaceStyle = palette.interfaceStyle
        view.backgroundColor = palette.background
        scroll.backgroundColor = palette.background
        cover.placeholderColor = palette.surface
        progressFill.backgroundColor = palette.accent
        progressTrack.backgroundColor = palette.rule.withAlphaComponent(0.4)
        summaryChip.tintColor = palette.accent
        footer.viewWithTag(Self.ruleTag)?.backgroundColor = palette.rule
        navigationController?.navigationBar.tintColor = settings.theme == .auto ? nil : palette.accent
    }

    private func restyleAuthor() {
        guard let tweet else { return }
        let name = NSMutableAttributedString(string: tweet.author.name, attributes: [
            .font: typography.byline, .foregroundColor: palette.text,
        ])
        if tweet.author.verified {
            let seal = NSTextAttachment(image: DesignSystem.icon("checkmark.seal.fill", pointSize: 13)?
                .withTintColor(DesignSystem.Color.verified, renderingMode: .alwaysOriginal) ?? UIImage())
            name.append(NSAttributedString(string: " "))
            name.append(NSAttributedString(attachment: seal))
        }
        authorName.attributedText = name
        let date = article?.publishedAt ?? tweet.createdAt
        authorDetail.text = "@\(tweet.author.handle) · \(Format.relativeTime(date))"
        authorDetail.font = typography.meta
        authorDetail.textColor = palette.secondary
    }

    private func restyleTitle() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.05
        titleLabel.attributedText = NSAttributedString(string: titleLabel.text ?? "", attributes: [
            .font: typography.title, .foregroundColor: palette.text, .paragraphStyle: paragraph,
        ])
        guard let article else {
            metaLabel.text = nil
            summaryChip.isHidden = true
            return
        }
        metaLabel.font = typography.meta
        metaLabel.textColor = palette.secondary
        metaLabel.text = "\(article.readingMinutes) min read"
        metaLabel.accessibilityLabel = "\(article.readingMinutes) minute read"
        summaryChip.isHidden = false
    }

    private func restyleFooter() {
        guard let tweet, let article else { return }
        footerNote.font = typography.caption
        footerNote.textColor = palette.secondary
        var parts: [String] = []
        if let published = article.publishedAt { parts.append("Published \(Format.absoluteTime(published))") }
        if let edited = article.modifiedAt { parts.append("Edited \(Format.relativeTime(edited))") }
        if let views = tweet.viewCount { parts.append("\(Format.count(views)) views") }
        footerNote.text = parts.joined(separator: " · ")
        var conversation = conversationButton.configuration
        conversation?.baseForegroundColor = palette.text
        conversationButton.configuration = conversation
        renderEngagement()
    }

    // MARK: - Engagement

    private func renderEngagement() {
        guard let tweet else { return }
        let liked = pendingEngagement[.like] ?? tweet.favorited
        let reposted = pendingEngagement[.repost] ?? tweet.retweeted
        let bookmarked = pendingEngagement[.bookmark] ?? tweet.bookmarked
        let adjust = { (base: Int, was: Bool, now: Bool) in max(0, base + (now == was ? 0 : (now ? 1 : -1))) }
        set("reply", symbol: "bubble.left", count: tweet.replyCount, on: false, tint: palette.secondary)
        set("repost", symbol: "arrow.2.squarepath", count: adjust(tweet.retweetCount, tweet.retweeted, reposted),
            on: reposted, tint: DesignSystem.Color.retweet)
        set("like", symbol: liked ? "heart.fill" : "heart", count: adjust(tweet.likeCount, tweet.favorited, liked),
            on: liked, tint: DesignSystem.Color.like)
        set("bookmark", symbol: bookmarked ? "bookmark.fill" : "bookmark",
            count: adjust(tweet.bookmarkCount, tweet.bookmarked, bookmarked), on: bookmarked, tint: palette.accent)
        set("share", symbol: "square.and.arrow.up", count: nil, on: false, tint: palette.secondary)
    }

    private func set(_ id: String, symbol: String, count: Int?, on: Bool, tint: UIColor) {
        guard let button = engagementButtons[id] else { return }
        var config = button.configuration
        config?.image = DesignSystem.icon(symbol, pointSize: 17, weight: on ? .semibold : .regular)
        config?.baseForegroundColor = on ? tint : palette.secondary
        if let count, count > 0 {
            config?.attributedTitle = AttributedString(Format.count(count), attributes: AttributeContainer([
                .font: DesignSystem.Typography.metric(),
            ]))
        } else {
            config?.attributedTitle = nil
        }
        button.configuration = config
        button.accessibilityValue = count.map { "\($0)" }
        button.accessibilityTraits = on ? [.button, .selected] : .button
    }

    private func engagementTapped(_ id: String) {
        guard let tweet else { return }
        switch id {
        case "reply": openConversation()
        case "repost": toggleRetweet(tweet, cell: nil)
        case "like": toggleLike(tweet, cell: nil)
        case "bookmark": toggleBookmark(tweet, cell: nil)
        default: shareArticle(from: engagementButtons[id])
        }
    }

    private func toggle(_ kind: Engagement.Kind, _ transform: @escaping (Tweet, Bool) -> Tweet?) {
        guard let tweet else { return }
        let current: Bool = switch kind {
        case .like: tweet.favorited
        case .repost: tweet.retweeted
        case .bookmark: tweet.bookmarked
        }
        pendingEngagement[kind] = !(pendingEngagement[kind] ?? current)
        if pendingEngagement[kind] == true, kind == .like { Haptics.success() } else { Haptics.selection() }
        renderEngagement()
        onDockChange?()
        Engagement.toggle(kind, tweet: tweet, cell: nil, host: self) { [weak self] on in
            guard let self, let current = self.tweet else { return }
            self.tweet = transform(current, on) ?? current
        }
    }

    @objc private func engagementSettled(_ note: Notification) {
        guard note.object as? String == tweetID else { return }
        pendingEngagement.removeAll()
        renderEngagement()
        onDockChange?()
    }

    func tweetCell(for tweet: Tweet) -> TweetCell? { nil }

    func toggleLike(_ tweet: Tweet, cell: TweetCell?) {
        toggle(.like) { $0.togglingLike(to: $1) }
    }

    func toggleRetweet(_ tweet: Tweet, cell: TweetCell?) {
        toggle(.repost) { $0.togglingRetweet(to: $1) }
    }

    func toggleBookmark(_ tweet: Tweet, cell: TweetCell?) {
        toggle(.bookmark) { $0.togglingBookmark(to: $1) }
    }

    func presentQuote(_ tweet: Tweet) {
        present(UINavigationController.sheet(rootViewController: ComposeViewController(mode: .quote(of: tweet))),
                animated: true)
    }

    func askMenu(for tweet: Tweet) -> UIMenu { UIMenu(children: []) }

    private func shareArticle(from source: UIView?) {
        guard let tweet else { return }
        let activity = UIActivityViewController(activityItems: [Self.articleURL(for: tweet)], applicationActivities: nil)
        activity.popoverPresentationController?.sourceView = source ?? view
        present(activity, animated: true)
    }

    // MARK: - Dock

    func dockActions() -> [DetailDock.Action] {
        guard let tweet else { return [] }
        let liked = pendingEngagement[.like] ?? tweet.favorited
        let bookmarked = pendingEngagement[.bookmark] ?? tweet.bookmarked
        return [
            DetailDock.Action(id: "text", symbol: "textformat.size", title: "Text settings") { [weak self] in
                self?.presentTextSettings()
            },
            DetailDock.Action(id: "reply", symbol: "bubble.left", title: "Conversation") { [weak self] in
                self?.openConversation()
            },
            DetailDock.Action(id: "like", symbol: "heart", title: liked ? "Unlike" : "Like", isOn: liked,
                              onSymbol: "heart.fill", onTint: DesignSystem.Color.like) { [weak self] in
                guard let self, let tweet = self.tweet else { return }
                self.toggleLike(tweet, cell: nil)
            },
            DetailDock.Action(id: "bookmark", symbol: "bookmark", title: bookmarked ? "Remove bookmark" : "Bookmark",
                              isOn: bookmarked, onSymbol: "bookmark.fill", onTint: DesignSystem.Color.accent) { [weak self] in
                guard let self, let tweet = self.tweet else { return }
                self.toggleBookmark(tweet, cell: nil)
            },
            DetailDock.Action(id: "share", symbol: "square.and.arrow.up", title: "Share") { [weak self] in
                self?.shareArticle(from: nil)
            },
        ]
    }

    // MARK: - Summary

    private func toggleSummary() {
        if case .closed = summaryState { openSummary() } else { closeSummary() }
    }

    private func openSummary() {
        guard let article else { return }
        Haptics.selection()
        if let cached = Self.summaries[article.id] {
            summaryState = .done(cached)
            restyleSummary(animated: true)
            return
        }
        if case .streaming = summaryState { return }
        summaryState = .streaming("")
        restyleSummary(animated: true)
        summaryTask?.cancel()
        let id = tweetID
        let articleID = article.id
        summaryTask = Task { [weak self] in
            var text = ""
            do {
                for try await event in AppEnvironment.shared.api.articleSummaryStream(tweetID: id) {
                    if event.done { break }
                    text += event.token
                    guard let self, !Task.isCancelled else { return }
                    self.summaryState = .streaming(text)
                    self.restyleSummary()
                }
                guard let self, !Task.isCancelled else { return }
                let finished = text.trimmingCharacters(in: .whitespacesAndNewlines)
                Self.summaries[articleID] = finished
                self.summaryState = .done(finished)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.summaryState = .failed(error.localizedDescription)
            }
            self?.restyleSummary()
        }
    }

    private func closeSummary() {
        summaryTask?.cancel()
        summaryTask = nil
        summaryState = .closed
        restyleSummary(animated: true)
    }

    private func restyleSummary(animated: Bool = false) {
        summaryCard.backgroundColor = palette.surface
        summaryHeading.font = typography.font(size: 15, weight: .semibold, design: .standard)
        summaryHeading.textColor = palette.text
        summaryCard.tintColor = palette.accent
        let open: Bool
        switch summaryState {
        case .closed:
            open = false
        case let .streaming(text):
            open = true
            summaryText.attributedText = summaryBody(text.isEmpty ? "Reading the article…" : text, muted: text.isEmpty)
        case let .done(text):
            open = true
            summaryText.attributedText = summaryBody(text, muted: false)
        case let .failed(message):
            open = true
            summaryText.attributedText = summaryBody("Couldn't summarise this article. \(message)", muted: true)
        }
        var chip = summaryChip.configuration
        let ink = open ? palette.accent : palette.text
        chip?.baseForegroundColor = ink
        chip?.image = DesignSystem.icon("sparkles", pointSize: 12, weight: .semibold)?
            .withTintColor(ink, renderingMode: .alwaysOriginal)
        summaryChip.configuration = chip
        summaryChip.accessibilityTraits = open ? [.button, .selected] : .button
        guard summaryCard.isHidden == open else { return }
        let change = { self.summaryCard.isHidden = !open; self.summaryCard.alpha = open ? 1 : 0 }
        if animated, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(springDuration: 0.4, bounce: 0.15) {
                change()
                self.view.layoutIfNeeded()
            }
        } else {
            change()
        }
    }

    /// The summary with each `- ` line set as a bullet with a hanging indent.
    private func summaryBody(_ text: String, muted: Bool) -> NSAttributedString {
        let font = typography.font(size: 16, design: .standard)
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.2
        style.paragraphSpacing = 6
        style.headIndent = 16
        style.tabStops = [NSTextTab(textAlignment: .natural, location: 16)]
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for marker in ["- ", "* ", "• "] where trimmed.hasPrefix(marker) {
                return "•\t" + trimmed.dropFirst(marker.count)
            }
            return trimmed
        }
        return NSAttributedString(string: lines.joined(separator: "\n"), attributes: [
            .font: font, .foregroundColor: muted ? palette.secondary : palette.text, .paragraphStyle: style,
        ])
    }

    // MARK: - Settings

    private func presentTextSettings() {
        ArticleTextSettingsViewController.present(over: self, settings: settings) { [weak self] next in
            guard let self else { return }
            self.settings = next
            self.restyle(keepingPlace: true)
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(title: "Bigger text", action: #selector(biggerText), input: "+", modifierFlags: .command),
            UIKeyCommand(title: "Smaller text", action: #selector(smallerText), input: "-", modifierFlags: .command),
            UIKeyCommand(title: "Page down", action: #selector(pageDown), input: " "),
            UIKeyCommand(title: "Page up", action: #selector(pageUp), input: " ", modifierFlags: .shift),
        ]
    }

    @objc private func biggerText() { stepText(by: ArticleReaderSettings.scaleStep) }
    @objc private func smallerText() { stepText(by: -ArticleReaderSettings.scaleStep) }

    private func stepText(by delta: Double) {
        var next = settings
        next.scale += delta
        next = next.normalized()
        guard next != settings else { return }
        settings = next
        ArticleReaderSettings.saved = next
        restyle(keepingPlace: true)
    }

    @objc private func pageDown() { page(by: 1) }
    @objc private func pageUp() { page(by: -1) }

    private func page(by direction: CGFloat) {
        let visible = scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom
        let top = -scroll.adjustedContentInset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let target = min(max(scroll.contentOffset.y + direction * visible * 0.9, top), bottom)
        scroll.setContentOffset(CGPoint(x: 0, y: target), animated: true)
    }

    // MARK: - Navigation

    private func openAuthor() {
        guard let tweet else { return }
        navigationController?.pushViewController(ProfileViewController(handle: tweet.author.handle), animated: true)
    }

    private func openConversation() {
        navigationController?.pushViewController(ThreadViewController(tweetID: tweetID), animated: true)
    }

    @objc private func coverTapped() {
        guard let cover = article?.cover else { return }
        present(ArticleImageViewer(media: cover, placeholder: self.cover.image), animated: true)
    }

    // MARK: - Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateScrollEffects()
        if scrollView.isTracking { hideBackToStart() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { savePosition() }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { savePosition() }
    }

    /// The fraction of the body read so far: 0 with its top at the top of
    /// the screen, 1 with its end in view.
    private var readFraction: CGFloat {
        guard article != nil else { return 0 }
        let top = -scroll.adjustedContentInset.top
        let end = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        guard end > top else { return 1 }
        return min(max((scroll.contentOffset.y - top) / (end - top), 0), 1)
    }

    /// The progress line's fill grown from the leading edge to `fraction` of
    /// `width`. Scaling keeps the centre fixed, so the fill is shifted back by
    /// half of what it loses; a changed anchor point would fight Auto Layout.
    static func progressTransform(fraction: CGFloat, width: CGFloat, rightToLeft: Bool) -> CGAffineTransform {
        let scale = min(max(fraction, 0.0001), 1)
        let shift = width * (1 - scale) / 2
        return CGAffineTransform(translationX: rightToLeft ? shift : -shift, y: 0).scaledBy(x: scale, y: 1)
    }

    /// Stretches the cover on a pull past the top, fills the progress line,
    /// and moves the title into the bar once the page's own title is gone.
    private func updateScrollEffects() {
        let pull = -(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        let base = column.bounds.width * coverRatio
        if pull > 0 {
            coverTop?.constant = -pull
            coverHeight?.constant = base + pull
        } else {
            coverTop?.constant = 0
            coverHeight?.constant = base
        }
        let fraction = readFraction
        progressFill.transform = Self.progressTransform(fraction: fraction, width: progressTrack.bounds.width,
                                                        rightToLeft: view.effectiveUserInterfaceLayoutDirection == .rightToLeft)
        let titleGone = titleLabel.convert(titleLabel.bounds, to: view).maxY < view.safeAreaInsets.top
        let showProgress = article != nil && titleGone
        if (progressTrack.alpha > 0) != showProgress {
            UIView.animate(withDuration: 0.2) { self.progressTrack.alpha = showProgress ? 1 : 0 }
        }
        if titleGone, let article {
            if navigationItem.title != article.title { navigationItem.title = article.title }
            let left = Int((Double(article.readingMinutes) * Double(1 - fraction)).rounded(.up))
            let subtitle = fraction > 0.985 ? "Finished" : (left <= 1 ? "Less than a minute left" : "\(left) min left")
            if navigationItem.secondLine != subtitle { navigationItem.secondLine = subtitle }
        } else if navigationItem.title != nil {
            navigationItem.title = nil
            navigationItem.secondLine = nil
        }
    }

    private func savePosition() {
        guard let article, restoredPosition else { return }
        ArticleReadingPositions.save(Double(readFraction), for: article.id)
    }

    /// Once the body is laid out, scrolls back to where the reader left this
    /// article (unless they had barely started or had finished it), and
    /// offers the way back to the top for a few seconds.
    private func restorePositionIfNeeded() {
        guard !restoredPosition, let article, !blockViews.isEmpty, scroll.contentSize.height > scroll.bounds.height else { return }
        restoredPosition = true
        guard let fraction = ArticleReadingPositions.fraction(for: article.id), fraction > 0.04, fraction < 0.97 else { return }
        let top = -scroll.adjustedContentInset.top
        let end = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        scroll.contentOffset = CGPoint(x: 0, y: top + (end - top) * CGFloat(fraction))
        showBackToStart()
    }

    private func showBackToStart() {
        backToStart.isHidden = false
        UIView.animate(springDuration: 0.4, bounce: 0.2) { self.backToStart.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.hideBackToStart() }
    }

    private func hideBackToStart() {
        guard !backToStart.isHidden else { return }
        UIView.animate(withDuration: 0.25, animations: { self.backToStart.alpha = 0 }) { _ in
            if self.backToStart.alpha == 0 { self.backToStart.isHidden = true }
        }
    }

    /// The view at the top of the screen and how far down it the screen's top
    /// is, as a fraction of its height, so a restyle can put it back.
    private func readingAnchor() -> (UIView, CGFloat)? {
        let visibleTop = scroll.contentOffset.y + scroll.adjustedContentInset.top
        guard visibleTop > 1 else { return nil }
        for entry in blockViews {
            let frame = entry.view.convert(entry.view.bounds, to: scroll)
            if frame.maxY > visibleTop, frame.height > 0 {
                return (entry.view, (visibleTop - frame.minY) / frame.height)
            }
        }
        return nil
    }

    private func restore(_ anchor: (UIView, CGFloat)) {
        let frame = anchor.0.convert(anchor.0.bounds, to: scroll)
        let y = frame.minY + anchor.1 * frame.height - scroll.adjustedContentInset.top
        let top = -scroll.adjustedContentInset.top
        let end = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        scroll.contentOffset = CGPoint(x: 0, y: min(max(y, top), max(end, top)))
    }
}

private extension ArticleBlock {
    /// Paragraphs, headings and list entries: what shares a text view.
    var isProse: Bool {
        switch self {
        case .paragraph, .heading, .listItem: true
        default: false
        }
    }
}
