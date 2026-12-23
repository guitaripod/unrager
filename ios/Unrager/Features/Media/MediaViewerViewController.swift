import AVFoundation
import UIKit
import UnragerKit

/// Everything a post carries, full screen: its photos, clips and GIFs side by
/// side in their own order. Swipe between them, or go straight to one from the
/// small pictures along the bottom; pinch or double-tap a photo to zoom; drag
/// up or down, or pinch it closed, to put it back in its post. A photo is
/// loaded at up to 4,096 px through the media proxy and the shared image
/// pipeline, over the feed's copy. A clip carries on from where the row was
/// playing it, and goes back there. A tap hides the controls.
final class MediaViewerViewController: UIViewController {
    let startPage: Int
    private(set) var page: Int
    /// Called once the gallery has closed and any borrowed clip is back in its
    /// row, for the list underneath to start its clips again.
    var onClose: (() -> Void)?

    private let items: [PostMediaItem]
    private let layout = UICollectionViewFlowLayout()
    private lazy var pages = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private let dimView = UIView()
    private let filmstrip: MediaFilmstripView
    private let clipControls = ClipControlsView()
    private let closeButton = UIButton(configuration: .unragerGlass())
    private let shareButton = UIButton(configuration: .unragerGlass())
    private let saveButton = UIButton(configuration: .unragerGlass())
    private let altButton = UIButton(configuration: .unragerGlass())
    private let captionPanel = EdgeShadeView(edge: .bottom, darkest: 0.85)
    /// Behind the controls, so white symbols and dimmed thumbnails read over a
    /// white screenshot as they do over black.
    private let topShade = EdgeShadeView(edge: .top, darkest: 0.45)
    private let bottomShade = EdgeShadeView(edge: .bottom, darkest: 0.6)
    private let captionScroll = UIScrollView()
    private let captionLabel = UILabel()

    private var zoomTransition: MediaZoomTransition?
    private var sourceProvider: MediaZoomTransition.SourceProvider?
    /// The tile whose picture is up, left empty in the feed until it comes back.
    private var hiddenTile: UIView?
    /// The frame the tapped clip was on, for the opening zoom.
    private var startStill: UIView?

    private var clips: [Int: GalleryClip] = [:]
    private weak var lender: MediaPlayerView?
    private var isMuted = false
    private var soundIsOn = false
    private var isScrubbing = false
    private var resumesAfterScrub = false
    private var wasPlaying = false
    private var idleTimer: Task<Void, Never>?

    /// The page size the pages were last laid out for; a scroll reported at any
    /// other size is the window changing shape, not a finger.
    private var pageSize = CGSize.zero
    /// Set while the pages glide to one picked below, so the ones passed on the
    /// way are not opened.
    private var isGliding = false
    private var chromeVisible = true
    /// Whether the controls went away on their own, for a zoom or a clip left to
    /// play, and so come back on their own too.
    private var hiddenByItself = false
    private var isDragging = false
    private var captionExpanded = false

    private static let maxPixel: CGFloat = 4096
    private static let idleSeconds: Double = 3
    /// How far a drag must go, or how fast it must be let go, to close.
    private static let closingDistance: CGFloat = 110
    private static let closingSpeed: CGFloat = 700

    init(items: [PostMediaItem], startPage: Int) {
        self.items = items
        self.startPage = min(max(0, startPage), max(0, items.count - 1))
        page = self.startPage
        filmstrip = MediaFilmstripView(items: items)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
        modalPresentationCapturesStatusBarAppearance = true
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Opts into the zoom out of the feed. Retains the transition (the
    /// controller's `transitioningDelegate` is weak); `sourceProvider` gives the
    /// tile of each page.
    func enableZoom(_ sourceProvider: @escaping MediaZoomTransition.SourceProvider) {
        let transition = MediaZoomTransition(viewer: self, sourceProvider: sourceProvider)
        self.sourceProvider = sourceProvider
        zoomTransition = transition
        transitioningDelegate = transition
    }

    /// Takes over the player of the tapped clip from its row.
    func borrowClip(from row: MediaPlayerView?) {
        guard items[startPage].isPlayable, let row else { return }
        startStill = row.pictureSnapshot()
        lender = row
    }

    override var prefersStatusBarHidden: Bool { true }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
    override var prefersHomeIndicatorAutoHidden: Bool { !chromeVisible }

    // MARK: - Life

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityViewIsModal = true
        dimView.backgroundColor = .black
        view.addManaged(dimView)
        dimView.pinEdges(to: view)
        configurePages()
        configureChrome()

        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.delegate = self
        drag.maximumNumberOfTouches = 1
        view.addGestureRecognizer(drag)
        prefetchNeighbors()
        startClip()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        InlineVideoPlayback.cover = self
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed else { return }
        idleTimer?.cancel()
        finishClips()
        showTile()
        InlineVideoPlayback.cover = nil
        onClose?()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = pages.bounds.size
        guard size != pageSize, size.width > 0, size.height > 0 else { return }
        pageSize = .zero
        layout.itemSize = size
        layout.invalidateLayout()
        pages.layoutIfNeeded()
        pages.contentOffset = CGPoint(x: CGFloat(page) * size.width, y: 0)
        pageSize = size
    }

    override func accessibilityPerformEscape() -> Bool {
        dismiss(animated: true)
        return true
    }

    // MARK: - Zoom to and from the feed

    /// The clip's frame at the moment it was tapped, once.
    func takeStartStill() -> UIView? {
        defer { startStill = nil }
        return startStill
    }

    /// The picture on show and where it is, for the closing zoom.
    func flight(in container: UIView) -> MediaFlight? { currentCell?.flight(in: container) }

    /// Hides the pages while the zoom's own copy of the picture is in the air.
    func setPagesHidden(_ hidden: Bool) { pages.alpha = hidden ? 0 : 1 }

    /// Leaves the tile of `page` empty in the feed and fills the one before it
    /// again. Only a tile is ever hidden, never a whole row's media.
    func hideTile(forPage page: Int) {
        let tile = sourceProvider?(page) as? AsyncImageView
        guard tile !== hiddenTile else { return }
        hiddenTile?.isHidden = false
        hiddenTile = tile
        tile?.isHidden = true
    }

    func showTile() {
        hiddenTile?.isHidden = false
        hiddenTile = nil
    }

    // MARK: - Pages

    private var currentCell: GalleryPageCell? {
        pages.cellForItem(at: IndexPath(item: page, section: 0)) as? GalleryPageCell
    }

    private func configurePages() {
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        pages.isPagingEnabled = true
        pages.backgroundColor = .clear
        pages.showsHorizontalScrollIndicator = false
        pages.contentInsetAdjustmentBehavior = .never
        pages.alwaysBounceHorizontal = items.count > 1
        pages.dataSource = self
        pages.delegate = self
        pages.register(GalleryPhotoCell.self, forCellWithReuseIdentifier: GalleryPhotoCell.reuseID)
        pages.register(GalleryClipCell.self, forCellWithReuseIdentifier: GalleryClipCell.reuseID)
        view.addManaged(pages)
        let overhang = GalleryPageCell.gap / 2
        pages.pinEdges(to: view, insets: UIEdgeInsets(top: 0, left: -overhang, bottom: 0, right: -overhang))
    }

    /// What stands in for a page until its own picture lands: the feed's copy,
    /// or the small one from the row below.
    private func placeholder(at page: Int) -> UIImage? {
        (sourceProvider?(page) as? UIImageView)?.image.flatMap { page < PhotoMosaic.maxPhotos ? $0 : nil }
            ?? filmstrip.thumbnail(at: page)
    }

    /// Fetches the photos either side, so swiping to them shows the picture.
    private func prefetchNeighbors() {
        for neighbour in [page - 1, page + 1] where items.indices.contains(neighbour) && !items[neighbour].isPlayable {
            ImageLoader.prefetch(items[neighbour].fileURL, maxPixel: Self.maxPixel)
        }
    }

    private func spokenLabel(at page: Int) -> String {
        [PostMediaItem.position(page, in: items), items[page].altText].compactMap { $0 }.joined(separator: ". ")
    }

    /// Makes `next` the open page: its tile, its clip, its description and its
    /// place in the row below.
    private func open(_ next: Int) {
        guard next != page, items.indices.contains(next) else { return }
        let previous = page
        page = next
        wasPlaying = false
        clips[previous]?.pause()
        if hiddenByItself { setChrome(visible: true) }
        filmstrip.show(page: next, animated: true)
        if hiddenTile != nil { hideTile(forPage: next) }
        prefetchNeighbors()
        updateActions()
        updateCaption()
        startClip()
        UIAccessibility.post(notification: .pageScrolled, argument: spokenLabel(at: next))
    }

    /// Goes to `next`, gliding there, or at once while a finger runs along the
    /// small pictures.
    private func go(to next: Int, gliding: Bool) {
        guard next != page, items.indices.contains(next), pageSize.width > 0 else { return }
        let offset = CGPoint(x: CGFloat(next) * pageSize.width, y: 0)
        let glides = gliding && !UIAccessibility.isReduceMotionEnabled
        isGliding = true
        open(next)
        pages.setContentOffset(offset, animated: glides)
        if !glides { isGliding = false }
    }

    // MARK: - Clips

    private func clip(at page: Int) -> GalleryClip? {
        guard items.indices.contains(page), items[page].isPlayable else { return nil }
        if let clip = clips[page] { return clip }
        let made = GalleryClip(url: items[page].playbackURL, isGIF: items[page].kind == .gif,
                               borrowedFrom: page == startPage ? lender : nil)
        lender = page == startPage ? nil : lender
        clips[page] = made
        made.onChange = { [weak self] in self?.clipChanged(at: page) }
        return made
    }

    /// Plays the open page's clip. The one that was tapped always plays; one
    /// swiped to waits for its play button when the system says not to autoplay.
    private func startClip() {
        guard let clip = clip(at: page) else {
            updateSound()
            applyChrome(animated: true)
            return
        }
        cell(at: page)?.follow(clip)
        updateSound()
        if page == startPage || UIAccessibility.isVideoAutoplayEnabled { clip.play(muted: isMuted) }
        clipControls.show(clip, muted: isMuted)
        applyChrome(animated: true)
    }

    private func cell(at page: Int) -> GalleryClipCell? {
        pages.cellForItem(at: IndexPath(item: page, section: 0)) as? GalleryClipCell
    }

    private func clipChanged(at changed: Int) {
        guard let clip = clips[changed] else { return }
        cell(at: changed)?.follow(clip)
        guard changed == page else { return }
        clipControls.show(clip, muted: isMuted)
        guard clip.isPlaying != wasPlaying else { return }
        wasPlaying = clip.isPlaying
        if clip.isPlaying {
            hideChromeWhenIdle()
        } else if !isScrubbing {
            idleTimer?.cancel()
            setChrome(visible: true)
        }
    }

    private func togglePlay() {
        guard let clip = clip(at: page) else { return }
        clip.isPlaying ? clip.pause() : clip.play(muted: isMuted)
    }

    private func toggleMute() {
        guard let clip = clip(at: page) else { return }
        Haptics.selection()
        isMuted.toggle()
        clip.player.isMuted = isMuted
        clipControls.show(clip, muted: isMuted)
        updateSound()
        hideChromeWhenIdle()
    }

    private func scrub(_ active: Bool) {
        guard let clip = clip(at: page), active != isScrubbing else { return }
        isScrubbing = active
        if active {
            resumesAfterScrub = clip.isPlaying
            clip.pause()
        } else if resumesAfterScrub {
            clip.play(muted: isMuted)
        }
    }

    /// Starts a clip that failed over again with a fresh player.
    private func retryClip() {
        clips[page]?.finish()
        clips[page] = nil
        cell(at: page)?.letGo()
        startClip()
    }

    /// Ducks other apps' audio while a clip with sound is open, and gives it
    /// back on a photo, a GIF or a muted clip.
    private func updateSound() {
        let wanted = !isMuted && items[page].kind == .clip
        guard wanted != soundIsOn else { return }
        soundIsOn = wanted
        wanted ? MediaAudioSession.activateFullScreen() : MediaAudioSession.deactivate()
    }

    /// Stops every clip and gives a borrowed player back to its row.
    func finishClips() {
        for (page, clip) in clips {
            cell(at: page)?.letGo()
            clip.finish()
        }
        clips = [:]
        if soundIsOn { MediaAudioSession.deactivate() }
        soundIsOn = false
    }

    // MARK: - Dragging away

    /// Moves the page with the finger, shrinking it and letting the feed show
    /// through the further it goes, up or down.
    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        switch gesture.state {
        case .began:
            isDragging = true
            applyChrome(animated: true)
        case .changed:
            drag(by: translation, from: gesture.location(in: view))
        case .ended where closes(translation.y, speed: gesture.velocity(in: view).y):
            dismiss(animated: true)
        case .ended, .cancelled, .failed:
            settleBack()
        default: break
        }
    }

    /// Whether letting go here closes: far enough, or thrown, and not on the way
    /// back.
    private func closes(_ distance: CGFloat, speed: CGFloat) -> Bool {
        let away = distance < 0 ? -speed : speed
        return away > Self.closingSpeed || (abs(distance) > Self.closingDistance && away > -100)
    }

    private func drag(by translation: CGPoint, from finger: CGPoint) {
        guard let stage = currentCell?.stage else { return }
        let progress = min(1, abs(translation.y) / max(1, view.bounds.height * 0.5))
        let scale = UIAccessibility.isReduceMotionEnabled ? 1 : 1 - 0.4 * progress
        let grip = CGPoint(x: finger.x - translation.x - view.bounds.midX, y: finger.y - translation.y - view.bounds.midY)
        stage.transform = CGAffineTransform(
            translationX: translation.x + grip.x * (1 - scale), y: translation.y + grip.y * (1 - scale))
            .scaledBy(x: scale, y: scale)
        dimView.alpha = 1 - progress
    }

    private func settleBack() {
        isDragging = false
        applyChrome(animated: true)
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.currentCell?.stage.transform = .identity
            self.dimView.alpha = 1
        }
    }

    // MARK: - Controls

    private func configureChrome() {
        configure(closeButton, symbol: "xmark", label: "Close") { [weak self] in self?.dismiss(animated: true) }
        configure(shareButton, symbol: "square.and.arrow.up", label: "Share") { [weak self] in self?.shareCurrent() }
        configure(saveButton, symbol: "square.and.arrow.down", label: "Save to Photos") { [weak self] in
            self?.saveCurrent()
        }
        clipControls.onTogglePlay = { [weak self] in self?.togglePlay() }
        clipControls.onToggleMute = { [weak self] in self?.toggleMute() }
        clipControls.onScrub = { [weak self] active in self?.scrub(active) }
        filmstrip.isHidden = items.count < 2
        filmstrip.show(page: page, animated: false)
        filmstrip.onSelect = { [weak self] page, running in self?.go(to: page, gliding: !running) }

        for shade in [topShade, bottomShade] {
            shade.isUserInteractionEnabled = false
            view.addManaged(shade)
        }
        configureCaption()
        for control in [closeButton, saveButton, shareButton, clipControls, filmstrip, altButton] as [UIView] {
            view.addManaged(control)
        }
        let safe = view.safeAreaLayoutGuide
        let controlsWidth = clipControls.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -32)
        controlsWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            topShade.topAnchor.constraint(equalTo: view.topAnchor),
            topShade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topShade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topShade.bottomAnchor.constraint(equalTo: closeButton.bottomAnchor, constant: 36),
            bottomShade.topAnchor.constraint(equalTo: clipControls.topAnchor, constant: -48),
            bottomShade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomShade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomShade.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            closeButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            closeButton.leadingAnchor.constraint(
                equalTo: view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal)).leadingAnchor, constant: 16),
            shareButton.topAnchor.constraint(equalTo: closeButton.topAnchor),
            shareButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            saveButton.topAnchor.constraint(equalTo: closeButton.topAnchor),
            saveButton.trailingAnchor.constraint(equalTo: shareButton.leadingAnchor, constant: -12),
            filmstrip.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            filmstrip.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8),
            filmstrip.leadingAnchor.constraint(greaterThanOrEqualTo: altButton.trailingAnchor, constant: 12),
            clipControls.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            clipControls.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
            controlsWidth,
            clipControls.bottomAnchor.constraint(equalTo: filmstrip.topAnchor, constant: -16),
            altButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            altButton.centerYAnchor.constraint(equalTo: filmstrip.centerYAnchor),
            altButton.heightAnchor.constraint(equalToConstant: 44),
        ])
        for button in [closeButton, saveButton, shareButton] {
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        filmstrip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        updateActions()
        updateCaption()
    }

    private func configure(_ button: UIButton, symbol: String, label: String, action: @escaping () -> Void) {
        button.configuration?.image = DesignSystem.icon(symbol, pointSize: 16, weight: .semibold)
        button.configuration?.baseForegroundColor = .white
        button.configuration?.cornerStyle = .capsule
        button.configuration?.contentInsets = .zero
        button.accessibilityLabel = label
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    /// Names Share and Save after the open page, and lets Save take the whole
    /// post when there is more than one.
    private func updateActions() {
        let item = items[page]
        shareButton.accessibilityLabel = PostMediaItem.action("Share", on: page, in: items)
        guard items.count > 1 else { return }
        saveButton.showsMenuAsPrimaryAction = true
        saveButton.menu = UIMenu(children: [
            saveItemAction(tweetID: item.tweetID, index: item.mediaIndex, isVideo: item.isPlayable,
                           title: PostMediaItem.action("Save", on: page, in: items)),
            saveAllAction(tweetID: item.tweetID, items: items.map { (index: $0.mediaIndex, isVideo: $0.isPlayable) }),
        ])
    }

    /// Shows or hides the controls after a tap, or a zoom. VoiceOver users keep
    /// them.
    private func setChrome(visible: Bool) {
        guard visible != chromeVisible, visible || !UIAccessibility.isVoiceOverRunning else { return }
        chromeVisible = visible
        hiddenByItself = false
        applyChrome(animated: true)
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    private func toggleChrome() {
        setChrome(visible: !chromeVisible)
        hideChromeWhenIdle()
    }

    /// Clears the controls away from a photo being looked at closely, and brings
    /// them back when the whole of it is on show again.
    private func zoomChanged(_ zoomed: Bool) {
        if zoomed, chromeVisible {
            setChrome(visible: false)
            hiddenByItself = !chromeVisible
        } else if !zoomed, hiddenByItself {
            setChrome(visible: true)
        }
    }

    /// Clears the controls off a clip that has been left to play for a moment.
    private func hideChromeWhenIdle() {
        idleTimer?.cancel()
        guard chromeVisible, items[page].kind == .clip, clips[page]?.isPlaying == true else { return }
        idleTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleSeconds))
            guard !Task.isCancelled, let self, self.clips[self.page]?.isPlaying == true,
                  !self.captionExpanded, !self.isDragging, self.presentedViewController == nil else { return }
            self.setChrome(visible: false)
            self.hiddenByItself = !self.chromeVisible
        }
    }

    private func applyChrome(animated: Bool) {
        let shown = chromeVisible && !isDragging
        let hasAlt = items[page].altText != nil
        let states: [(UIView, Bool)] = [
            (closeButton, shown), (shareButton, shown), (saveButton, shown), (filmstrip, shown),
            (altButton, shown && hasAlt && !captionExpanded),
            (captionPanel, shown && hasAlt && captionExpanded),
            (clipControls, shown && items[page].kind == .clip && !captionExpanded && clips[page]?.hasFailed != true),
        ]
        let needsBottomShade = shown && !captionExpanded && (items.count > 1 || hasAlt)
        let apply = {
            self.topShade.alpha = shown ? 1 : 0
            self.bottomShade.alpha = needsBottomShade ? 1 : 0
            for (view, shown) in states {
                view.alpha = shown ? 1 : 0
                view.accessibilityElementsHidden = !shown
                view.isUserInteractionEnabled = shown
            }
        }
        guard animated else { return apply() }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                       animations: apply)
    }

    // MARK: - Description

    /// The ALT button at the bottom-leading corner, and the description it
    /// opens: a scrollable caption over a gradient along the bottom edge.
    private func configureCaption() {
        altButton.configuration?.attributedTitle = AttributedString("ALT", attributes: AttributeContainer([
            .font: DesignSystem.Typography.system(13, weight: .heavy)]))
        altButton.configuration?.baseForegroundColor = .white
        altButton.configuration?.cornerStyle = .capsule
        altButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 13, bottom: 0, trailing: 13)
        altButton.accessibilityLabel = "Show description"
        altButton.addAction(UIAction { [weak self] _ in self?.setCaptionExpanded(true) }, for: .touchUpInside)

        captionLabel.numberOfLines = 0
        captionLabel.font = DesignSystem.Typography.body()
        captionLabel.textColor = .white
        captionScroll.indicatorStyle = .white
        captionScroll.addManaged(captionLabel)
        captionPanel.addManaged(captionScroll)
        captionPanel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(collapseCaption)))
        view.addManaged(captionPanel)

        let fitsContent = captionScroll.heightAnchor.constraint(equalTo: captionScroll.contentLayoutGuide.heightAnchor)
        fitsContent.priority = .defaultLow
        let guide = makeContentGuide()
        let foot = items.count > 1 ? -(MediaFilmstripView.thumbnailSize.height + 22) : -16
        NSLayoutConstraint.activate([
            captionPanel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            captionPanel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            captionPanel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            captionScroll.topAnchor.constraint(equalTo: captionPanel.topAnchor, constant: 56),
            captionScroll.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            captionScroll.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
            captionScroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: foot),
            captionScroll.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.35),
            fitsContent,
            captionLabel.topAnchor.constraint(equalTo: captionScroll.contentLayoutGuide.topAnchor),
            captionLabel.bottomAnchor.constraint(equalTo: captionScroll.contentLayoutGuide.bottomAnchor),
            captionLabel.leadingAnchor.constraint(equalTo: captionScroll.frameLayoutGuide.leadingAnchor),
            captionLabel.trailingAnchor.constraint(equalTo: captionScroll.frameLayoutGuide.trailingAnchor),
        ])
    }

    private func setCaptionExpanded(_ expanded: Bool) {
        captionExpanded = expanded
        captionScroll.contentOffset = .zero
        applyChrome(animated: true)
        hideChromeWhenIdle()
        UIAccessibility.post(notification: .layoutChanged, argument: expanded ? captionLabel : altButton)
    }

    @objc private func collapseCaption() { setCaptionExpanded(false) }

    /// Shows the open page's description in the caption, keeping it open across
    /// pages that have one.
    private func updateCaption() {
        captionLabel.text = items[page].altText
        if captionLabel.text == nil { captionExpanded = false }
        applyChrome(animated: false)
    }

    // MARK: - Save and share

    private func saveCurrent() {
        let item = items[page]
        saveMedia(tweetID: item.tweetID, index: item.mediaIndex, isVideo: item.isPlayable)
    }

    /// Shares the photo as uploaded, or the clip, as a file: never the decoded
    /// copy on screen (re-encoding it would lose quality) or the tailnet-only
    /// proxy URL (useless to any recipient outside the tailnet). The button
    /// turns while the file is fetched; a failed fetch says so.
    private func shareCurrent() {
        let item = items[page]
        shareButton.isEnabled = false
        shareButton.configuration?.showsActivityIndicator = true
        Task { [weak self] in
            defer {
                self?.shareButton.isEnabled = true
                self?.shareButton.configuration?.showsActivityIndicator = false
            }
            do {
                let file = try await Self.download(item)
                self?.presentShare(file)
            } catch {
                AppLogger.shared.warn("share fetch failed: \(error)", category: .media)
                self?.presentShareFailure(of: item)
            }
        }
    }

    /// The item saved to a temporary file named for its type, so the share sheet
    /// offers it as a picture or a video with its original bytes.
    private static func download(_ item: PostMediaItem) async throws -> URL {
        let (downloaded, response) = try await URLSession.shared.download(from: item.fileURL)
        defer { try? FileManager.default.removeItem(at: downloaded) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(item.isPlayable ? "mp4" : photoExtension(forMIMEType: response.mimeType))
        try FileManager.default.moveItem(at: downloaded, to: file)
        return file
    }

    private static func photoExtension(forMIMEType mime: String?) -> String {
        switch mime {
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic": return "heic"
        default: return "jpg"
        }
    }

    private func presentShare(_ file: URL) {
        let activity = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        activity.popoverPresentationController?.sourceView = shareButton
        activity.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: file) }
        present(activity, animated: true)
    }

    private func presentShareFailure(of item: PostMediaItem) {
        let alert = UIAlertController(
            title: item.isPlayable ? "Couldn't get the video" : "Couldn't get the full-size photo",
            message: "The server didn't send it. Check the connection and try again.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    // MARK: - Keyboard

    /// Escape closes the gallery, or the description first when it is open; the
    /// arrows step through the pages; Space plays and pauses a clip, and shows or
    /// hides the controls over a photo.
    override var keyCommands: [UIKeyCommand]? {
        let escape = UIKeyCommand(title: "Close", action: #selector(closeFromKeyboard), input: UIKeyCommand.inputEscape)
        escape.wantsPriorityOverSystemBehavior = true
        let isClip = items[page].kind == .clip
        return [
            escape,
            UIKeyCommand(title: "Previous", action: #selector(previousFromKeyboard), input: UIKeyCommand.inputLeftArrow),
            UIKeyCommand(title: "Next", action: #selector(nextFromKeyboard), input: UIKeyCommand.inputRightArrow),
            UIKeyCommand(title: isClip ? "Play or pause" : "Show or hide controls",
                         action: #selector(spaceFromKeyboard), input: " "),
        ]
    }

    @objc private func closeFromKeyboard() {
        captionExpanded ? setCaptionExpanded(false) : dismiss(animated: true)
    }

    @objc private func previousFromKeyboard() { go(to: page - 1, gliding: true) }
    @objc private func nextFromKeyboard() { go(to: page + 1, gliding: true) }

    @objc private func spaceFromKeyboard() {
        items[page].kind == .clip ? togglePlay() : toggleChrome()
    }

    // MARK: - Screenshot QA

    #if DEBUG
    /// Runs the steps of a `viewer/<id>/…` route: a number opens that page as a
    /// tap below would, `caption` opens the description, `drag` holds a drag
    /// half-way, `zoom` zooms the photo in and `bare` hides the controls.
    func debugRun(_ steps: [String]) {
        for step in steps {
            switch step {
            case "caption": setCaptionExpanded(true)
            case "bare": setChrome(visible: false)
            case "zoom": (currentCell as? GalleryPhotoCell)?.debugZoom()
            case "drag":
                isDragging = true
                applyChrome(animated: false)
                drag(by: CGPoint(x: 40, y: 170), from: CGPoint(x: view.bounds.midX + 40, y: view.bounds.midY + 170))
            default:
                if let page = Int(step) { go(to: page, gliding: false) }
            }
        }
    }
    #endif
}

extension MediaViewerViewController: UICollectionViewDataSource, UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let item = items[indexPath.item]
        let label = spokenLabel(at: indexPath.item)
        let seed = placeholder(at: indexPath.item)
        guard item.isPlayable else {
            let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: GalleryPhotoCell.reuseID, for: indexPath) as! GalleryPhotoCell
            cell.load(item.fileURL, maxPixel: Self.maxPixel, placeholder: seed, label: label)
            cell.onSingleTap = { [weak self] in self?.toggleChrome() }
            cell.onZoom = { [weak self] zoomed in self?.zoomChanged(zoomed) }
            cell.onPinchedAway = { [weak self] in self?.dismiss(animated: true) }
            return cell
        }
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: GalleryClipCell.reuseID, for: indexPath) as! GalleryClipCell
        cell.show(item, placeholder: seed, label: label)
        cell.onSingleTap = { [weak self] in self?.toggleChrome() }
        cell.onActivate = { [weak self] in self?.togglePlay() }
        cell.onRetry = { [weak self] in self?.retryClip() }
        if let clip = clips[indexPath.item] { cell.follow(clip) }
        return cell
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { isGliding = false }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { isGliding = false }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isGliding, pageSize.width > 0, scrollView.bounds.size == pageSize else { return }
        open(Int((scrollView.contentOffset.x / pageSize.width).rounded()))
    }
}

extension MediaViewerViewController: UIGestureRecognizerDelegate {
    /// A drag that starts on the description scrolls it instead.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let touched = touch.view else { return true }
        return ![captionPanel, filmstrip, clipControls].contains { touched.isDescendant(of: $0) }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: view)
        return abs(velocity.y) > abs(velocity.x) && currentCell?.isAtRest ?? true
    }
}

extension MediaViewerViewController: QuickMessageHost {
    /// "Saved to Photos" sits above the small pictures and the clip's controls.
    var messageFloor: CGFloat {
        let lowest = clipControls.alpha > 0 ? clipControls.frame.minY : filmstrip.frame.minY
        return chromeVisible && items.count > 1 ? lowest : view.safeAreaLayoutGuide.layoutFrame.maxY
    }
}

/// A gradient that darkens towards one edge of the screen, so white text and
/// symbols read over any photo.
private final class EdgeShadeView: UIView {
    enum Edge { case top, bottom }

    override class var layerClass: AnyClass { CAGradientLayer.self }

    init(edge: Edge, darkest: CGFloat) {
        super.init(frame: .zero)
        guard let gradient = layer as? CAGradientLayer else { return }
        let shades = [0, darkest * 0.7, darkest].map { UIColor.black.withAlphaComponent($0).cgColor }
        gradient.colors = edge == .bottom ? shades : shades.reversed()
        gradient.locations = edge == .bottom ? [0, 0.4, 1] : [0, 0.6, 1]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
