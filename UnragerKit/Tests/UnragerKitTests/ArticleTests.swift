import Foundation
import Testing
@testable import UnragerKit

@Suite("Article wire contract")
struct ArticleTests {
    /// The same file the server's `shared_fixture_matches_the_wire_shape`
    /// test checks against its own serializer.
    private func fixture() throws -> ArticleView {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/article-view.json")
        return try UnragerJSON.decode(ArticleView.self, from: Data(contentsOf: url))
    }

    @Test("Decodes every block kind the server sends")
    func decodesFixture() throws {
        let view = try fixture()
        let article = view.article
        #expect(article.title == "How a wine glass learns to sing")
        #expect(article.readingMinutes == 6)
        #expect(article.publishedAt == Date(timeIntervalSince1970: 1_796_300_000))
        #expect(article.cover?.aspectRatio != nil)
        let kinds = Set(article.blocks.map(\.kindName))
        #expect(kinds == ["paragraph", "heading", "quote", "list", "media", "post", "code", "table", "divider"])
        guard case let .post(_, tweet) = article.blocks.first(where: { $0.kindName == "post" }) else {
            Issue.record("no post block")
            return
        }
        #expect(tweet != nil)
        let video = article.blocks.compactMap { block -> ArticleMedia? in
            if case let .media(items, _) = block { return items.first(where: { $0.videoURL != nil }) }
            return nil
        }.first
        #expect(video?.durationMs == 4200)
    }

    @Test("A block of an unknown kind is skipped, not fatal")
    func unknownBlockSkipped() throws {
        let json = #"{"id":"1","title":"T","word_count":3,"reading_minutes":0,"blocks":[{"type":"hologram"},{"type":"divider"}]}"#
        let article = try UnragerJSON.decode(Article.self, from: Data(json.utf8))
        #expect(article.blocks == [.divider])
        #expect(article.readingMinutes == 1)
    }

    @Test("Span ranges clamp to the text and count UTF-16 units")
    func spanRanges() {
        let text = "😀 bold"
        #expect(ArticleSpan(offset: 3, length: 4, style: .bold).range(in: text) == NSRange(location: 3, length: 4))
        #expect(ArticleSpan(offset: 3, length: 40, style: .bold).range(in: text) == NSRange(location: 3, length: 4))
        #expect(ArticleSpan(offset: 9, length: 1, style: .bold).range(in: text) == nil)
    }
}

private extension ArticleBlock {
    var kindName: String {
        switch self {
        case .paragraph: "paragraph"
        case .heading: "heading"
        case .quote: "quote"
        case .listItem: "list"
        case .media: "media"
        case .post: "post"
        case .code: "code"
        case .table: "table"
        case .divider: "divider"
        }
    }
}
