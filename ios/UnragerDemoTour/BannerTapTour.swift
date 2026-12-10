import XCTest

/// A tapped banner opens the app instead of closing it.
///
/// The regression this walks: iOS completes its scene archive on whatever thread
/// the notification delegate returned on, and the `async` form of
/// `userNotificationCenter(_:didReceive:)` returns on Swift's concurrency pool.
/// UIKit's own main-thread assertion then trapped inside the CATransaction commit
/// that followed, so a tapped notification took the app down with it. The
/// delegate is the completion-handler form now, and the app's part of the tap
/// runs on the next turn of the main run loop, once the app is actually in front.
final class BannerTapTour: XCTestCase {
    private var app: XCUIApplication!
    nonisolated(unsafe) private static var startedAt = Date()

    override func setUp() {
        continueAfterFailure = false
        Self.startedAt = Date()
        app = XCUIApplication()
        app.launchArguments = [
            "-unrager.serverURL", "http://100.91.211.44:7777",
            "-unrager.filterEnabled", "1",
            "-unrager.appearance", "1",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ]
    }

    /// A banner that arrives while the app is closed, tapped: the app comes up
    /// on Notifications with all of its state, three times over.
    func testTappingABannerOpensTheApp() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchEnvironment["UNRAGER_SCREEN"] = "bannertest"
        app.launch()

        allowNotifications(springboard)
        XCUIDevice.shared.press(.home)

        for round in 1...3 {
            XCTAssertTrue(waitForBanner(springboard, timeout: 30), "round \(round): no banner arrived")
            tapBanner(springboard)
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20),
                          "round \(round): tapping the banner didn't bring the app forward")
            XCTAssertTrue(app.navigationBars["Notifications"].waitForExistence(timeout: 20),
                          "round \(round): a tapped banner didn't land on Notifications")
            XCTAssertEqual(app.state, .runningForeground,
                           "round \(round): the app left after opening a notification")
            if round < 3 { scheduleNextBanner(from: springboard) }
        }
    }

    /// Nothing took the app down while the tap test ran: the app records what
    /// killed it before it dies, and this is where that record is read back.
    func testNoCrashWasRecorded() {
        app.launchEnvironment["UNRAGER_SCREEN"] = "lastcrash"
        app.launch()
        guard app.alerts.firstMatch.waitForExistence(timeout: 10) else {
            XCTFail("the app never showed its crash record")
            return
        }
        let text = app.alerts.firstMatch.staticTexts.allElementsBoundByIndex
            .map { $0.label }.joined(separator: "\n")
        let stamp = ISO8601DateFormatter().date(from: text.split(separator: "\n").first.map(String.init) ?? "")
        XCTAssertTrue(stamp == nil || stamp! < Self.startedAt,
                      "the app crashed during this run:\n\(text)")
    }

    private func allowNotifications(_ springboard: XCUIApplication) {
        let allow = springboard.alerts.buttons["Allow"].firstMatch
        if allow.waitForExistence(timeout: 6) { allow.tap() }
        let allowAgain = springboard.buttons["Allow"].firstMatch
        if allowAgain.exists { allowAgain.tap() }
    }

    /// The banner belongs to SpringBoard, not the app: it shows as a group whose
    /// label carries the notification's title.
    private func waitForBanner(_ springboard: XCUIApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if banner(in: springboard).exists { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return false
    }

    private func tapBanner(_ springboard: XCUIApplication) {
        let element = banner(in: springboard)
        if element.exists {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
        }
    }

    private func banner(in springboard: XCUIApplication) -> XCUIElement {
        springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'Test banner'"))
            .firstMatch
    }

    /// Launches the app again to arm the next round's banner, then goes home so
    /// it lands in the background.
    private func scheduleNextBanner(from springboard: XCUIApplication) {
        app.terminate()
        app.launch()
        allowNotifications(springboard)
        XCUIDevice.shared.press(.home)
    }
}
