import Foundation

public struct TimelinePage: Decodable, Sendable {
    public let tweets: [Tweet]
    public let cursor: String?
    /// The account's pinned post, on a profile's posts, replies or a post's
    /// quotes when the server sends it.
    public let pinned: Tweet?

    enum CodingKeys: String, CodingKey {
        case tweets, cursor, pinned
    }

    /// A tweet the client can't decode is skipped rather than failing the page,
    /// and so is a pinned post.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tweets = try c.decodeLossy(Tweet.self, forKey: .tweets)
        cursor = try c.decodeIfPresent(String.self, forKey: .cursor)
        pinned = try? c.decodeIfPresent(Tweet.self, forKey: .pinned)
    }
}

/// Freshness of one materialized Home variant from `GET /api/feed/status`.
/// `ageSecs == -1` means that variant has never been ingested (cold buffer).
public struct FeedStatus: Decodable, Sendable {
    public let variant: String
    public let lastIngestAt: Int
    public let lastIngestCount: Int
    public let ageSecs: Int

    enum CodingKeys: String, CodingKey {
        case variant
        case lastIngestAt = "last_ingest_at"
        case lastIngestCount = "last_ingest_count"
        case ageSecs = "age_secs"
    }
}

public struct FeedStatusResponse: Decodable, Sendable {
    public let feeds: [FeedStatus]
}

/// A conversation page. First pages always carry `focal`; continuation pages
/// (fetched with a cursor) carry only `replies` + `cursor` and omit `focal`
/// entirely, so it is optional here and callers fall back to the copy already
/// in hand.
public struct ThreadView: Decodable, Sendable {
    public let focal: Tweet?
    public let ancestors: [Tweet]
    public let replies: [Tweet]
    public let cursor: String?
    /// The order the replies came in, nil from a server too old to sort them.
    public let sort: ReplySort?

    enum CodingKeys: String, CodingKey {
        case focal, ancestors, replies, cursor, sort
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        focal = try c.decodeIfPresent(Tweet.self, forKey: .focal)
        ancestors = try c.decodeLossy(Tweet.self, forKey: .ancestors)
        replies = try c.decodeLossy(Tweet.self, forKey: .replies)
        cursor = try c.decodeIfPresent(String.self, forKey: .cursor)
        sort = try? c.decodeIfPresent(ReplySort.self, forKey: .sort)
    }
}

public struct ProfileView: Decodable, Sendable {
    public let user: User
    public let pinned: Tweet?
    public let recent: [Tweet]
    public let cursor: String?

    enum CodingKeys: String, CodingKey {
        case user, pinned, recent, cursor
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        user = try c.decode(User.self, forKey: .user)
        pinned = try? c.decodeIfPresent(Tweet.self, forKey: .pinned)
        recent = try c.decodeLossy(Tweet.self, forKey: .recent)
        cursor = try c.decodeIfPresent(String.self, forKey: .cursor)
    }
}

public struct LikersPage: Decodable, Sendable {
    public let users: [User]
    public let cursor: String?

    enum CodingKeys: String, CodingKey { case users, cursor }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        users = try c.decodeLossy(User.self, forKey: .users)
        cursor = try c.decodeIfPresent(String.self, forKey: .cursor)
    }
}

public struct Whoami: Decodable, Sendable, Hashable {
    public let handle: String
    public let restID: String
    public let name: String

    enum CodingKeys: String, CodingKey {
        case handle
        case restID = "rest_id"
        case name
    }
}

public struct ComposeResult: Decodable, Sendable {
    public let id: String
    public let url: String
    public let idempotent: Bool

    enum CodingKeys: String, CodingKey { case id, url, idempotent }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        url = try c.decode(String.self, forKey: .url)
        idempotent = try c.decodeIfPresent(Bool.self, forKey: .idempotent) ?? false
    }
}

public struct EngageResult: Decodable, Sendable {
    public let ok: Bool
    public let idempotent: Bool?
}

/// `DELETE /api/tweets/{id}`.
public struct DeleteTweetResult: Decodable, Sendable {
    public let ok: Bool
    /// True when the post was already gone.
    public let idempotent: Bool

    enum CodingKeys: String, CodingKey { case ok, idempotent }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        idempotent = try c.decodeIfPresent(Bool.self, forKey: .idempotent) ?? false
    }
}

public struct MarkSeenRequest: Encodable, Sendable {
    public let ids: [String]
    public init(ids: [String]) { self.ids = ids }
}

public struct MarkSeenResult: Decodable, Sendable {
    public let marked: Int
}

public struct SeenCheck: Decodable, Sendable {
    public let id: String
    public let seen: Bool
}

/// The five `ask` presets the SSE endpoint accepts.
public enum AskPreset: String, Sendable, CaseIterable {
    case explain
    case summary
    case counter
    case eli5
    case entities

    public var title: String {
        switch self {
        case .explain: return "Explain"
        case .summary: return "Summary"
        case .counter: return "Counterpoint"
        case .eli5: return "ELI5"
        case .entities: return "Entities"
        }
    }
}

public enum FilterVerdict: String, Codable, Sendable {
    case hide
    case keep
}

/// One `data:` payload on `GET /api/sse/filter`.
public struct FilterVerdictEvent: Decodable, Sendable {
    public let id: String
    public let verdict: FilterVerdict
    /// The rule a hide was for, as the user wrote it or a built-in rule's
    /// name; `nil` when the model didn't name one.
    public let reason: String?
    /// The user set this verdict on the post themselves.
    public let overridden: Bool

    enum CodingKeys: String, CodingKey { case id, verdict, reason, overridden }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        verdict = try c.decode(FilterVerdict.self, forKey: .verdict)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        overridden = try c.decodeIfPresent(Bool.self, forKey: .overridden) ?? false
    }
}

/// One `data:` payload on the ask/brief/translate token streams.
public struct TokenEvent: Decodable, Sendable {
    public let token: String
    public let done: Bool
    /// Set on the final event when the model failed; a stream that ends with it
    /// is an error, not an empty answer.
    public let error: String?

    enum CodingKeys: String, CodingKey { case token, done, error }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}
