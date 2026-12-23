import Foundation
import Testing
import UIKit
@testable import Unrager

@Suite("Changelog")
struct ChangelogTests {
    private static let markdown = """
    # Changelog

    Intro prose about the file.

    ## [Unreleased]

    - **A bold claim.** And its `body`.

    ## [0.20.0] — 2026-06-24

    - Plain bullet
      that runs on.

    - **Only a claim.**

    [unreleased]: https://example.com/compare
    [0.20.0]: https://example.com/tag
    """

    @Test("Versions carry their number, day and entries; the intro and link references stay out")
    func readsVersions() throws {
        let versions = Changelog(markdown: Self.markdown).versions
        #expect(versions.count == 2)
        #expect(versions[0].number == nil && versions[0].date == nil)
        #expect(versions[1].number == "0.20.0")
        #expect(versions[1].date == (try Date("2026-06-24T00:00:00Z", strategy: .iso8601)))
        #expect(versions[0].entries.map(\.claim) == ["A bold claim"])
        #expect(versions[0].entries.map(\.details) == ["And its `body`."])
        #expect(versions[1].entries.map(\.details) == ["Plain bullet that runs on.", ""])
        #expect(versions[1].entries.map(\.claim) == [nil, "Only a claim"])
        #expect(Set(versions.flatMap(\.entries).map(\.id)).count == 3)
    }

    @Test("A version with nothing under it is left out")
    func skipsEmptyVersions() {
        let versions = Changelog(markdown: "# C\n\n## [Unreleased]\n\n## [0.3.0] — 2026-09-01\n\n- Three.").versions
        #expect(versions.map(\.number) == ["0.3.0"])
        #expect(Changelog(markdown: "").versions.isEmpty)
    }

    @Test("Every version of the bundled CHANGELOG.md is read, each with a day and something in it")
    func readsBundledChangelog() throws {
        let url = try #require(Bundle(for: ChangelogViewController.self).url(forResource: "CHANGELOG", withExtension: "md"))
        let markdown = try String(contentsOf: url, encoding: .utf8)
        let versions = Changelog(markdown: markdown).versions
        #expect(versions.count > 20)
        #expect(versions.allSatisfy { $0.number == nil || $0.date != nil })
        #expect(versions.filter { $0.number == nil }.count <= 1)
        let bullets = markdown.split(separator: "\n").filter { $0.hasPrefix("- ") }.count
        #expect(versions.reduce(0) { $0 + $1.entries.count } == bullets)
    }
}

@MainActor
@Suite("Ask presets")
struct AskPresetTests {
    @Test("All five TUI presets exist and the replies preset is gated on replies")
    func presetGating() {
        #expect(AskConversationViewController.allPresets.count == 5)
        let withReplies = AskConversationViewController.presets(hasReplies: true)
        #expect(withReplies.count == 5)
        let withoutReplies = AskConversationViewController.presets(hasReplies: false)
        #expect(withoutReplies.count == 4)
        #expect(!withoutReplies.contains { $0.label == "Replies" })
    }
}
