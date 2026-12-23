import Foundation

/// What the search screen offers while there are no results to show: the
/// searches run before, narrowed as you type, under the things the typed text
/// can lead to straight away.
enum SearchSuggestion: Hashable, Sendable {
    /// A pasted x.com address, opened instead of searched for.
    case link(String)
    case search(String)
    case profile(handle: String)
    case recent(String)

    /// The rows for `typed`. With nothing typed they are the recent searches as
    /// they stand; an address offers only what it points at; anything else can
    /// be searched for, or opened as an account when it could be a handle, with
    /// the recent searches it appears in below.
    static func rows(typed: String, recents: [String]) -> [SearchSuggestion] {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return recents.map(SearchSuggestion.recent) }
        if text.contains("/"), let link = XLink.reference(in: text), link.opensInApp { return [.link(text)] }
        var rows: [SearchSuggestion] = [.search(text)]
        if case .profile(let handle)? = XLink.reference(in: text.hasPrefix("@") ? text : "@" + text) {
            rows.append(.profile(handle: handle))
        }
        let matches = recents.filter {
            $0.localizedCaseInsensitiveContains(text) && $0.caseInsensitiveCompare(text) != .orderedSame
        }
        return rows + matches.map(SearchSuggestion.recent)
    }
}

private extension XLink {
    var opensInApp: Bool {
        if case .web = self { return false }
        return true
    }
}
