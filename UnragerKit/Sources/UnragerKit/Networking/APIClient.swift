import Foundation

/// Multipart file part for compose/reply.
public struct ComposeMedia: Sendable {
    public let data: Data
    public let filename: String
    public let mimeType: String

    public init(data: Data, filename: String, mimeType: String) {
        self.data = data
        self.filename = filename
        self.mimeType = mimeType
    }
}

public struct ServerHealth: Decodable, Sendable {
    public let ok: Bool
    public let name: String
    public let version: String
}

/// Typed client for the unrager HTTP API. Stateless aside from the transport
/// and a base-URL provider (so the server address can change at runtime via
/// Settings). Cross-platform — shared by both apps.
public final class APIClient: Sendable {
    private let transport: HTTPTransport
    private let baseURL: @Sendable () -> URL

    public init(transport: HTTPTransport, baseURL: @escaping @Sendable () -> URL) {
        self.transport = transport
        self.baseURL = baseURL
    }

    public convenience init(baseURL: @escaping @Sendable () -> URL) {
        self.init(transport: URLSessionTransport.shared, baseURL: baseURL)
    }

    // MARK: - Health / Whoami

    public func health() async throws -> ServerHealth {
        try await get("api/health", as: ServerHealth.self)
    }

    public func whoami() async throws -> Whoami {
        try await get("api/whoami", as: Whoami.self)
    }

    // MARK: - Timelines / Sources

    public func home(following: Bool, originals: Bool, cursor: String?, count: Int? = nil) async throws -> TimelinePage {
        var query = [URLQueryItem(name: "following", value: following ? "true" : "false")]
        if originals { query.append(URLQueryItem(name: "mode", value: "originals")) }
        append(&query, cursor: cursor, count: count)
        return try await get("api/sources/home", query: query, as: TimelinePage.self)
    }

    public func userTimeline(handle: String, cursor: String?, count: Int? = nil) async throws -> TimelinePage {
        var query: [URLQueryItem] = []
        append(&query, cursor: cursor, count: count)
        return try await get("api/sources/user/\(pathSegment(handle))", query: query, as: TimelinePage.self)
    }

    public func search(query q: String, product: SourceProduct, cursor: String?, count: Int? = nil) async throws -> TimelinePage {
        var query = [
            URLQueryItem(name: "q", value: q),
            URLQueryItem(name: "product", value: product.apiValue),
        ]
        append(&query, cursor: cursor, count: count)
        return try await get("api/sources/search", query: query, as: TimelinePage.self)
    }

    public func mentions(cursor: String?, count: Int? = nil) async throws -> TimelinePage {
        var query: [URLQueryItem] = []
        append(&query, cursor: cursor, count: count)
        return try await get("api/sources/mentions", query: query, as: TimelinePage.self)
    }

    public func bookmarks(query q: String, cursor: String?, count: Int? = nil) async throws -> TimelinePage {
        var query = [URLQueryItem(name: "q", value: q)]
        append(&query, cursor: cursor, count: count)
        return try await get("api/sources/bookmarks", query: query, as: TimelinePage.self)
    }

    public func notifications(cursor: String?, count: Int? = nil) async throws -> NotificationsPage {
        var query: [URLQueryItem] = []
        append(&query, cursor: cursor, count: count)
        return try await get("api/sources/notifications", query: query, as: NotificationsPage.self)
    }

    /// Freshness of the materialized Home buffer (per variant), for the
    /// "updated Nm ago" indicator.
    public func feedStatus() async throws -> FeedStatusResponse {
        try await get("api/feed/status", as: FeedStatusResponse.self)
    }

    // MARK: - Tweets / Threads

    public func tweet(id: String) async throws -> Tweet {
        try await get("api/tweet/\(pathSegment(id))", as: Tweet.self)
    }

    /// The X Article carried by post `tweetID`, read in full.
    public func article(tweetID: String) async throws -> ArticleView {
        try await get("api/article/\(pathSegment(tweetID))", as: ArticleView.self)
    }

    /// One page of the conversation around a post, its replies in `sort` order.
    /// A cursor belongs to the order it was handed out under.
    public func thread(id: String, cursor: String? = nil, sort: ReplySort = .top) async throws -> ThreadView {
        var query: [URLQueryItem] = []
        if sort != .top { query.append(URLQueryItem(name: "sort", value: sort.rawValue)) }
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await get("api/thread/\(pathSegment(id))", query: query, as: ThreadView.self)
    }

    /// One page of the posts quoting `tweetID`, newest first; the same page
    /// shape a search returns.
    public func quotes(tweetID: String, cursor: String? = nil) async throws -> TimelinePage {
        var query: [URLQueryItem] = []
        append(&query, cursor: cursor, count: nil)
        return try await get("api/tweets/\(pathSegment(tweetID))/quotes", query: query, as: TimelinePage.self)
    }

    /// Deletes one of the signed-in account's own posts. Deleting a post that
    /// is already gone succeeds with `idempotent` set.
    @discardableResult
    public func deleteTweet(id: String) async throws -> DeleteTweetResult {
        try await perform(HTTPRequest(method: .delete, url: url("api/tweets/\(pathSegment(id))")))
    }

    /// X's analytics for one of the signed-in account's own posts, or nil for
    /// anyone else's (X sends nothing, and the server answers 404).
    public func postAnalytics(tweetID: String) async throws -> PostAnalytics? {
        do {
            return try await get("api/tweets/\(pathSegment(tweetID))/analytics", as: PostAnalytics.self)
        } catch APIError.notFound {
            return nil
        }
    }

    /// X's analytics and the newest likers and reposters of one of the
    /// signed-in account's own posts, asked of X together. `parts` names what
    /// to fetch; all of it when empty.
    public func postInsights(tweetID: String, parts: [InsightPart] = [], count: Int? = nil) async throws -> PostInsights {
        var query: [URLQueryItem] = []
        if !parts.isEmpty {
            query.append(URLQueryItem(name: "parts", value: parts.map(\.rawValue).joined(separator: ",")))
        }
        append(&query, cursor: nil, count: count)
        return try await get("api/tweets/\(pathSegment(tweetID))/insights", query: query, as: PostInsights.self)
    }

    /// Glances at several of the signed-in account's posts in one request,
    /// answered from the server's cache at once; ask again for the parts in
    /// each post's `refreshing`.
    public func postInsightsBatch(_ posts: [InsightsBatchPost], parts: [InsightPart] = [],
                                  count: Int? = nil) async throws -> InsightsBatch {
        struct Body: Encodable {
            let posts: [InsightsBatchPost]
            let parts: [String]?
            let count: Int?
        }
        let body = Body(posts: posts, parts: parts.isEmpty ? nil : parts.map(\.rawValue), count: count)
        return try await postJSON("api/insights", body: body, as: InsightsBatch.self)
    }

    /// The flags of a list of accounts (by `restID` and handle) whose country
    /// the server knows from its cache or the community cache.
    public func flags(for users: [(restID: String, handle: String)]) async throws -> FlagsResponse {
        struct Body: Encodable {
            struct User: Encodable {
                let rest_id: String
                let handle: String
            }
            let users: [User]
        }
        let body = Body(users: users.map { Body.User(rest_id: $0.restID, handle: $0.handle) })
        return try await postJSON("api/flags", body: body, as: FlagsResponse.self)
    }

    /// Who reposted a post, newest first, a page at a time.
    public func reposters(tweetID: String, cursor: String? = nil, count: Int? = nil) async throws -> UserListPage {
        var query: [URLQueryItem] = []
        append(&query, cursor: cursor, count: count)
        return try await get("api/tweets/\(pathSegment(tweetID))/reposters", query: query, as: UserListPage.self)
    }

    // MARK: - Profiles / Likers

    /// The profile and its recent posts. `includeTweets: false` asks for the
    /// account alone (`?tweets=false`: empty `recent`, no pinned post or
    /// cursor).
    public func profile(handle: String, includeReplies: Bool = false, includeTweets: Bool = true) async throws -> ProfileView {
        var query: [URLQueryItem] = []
        if includeReplies { query.append(URLQueryItem(name: "include_replies", value: "true")) }
        if !includeTweets { query.append(URLQueryItem(name: "tweets", value: "false")) }
        return try await get("api/profile/\(pathSegment(handle))", query: query, as: ProfileView.self)
    }

    public func likers(tweetID: String, cursor: String?, count: Int? = nil) async throws -> LikersPage {
        var query: [URLQueryItem] = []
        append(&query, cursor: cursor, count: count)
        return try await get("api/likers/\(pathSegment(tweetID))", query: query, as: LikersPage.self)
    }

    /// The about-account view for a user: X's self-declared "based in"
    /// country with a server-derived alpha-2 code and flag emoji. A
    /// `deferred` status means the server was rate-limited upstream — never
    /// cache it, retry later.
    public func about(restID: String, screenName: String) async throws -> AboutView {
        try await get("api/about/\(pathSegment(restID))",
                      query: [URLQueryItem(name: "screen_name", value: screenName)],
                      as: AboutView.self)
    }

    // MARK: - Engage

    public func like(tweetID: String) async throws -> EngageResult {
        try await postEmpty("api/engage/\(pathSegment(tweetID))/like", as: EngageResult.self)
    }

    public func unlike(tweetID: String) async throws -> EngageResult {
        try await postEmpty("api/engage/\(pathSegment(tweetID))/unlike", as: EngageResult.self)
    }

    // MARK: - Compose

    public func compose(text: String, media: [ComposeMedia] = []) async throws -> ComposeResult {
        try await multipart("api/compose", text: text, media: media)
    }

    public func reply(to tweetID: String, text: String, media: [ComposeMedia] = []) async throws -> ComposeResult {
        try await multipart("api/reply/\(pathSegment(tweetID))", text: text, media: media)
    }

    // MARK: - Seen

    @discardableResult
    public func markSeen(ids: [String]) async throws -> MarkSeenResult {
        try await postJSON("api/seen", body: MarkSeenRequest(ids: ids), as: MarkSeenResult.self)
    }

    public func checkSeen(id: String) async throws -> Bool {
        try await get("api/seen/\(pathSegment(id))", as: SeenCheck.self).seen
    }

    // MARK: - Session

    public func session() async throws -> SessionState {
        try await get("api/session", as: SessionState.self)
    }

    @discardableResult
    public func patchSession(_ patch: SessionPatch) async throws -> SessionState {
        try await self.patch("api/session", body: patch, as: SessionState.self)
    }

    // MARK: - Filter config

    public func filterConfig() async throws -> FilterConfig {
        try await get("api/config/filter", as: FilterConfig.self)
    }

    @discardableResult
    public func patchFilterConfig(_ patch: FilterPatch) async throws -> FilterConfig {
        try await self.patch("api/config/filter", body: patch, as: FilterConfig.self)
    }

    // MARK: - Media

    /// The proxy URL for a tweet's media at `index`; stream bytes from here to
    /// display an image/video (the server forwards X CDN bytes with a real
    /// content-type and a 7-day cache header). `original` asks for a photo as
    /// uploaded instead of X's default rendition (at most 1200 px); videos and
    /// GIFs ignore it.
    public func mediaURL(tweetID: String, index: Int, original: Bool = false) -> URL {
        url("api/media/\(pathSegment(tweetID))/\(index)",
            query: original ? [URLQueryItem(name: "size", value: "orig")] : [])
    }

    // MARK: - SSE / LLM streams

    public func filterStream(ids: [String]) -> AsyncThrowingStream<FilterVerdictEvent, Error> {
        sseStream("api/sse/filter",
                  query: [URLQueryItem(name: "ids", value: ids.joined(separator: ","))],
                  as: FilterVerdictEvent.self)
    }

    public func askStream(tweetID: String, preset: AskPreset) -> AsyncThrowingStream<TokenEvent, Error> {
        sseStream("api/sse/ask",
                  query: [URLQueryItem(name: "tweet_id", value: tweetID),
                          URLQueryItem(name: "preset", value: preset.rawValue)],
                  as: TokenEvent.self, failure: { $0.error }, isTerminal: { $0.done })
    }

    public func briefStream(handle: String) -> AsyncThrowingStream<TokenEvent, Error> {
        sseStream("api/sse/brief",
                  query: [URLQueryItem(name: "handle", value: handle)],
                  as: TokenEvent.self, failure: { $0.error }, isTerminal: { $0.done })
    }

    /// A few bullet points summing up the article carried by post `tweetID`,
    /// streamed from the server's quick model.
    public func articleSummaryStream(tweetID: String) -> AsyncThrowingStream<TokenEvent, Error> {
        sseStream("api/sse/article-summary",
                  query: [URLQueryItem(name: "tweet_id", value: tweetID)],
                  as: TokenEvent.self, failure: { $0.error }, isTerminal: { $0.done })
    }

    public func translateStream(tweetID: String) -> AsyncThrowingStream<TokenEvent, Error> {
        sseStream("api/sse/translate",
                  query: [URLQueryItem(name: "tweet_id", value: tweetID)],
                  as: TokenEvent.self, failure: { $0.error }, isTerminal: { $0.done })
    }

    // MARK: - Request plumbing

    /// Builds a request URL. `URLComponents` leaves a literal `+` unescaped in
    /// query values, but the server decodes queries with form-urlencoded
    /// semantics (`+` → space), so pluses are re-encoded as `%2B` — otherwise a
    /// search for "c++" (or a cursor containing `+`) silently corrupts.
    private func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        let base = baseURL().appendingPathComponent(path)
        guard !query.isEmpty,
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        comps.queryItems = query
        comps.percentEncodedQuery = comps.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        return comps.url ?? base
    }

    private func pathSegment(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? raw
    }

    private func append(_ query: inout [URLQueryItem], cursor: String?, count: Int?) {
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        if let count { query.append(URLQueryItem(name: "count", value: String(count))) }
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = [], as type: T.Type) async throws -> T {
        try await perform(HTTPRequest(method: .get, url: url(path, query: query)))
    }

    private func postEmpty<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        try await perform(HTTPRequest(method: .post, url: url(path)))
    }

    private func postJSON<Body: Encodable, T: Decodable>(_ path: String, body: Body, as type: T.Type) async throws -> T {
        let data = try UnragerJSON.encoder.encode(body)
        let request = HTTPRequest(
            method: .post, url: url(path),
            headers: ["Content-Type": "application/json"], body: data)
        return try await perform(request)
    }

    private func patch<Body: Encodable, T: Decodable>(_ path: String, body: Body, as type: T.Type) async throws -> T {
        let data = try UnragerJSON.encoder.encode(body)
        let request = HTTPRequest(
            method: .patch, url: url(path),
            headers: ["Content-Type": "application/json"], body: data)
        return try await perform(request)
    }

    private func multipart(_ path: String, text: String, media: [ComposeMedia]) async throws -> ComposeResult {
        let boundary = "unrager.\(UUID().uuidString)"
        var body = Data()
        func appendString(_ string: String) { body.append(Data(string.utf8)) }

        if !text.isEmpty {
            appendString("--\(boundary)\r\n")
            appendString("Content-Disposition: form-data; name=\"text\"\r\n\r\n")
            appendString(text)
            appendString("\r\n")
        }
        for item in media {
            appendString("--\(boundary)\r\n")
            appendString("Content-Disposition: form-data; name=\"media\"; filename=\"\(item.filename)\"\r\n")
            appendString("Content-Type: \(item.mimeType)\r\n\r\n")
            body.append(item.data)
            appendString("\r\n")
        }
        appendString("--\(boundary)--\r\n")

        let request = HTTPRequest(
            method: .post, url: url(path),
            headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"], body: body,
            timeout: HTTPRequest.publishTimeout)
        return try await RequestPlumbing.publishing { try await perform(request) }
    }

    private func perform<T: Decodable>(_ request: HTTPRequest) async throws -> T {
        try await RequestPlumbing.perform(request, over: transport)
    }

    private func sseStream<T: Decodable & Sendable>(
        _ path: String, query: [URLQueryItem], as type: T.Type,
        failure: @escaping @Sendable (T) -> String? = { _ in nil },
        isTerminal: @escaping @Sendable (T) -> Bool = { _ in false }
    ) -> AsyncThrowingStream<T, Error> {
        SSEStream.open(transport: transport,
                       request: { HTTPRequest(method: .get, url: self.url(path, query: query)) },
                       as: type, failure: failure, isTerminal: isTerminal)
    }
}
