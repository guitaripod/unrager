import Foundation
import Testing
import UIKit
import UnragerKit
@testable import Unrager

@MainActor
@Suite("Profile header on the iPad board", .serialized)
struct ProfileBoardHeaderTests {
    private static let handle = "boardheadertest"

    private static func account() throws -> User {
        let json = """
        {"rest_id":"77","handle":"\(handle)","name":"Mira Koski","verified":true,"followers":48000,"following":611,
         "bio":"Illustrator and product designer.\\nDrawing the diagrams for a book.\\nPortfolio: https://mirakoski.example/work"}
        """
        return try UnragerJSON.decode(User.self, from: Data(json.utf8))
    }

    /// The header as the board shows it, with the room it was given and the
    /// room it needs.
    private static func header(in profile: ProfileViewController) -> (view: ProfileHeaderView, given: CGFloat, needed: CGFloat)? {
        profile.view.layoutIfNeeded()
        guard let host = profile.collectionView.supplementaryView(
            forElementKind: FeedViewController.headerKind, at: IndexPath(item: 0, section: 0)),
            let header = host.subviews.compactMap({ $0 as? ProfileHeaderView }).first else { return nil }
        let needed = header.systemLayoutSizeFitting(
            CGSize(width: host.bounds.width, height: 0),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        return (header, host.bounds.height, needed)
    }

    @Test("The board gives the header the height of what it shows, not of what it showed before")
    func headerKeepsItsHeight() async throws {
        let server = AppSettings.serverURLString
        AppSettings.serverURLString = "http://127.0.0.1:9"
        defer { AppSettings.serverURLString = server }
        ProfileCache.shared.save(user: try Self.account(), followedByMe: true, handle: Self.handle)
        defer { ProfileCache.shared.clear(handle: Self.handle) }

        let profile = ProfileViewController(handle: Self.handle)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 834, height: 1194))
        window.rootViewController = UINavigationController(rootViewController: profile)
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        profile.setGrid(true)
        #expect(profile.usesGrid)

        var name: String?
        for _ in 0..<60 where name == nil {
            try await Task.sleep(for: .milliseconds(50))
            name = Self.header(in: profile)?.view.shownName
        }
        #expect(name?.hasPrefix("Mira Koski") == true)
        let shown = try #require(Self.header(in: profile))
        #expect(abs(shown.given - shown.needed) <= 1)
    }
}
