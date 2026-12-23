import Foundation
import Testing
import UIKit
import UnragerKit
@testable import Unrager

@Suite("Small pieces of the app's screens")
@MainActor
struct PolishTests {
    private func tweet(text: String, media: String = "") throws -> Tweet {
        let json = """
        {"rest_id":"1","author":{"rest_id":"2","handle":"a","name":"Ada","verified":false,
          "followers":0,"following":0},"created_at":"2026-06-19T12:00:00Z","text":"\(text)",
          "reply_count":0,"retweet_count":0,"like_count":0,"quote_count":0,"bookmark_count":0,
          "media":[\(media)],"url":"https://x.com/a/status/1"}
        """
        return try UnragerJSON.decode(Tweet.self, from: Data(json.utf8))
    }

    @Test("A preview folds a post's line breaks, and names what a wordless post carries")
    func previewWords() throws {
        let photo = #"{"kind":"photo","url":"https://pbs.twimg.com/media/a.jpg"}"#
        let clip = #"{"kind":"video","url":"https://pbs.twimg.com/media/b.jpg"}"#
        #expect(PostPreviewView.words(of: try tweet(text: "one\\n\\ntwo")) == "one two")
        #expect(PostPreviewView.words(of: try tweet(text: "", media: photo)) == "Photo")
        #expect(PostPreviewView.words(of: try tweet(text: "", media: "\(photo),\(photo)")) == "2 photos")
        #expect(PostPreviewView.words(of: try tweet(text: "", media: clip)) == "Video")
        #expect(PostPreviewView.words(of: try tweet(text: "")) == "")
    }

    @Test("A hidden post names its rule, or nothing when the model gave none")
    func hiddenRule() throws {
        let post = try tweet(text: "hi")
        #expect(HiddenPostCell.rule(of: HiddenPost(tweet: post, reason: " outrage bait ")) == "outrage bait")
        #expect(HiddenPostCell.rule(of: HiddenPost(tweet: post, reason: "  ")) == nil)
        #expect(HiddenPostCell.rule(of: HiddenPost(tweet: post, reason: nil)) == nil)
    }

    @Test("The composer's ring fills with the text and never past full")
    func characterRing() {
        #expect(CharacterRing.filled(remaining: 280) == 0)
        #expect(CharacterRing.filled(remaining: 140) == 0.5)
        #expect(CharacterRing.filled(remaining: -30) == 1)
    }

    @Test("A message stays long enough to read, and no longer than four seconds")
    func readingTime() {
        #expect(QuickMessageView.readingTime(for: "Copied") == 1.8)
        #expect(QuickMessageView.readingTime(for: String(repeating: "a", count: 40)) == 3)
        #expect(QuickMessageView.readingTime(for: String(repeating: "a", count: 400)) == 4)
    }

    @Test("A bio's line breaks become spaces")
    func bio() {
        #expect(UserRowCell.oneParagraph("Illustrator.\n\nPortfolio: a.example") == "Illustrator. Portfolio: a.example")
    }

    @Test("A bio in a row shortens its addresses, and an empty one is nothing")
    func plainBio() {
        #expect(ProfileText.plainBio("Portfolio: https://mirakoski.example/work/") == "Portfolio: mirakoski.example/work")
        #expect(ProfileText.plainBio("Coffee & maps") == "Coffee & maps")
        #expect(ProfileText.plainBio("") == nil)
        #expect(ProfileText.plainBio(nil) == nil)
    }
}
