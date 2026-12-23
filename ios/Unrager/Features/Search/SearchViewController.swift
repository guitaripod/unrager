import UIKit
import UnragerKit

/// Live search over the feed infrastructure. Typing a query swaps the feed's
/// source to `.search`; the chips over the results switch what kind they are
/// (Top, Latest, People, Photos, Videos). Until a query runs, the screen shows
/// what the typed text can lead to and the persisted recent searches.
final class SearchViewController: FeedViewController {
    private let searchController = UISearchController(searchResultsController: nil)
    private var product: SourceProduct = .top
    private let suggestions = SearchSuggestionsView()
    private let chipBar = LensBarView()

    init() {
        super.init(viewModel: TimelineViewModel(source: .search(query: "", product: .top)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Search"
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = false
        searchController.searchBar.delegate = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = "Search X"
        searchController.searchBar.autocapitalizationType = .none
        if traitCollection.userInterfaceIdiom == .pad {
            navigationItem.preferredSearchBarPlacement = .stacked
        }
        configureSuggestions()
        configureChips()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshSuggestions()
    }

    /// Puts the cursor in the search field (⌘F). Waits a run-loop turn so a
    /// tab that was only just selected is on screen first.
    func focusSearchField() {
        loadViewIfNeeded()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.searchController.isActive = true
            self.searchController.searchBar.becomeFirstResponder()
        }
    }

    /// People results are accounts rather than tweets, so they are listed by
    /// their own screen laid over the feed.
    private var peopleController: PeopleResultsViewController?

    private var typedText: String {
        searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func runSearch() {
        let query = typedText
        guard !query.isEmpty else { return }
        if openPastedLink(in: query) { return }
        ClientSettings.addRecentSearch(query)
        isSuggesting = false
        showResults(for: query)
    }

    /// Asks for the chosen kind of result for `query`.
    private func showResults(for query: String) {
        shownQuery = query
        if product == .people {
            viewModel.updateSource(.search(query: "", product: .top))
            showPeople(for: query)
        } else {
            hidePeople()
            viewModel.updateSource(.search(query: query, product: product))
        }
        refreshSuggestions()
    }

    /// Opens the post or profile a pasted x.com / twitter.com address points
    /// at, instead of searching for the address as text. A bare `@handle` still
    /// searches, so only text with a path in it counts.
    private func openPastedLink(in query: String) -> Bool {
        guard query.contains("/"), let link = XLink.reference(in: query) else { return false }
        switch link {
        case .post(let id):
            navigationController?.pushViewController(ThreadViewController(tweetID: id), animated: true)
        case .profile(let handle):
            navigationController?.pushViewController(ProfileViewController(handle: handle), animated: true)
        case .article(let tweetID):
            navigationController?.pushViewController(ArticleViewController(tweetID: tweetID), animated: true)
        case .web:
            return false
        }
        return true
    }

    // MARK: - Result kinds

    /// The query the results on screen are for, which the field may have moved
    /// on from while it is being edited.
    private var shownQuery = ""

    /// Lays the chips under the search field and gives the lists below the room
    /// they take, so rows start beneath the chips and scroll up behind them.
    private func configureChips() {
        chipBar.veilAbove = 160
        chipBar.onSelect = { [weak self] id in self?.selectProduct(id) }
        view.addManaged(chipBar)
        NSLayoutConstraint.activate([
            chipBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            chipBar.leadingAnchor.constraint(equalTo: contentGuide.leadingAnchor),
            chipBar.trailingAnchor.constraint(equalTo: contentGuide.trailingAnchor),
        ])
        refreshChips()
    }

    private func refreshChips() {
        let chips = isSuggesting ? [] : SourceProduct.allCases.map(\.chip)
        chipBar.configure(chips: chips, selected: product.rawValue)
        let room = isSuggesting ? 0 : LensBarView.height
        if additionalSafeAreaInsets.top != room { additionalSafeAreaInsets.top = room }
    }

    private func selectProduct(_ id: String) {
        guard let choice = SourceProduct(rawValue: id), choice != product else { return }
        product = choice
        UIAccessibility.post(notification: .announcement, argument: "Showing \(choice.apiValue)")
        showResults(for: shownQuery)
    }

    // MARK: - Suggestions

    /// Whether the screen offers searches rather than showing the results of
    /// one: before the first search, and again once the text is changed.
    private var isSuggesting = true

    private func configureSuggestions() {
        suggestions.isHidden = true
        view.addManaged(suggestions)
        suggestions.pinEdges(to: contentGuide)
        suggestions.onChoose = { [weak self] in self?.choose($0) }
        suggestions.onRefine = { [weak self] text in self?.refine(text) }
        suggestions.onForget = { [weak self] text in
            ClientSettings.removeRecentSearch(text)
            self?.refreshSuggestions()
        }
        suggestions.onClear = { [weak self] in
            Haptics.selection()
            ClientSettings.clearRecentSearches()
            self?.refreshSuggestions()
        }
    }

    /// Shows the suggestions while there is something to suggest; with nothing
    /// typed and nothing searched for yet, the "Search X" empty state stays in
    /// charge.
    private func refreshSuggestions() {
        let rows = SearchSuggestion.rows(typed: typedText, recents: ClientSettings.recentSearches)
        suggestions.isHidden = !isSuggesting || rows.isEmpty
        if isSuggesting { suggestions.show(rows) }
        refreshChips()
    }

    private func choose(_ suggestion: SearchSuggestion) {
        Haptics.selection()
        switch suggestion {
        case .link(let text):
            _ = openPastedLink(in: text)
        case .profile(let handle):
            navigationController?.pushViewController(ProfileViewController(handle: handle), animated: true)
        case .search(let text), .recent(let text):
            searchController.searchBar.text = text
            runSearch()
            searchController.searchBar.resignFirstResponder()
        }
    }

    /// Puts a recent search back in the field with the cursor after it, to be
    /// added to before it runs.
    private func refine(_ text: String) {
        Haptics.selection()
        searchController.isActive = true
        searchController.searchBar.text = text
        searchController.searchBar.becomeFirstResponder()
        refreshSuggestions()
    }

    /// Drops the results and goes back to suggesting, after the query is
    /// emptied or the search is cancelled.
    private func returnToSuggestions() {
        isSuggesting = true
        shownQuery = ""
        hidePeople()
        viewModel.updateSource(.search(query: "", product: product == .people ? .top : product))
        refreshSuggestions()
    }

    // MARK: - People

    private func showPeople(for query: String) {
        if peopleController == nil {
            let controller = PeopleResultsViewController()
            addChild(controller)
            view.insertSubview(controller.view, belowSubview: suggestions)
            controller.view.translatesAutoresizingMaskIntoConstraints = false
            controller.view.pinEdges(to: view)
            controller.didMove(toParent: self)
            peopleController = controller
        }
        peopleController?.view.isHidden = false
        peopleController?.show(query: query)
    }

    private func hidePeople() {
        peopleController?.view.isHidden = true
    }

    #if DEBUG
    /// Screenshot-QA hook: types `text`, and runs it as a search for `kind`
    /// unless `kind` is `typing`.
    func debugSearch(_ text: String, kind: String?) {
        loadViewIfNeeded()
        searchController.isActive = true
        searchController.searchBar.text = text
        guard kind != "typing" else { return refreshSuggestions() }
        product = kind.flatMap(SourceProduct.init(rawValue:)) ?? .top
        runSearch()
    }
    #endif
}

extension SourceProduct {
    /// The chip that asks for this kind of result.
    var chip: LensChip {
        LensChip(id: rawValue, title: apiValue, count: nil, tint: DesignSystem.Color.accent)
    }
}

extension SearchViewController: UISearchBarDelegate {
    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        runSearch()
        searchBar.resignFirstResponder()
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        guard !searchText.isEmpty else { return returnToSuggestions() }
        isSuggesting = typedText != shownQuery
        refreshSuggestions()
    }

    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        searchBar.text = nil
        returnToSuggestions()
    }
}
