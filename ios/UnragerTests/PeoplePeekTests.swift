import Foundation
import Testing
import UIKit
import UnragerKit
@testable import Unrager

@Suite("People peek")
struct PeoplePeekTests {
    private func person(_ handle: String, id: String = "", bio: String? = nil,
                        followsMe: Bool? = nil, followedByMe: Bool? = nil,
                        followers: Int = 0) -> PeekPerson {
        PeekPerson(user: User(restID: id.isEmpty ? handle : id, handle: handle, name: handle.capitalized,
                              verified: false, followers: followers, following: 10,
                              avatarURL: "https://example.com/\(handle).jpg", bio: bio,
                              followedByMe: followedByMe, followsMe: followsMe))
    }

    @Test("The card is measured for the window it is in, never wider than a card should be")
    func metricsForAWindow() {
        let phone = PeekMetrics.make(view: CGSize(width: 402, height: 874), safe: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0))
        #expect(phone.card == CGSize(width: 346, height: 430))
        #expect(phone.sideInset == 28)
        #expect(phone.step == 362)
        #expect(phone.density == .regular)

        let pad = PeekMetrics.make(view: CGSize(width: 1024, height: 768), safe: UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0))
        #expect(pad.card == CGSize(width: 420, height: 430))
        #expect(pad.sideInset == 302)

        let short = PeekMetrics.make(view: CGSize(width: 744, height: 400), safe: UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0))
        #expect(short.card.width == 420)
        #expect(short.card.height == 238)
        #expect(short.density == .tiny)
    }

    @Test("A page snaps to the card nearest the projected offset and stays inside the list")
    func pageSnapping() {
        let metrics = PeekMetrics.make(view: CGSize(width: 402, height: 874), safe: .zero)
        #expect(metrics.page(forOffset: 0, limit: 13) == 0)
        #expect(metrics.page(forOffset: metrics.step * 1.4, limit: 13) == 1)
        #expect(metrics.page(forOffset: metrics.step * 1.6, limit: 13) == 2)
        #expect(metrics.page(forOffset: -80, limit: 13) == 0)
        #expect(metrics.page(forOffset: metrics.step * 40, limit: 13) == 12)
        #expect(metrics.page(forOffset: 0, limit: 0) == 0)
        #expect(metrics.offset(forPage: 3) == metrics.step * 3)
        #expect(metrics.snappedOffset(metrics.step * 3.7, limit: 13) == metrics.step * 4)
    }

    @Test("A context line names the first other person and counts the rest of the group")
    func contextLine() {
        let a = person("a")
        let b = person("b")
        let c = person("c")
        let group = [a, b, c]
        #expect(PeekCopy.contextLine(a, group: group, total: 44) == "with @b and 42 others")
        #expect(PeekCopy.contextLine(a, group: group, total: 2) == "with @b")
        #expect(PeekCopy.contextLine(person("outsider"), group: group, total: 44) == nil)
        #expect(PeekCopy.contextLine(a, group: [a], total: 8) == "with 7 others")
        #expect(PeekCopy.contextLine(a, group: [a], total: 1) == nil)
    }

    @Test("Counts read as the app's own counts do")
    func counts() {
        #expect(PeekCopy.people(1) == "1 person")
        #expect(PeekCopy.people(44) == "44 people")
        #expect(PeekCopy.people(1_432) == "1.4K people")
        #expect(PeekCopy.moreTitle(1_419) == "+1.4K")
        #expect(PeekCopy.moreSubtitle(1, verb: "liked your post") == "person liked your post")
        #expect(PeekCopy.moreSubtitle(1_419, verb: "liked your post") == "people liked your post")
        #expect(PeekCopy.title("liked your post") == "Liked your post")
    }

    @Test("The named faces stay first and a wider list fills their blanks without repeating them")
    func merge() throws {
        let a = person("a", id: "1")
        let actor = try UnragerJSON.decode(
            NotificationActor.self,
            from: Data(#"{"handle":"b","name":"B","rest_id":"2","verified":false}"#.utf8))
        let b = PeekPerson(actor: actor)
        let richB = person("b", id: "2", bio: "Design lead in fintech.", followedByMe: true, followers: 24_100)
        let c = person("c", id: "3", bio: "Small apps on weekends.")
        let merged = PeekMerge.people(named: [a, b], engagement: [richB, c])
        #expect(merged.map(\.restID) == ["1", "2", "3"])
        #expect(merged[1].bio == "Design lead in fintech.")
        #expect(merged[1].followedByMe == true)
        #expect(merged[1].followers == 24_100)
        #expect(merged[2].bio == "Small apps on weekends.")
    }

    @Test("Filling a person keeps what is already known")
    func fill() {
        var seed = person("ines", bio: "Design lead.", followers: 24_100)
        seed.verified = true
        let richer = person("ines", bio: "A longer bio", followsMe: true, followers: 999)
        seed.fill(from: richer)
        #expect(seed.bio == "Design lead.")
        #expect(seed.followers == 24_100)
        #expect(seed.verified)
        #expect(seed.followsMe == true)
    }

    @Test("A follower not followed back is the one action the card offers, and following takes it away")
    func followBack() {
        let follower = person("ines", followsMe: true, followedByMe: false)
        #expect(follower.offersFollowBack)
        #expect(follower.standing == .followsYou)
        var following = follower
        following.followedByMe = true
        #expect(!following.offersFollowBack)
        #expect(following.standing == .mutual)
        #expect(person("stranger", followsMe: false, followedByMe: false).standing == .stranger)
        #expect(!person("unknown", followsMe: true, followedByMe: nil).offersFollowBack)
    }
}
