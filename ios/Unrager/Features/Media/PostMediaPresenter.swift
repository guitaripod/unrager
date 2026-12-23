import UIKit
import UnragerKit

extension UIViewController {
    /// Opens the photos, clips and GIFs of `tweet` full screen on the one at
    /// `position`, growing out of the tile `source` gives for it and going back
    /// into the tile of whichever is on show at the end. A clip that is all the
    /// post has gets the system's player, with its picture in picture and
    /// AirPlay; anything else gets the gallery, where photos and clips are
    /// browsed together. `clip` gives the row's own player of an item, so a
    /// playing clip carries on instead of starting over, and `onClose` runs once
    /// the row has it back. Returns false when the post has nothing to open.
    @discardableResult
    func presentMedia(of tweet: Tweet, at position: Int, source: @escaping MediaZoomTransition.SourceProvider,
                      clip: (Int) -> MediaPlayerView? = { _ in nil }, onClose: (() -> Void)? = nil) -> Bool {
        let items = PostMediaItem.items(of: tweet)
        guard let first = items.first else { return false }
        if items.count == 1, first.isPlayable {
            presentFullScreenVideo(first.playbackURL, isGIF: first.kind == .gif, from: clip(0), onClose: onClose)
            return true
        }
        let viewer = MediaViewerViewController(items: items, startPage: position)
        viewer.onClose = onClose
        viewer.enableZoom(source)
        viewer.borrowClip(from: clip(viewer.startPage))
        present(viewer, animated: true)
        return true
    }
}
