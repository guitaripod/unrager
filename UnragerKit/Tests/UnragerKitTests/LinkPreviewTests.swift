import Foundation
import Testing
@testable import UnragerKit

@Suite("Website preview")
struct LinkPreviewTests {
    private let base = URL(string: "https://midgar.example/home/")!

    @Test("The site's name leads, the rest of the title follows, and the home screen icon wins")
    func fullHead() throws {
        let html = """
        <html><head><link rel="icon" type="image/svg+xml" href="data:image/svg+xml,%3Csvg width='3'%3E">
        <link rel="alternate icon" type="image/png" sizes="32x32" href="/favicon-32.png?v=2">
        <link rel="apple-touch-icon" sizes="120x120" href="/small.png">
        <LINK REL='apple-touch-icon' sizes='180x180' href='/apple-touch-icon.png?v=2&amp;x=1'>
        <title>Ignored</title>
        <meta property="og:title" content="Midgar Corp | iPhone &amp; Mac Apps > more">
        <meta property="og:site_name" content="Midgar Corp"><meta property="og:image" content="og.png"></head>
        """
        let preview = try #require(LinkPreview.parse(html: html, base: base))
        #expect(preview.name == "Midgar Corp")
        #expect(preview.tagline == "iPhone & Mac Apps > more")
        #expect(preview.iconURL?.absoluteString == "https://midgar.example/apple-touch-icon.png?v=2&x=1")
    }

    @Test("A bare page gives its title and description, with the cover standing in for an icon")
    func sparseHead() throws {
        let html = """
        <title>
          Bob&#39;s &#x1F375; tea </title><meta content=Tea name=description><meta property=og:image content=/cover.jpg>
        """
        let preview = try #require(LinkPreview.parse(html: html, base: base))
        #expect(preview == LinkPreview(name: "Bob's 🍵 tea", tagline: "Tea",
                                       iconURL: URL(string: "https://midgar.example/cover.jpg")))
        #expect(LinkPreview.parse(html: "<p>hello</p>", base: base) == nil)
        #expect(LinkPreview.parse(html: "", base: base) == nil)
    }

    @Test("A name at the end of the title comes off too, and a title that is only the name leaves the description")
    func names() throws {
        func tagline(_ title: String) -> String? {
            LinkPreview.parse(html: """
            <meta property="og:site_name" content="Midgar"><meta name="description" content="About">
            <title>\(title)</title>
            """, base: base)?.tagline
        }
        #expect(tagline("Apps for iPhone — Midgar") == "Apps for iPhone")
        #expect(tagline("midgar") == "About")
        #expect(tagline("") == "About")
    }

    @Test("Only the last page is remembered, and it is served without asking again while fresh")
    func remembers() async throws {
        let suite = "link-preview-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LinkPreviewStore(defaults: defaults)
        let one = LinkPreview(name: "One", tagline: nil, iconURL: nil)
        let first = try #require(URL(string: "http://127.0.0.1:9/one"))
        let second = try #require(URL(string: "http://127.0.0.1:9/two"))
        let now = Date()
        store.save(one, for: first, at: now)
        #expect(await store.load(first, now: now) == one)
        #expect(await store.load(first, now: now.addingTimeInterval(LinkPreviewStore.freshFor + 1)) == nil)
        #expect(store.saved(for: first) == one)
        store.save(LinkPreview(name: "Two", tagline: nil, iconURL: nil), for: second, at: now)
        #expect(store.saved(for: first) == nil)
        #expect(store.saved(for: second)?.name == "Two")
    }
}
