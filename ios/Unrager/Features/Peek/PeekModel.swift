import UIKit
import UnragerKit

/// One person in a peek: the little a notification already says, with the
/// profile's own details filled in as they land. A named actor starts with only
/// a face and a handle; a liker from the post's list starts rich and may only
/// lack a banner.
struct PeekPerson: Identifiable, Hashable {
    let restID: String
    var handle: String
    var name: String
    var verified: Bool
    var avatarURL: URL?
    var bio: String?
    var bannerURL: URL?
    var followers: Int?
    var following: Int?
    var followsMe: Bool?
    var followedByMe: Bool?

    var id: String { restID }

    init(actor: NotificationActor) {
        restID = actor.restID
        handle = actor.handle
        name = actor.name
        verified = actor.verified
        avatarURL = actor.avatarURL.flatMap(URL.init)
    }

    init(user: User) {
        restID = user.restID
        handle = user.handle
        name = user.name
        verified = user.verified
        avatarURL = user.avatarURL.flatMap(URL.init)
        bio = user.bio.flatMap { $0.isEmpty ? nil : $0 }
        bannerURL = user.bannerURL.flatMap(URL.init)
        followers = user.followers
        following = user.following
        followsMe = user.followsMe
        followedByMe = user.followedByMe
    }

    /// How this account stands with the viewer, once both directions are known.
    var standing: Standing? {
        Standing(following: followedByMe, followsMe: followsMe)
    }

    /// A follower the viewer hasn't followed back is the one action a preview
    /// offers of its own. Both directions must be known, so an unknown follow
    /// state never draws a button that might be wrong.
    var offersFollowBack: Bool { followedByMe == false && followsMe == true }

    var isFollowedByViewer: Bool { followedByMe == true }

    /// Keeps every fact this copy already has and takes the ones it lacks from
    /// `other`, so a rich liker payload can fill a notification's actor without
    /// walking a visible fact back.
    mutating func fill(from other: PeekPerson) {
        if handle.isEmpty { handle = other.handle }
        if name.isEmpty { name = other.name }
        if !verified { verified = other.verified }
        if avatarURL == nil { avatarURL = other.avatarURL }
        if (bio ?? "").isEmpty, let value = other.bio, !value.isEmpty { bio = value }
        if bannerURL == nil { bannerURL = other.bannerURL }
        if followers == nil { followers = other.followers }
        if following == nil { following = other.following }
        if followsMe == nil { followsMe = other.followsMe }
        if followedByMe == nil { followedByMe = other.followedByMe }
    }
}

/// What a page of the carousel is: a person, or the card that leads to everyone
/// X didn't name.
enum PeekItem: Hashable {
    case person(String)
    case more
}

/// Everything a peek needs to know about the notification it came from.
struct PeekGroup {
    let style: NotificationStyle
    let verb: String
    let people: [PeekPerson]
    /// The headline count: the post's likes where there are more of those than
    /// the notification names, the notification's people otherwise.
    let total: Int
    /// The people the notification group itself stands for, for the line that
    /// puts a named card in its company.
    let groupTotal: Int
    /// A first page of everyone behind a post's likes or reposts, loaded after
    /// the named faces are already on screen.
    let engagement: (() async -> [PeekPerson])?
    let onSeeAll: (() -> Void)?
    let onFollowed: ((String) -> Void)?
    let onOpenProfile: ((String) -> Void)?

    var title: String { PeekCopy.title(verb) }
}

/// The measurements of the peek for one window: the card, and the chrome above
/// and below it. Pure so every break point can be tested without a screen.
struct PeekMetrics: Equatable {
    enum Density: Equatable {
        case regular, compact, tiny

        init(cardHeight: CGFloat) {
            if cardHeight >= 340 { self = .regular } else if cardHeight >= 240 { self = .compact } else { self = .tiny }
        }
    }

    static let maxCardWidth: CGFloat = 420
    static let maxCardHeight: CGFloat = 430
    static let gap: CGFloat = 16
    static let sideMargin: CGFloat = 28

    let viewWidth: CGFloat
    let card: CGSize
    let headerHeight: CGFloat
    let headerGap: CGFloat
    let pagerGap: CGFloat
    let pagerHeight: CGFloat

    var step: CGFloat { card.width + Self.gap }
    var sideInset: CGFloat { max(0, (viewWidth - card.width) / 2) }
    var density: Density { Density(cardHeight: card.height) }

    static func make(view: CGSize, safe: UIEdgeInsets) -> PeekMetrics {
        let width = min(maxCardWidth, max(200, view.width - sideMargin * 2))
        let available = view.height - safe.top - safe.bottom
        let regular = available >= 560
        let height: CGFloat
        if regular {
            height = min(maxCardHeight, max(300, available - 190))
        } else {
            height = min(340, max(180, available - 118))
        }
        return PeekMetrics(
            viewWidth: view.width,
            card: CGSize(width: width, height: height),
            headerHeight: regular ? 36 : 30,
            headerGap: regular ? 22 : 14,
            pagerGap: regular ? 18 : 12,
            pagerHeight: regular ? 30 : 26)
    }

    /// The content offset at which `page` sits centred.
    func offset(forPage page: Int) -> CGFloat {
        CGFloat(max(0, page)) * step
    }

    /// The page nearest `offset`, clamped to `limit`.
    func page(forOffset offset: CGFloat, limit: Int) -> Int {
        guard limit > 0 else { return 0 }
        return min(limit - 1, max(0, Int((offset / step).rounded())))
    }

    func snappedOffset(_ position: CGFloat, limit: Int) -> CGFloat {
        offset(forPage: page(forOffset: position, limit: limit))
    }
}

/// The words a peek says, kept apart from its views so the copy is tested on
/// its own.
enum PeekCopy {
    static func title(_ verb: String) -> String {
        guard let first = verb.first else { return verb }
        return first.uppercased() + verb.dropFirst()
    }

    static func people(_ count: Int) -> String {
        let value = max(0, count)
        return "\(Format.count(value)) \(value == 1 ? "person" : "people")"
    }

    /// "with @anyavoss and 42 others" for a card the notification named; nil for
    /// a face from the post's wider list, which the notification group doesn't
    /// stand for.
    static func contextLine(_ person: PeekPerson, group: [PeekPerson], total: Int) -> String? {
        guard group.contains(where: { $0.restID == person.restID }) else { return nil }
        let others = max(0, total - 1)
        guard others > 0 else { return nil }
        guard let first = group.first(where: { $0.restID != person.restID }) else {
            return "with \(others) other\(others == 1 ? "" : "s")"
        }
        let rest = others - 1
        guard rest > 0 else { return "with @\(first.handle)" }
        return "with @\(first.handle) and \(rest) other\(rest == 1 ? "" : "s")"
    }

    static func moreTitle(_ remaining: Int) -> String {
        "+\(Format.count(max(0, remaining)))"
    }

    static func moreSubtitle(_ remaining: Int, verb: String) -> String {
        "\(remaining == 1 ? "person" : "people") \(verb)"
    }

    static let moreAction = "See everyone"
}

/// How a notification's named people and a post's wider list become one
/// carousel: the named faces first, in the order the row showed them, with a
/// duplicate letting its richer copy fill the blanks it left.
enum PeekMerge {
    static func people(named: [PeekPerson], engagement: [PeekPerson]) -> [PeekPerson] {
        var merged = named
        var indexByID: [String: Int] = [:]
        for (index, person) in merged.enumerated() { indexByID[person.restID] = index }
        for person in engagement {
            if let index = indexByID[person.restID] {
                merged[index].fill(from: person)
            } else {
                indexByID[person.restID] = merged.count
                merged.append(person)
            }
        }
        return merged
    }
}
