import UIKit

/// The list under the search field before a search runs: what the typed text
/// can lead to, and the recent searches. A recent search runs again on a tap,
/// goes back into the field from its arrow to be added to, and is forgotten on
/// a swipe.
final class SearchSuggestionsView: UIView {
    private enum Section: Hashable, Sendable {
        case typed, recent
    }

    var onChoose: ((SearchSuggestion) -> Void)?
    var onRefine: ((String) -> Void)?
    var onForget: ((String) -> Void)?
    var onClear: (() -> Void)?

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, SearchSuggestion>!

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = DesignSystem.Color.background
        configureCollectionView()
        configureDataSource()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.dataSource.reconfigureAllItems()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ rows: [SearchSuggestion]) {
        let recents = rows.filter { if case .recent = $0 { return true } else { return false } }
        let typed = rows.filter { !recents.contains($0) }
        var snapshot = NSDiffableDataSourceSnapshot<Section, SearchSuggestion>()
        if !typed.isEmpty {
            snapshot.appendSections([.typed])
            snapshot.appendItems(typed, toSection: .typed)
        }
        if !recents.isEmpty {
            snapshot.appendSections([.recent])
            snapshot.appendItems(recents, toSection: .recent)
        }
        let forgetting = dataSource.snapshot().numberOfItems > snapshot.numberOfItems && typed.isEmpty
        dataSource.apply(snapshot, animatingDifferences: forgetting && window != nil)
    }

    private func configureCollectionView() {
        let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in
            var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
            configuration.backgroundColor = .clear
            configuration.showsSeparators = false
            let section = self?.dataSource?.sectionIdentifier(for: index)
            configuration.headerMode = section == .recent ? .supplementary : .none
            configuration.headerTopPadding = 0
            configuration.trailingSwipeActionsConfigurationProvider = { [weak self] in self?.forgetActions(at: $0) }
            return NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
        }
        collectionView = UICollectionView(frame: bounds, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .onDrag
        collectionView.delegate = self
        addManaged(collectionView)
        collectionView.pinEdges(to: self)
    }

    private func configureDataSource() {
        let row = UICollectionView.CellRegistration<UICollectionViewListCell, SearchSuggestion> {
            [weak self] cell, _, suggestion in
            self?.configure(cell, for: suggestion)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { list, indexPath, suggestion in
            list.dequeueConfiguredReusableCell(using: row, for: indexPath, item: suggestion)
        }
        let header = UICollectionView.SupplementaryRegistration<RecentSearchesHeader>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] header, _, _ in
            header.onClear = { [weak self] in self?.onClear?() }
        }
        dataSource.supplementaryViewProvider = { list, _, indexPath in
            list.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
    }

    private func configure(_ cell: UICollectionViewListCell, for suggestion: SearchSuggestion) {
        var content = UIListContentConfiguration.cell()
        content.textProperties.font = DesignSystem.Typography.body()
        content.textProperties.color = DesignSystem.Color.label
        content.textProperties.numberOfLines = 2
        content.imageProperties.tintColor = DesignSystem.Color.secondaryLabel
        content.imageProperties.reservedLayoutSize = CGSize(width: 24, height: 0)
        content.imageToTextPadding = DesignSystem.Spacing.m
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: DesignSystem.Spacing.m, leading: DesignSystem.Spacing.l,
            bottom: DesignSystem.Spacing.m, trailing: DesignSystem.Spacing.s)
        cell.accessories = []
        cell.accessibilityCustomActions = nil
        switch suggestion {
        case .link:
            content.text = "Open this link"
            content.image = DesignSystem.rowIcon("link")
        case .search(let text):
            content.text = "Search for \u{201C}\(text)\u{201D}"
            content.image = DesignSystem.rowIcon("magnifyingglass")
        case .profile(let handle):
            content.text = "Go to @\(handle)"
            content.image = DesignSystem.rowIcon("person")
        case .recent(let text):
            content.text = text
            content.image = DesignSystem.rowIcon("clock")
            cell.accessories = [.customView(configuration: .init(
                customView: refineButton(for: text), placement: .trailing(), maintainsFixedSize: true))]
            cell.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "Edit before searching") { [weak self] _ in
                    self?.onRefine?(text)
                    return true
                },
            ]
        }
        cell.contentConfiguration = content
    }

    private func refineButton(for text: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(DesignSystem.icon("arrow.up.left", pointSize: 14, weight: .medium), for: .normal)
        button.tintColor = DesignSystem.Color.tertiaryLabel
        button.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        button.contentHorizontalAlignment = .trailing
        button.isAccessibilityElement = false
        button.addPointerHighlight(shape: .capsule)
        button.addAction(UIAction { [weak self] _ in self?.onRefine?(text) }, for: .touchUpInside)
        return button
    }

    private func forgetActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard case .recent(let text)? = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let forget = UIContextualAction(style: .destructive, title: "Remove") { [weak self] _, _, done in
            self?.onForget?(text)
            done(true)
        }
        forget.image = DesignSystem.icon("trash", pointSize: 17)
        return UISwipeActionsConfiguration(actions: [forget])
    }
}

extension SearchSuggestionsView: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let suggestion = dataSource.itemIdentifier(for: indexPath) else { return }
        onChoose?(suggestion)
    }
}

/// "Recent" over the recent searches, with the way to forget them all at its
/// end. Clearing opens a one-item menu, so a stray tap can't lose the list.
private final class RecentSearchesHeader: UICollectionReusableView {
    var onClear: (() -> Void)?
    private let label = UILabel()
    private let clear = UIButton(configuration: .plain())

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.text = "Recent"
        label.accessibilityTraits = .header
        label.adjustsFontForContentSizeCategory = true
        clear.menu = UIMenu(children: [
            UIAction(title: "Clear Recent Searches", image: DesignSystem.icon("trash"),
                     attributes: .destructive) { [weak self] _ in self?.onClear?() },
        ])
        clear.showsMenuAsPrimaryAction = true
        clear.accessibilityLabel = "Clear recent searches"
        clear.setContentCompressionResistancePriority(.required, for: .horizontal)
        clear.setContentHuggingPriority(.required, for: .horizontal)
        addManaged(label)
        addManaged(clear)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DesignSystem.Spacing.l),
            label.trailingAnchor.constraint(lessThanOrEqualTo: clear.leadingAnchor, constant: -DesignSystem.Spacing.s),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: DesignSystem.Spacing.s),
            clear.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DesignSystem.Spacing.xs),
            clear.topAnchor.constraint(equalTo: topAnchor, constant: DesignSystem.Spacing.xs),
            clear.bottomAnchor.constraint(equalTo: bottomAnchor),
            clear.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        applyFonts()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in self.applyFonts() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func applyFonts() {
        label.font = DesignSystem.Typography.name()
        label.textColor = DesignSystem.Color.secondaryLabel
        var configuration = UIButton.Configuration.plain()
        configuration.attributedTitle = AttributedString(
            "Clear", attributes: AttributeContainer([.font: DesignSystem.Typography.handle()]))
        clear.configuration = configuration
    }
}
