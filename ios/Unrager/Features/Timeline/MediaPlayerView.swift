import AVFoundation
import UIKit
import UnragerKit

/// Inline, autoplaying video surface backed by a streamed `AVPlayer`. Streams
/// from the server media proxy (which forwards real `video/mp4` bytes), shows
/// the poster image until the first frame is ready, loops forever, and stays
/// muted. The box takes the clip's own shape up to `MediaShape`'s limits, so
/// the picture fills it with no bars. A clip beyond them (or of unknown shape)
/// is shown whole (`.resizeAspect`) over a blurred copy of its poster rather
/// than over black, never cropped. Reuse-safe: `tearDown()`
/// releases the player and its observers so a recycled cell never plays the
/// previous tweet's clip.
final class MediaPlayerView: UIView {

    /// Session-wide inline-audio preference. Inline clips autoplay muted (like
    /// X); tapping any clip's speaker unmutes them all for the session and
    /// switches the audio session to `.playback`. Resets to muted on relaunch.
    static var audioEnabled = false

    private let host = PlayerHostView()
    private var playerLayer: AVPlayerLayer { host.playerLayer }
    private let ambient = AmbientBackdropView(frame: .zero)
    private let poster = AsyncImageView(frame: .zero)
    private let playBadge = UIImageView()
    private let gifBadge = UILabel()
    private let muteButton = HitSlopButton(type: .system)
    private var player: AVPlayer?
    private var pendingVideoURL: URL?
    private var isGIF = false
    private var statusObservation: NSKeyValueObservation?
    private var displayObservation: NSKeyValueObservation?
    private nonisolated(unsafe) var loopObserver: (any NSObjectProtocol)?
    private var aspectConstraint: NSLayoutConstraint?
    private var frameRatio: CGFloat = 16.0 / 9.0
    /// Set while the full-screen player has this clip's `AVPlayer`: the feed
    /// going quiet behind it must not pause what is being watched.
    private(set) var isLent = false
    /// Called when the clip has run to its end and is back on its first frame,
    /// instead of it starting over: a post with several clips lets the next one
    /// have its turn. Nil loops the clip.
    var onReachedEnd: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIgnoresInvertColors = true
        clipsToBounds = true
        backgroundColor = .black
        setAspectRatio(16.0 / 9.0)

        ambient.translatesAutoresizingMaskIntoConstraints = false
        addManaged(ambient)
        ambient.pinEdges(to: self)
        host.translatesAutoresizingMaskIntoConstraints = false
        addManaged(host)
        host.pinEdges(to: self)
        poster.translatesAutoresizingMaskIntoConstraints = false
        addManaged(poster)
        poster.pinEdges(to: self)

        playBadge.image = DesignSystem.icon("play.circle.fill", pointSize: 44)
        playBadge.tintColor = .white
        playBadge.translatesAutoresizingMaskIntoConstraints = false
        addManaged(playBadge)

        gifBadge.text = "GIF"
        gifBadge.font = DesignSystem.Typography.system(11, weight: .bold)
        gifBadge.textColor = .white
        gifBadge.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        gifBadge.textAlignment = .center
        gifBadge.layer.cornerRadius = 4
        gifBadge.layer.masksToBounds = true
        gifBadge.isHidden = true
        addManaged(gifBadge)

        var config = UIButton.Configuration.plain()
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        config.background.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        config.baseForegroundColor = .white
        config.symbolContentTransition = UISymbolContentTransition(.replace)
        muteButton.configuration = config
        muteButton.translatesAutoresizingMaskIntoConstraints = false
        muteButton.isHidden = true
        muteButton.addAction(UIAction { [weak self] _ in self?.toggleMute() }, for: .touchUpInside)
        addManaged(muteButton)

        NSLayoutConstraint.activate([
            playBadge.centerXAnchor.constraint(equalTo: centerXAnchor),
            playBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            gifBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            gifBadge.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            gifBadge.widthAnchor.constraint(equalToConstant: 34),
            gifBadge.heightAnchor.constraint(equalToConstant: 18),
            muteButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            muteButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            muteButton.widthAnchor.constraint(equalToConstant: 32),
            muteButton.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    /// Flips the session-wide inline-audio preference, applies it to the live
    /// player, and switches the audio session to `.playback` so sound is audible
    /// even with the ring switch on — or, muting again, back to the passive one.
    private func toggleMute() {
        Haptics.selection()
        Self.audioEnabled.toggle()
        if Self.audioEnabled { MediaAudioSession.activatePlayback() } else { MediaAudioSession.deactivate() }
        player?.isMuted = !Self.audioEnabled
        updateMuteIcon()
    }

    private func updateMuteIcon() {
        let symbol = Self.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill"
        muteButton.configuration?.image = DesignSystem.icon(symbol, pointSize: 13, weight: .semibold)
        muteButton.accessibilityLabel = Self.audioEnabled ? "Mute" : "Unmute"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setRounded(_ radius: CGFloat) {
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
    }

    /// Sizes the player box from a width ÷ height aspect by replacing the
    /// height-to-width constraint (cheaper than mutating a multiplier and avoids
    /// stale priorities on reuse). The clip fills the box, which already has its
    /// shape, so no black shows around it.
    func setAspectRatio(_ ratio: CGFloat) {
        aspectConstraint?.isActive = false
        let safe = ratio > 0 ? ratio : 16.0 / 9.0
        let constraint = heightAnchor.constraint(equalTo: widthAnchor, multiplier: 1.0 / safe)
        constraint.priority = .defaultHigh
        constraint.isActive = true
        aspectConstraint = constraint
    }

    /// Shows the poster and remembers the clip, but creates NO `AVPlayer` and
    /// starts NO decode — so scrolling a video cell into view costs nothing.
    /// Playback begins only when `play()` is called (by the feed once it's at
    /// rest and this is the focused clip). Configuring the same clip again
    /// while its player is live (a like, an expanded body or newly loaded emoji
    /// re-rendering the row) only reshapes the box, so playback and sound
    /// carry on where they were.
    func configure(posterURL: URL?, videoURL: URL, isGIF: Bool, aspectRatio: CGFloat, fills: Bool,
                   posterSize: CGSize, imagesEnabled: Bool) {
        if videoURL == pendingVideoURL, player != nil, isGIF == self.isGIF {
            applyShape(aspectRatio: aspectRatio, fills: fills)
            updateMuteIcon()
            return
        }
        tearDown()
        applyShape(aspectRatio: aspectRatio, fills: fills)
        poster.fadesIn = true
        poster.onLoad = { [weak self] image in self?.fit(to: image, key: posterURL?.absoluteString) }
        pendingVideoURL = videoURL
        self.isGIF = isGIF
        gifBadge.isHidden = !isGIF
        playBadge.isHidden = false
        muteButton.isHidden = isGIF
        updateMuteIcon()
        if imagesEnabled {
            poster.load(url: posterURL, targetSize: posterSize)
        } else {
            poster.cancel()
        }
    }

    private func applyShape(aspectRatio: CGFloat, fills: Bool) {
        frameRatio = aspectRatio
        setAspectRatio(aspectRatio)
        setFilling(fills)
    }

    /// Fills the box with the clip when it is the box's shape, and otherwise
    /// shows it whole over the soft backdrop.
    private func setFilling(_ fills: Bool) {
        playerLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
        poster.contentMode = fills ? .scaleAspectFill : .scaleAspectFit
        if fills { ambient.clear() }
    }

    /// Settles fill or whole from the poster itself once it lands, since its
    /// shape is the clip's, whatever the server said before.
    private func fit(to image: UIImage, key: String?) {
        let fills = MediaShape.matches(image.size, in: CGSize(width: frameRatio, height: 1))
        setFilling(fills)
        if !fills { ambient.show(from: image, key: key ?? "poster-\(image.hash)") }
    }

    /// Lazily creates the player on first call (off the scroll path), loops
    /// forever, plays muted. Cheap to call repeatedly — resumes an existing player.
    func play() {
        guard !isLent, let player = livePlayer() else { return }
        if Self.audioEnabled, !isGIF { MediaAudioSession.activatePlayback() }
        player.play()
    }

    /// The clip's player, made the first time it is needed.
    private func livePlayer() -> AVPlayer? {
        if let player { return player }
        guard let url = pendingVideoURL else { return nil }
        let made = AVPlayer(url: url)
        player = made
        playerLayer.player = made
        observeReadiness(of: made)
        playInline(made)
        return made
    }

    /// Sets `player` up the way a clip plays in a row: looping, and as loud as
    /// the session's inline sound allows.
    private func playInline(_ player: AVPlayer) {
        player.isMuted = isGIF || !Self.audioEnabled
        player.actionAtItemEnd = .none
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem, queue: .main) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                player?.seek(to: .zero)
                guard let onReachedEnd = self?.onReachedEnd else {
                    player?.play()
                    return
                }
                onReachedEnd()
            }
        }
    }

    private func stopLooping() {
        if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
        loopObserver = nil
    }

    func pause() {
        guard !isLent else { return }
        player?.pause()
    }

    /// Hands the clip's own player to the full-screen one, so the video goes on
    /// from the frame on screen with everything it has buffered, instead of a
    /// second player starting over from black. The row keeps drawing it until
    /// it comes back through `takeBack(_:)`.
    func lendPlayer() -> AVPlayer? {
        guard !isLent, let player = livePlayer() else { return nil }
        isLent = true
        stopLooping()
        return player
    }

    /// What the clip shows this instant as a view that scales with its frame, or
    /// nil while it is still on its poster.
    func pictureSnapshot() -> UIView? {
        guard poster.alpha == 0 else { return nil }
        return host.snapshotView(afterScreenUpdates: false)
    }

    /// Returns a lent player to the row, which plays on from where full screen
    /// left off. A row that has moved on to another post in the meantime has
    /// let go of it already, and leaves it alone.
    func takeBack(_ returned: AVPlayer) {
        guard isLent, returned === player else { return }
        isLent = false
        playInline(returned)
        if let item = returned.currentItem, item.duration.isNumeric,
           returned.currentTime().seconds > item.duration.seconds - 0.1 {
            returned.seek(to: .zero)
        }
    }

    /// Fades the poster only once the layer has a decoded frame to show (a
    /// player that is merely `readyToPlay` may still be buffering on a slow
    /// link, which would leave a black box), and brings the poster back if the
    /// clip fails to load.
    private func observeReadiness(of player: AVPlayer) {
        displayObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor in self?.firstFrameReady() }
        }
        statusObservation = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in self?.playbackFailed() }
        }
    }

    private func firstFrameReady() {
        guard player != nil, playerLayer.isReadyForDisplay else { return }
        UIView.animate(withDuration: 0.2) { self.poster.alpha = 0 }
        playBadge.isHidden = true
    }

    /// Puts the poster back and drops the failed player, so the next time the
    /// row comes to rest a fresh one tries again; a failed item never recovers.
    private func playbackFailed() {
        guard let player else { return }
        AppLogger.shared.warn("inline video failed to load: \(String(describing: player.currentItem?.error))",
                              category: .timeline)
        releasePlayer()
    }

    /// Drops the player, its buffered item and observers while keeping the
    /// poster and the clip's address, so an off-screen row holds no decoder
    /// and starts again from its poster when it next comes to rest on screen.
    func releasePlayer() {
        displayObservation?.invalidate()
        displayObservation = nil
        statusObservation?.invalidate()
        statusObservation = nil
        stopLooping()
        if !isLent { player?.pause() }
        isLent = false
        player = nil
        playerLayer.player = nil
        poster.layer.removeAllAnimations()
        poster.alpha = 1
        playBadge.isHidden = false
    }

    func tearDown() {
        ambient.clear()
        releasePlayer()
        pendingVideoURL = nil
        poster.cancel()
        muteButton.isHidden = true
    }

    deinit {
        statusObservation?.invalidate()
        displayObservation?.invalidate()
        if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
    }
}

/// A view whose layer is the `AVPlayerLayer`, so the video can sit between the
/// soft backdrop behind it and the poster in front.
final class PlayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// A button whose touch target reaches past its visible bounds, so a small
/// control drawn over video still meets the 44 pt minimum without growing.
private final class HitSlopButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let dx = max(0, (44 - bounds.width) / 2)
        let dy = max(0, (44 - bounds.height) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }
}
