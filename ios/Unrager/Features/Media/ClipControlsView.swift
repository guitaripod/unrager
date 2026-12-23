import UIKit

/// The gallery's controls for a clip: play or pause, where it is, how long it
/// is, and its sound, in one glass capsule. The bar follows the clip as it
/// plays, and dragging it shows the frames on the way.
final class ClipControlsView: UIView {
    var onTogglePlay: (() -> Void)?
    var onToggleMute: (() -> Void)?
    /// Called when a drag along the bar starts and ends.
    var onScrub: ((Bool) -> Void)?

    private let glass = UIVisualEffectView.glass(interactive: true)
    private let playButton = UIButton(configuration: .plain())
    private let muteButton = UIButton(configuration: .plain())
    private let elapsedLabel = ClipControlsView.makeTimeLabel()
    private let durationLabel = ClipControlsView.makeTimeLabel()
    private let slider = UISlider()
    private weak var clip: GalleryClip?

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.setCapsuleCorners()
        addManaged(glass)
        glass.pinEdges(to: self)

        for button in [playButton, muteButton] {
            button.configuration?.baseForegroundColor = .white
            button.configuration?.contentInsets = .zero
            button.configuration?.symbolContentTransition = UISymbolContentTransition(.replace)
        }
        playButton.addAction(UIAction { [weak self] _ in self?.onTogglePlay?() }, for: .touchUpInside)
        muteButton.addAction(UIAction { [weak self] _ in self?.onToggleMute?() }, for: .touchUpInside)

        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.3)
        slider.accessibilityLabel = "Position"
        slider.addAction(UIAction { [weak self] _ in self?.onScrub?(true) }, for: .touchDown)
        slider.addAction(UIAction { [weak self] _ in self?.scrubbed(exactly: false) }, for: .valueChanged)
        slider.addAction(UIAction { [weak self] _ in self?.scrubEnded() },
                         for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let row = UIStackView(arrangedSubviews: [playButton, elapsedLabel, slider, durationLabel, muteButton])
        row.alignment = .center
        row.spacing = DesignSystem.Spacing.s
        row.setCustomSpacing(2, after: playButton)
        row.setCustomSpacing(2, after: durationLabel)
        glass.contentView.addManaged(row)
        row.pinEdges(to: glass.contentView, insets: UIEdgeInsets(top: 2, left: 6, bottom: 2, right: 6))
        NSLayoutConstraint.activate([
            playButton.widthAnchor.constraint(equalToConstant: 44),
            playButton.heightAnchor.constraint(equalToConstant: 44),
            muteButton.widthAnchor.constraint(equalToConstant: 44),
            muteButton.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Shows where `clip` is and whether its sound is on.
    func show(_ clip: GalleryClip, muted: Bool) {
        self.clip = clip
        let duration = clip.duration
        slider.isEnabled = duration > 0
        if !slider.isTracking {
            slider.value = duration > 0 ? Float(clip.elapsed / duration) : 0
        }
        elapsedLabel.text = Self.time(slider.isTracking ? Double(slider.value) * duration : clip.elapsed)
        durationLabel.text = duration > 0 ? Self.time(duration) : "–:––"
        slider.accessibilityValue = "\(elapsedLabel.text ?? "") of \(durationLabel.text ?? "")"
        set(playButton, symbol: clip.isPlaying ? "pause.fill" : "play.fill", size: 18,
            label: clip.isPlaying ? "Pause" : "Play")
        set(muteButton, symbol: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 14,
            label: muted ? "Unmute" : "Mute")
    }

    /// "0:07", "12:30", "1:02:05".
    static func time(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds.isFinite ? seconds : 0))
        let (hours, minutes, rest) = (whole / 3600, whole / 60 % 60, whole % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    /// Changes a button's symbol only when it differs, so its replace animation
    /// runs once per change rather than ten times a second.
    private func set(_ button: UIButton, symbol: String, size: CGFloat, label: String) {
        guard button.accessibilityLabel != label else { return }
        button.accessibilityLabel = label
        button.configuration?.image = DesignSystem.icon(symbol, pointSize: size, weight: .semibold)
    }

    private func scrubbed(exactly: Bool) {
        guard let clip else { return }
        clip.seek(to: Double(slider.value), exactly: exactly)
        elapsedLabel.text = Self.time(Double(slider.value) * clip.duration)
    }

    private func scrubEnded() {
        scrubbed(exactly: true)
        onScrub?(false)
    }

    private static func makeTimeLabel() -> UILabel {
        let label = UILabel()
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.isAccessibilityElement = false
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }
}
