import XCTest

/// The notification lenses the iPhone's sidebar offers, reached the way a
/// person reaches them: the panel opens over whatever tab is in front, and a
/// row under Notifications picks one.
///
/// A regression walk for the crash that killed the app when a lens was chosen
/// from the sidebar before the Notifications tab had ever been shown — the list
/// was used before its view existed. The debug screenshot routes never take that
/// path because they select the tab first.
final class SidebarNotificationsTour: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "-unrager.serverURL", "http://100.91.211.44:7777",
            "-unrager.filterEnabled", "1",
            "-unrager.postStatsMode", "0",
            "-unrager.appearance", "1",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ]
    }

    /// Every lens opens from the panel: the first one loads the Notifications
    /// tab inside the panel's own tap, which is where the app used to trap.
    func testNotificationLensesOpenFromTheSidebar() {
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "Home never appeared")

        for lens in ["all", "mentions", "likes", "reposts", "follows"] {
            openSidebar()
            let row = app.cells["sidebar.notifications.\(lens)"]
            for _ in 0..<3 where !row.exists {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.85))
                    .press(forDuration: 0.05,
                           thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.45)))
            }
            XCTAssertTrue(row.waitForExistence(timeout: 10), "the sidebar never listed \(lens)")
            row.tap()
            XCTAssertEqual(app.state, .runningForeground,
                           "picking \(lens) from the sidebar left the app")
            XCTAssertTrue(app.navigationBars["Notifications"].waitForExistence(timeout: 20),
                          "\(lens) never opened the list")
        }
    }

    /// Opens the panel, whichever way this screen offers it, and waits until its
    /// rows are actually there.
    private func openSidebar() {
        let anyRow = app.cells["sidebar.notifications.all"]
        if anyRow.exists { return }
        for attempt in 0..<3 {
            let button = app.buttons["Sidebar"].firstMatch
            if attempt < 2, button.waitForExistence(timeout: 5), button.isHittable {
                button.tap()
            } else {
                let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                edge.press(forDuration: 0.05,
                           thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)))
            }
            if anyRow.waitForExistence(timeout: 4) { return }
        }
    }
}
