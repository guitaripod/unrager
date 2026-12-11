import Foundation
import MidgarUI
import Testing
@testable import Unrager

@Suite("The iPhone's sidebar")
@MainActor
struct PhoneSidebarTests {
    private typealias Sidebar = PhoneSidebar
    private typealias Identifier = PhoneSidebar.Identifier

    private func ids(_ facts: Sidebar.Facts) -> [String] {
        Sidebar.content(facts).sections.flatMap(\.items).map(\.id)
    }

    @Test("Every tab of the catalog is a row, in the catalog's order, whatever the bar carries")
    func theWholeCatalog() {
        for tabs in [TabItem.defaults, [.search, .settings], TabItem.allCases] {
            let places = Sidebar.content(Sidebar.Facts(tabs: tabs)).sections.first { $0.id == Identifier.places }
            #expect(places?.items.map(\.id) == TabItem.allCases.map(\.rawValue))
            #expect(places?.title == nil)
        }
    }

    @Test("The rail's places follow under their tabs' names: Home's feeds, the filters, Settings' pages")
    func theRailsPlaces() {
        let content = Sidebar.content(Sidebar.Facts(tabs: [.home, .notifications, .settings]))
        let titled = content.sections.filter { $0.title != nil }
        #expect(titled.map(\.title) == ["Home", "Notifications", "Settings"])
        #expect(titled[0].items.map(\.id) == ["home.forYou", "home.following", Identifier.hidden])
        #expect(titled[1].items.map(\.id) == NotificationCategory.allCases.map { "notifications.\($0.rawValue)" })
        #expect(titled[2].items.map(\.id) == ["settings.filter", "settings.notifications", "settings.tabs", "settings.changelog"])
        #expect(titled[2].items.map(\.title) == SettingsPage.allCases.map(\.title))
        let all = ids(Sidebar.Facts(tabs: TabItem.allCases))
        #expect(Set(all).count == all.count, "every id is listed once")
        #expect(!Set(all).contains(where: { id in content.sections.contains { $0.id == id } }), "no row shares a section's id")
    }

    @Test("Each kind of notification wears its list's colour, and Settings' pages stand on tiles")
    func coloursAndTiles() {
        let rows = Dictionary(uniqueKeysWithValues: Sidebar.content(Sidebar.Facts(tabs: TabItem.allCases)).allItems.compactMap { item -> (String, MidgarSidebarRow)? in
            if case .row(let row) = item.kind { (item.id, row) } else { nil }
        })
        #expect(rows["notifications.likes"]?.tint == MidgarColor(DesignSystem.Color.like))
        #expect(rows["notifications.reposts"]?.tint == MidgarColor(DesignSystem.Color.retweet))
        #expect(rows["notifications.all"]?.tint == nil)
        #expect(SettingsPage.allCases.allSatisfy { rows[Identifier.page($0)]?.symbolStyle == .tile && rows[Identifier.page($0)]?.tint != nil })
        #expect(TabItem.allCases.allSatisfy { rows[$0.rawValue]?.tint == nil }, "the places keep the accent")
    }

    @Test("Home's feeds and hidden posts are listed only while the bar carries Home")
    func homeNeedsItsTab() {
        #expect(!ids(Sidebar.Facts(tabs: [.search, .settings])).contains(Identifier.hidden))
        #expect(ids(Sidebar.Facts(tabs: [.home, .settings])).contains(Identifier.hidden))
    }

    @Test("A server that does not answer is a card above the places, and nothing in the sidebar is locked")
    func theServerCard() {
        var facts = Sidebar.Facts(server: "100.64.0.7:7777")
        #expect(Sidebar.content(facts).sections.first?.id == Identifier.places)
        facts.serverDown = true
        let content = Sidebar.content(facts)
        #expect(content.sections.first?.items.map(\.id) == [Identifier.server])
        #expect(content.sections.dropFirst().map(\.id) == Sidebar.content(Sidebar.Facts(server: "100.64.0.7:7777")).sections.map(\.id))
        #expect(content.sections.flatMap(\.items).allSatisfy { $0.access == .open })
    }

    @Test("Badges: the unread count on Notifications, the hidden count on Hidden posts")
    func badges() {
        let content = Sidebar.content(Sidebar.Facts(tabs: [.home, .settings], unread: "3", hidden: 2))
        guard case .row(let notifications)? = content.itemsByID[TabItem.notifications.rawValue]?.kind,
              case .row(let hidden)? = content.itemsByID[Identifier.hidden]?.kind else {
            Issue.record("rows missing")
            return
        }
        #expect(notifications.badge == "3")
        #expect(hidden.badge == "2")
    }

    @Test("The header is the signed-in account over its server")
    func theHeader() {
        let named = Sidebar.content(Sidebar.Facts(name: "Ada", handle: "ada", server: "100.64.0.7:7777")).header
        #expect(named?.name == "Ada")
        #expect(named?.subtitle == "@ada · 100.64.0.7:7777")
        let remembered = Sidebar.content(Sidebar.Facts(handle: "ada", server: "100.64.0.7:7777")).header
        #expect(remembered?.name == "@ada")
        #expect(remembered?.subtitle == "100.64.0.7:7777")
        #expect(Sidebar.content(Sidebar.Facts(server: "box.local")).header?.name == "Unrager")
        #expect(Sidebar.serverName(URL(string: "http://100.64.0.7:7777")!) == "100.64.0.7:7777")
        #expect(Sidebar.serverName(URL(string: "https://unrager.example.net")!) == "unrager.example.net")
    }
}
