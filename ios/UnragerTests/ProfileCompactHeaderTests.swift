import Foundation
import Testing
import UIKit
import UnragerKit
@testable import Unrager

/// The viewer's own profile header has to stay well under the height of the
/// one everybody else gets, at every phone width.
@MainActor
@Suite("Compact profile header")
struct ProfileCompactHeaderTests {
    private static func account(name: String, website: Bool) throws -> User {
        let json = """
        {"rest_id":"77","handle":"compacttest","name":"\(name)","verified":true,"followers":2200,"following":350,
         "description":"i know way too much, yet i know nothing","location":"somewhere on planet earth"\(website ? #","website":"https://midgar.example""# : "")}
        """
        return try UnragerJSON.decode(User.self, from: Data(json.utf8))
    }

    private static func insights() throws -> ProfileInsights {
        let tweets = try (0..<18).map { index in
            let json = """
            {"rest_id":"\(index)","author":{"rest_id":"77","handle":"compacttest","name":"M","verified":true,
             "followers":0,"following":0},"created_at":"2026-01-01T00:00:00Z","text":"post \(index)",
             "reply_count":1,"retweet_count":1,"like_count":5,"quote_count":0,"view_count":\(40 + index * 90),
             "bookmark_count":0,"favorited":false,"retweeted":false,"bookmarked":false,"media":[],
             "url":"https://x.com/a/status/\(index)","urls":[]}
            """
            return try UnragerJSON.decode(Tweet.self, from: Data(json.utf8))
        }
        return try #require(ProfileInsights.make(from: tweets))
    }

    private static func height(own: Bool, width: CGFloat, name: String = "Marcus",
                               website: Bool = false, preview: LinkPreview? = nil) throws -> CGFloat {
        let header = ProfileHeaderView()
        header.setOwnProfile(own)
        header.setState(.loaded)
        header.configure(with: try account(name: name, website: website))
        header.setWebsitePreview(preview)
        header.setBasedIn(flag: "🇫🇮", country: "Finland")
        header.setInsights(try insights())
        header.placeActions(width: width - 32)
        return header.systemLayoutSizeFitting(
            CGSize(width: width, height: 0), withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel).height
    }

    @Test("It is at least 100 points shorter than the full header", arguments: [375.0, 393.0, 420.0, 440.0])
    func shorter(width: Double) throws {
        let own = try Self.height(own: true, width: width)
        let full = try Self.height(own: false, width: width)
        #expect(own <= full - 100, "own \(own), full \(full)")
        #expect(own <= 445, "own \(own)")
    }

    @Test("The website card takes one short row, as tall before its page is read as after")
    func websiteCard() throws {
        let preview = LinkPreview(name: "Midgar Corp", tagline: String(repeating: "Apps for iPhone ", count: 9), iconURL: nil)
        let without = try Self.height(own: true, width: 393)
        let waiting = try Self.height(own: true, width: 393, website: true)
        let read = try Self.height(own: true, width: 393, website: true, preview: preview)
        #expect(waiting == read)
        #expect(read - without > 40 && read - without <= 66, "\(read - without)")
        #expect(read <= (try Self.height(own: false, width: 393, website: true)) - 60)
    }

    @Test("The Recent posts card's stand-in is as tall as the card")
    func standIn() throws {
        let card = ProfileInsightsView()
        card.configure(with: try Self.insights())
        let height = card.systemLayoutSizeFitting(
            CGSize(width: 388, height: 0), withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel).height
        #expect(abs(height - ProfileInsightsView.usualHeight) <= 4, "\(height)")
    }

    @Test("A name too long to stand beside the picture gets the row under it")
    func longName() throws {
        let long = "Wolfeschlegelsteinhausenbergerdorff the Third of Somewhere Very Far"
        #expect(try Self.height(own: true, width: 375, name: long) > Self.height(own: true, width: 375) + 20)
    }
}
