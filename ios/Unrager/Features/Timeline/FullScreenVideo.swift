import AVKit
import UIKit

/// The system player for a video opened full screen. Its soundtrack ducks the
/// user's other audio while it is up, and closing it gives that audio back.
/// A GIF has no soundtrack, so it leaves the user's audio alone and repeats
/// like it does inline.
final class FullScreenVideoController: AVPlayerViewController {
    private var loopObserver: NSObjectProtocol?
    private var duckedAudio = false
    /// The row whose player this is, which gets it back on the way out.
    private weak var lender: MediaPlayerView?
    /// Called once the video has closed and the row has its player back, for
    /// the list underneath to start its clips again: it never left the window,
    /// so nothing else tells it that it is in front.
    var onClose: (() -> Void)?

    /// Starts `player` full screen; `isGIF` makes it loop and keeps the user's
    /// audio playing. `lender` is the row it was borrowed from, if any.
    func attach(_ player: AVPlayer, isGIF: Bool, lender: MediaPlayerView? = nil) {
        self.player = player
        self.lender = lender
        duckedAudio = !isGIF
        InlineVideoPlayback.cover = self
        guard isGIF else {
            player.isMuted = false
            player.actionAtItemEnd = .pause
            return
        }
        player.isMuted = true
        player.actionAtItemEnd = .none
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak player] _ in
            player?.seek(to: .zero)
            player?.play()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed else { return }
        player?.pause()
        if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
        loopObserver = nil
        if duckedAudio { MediaAudioSession.deactivate() }
        if let player { lender?.takeBack(player) }
        InlineVideoPlayback.cover = nil
        onClose?()
    }
}

extension UIViewController {
    /// Plays `url` full screen with the system controls. When `source` is the
    /// row's own inline clip its player moves over too, so the picture never
    /// restarts. The system's own transition stays: with a zoom set, AVKit's
    /// Close button does nothing.
    func presentFullScreenVideo(_ url: URL, isGIF: Bool = false, from source: MediaPlayerView? = nil,
                                onClose: (() -> Void)? = nil) {
        if !isGIF { MediaAudioSession.activateFullScreen() }
        let borrowed = source?.lendPlayer()
        let player = borrowed ?? AVPlayer(url: url)
        let controller = FullScreenVideoController()
        controller.attach(player, isGIF: isGIF, lender: borrowed == nil ? nil : source)
        controller.onClose = onClose
        player.play()
        present(controller, animated: true)
    }
}
