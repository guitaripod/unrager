import Foundation

/// Reads the card for the viewer's own website and remembers it, so the
/// profile opens with it drawn. It keeps one page only, the last one asked
/// for, and reads it again after `freshFor`.
public final class LinkPreviewStore: @unchecked Sendable {
    public static let shared = LinkPreviewStore()

    static let freshFor: TimeInterval = 24 * 60 * 60
    /// A head is a few kilobytes; a page that hasn't closed its own by here
    /// isn't worth more of a phone's data.
    static let longestHead = 512 * 1024
    private static let key = "website-preview"

    private let defaults: UserDefaults
    private let session: URLSession

    private struct Entry: Codable {
        let page: URL
        let savedAt: Date
        let preview: LinkPreview
    }

    public init(defaults: UserDefaults = .standard, session: URLSession = LinkPreviewStore.defaultSession()) {
        self.defaults = defaults
        self.session = session
    }

    public static func defaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }

    /// The remembered card for `page`, however old.
    public func saved(for page: URL) -> LinkPreview? {
        entry(for: page)?.preview
    }

    /// The card for `page`: the remembered one while it is fresh, else read
    /// from the page. Nil when the page can't be read or says nothing.
    public func load(_ page: URL, now: Date = Date()) async -> LinkPreview? {
        if let entry = entry(for: page), abs(now.timeIntervalSince(entry.savedAt)) < Self.freshFor { return entry.preview }
        guard let (html, address) = await head(of: page),
              let preview = LinkPreview.parse(html: html, base: address) else { return nil }
        save(preview, for: page, at: now)
        return preview
    }

    func save(_ preview: LinkPreview, for page: URL, at date: Date) {
        defaults.set(try? JSONEncoder().encode(Entry(page: page, savedAt: date, preview: preview)), forKey: Self.key)
    }

    private func entry(for page: URL) -> Entry? {
        guard let data = defaults.data(forKey: Self.key),
              let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.page == page else { return nil }
        return entry
    }

    /// The page up to the end of its head, and where it ended up after
    /// redirects.
    private func head(of page: URL) async -> (html: String, address: URL)? {
        var request = URLRequest(url: page)
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.mimeType?.contains("html") != false else { return nil }
            var data = Data()
            let end = Array("</head>".utf8)
            for try await byte in bytes {
                data.append(byte)
                if byte == end.last, data.suffix(end.count).elementsEqual(end) { break }
                if data.count >= Self.longestHead { break }
            }
            return (String(decoding: data, as: UTF8.self), http.url ?? page)
        } catch {
            AppLogger.shared.info("website preview failed: \(error.localizedDescription)", category: .profile)
            return nil
        }
    }
}
