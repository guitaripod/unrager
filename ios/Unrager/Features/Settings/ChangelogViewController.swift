import UIKit
import UnragerKit

/// "What's new": the bundled changelog as a list, a version at a time. Each row
/// says what changed in a line and shows the start of the explanation; a tap
/// opens the rest of it. Works offline, as the file ships in the app.
final class ChangelogViewController: UIViewController {
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, Int>!
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private let emptyState = EmptyStateView()
    private var versions: [Changelog.Version] = []
    private var entries: [Int: Changelog.Entry] = [:]
    private var opened: Set<Int> = []

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "What's new"
        view.backgroundColor = DesignSystem.Color.background
        navigationItem.largeTitleDisplayMode = .never
        configureList()

        emptyState.isHidden = true
        view.addManaged(emptyState)
        emptyState.pinEdges(toSafeAreaOf: view)
        loadingIndicator.hidesWhenStopped = true
        view.addManaged(loadingIndicator)
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        loadingIndicator.startAnimating()
        Task { [weak self] in
            let changelog = await Task.detached(priority: .userInitiated) {
                Changelog(markdown: Self.bundledChangelog())
            }.value
            self?.show(changelog)
        }
    }

    private func configureList() {
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.headerMode = .supplementary
        configuration.backgroundColor = .clear
        collectionView = UICollectionView(
            frame: view.bounds, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        view.addManaged(collectionView)
        collectionView.pinEdges(to: makeContentGuide())

        let rows = UICollectionView.CellRegistration<ChangelogEntryCell, Int> { [weak self] cell, _, id in
            guard let self, let entry = self.entries[id] else { return }
            cell.configure(with: entry, isOpen: self.opened.contains(id))
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, indexPath, id in
            view.dequeueConfiguredReusableCell(using: rows, for: indexPath, item: id)
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] cell, _, indexPath in
            guard let self, self.versions.indices.contains(indexPath.section) else { return }
            let version = self.versions[indexPath.section]
            var content = UIListContentConfiguration.groupedHeader()
            content.prefersSideBySideTextAndSecondaryText = true
            content.text = version.number.map { "Version \($0)" } ?? "Newest, in this build"
            content.secondaryText = version.date?.formatted(
                Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt))
            content.secondaryTextProperties.font = DesignSystem.Typography.metric()
            content.secondaryTextProperties.color = DesignSystem.Color.secondaryLabel
            cell.contentConfiguration = content
        }
        dataSource.supplementaryViewProvider = { view, _, indexPath in
            view.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
    }

    private func show(_ changelog: Changelog) {
        loadingIndicator.stopAnimating()
        versions = changelog.versions
        guard !versions.isEmpty else {
            emptyState.show(symbol: "sparkles", title: "Nothing to show",
                            subtitle: "The list of changes isn't part of this build.", showRetry: false)
            return
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
        for (index, version) in versions.enumerated() {
            snapshot.appendSections([index])
            snapshot.appendItems(version.entries.map(\.id), toSection: index)
            for entry in version.entries { entries[entry.id] = entry }
        }
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private nonisolated static func bundledChangelog() -> String {
        guard let url = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            AppLogger.shared.warn("CHANGELOG.md missing from bundle", category: .app)
            return ""
        }
        return text
    }
}

extension ChangelogViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath),
              let cell = collectionView.cellForItem(at: indexPath) as? ChangelogEntryCell, cell.canOpen else { return }
        if opened.remove(id) == nil { opened.insert(id) }
        Haptics.selection()
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems([id])
        dataSource.apply(snapshot, animatingDifferences: !UIAccessibility.isReduceMotionEnabled)
    }
}

/// One change: what it is in bold, then the first lines of why and how, with a
/// chevron when there is more to read.
final class ChangelogEntryCell: UICollectionViewListCell {
    private static let closedLines = 2

    private let claim = UILabel()
    private let details = UILabel()
    private let chevron = UIImageView(image: DesignSystem.icon("chevron.down", pointSize: 12, weight: .semibold))
    private var chevronByClaim: NSLayoutConstraint!
    private var chevronByDetails: NSLayoutConstraint!
    private var isOpen = false
    /// Whether the closed row cuts its explanation short.
    private(set) var canOpen = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        claim.numberOfLines = 0
        details.numberOfLines = Self.closedLines
        chevron.tintColor = DesignSystem.Color.tertiaryLabel
        let words = UIStackView(arrangedSubviews: [claim, details])
        words.axis = .vertical
        words.spacing = DesignSystem.Spacing.xs
        contentView.addManaged(words)
        contentView.addManaged(chevron)
        words.pinEdges(to: contentView, insets: UIEdgeInsets(top: 13, left: 20, bottom: 13, right: 46))
        chevronByClaim = chevron.centerYAnchor.constraint(equalTo: claim.centerYAnchor)
        chevronByDetails = chevron.centerYAnchor.constraint(equalTo: details.centerYAnchor)
        chevron.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -18).isActive = true
        separatorLayoutGuide.leadingAnchor.constraint(equalTo: claim.leadingAnchor).isActive = true
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(with entry: Changelog.Entry, isOpen: Bool) {
        var background = UIBackgroundConfiguration.listCell()
        background.backgroundColor = DesignSystem.Color.elevatedBackground
        backgroundConfiguration = background
        self.isOpen = isOpen
        let bodyFont = DesignSystem.Typography.handle()
        claim.attributedText = entry.claim.map {
            InlineMarkdown.render($0, font: DesignSystem.Typography.rowName(), color: DesignSystem.Color.label)
        }
        claim.isHidden = entry.claim == nil
        chevronByClaim.isActive = false
        chevronByDetails.isActive = false
        (entry.claim == nil ? chevronByDetails : chevronByClaim).isActive = true
        details.attributedText = InlineMarkdown.render(
            entry.details, font: bodyFont,
            color: entry.claim == nil ? DesignSystem.Color.label : DesignSystem.Color.secondaryLabel)
        details.isHidden = entry.details.isEmpty
        details.numberOfLines = isOpen ? 0 : Self.closedLines
        details.lineBreakMode = .byTruncatingTail
        chevron.transform = isOpen ? CGAffineTransform(rotationAngle: .pi) : .identity
        accessibilityLabel = [entry.claim, details.attributedText?.string].compactMap { $0 }.joined(separator: ". ")
        setNeedsLayout()
    }

    /// The chevron shows only where the explanation is longer than the closed
    /// row; its room is kept either way, so the words wrap the same.
    override func layoutSubviews() {
        super.layoutSubviews()
        guard details.bounds.width > 0, !details.isHidden else {
            canOpen = false
            chevron.alpha = 0
            return
        }
        let whole = details.attributedText?.boundingRect(
            with: CGSize(width: details.bounds.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height ?? 0
        let line = details.font.lineHeight
        canOpen = whole > line * (CGFloat(Self.closedLines) + 0.5)
        chevron.alpha = canOpen ? 1 : 0
    }
}

#if DEBUG
extension ChangelogViewController {
    /// Screenshot-QA hook (`UNRAGER_SCREEN=changelog/end`): opens the first
    /// row's explanation.
    func debugOpenFirst() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.collectionView(self.collectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
        }
    }
}
#endif
