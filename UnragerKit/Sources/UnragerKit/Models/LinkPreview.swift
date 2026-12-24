import Foundation

/// What a small card says about a web page: the site's name, a line about it
/// and a square icon, read from the page's own head.
public struct LinkPreview: Codable, Equatable, Sendable {
    public let name: String
    public let tagline: String?
    public let iconURL: URL?

    public init(name: String, tagline: String?, iconURL: URL?) {
        self.name = name
        self.tagline = tagline
        self.iconURL = iconURL
    }

    /// Reads a page's head. `base` is the address it was served from, which its
    /// relative links hang off. Nil when the page doesn't say what it is.
    public static func parse(html: String, base: URL) -> LinkPreview? {
        var meta: [String: String] = [:]
        var icons: [Icon] = []
        for match in html.matches(of: /<(?i:(meta|link))\b((?:[^>"']|"[^"]*"|'[^']*')*)>/) {
            let attributes = attributes(in: match.output.2)
            if match.output.1.lowercased() == "meta" {
                guard let key = (attributes["property"] ?? attributes["name"])?.lowercased(),
                      let content = attributes["content"].map(plain), !content.isEmpty, meta[key] == nil else { continue }
                meta[key] = content
            } else if let icon = Icon(attributes, base: base) {
                icons.append(icon)
            }
        }
        let written = html.firstMatch(of: /<(?i:title)[^>]*>([^<]*)</).map { plain(String($0.output.1)) } ?? ""
        let title = meta["og:title"] ?? meta["twitter:title"] ?? written
        guard let name = meta["og:site_name"] ?? (title.isEmpty ? nil : title) else { return nil }
        let rest = remainder(of: title, without: name)
        let cover = meta["og:image"].flatMap { web($0, base: base) }
        return LinkPreview(
            name: name,
            tagline: rest.isEmpty ? meta["og:description"] ?? meta["description"] : rest,
            iconURL: icons.max { $0.rank < $1.rank }?.url ?? cover)
    }

    /// An icon the page offers, ranked: one made for a home screen before a
    /// favicon, the larger the better. Vector and inline ones don't count, since
    /// they can't be drawn as pictures.
    private struct Icon {
        let url: URL
        let rank: Int

        init?(_ attributes: [String: String], base: URL) {
            let kinds = (attributes["rel"] ?? "").lowercased().split(separator: " ")
            let touch = kinds.contains { $0.hasPrefix("apple-touch-icon") }
            guard touch || kinds.contains("icon"), attributes["type"]?.contains("svg") != true,
                  let url = attributes["href"].flatMap({ LinkPreview.web(LinkPreview.plain($0), base: base) }),
                  url.pathExtension.lowercased() != "svg" else { return nil }
            self.url = url
            let side = attributes["sizes"].flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
            rank = (touch ? 10_000 : 0) + min(side, 9_999)
        }
    }

    private static func attributes(in tag: Substring) -> [String: String] {
        var found: [String: String] = [:]
        for match in tag.matches(of: /([A-Za-z:\-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/) {
            let value = match.output.2 ?? match.output.3 ?? match.output.4 ?? ""
            found[match.output.1.lowercased()] = String(value)
        }
        return found
    }

    private static func web(_ address: String, base: URL) -> URL? {
        guard let url = URL(string: address, relativeTo: base)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    /// What a title says beyond the site's name at either end of it: "Midgar |
    /// Apps for iPhone" is "Apps for iPhone".
    private static func remainder(of title: String, without name: String) -> String {
        var rest = title
        if let range = rest.range(of: name, options: [.caseInsensitive, .anchored]) {
            rest.removeSubrange(range)
        } else if let range = rest.range(of: name, options: [.caseInsensitive, .anchored, .backwards]) {
            rest.removeSubrange(range)
        }
        return rest.trimmingCharacters(in: CharacterSet(charactersIn: "|·•:-–—").union(.whitespaces))
    }

    private static let entities = [
        "quot": "\"", "apos": "'", "lt": "<", "gt": ">", "nbsp": " ", "middot": "·", "bull": "•", "ndash": "–",
        "mdash": "—", "hellip": "…", "rsquo": "’", "lsquo": "‘", "ldquo": "“", "rdquo": "”", "amp": "&",
    ]

    /// Text from the page's markup: entities as characters, on one line.
    private static func plain(_ text: String) -> String {
        text.replacing(/&(?:#([0-9]{1,7})|#[xX]([0-9A-Fa-f]{1,6})|([A-Za-z]+));/) { match in
            let code = match.output.1.flatMap { UInt32($0) } ?? match.output.2.flatMap { UInt32($0, radix: 16) }
            if let code { return Unicode.Scalar(code).map { String(Character($0)) } ?? "" }
            return match.output.3.flatMap { entities[String($0)] } ?? String(match.output.0)
        }
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
