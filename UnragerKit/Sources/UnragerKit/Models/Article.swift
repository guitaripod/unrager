import Foundation

/// `GET /api/article/{tweet_id}`: the post that carries an X Article, and the
/// article read in full.
public struct ArticleView: Decodable, Sendable {
    public let tweet: Tweet
    public let article: Article

    enum CodingKeys: String, CodingKey {
        case tweet, article
    }
}

/// An X Article (long-form post). Span offsets are UTF-16 code units, the
/// same units `NSString` and `NSRange` count in.
public struct Article: Decodable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let previewText: String
    public let cover: ArticleMedia?
    public let publishedAt: Date?
    public let modifiedAt: Date?
    public let wordCount: Int
    public let readingMinutes: Int
    public let blocks: [ArticleBlock]

    enum CodingKeys: String, CodingKey {
        case id, title, cover, blocks
        case previewText = "preview_text"
        case publishedAt = "published_at"
        case modifiedAt = "modified_at"
        case wordCount = "word_count"
        case readingMinutes = "reading_minutes"
    }

    public init(id: String, title: String, previewText: String = "", cover: ArticleMedia? = nil,
                publishedAt: Date? = nil, modifiedAt: Date? = nil, wordCount: Int = 0,
                readingMinutes: Int = 1, blocks: [ArticleBlock] = []) {
        self.id = id
        self.title = title
        self.previewText = previewText
        self.cover = cover
        self.publishedAt = publishedAt
        self.modifiedAt = modifiedAt
        self.wordCount = wordCount
        self.readingMinutes = readingMinutes
        self.blocks = blocks
    }

    /// A block of a kind this client doesn't know is skipped, not fatal.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        previewText = try c.decodeIfPresent(String.self, forKey: .previewText) ?? ""
        cover = try? c.decodeIfPresent(ArticleMedia.self, forKey: .cover)
        publishedAt = try c.decodeIfPresent(Int64.self, forKey: .publishedAt).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        modifiedAt = try c.decodeIfPresent(Int64.self, forKey: .modifiedAt).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        wordCount = try c.decodeIfPresent(Int.self, forKey: .wordCount) ?? 0
        readingMinutes = max(1, try c.decodeIfPresent(Int.self, forKey: .readingMinutes) ?? 1)
        blocks = try c.decodeLossy(ArticleBlock.self, forKey: .blocks)
    }
}

/// One block of an article's body, in reading order.
public enum ArticleBlock: Decodable, Sendable, Equatable {
    case paragraph(ArticleText)
    case heading(level: Int, text: ArticleText)
    case quote(ArticleText)
    /// `number` counts a run of ordered entries at one depth from 1; 0 when
    /// the entry is unordered.
    case listItem(ordered: Bool, depth: Int, number: Int, text: ArticleText)
    case media(items: [ArticleMedia], caption: String?)
    /// An embedded post; `tweet` is nil when the server couldn't read it.
    case post(tweetID: String, tweet: Tweet?)
    case code(language: String?, code: String)
    case table(header: [String], rows: [[String]])
    case divider

    enum CodingKeys: String, CodingKey {
        case type, text, level, ordered, depth, number, items, caption, tweet, language, code, header, rows
        case tweetID = "tweet_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "paragraph":
            self = .paragraph(try c.decode(ArticleText.self, forKey: .text))
        case "heading":
            self = .heading(level: try c.decodeIfPresent(Int.self, forKey: .level) ?? 2,
                            text: try c.decode(ArticleText.self, forKey: .text))
        case "quote":
            self = .quote(try c.decode(ArticleText.self, forKey: .text))
        case "list_item":
            self = .listItem(ordered: try c.decodeIfPresent(Bool.self, forKey: .ordered) ?? false,
                             depth: try c.decodeIfPresent(Int.self, forKey: .depth) ?? 0,
                             number: try c.decodeIfPresent(Int.self, forKey: .number) ?? 0,
                             text: try c.decode(ArticleText.self, forKey: .text))
        case "media":
            self = .media(items: try c.decodeLossy(ArticleMedia.self, forKey: .items),
                          caption: try c.decodeIfPresent(String.self, forKey: .caption))
        case "post":
            self = .post(tweetID: try c.decode(String.self, forKey: .tweetID),
                         tweet: try? c.decodeIfPresent(Tweet.self, forKey: .tweet))
        case "code":
            self = .code(language: try c.decodeIfPresent(String.self, forKey: .language),
                         code: try c.decode(String.self, forKey: .code))
        case "table":
            self = .table(header: try c.decode([String].self, forKey: .header),
                          rows: try c.decodeIfPresent([[String]].self, forKey: .rows) ?? [])
        case "divider":
            self = .divider
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c,
                                                   debugDescription: "Unknown article block \(other)")
        }
    }

    public static func == (lhs: ArticleBlock, rhs: ArticleBlock) -> Bool {
        switch (lhs, rhs) {
        case let (.paragraph(a), .paragraph(b)), let (.quote(a), .quote(b)): return a == b
        case let (.heading(la, ta), .heading(lb, tb)): return la == lb && ta == tb
        case let (.listItem(oa, da, na, ta), .listItem(ob, db, nb, tb)):
            return oa == ob && da == db && na == nb && ta == tb
        case let (.media(ia, ca), .media(ib, cb)): return ia == ib && ca == cb
        case let (.post(a, ta), .post(b, tb)): return a == b && ta?.restID == tb?.restID
        case let (.code(la, ca), .code(lb, cb)): return la == lb && ca == cb
        case let (.table(ha, ra), .table(hb, rb)): return ha == hb && ra == rb
        case (.divider, .divider): return true
        default: return false
        }
    }
}

/// A run of text with its inline styling.
public struct ArticleText: Decodable, Sendable, Equatable {
    public let text: String
    public let spans: [ArticleSpan]

    enum CodingKeys: String, CodingKey {
        case text, spans
    }

    public init(_ text: String, spans: [ArticleSpan] = []) {
        self.text = text
        self.spans = spans
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        spans = try c.decodeLossy(ArticleSpan.self, forKey: .spans)
    }
}

/// A styled stretch of an `ArticleText`, in UTF-16 code units.
public struct ArticleSpan: Decodable, Sendable, Equatable {
    public enum Style: String, Decodable, Sendable {
        case bold, italic, strikethrough, code, link
    }

    public let offset: Int
    public let length: Int
    public let style: Style
    public let url: String?

    public init(offset: Int, length: Int, style: Style, url: String? = nil) {
        self.offset = offset
        self.length = length
        self.style = style
        self.url = url
    }

    /// The span as a range of `text`, clamped to it; nil when it falls outside.
    public func range(in text: String) -> NSRange? {
        let limit = (text as NSString).length
        guard offset >= 0, length > 0, offset < limit else { return nil }
        return NSRange(location: offset, length: min(length, limit - offset))
    }
}

/// A picture or clip in an article; `videoURL` is set for video and GIFs,
/// with `url` then the poster frame.
public struct ArticleMedia: Decodable, Sendable, Equatable {
    public let url: String
    public let width: Int?
    public let height: Int?
    public let videoURL: String?
    public let durationMs: Int?
    public let isGIF: Bool

    enum CodingKeys: String, CodingKey {
        case url, width, height
        case videoURL = "video_url"
        case durationMs = "duration_ms"
        case isGIF = "is_gif"
    }

    public init(url: String, width: Int? = nil, height: Int? = nil, videoURL: String? = nil,
                durationMs: Int? = nil, isGIF: Bool = false) {
        self.url = url
        self.width = width
        self.height = height
        self.videoURL = videoURL
        self.durationMs = durationMs
        self.isGIF = isGIF
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decode(String.self, forKey: .url)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        videoURL = try c.decodeIfPresent(String.self, forKey: .videoURL)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        isGIF = try c.decodeIfPresent(Bool.self, forKey: .isGIF) ?? false
    }

    /// Height over width, or nil when the server didn't send both.
    public var aspectRatio: Double? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return Double(height) / Double(width)
    }
}
