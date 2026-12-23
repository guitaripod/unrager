import Foundation

/// The bundled `CHANGELOG.md` as data: its versions, newest first, and what
/// changed in each. Only the shape that file has is read: `##` version headings
/// with a date after a dash, `-` bullets that open on a bold claim. The intro
/// and the link references at the foot are for the repository, not the app.
struct Changelog: Equatable {
    struct Entry: Hashable, Identifiable {
        let id: Int
        /// The bullet's opening claim without its bold marks and final stop, or
        /// nil when it has none.
        let claim: String?
        /// Everything after the claim, as inline markdown.
        let details: String
    }

    struct Version: Equatable {
        /// "0.34.0", or nil for changes that aren't in a release yet.
        let number: String?
        let date: Date?
        let entries: [Entry]
    }

    let versions: [Version]

    init(markdown: String) {
        var versions: [Version] = []
        var heading: Substring?
        var bullets: [String] = []
        var nextID = 0

        func close() {
            defer { bullets = [] }
            guard let heading, !bullets.isEmpty else { return }
            let entries = bullets.map { text -> Entry in
                defer { nextID += 1 }
                let parts = Self.split(text)
                return Entry(id: nextID, claim: parts.claim, details: parts.details)
            }
            let title = Self.version(from: heading)
            versions.append(Version(number: title.number, date: title.date, entries: entries))
        }

        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                close()
                heading = line.dropFirst(3)
            } else if trimmed.isEmpty || heading == nil || Self.isLinkReference(trimmed) {
                continue
            } else if trimmed.hasPrefix("- ") {
                bullets.append(String(trimmed.dropFirst(2)))
            } else if bullets.isEmpty {
                bullets.append(trimmed)
            } else {
                bullets[bullets.count - 1] += " " + trimmed
            }
        }
        close()
        self.versions = versions
    }

    /// "**A claim.** Then more" as the claim and the rest.
    static func split(_ bullet: String) -> (claim: String?, details: String) {
        guard bullet.hasPrefix("**"),
              let end = bullet.range(of: "**", range: bullet.index(bullet.startIndex, offsetBy: 2)..<bullet.endIndex)
        else { return (nil, bullet) }
        var claim = String(bullet[bullet.index(bullet.startIndex, offsetBy: 2)..<end.lowerBound])
        if claim.hasSuffix(".") || claim.hasSuffix(":") { claim.removeLast() }
        guard !claim.isEmpty else { return (nil, bullet) }
        return (claim, String(bullet[end.upperBound...]).trimmingCharacters(in: .whitespaces))
    }

    /// "[0.34.0] — 2026-11-29" as its number and day; "[Unreleased]" has
    /// neither.
    private static func version(from heading: Substring) -> (number: String?, date: Date?) {
        let words = heading.split(whereSeparator: { " []".contains($0) }).map(String.init)
        let number = words.first.flatMap { $0.first?.isNumber == true ? $0 : nil }
        let date = words.dropFirst().compactMap { try? Date($0, strategy: day) }.first
        return (number, date)
    }

    private static let day = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()

    private static func isLinkReference(_ line: String) -> Bool {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return false }
        return line[line.index(after: close)...].hasPrefix(":")
    }
}
