import AVFoundation
import UIKit
import UnragerKit

/// The player behind one clip or GIF in the gallery. The clip that was tapped
/// may bring the row's own `AVPlayer` along, so it carries on from the frame it
/// was on and goes back to the row where the gallery left it. A GIF loops and
/// is always silent; a clip stops on its last frame.
@MainActor
final class GalleryClip {
    let player: AVPlayer
    let isGIF: Bool

    /// Called when playing starts, stops, ends or fails, and as time passes.
    var onChange: (() -> Void)?

    /// Whether the clip has been told to play and hasn't ended or been paused.
    private(set) var isPlaying = false
    private(set) var hasFailed = false

    private weak var lender: MediaPlayerView?
    private var timeObserver: Any?
    private var endObserver: (any NSObjectProtocol)?
    private var statusObservation: NSKeyValueObservation?

    init(url: URL, isGIF: Bool, borrowedFrom lender: MediaPlayerView?) {
        self.isGIF = isGIF
        let borrowed = lender?.lendPlayer()
        player = borrowed ?? AVPlayer(url: url)
        self.lender = borrowed == nil ? nil : lender
        player.actionAtItemEnd = isGIF ? .none : .pause
        observe()
    }

    var duration: Double {
        guard let duration = player.currentItem?.duration, duration.isNumeric else { return 0 }
        return max(0, duration.seconds)
    }

    var elapsed: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var isAtEnd: Bool { duration > 0 && elapsed >= duration - 0.05 }

    /// Plays from where the clip is, or from the start once it has ended.
    func play(muted: Bool) {
        player.isMuted = isGIF || muted
        if isAtEnd { player.seek(to: .zero) }
        isPlaying = true
        player.play()
        onChange?()
    }

    func pause() {
        guard isPlaying else { return }
        isPlaying = false
        player.pause()
        onChange?()
    }

    /// Moves to `fraction` of the clip. While a finger is dragging the nearest
    /// easy frame will do, so the picture keeps up; the exact one is found once
    /// it lets go.
    func seek(to fraction: Double, exactly: Bool) {
        guard duration > 0 else { return }
        let time = CMTime(seconds: duration * min(max(0, fraction), 1), preferredTimescale: 600)
        let slack = exactly ? CMTime.zero : CMTime(seconds: 0.2, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: slack, toleranceAfter: slack)
    }

    /// Stops the clip for good and gives a borrowed player back to its row.
    func finish() {
        onChange = nil
        isPlaying = false
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        lender?.takeBack(player)
        lender = nil
    }

    private func observe() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onChange?() }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reachedEnd() }
        }
        statusObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in self?.failed() }
        }
    }

    private func reachedEnd() {
        if isGIF {
            player.seek(to: .zero)
            if isPlaying { player.play() }
        } else {
            isPlaying = false
        }
        onChange?()
    }

    private func failed() {
        AppLogger.shared.warn("gallery clip failed to load: \(String(describing: player.currentItem?.error))",
                              category: .media)
        hasFailed = true
        isPlaying = false
        onChange?()
    }
}
