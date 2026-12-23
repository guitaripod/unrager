import UIKit
import UnragerKit

/// Which inline clip plays in a list of posts: the one with the most of itself
/// on screen, once the list is at rest, never while it is being scrolled. A
/// post's quoted clip competes on the same terms as its own, so a quoted video
/// plays wherever a posted one would. Every list of `TweetCell`s settles
/// through here, whether a feed, a profile or a thread opened from a
/// notification.
@MainActor
enum InlineVideoPlayback {
    /// How much of a clip must be in view for it to start: a sliver peeking
    /// under the bar stays a poster.
    static let minimumShare: CGFloat = 0.4

    /// Whether clips may start on their own: not with the system's video
    /// autoplay switched off, Reduce Motion on, or images switched off in the
    /// app, where a clip would pull its poster and stream regardless.
    static var isAllowed: Bool {
        UIAccessibility.isVideoAutoplayEnabled && !UIAccessibility.isReduceMotionEnabled && AppSettings.imagesEnabled
    }

    /// The full-screen player or gallery that is up, if any. The lists
    /// underneath never leave the window for it, so without this one that
    /// refreshed, or the app coming back to the front, would start a clip
    /// behind it.
    static weak var cover: UIViewController?

    private static var isCovered: Bool { cover?.viewIfLoaded?.window != nil }

    /// The clip playing right now, whichever list it belongs to. Two columns on
    /// an iPad are two lists at rest, and only one clip may play at a time, so a
    /// list that settles takes the sound from the one beside it.
    private static weak var playing: MediaContentView?

    static func pauseAll(in collectionView: UICollectionView) {
        for case let cell as TweetCell in collectionView.visibleCells { cell.pauseVideo() }
    }

    /// Plays the most visible clip and pauses the rest; with `isShowing` false
    /// (the list is covered or the app is in the background), or autoplay off,
    /// pauses them all.
    static func settle(in collectionView: UICollectionView, isShowing: Bool) {
        guard isAllowed, isShowing, !isCovered else {
            pauseAll(in: collectionView)
            return
        }
        let viewport = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        var clips: [(surface: MediaContentView, visible: CGFloat)] = []
        for case let cell as TweetCell in collectionView.visibleCells {
            for surface in cell.videoSurfaces {
                let frame = surface.convert(surface.bounds, to: collectionView)
                let shown = frame.intersection(viewport)
                let share = shown.isNull || frame.height <= 0 ? 0 : shown.height / frame.height
                clips.append((surface, share >= minimumShare ? shown.height : 0))
            }
        }
        let best = clips.max { $0.visible < $1.visible }
        if let other = playing, other !== best?.surface { other.pauseVideo() }
        for clip in clips {
            if clip.surface === best?.surface, clip.visible > 0 {
                clip.surface.playVideo()
            } else {
                clip.surface.pauseVideo()
            }
        }
        playing = best.flatMap { $0.visible > 0 ? $0.surface : nil }
    }
}
