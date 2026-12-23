import Foundation
import Testing
@testable import Unrager

@Suite("Search suggestions")
struct SearchSuggestionTests {
    private let recents = ["light", "Lightroom", "ko"]

    @Test("With nothing typed the recent searches stand as they are")
    func untouched() {
        #expect(SearchSuggestion.rows(typed: "", recents: recents) == recents.map(SearchSuggestion.recent))
        #expect(SearchSuggestion.rows(typed: "  ", recents: []).isEmpty)
    }

    @Test("Typed text can be searched for or opened as an account, over the recent searches it is part of")
    func typed() {
        #expect(SearchSuggestion.rows(typed: "light", recents: recents)
            == [.search("light"), .profile(handle: "light"), .recent("Lightroom")])
        #expect(SearchSuggestion.rows(typed: "@light", recents: []) == [.search("@light"), .profile(handle: "light")])
    }

    @Test("Text that can't be a handle offers no account")
    func notAHandle() {
        #expect(SearchSuggestion.rows(typed: "blue sky", recents: recents) == [.search("blue sky")])
        #expect(SearchSuggestion.rows(typed: "waytoolongtobeahandle", recents: []) == [.search("waytoolongtobeahandle")])
    }

    @Test("A pasted post address opens the post; any other address is searched for")
    func address() {
        let post = "https://x.com/ann/status/123"
        #expect(SearchSuggestion.rows(typed: post, recents: recents) == [.link(post)])
        #expect(SearchSuggestion.rows(typed: "https://example.com/a", recents: [])
            == [.search("https://example.com/a")])
    }
}
