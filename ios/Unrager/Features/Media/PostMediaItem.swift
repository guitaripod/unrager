import CoreGraphics
import Foundation
import UnragerKit

/// One photo, clip or GIF of a post, in the order the post carries them. The
/// row that lays a post's media out and the gallery that opens over it both
/// count in these, so the third tile is always the third page, whatever mix of
/// photos and clips comes before it.
struct PostMediaItem: Hashable {
    enum Kind {
        case photo
        case clip
        case gif
    }

    let tweetID: String
    /// Where the item sits in the post's raw `media`, which is how the server's
    /// media route addresses it.
    let mediaIndex: Int
    let kind: Kind
    /// The photo itself at feed size, or a clip's poster.
    let pictureURL: URL
    let clipURL: URL?
    let altText: String?
    let aspectRatio: CGFloat?

    /// Whether the item moves: a clip with sound or a GIF.
    var isPlayable: Bool { kind != .photo }

    /// "Photo", "Video" or "GIF", as a label starts with it.
    var noun: String {
        switch kind {
        case .photo: return "Photo"
        case .clip: return "Video"
        case .gif: return "GIF"
        }
    }

    init?(_ media: Media, at index: Int, of tweetID: String) {
        switch media.kind {
        case .photo: kind = .photo
        case .video: kind = .clip
        case .animatedGif: kind = .gif
        default: return nil
        }
        guard let picture = URL(string: media.url) else { return nil }
        self.tweetID = tweetID
        mediaIndex = index
        pictureURL = picture
        clipURL = kind == .photo ? nil : media.videoURL.flatMap(URL.init)
        let alt = media.altText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        altText = alt.isEmpty ? nil : alt
        aspectRatio = media.aspectRatio
    }

    /// Every photo, clip and GIF of `tweet`; cards, polls and the like are left out.
    static func items(of tweet: Tweet) -> [PostMediaItem] {
        tweet.media.enumerated().compactMap { PostMediaItem($0.element, at: $0.offset, of: tweet.restID) }
    }

    /// "Photo 2 of 4", or just "Photo" when it is the only one.
    static func position(_ page: Int, in items: [PostMediaItem]) -> String {
        guard items.indices.contains(page) else { return "" }
        return items.count == 1 ? items[page].noun : "\(items[page].noun) \(page + 1) of \(items.count)"
    }

    /// "View photo 2 of 4" or "Play video": what opening the item is called.
    static func openAction(_ page: Int, in items: [PostMediaItem]) -> String {
        action(items.indices.contains(page) && items[page].isPlayable ? "Play" : "View", on: page, in: items)
    }

    /// `verb` said of one item: "Save video 2 of 3".
    static func action(_ verb: String, on page: Int, in items: [PostMediaItem]) -> String {
        guard items.indices.contains(page) else { return "" }
        let word = name(of: items[page].kind, count: 1)
        return items.count == 1 ? "\(verb) \(word)" : "\(verb) \(word) \(page + 1) of \(items.count)"
    }

    /// "3 photos, 1 video", counting each kind in the order it first appears.
    static func summary(of items: [PostMediaItem]) -> String? {
        var order: [Kind] = []
        for item in items where !order.contains(item.kind) { order.append(item.kind) }
        let parts = order.map { kind -> String in
            let count = items.filter { $0.kind == kind }.count
            return "\(count) \(name(of: kind, count: count))"
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private static func name(of kind: Kind, count: Int) -> String {
        switch kind {
        case .photo: return count == 1 ? "photo" : "photos"
        case .clip: return count == 1 ? "video" : "videos"
        case .gif: return count == 1 ? "GIF" : "GIFs"
        }
    }
}

extension PostMediaItem {
    /// Where a clip streams from: X's own address, or the server's media route
    /// when the post came without one.
    @MainActor
    var playbackURL: URL { clipURL ?? fileURL }

    /// The item's file on the server: a photo as it was uploaded, or a clip.
    @MainActor
    var fileURL: URL {
        AppEnvironment.shared.api.mediaURL(tweetID: tweetID, index: mediaIndex, original: !isPlayable)
    }
}
