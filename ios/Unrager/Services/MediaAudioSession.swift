import AVFoundation
import os

/// Inline clips never interrupt other apps' audio: they autoplay muted under a
/// mixable `.ambient` session, and unmuting one switches to a `.playback`
/// session (audible with the ring/silent switch on, like X/YouTube) that still
/// mixes, so the user's music or podcast keeps playing. A video opened full
/// screen is something the user chose to watch, so it ducks other audio for as
/// long as it is up; closing it, or muting inline sound again, hands the audio
/// back to the other app and returns to the passive session.
///
/// Every request is applied off the main thread: a session change is a
/// synchronous round trip to the audio server that can take most of a second
/// when that server is busy, and it lands inside dismissal animations, where
/// it stalls the run loop. Requests coalesce, so a queued `deactivate()` can
/// never overtake a newer activation.
enum MediaAudioSession {
    private enum Request: Sendable {
        case inlinePlayback
        case fullScreenPlayback
        case passive
    }

    private struct Pending: Sendable {
        var request = Request.passive
        var draining = false
    }

    private static let queue = DispatchQueue(
        label: "com.guitaripod.unrager.media-audio-session", qos: .userInitiated)
    private static let pending = OSAllocatedUnfairLock(initialState: Pending())

    /// The default, passive session: mixable so muted inline autoplay never
    /// captures the output or pauses whatever the user is already listening to.
    /// Set at launch and restored by `deactivate()`.
    static func configureMixable() {
        request(.passive)
    }

    /// Switches to playback (audible even on silent) for inline sound the user
    /// turned on, keeping `.mixWithOthers` so other apps are never interrupted.
    static func activatePlayback() {
        request(.inlinePlayback)
    }

    /// Playback for the full-screen player: other apps' audio is ducked under
    /// the clip's soundtrack instead of playing over it at full volume.
    static func activateFullScreen() {
        request(.fullScreenPlayback)
    }

    /// Ends app sound: tells other apps they may resume at full volume and
    /// returns to the passive mixable session.
    static func deactivate() {
        request(.passive)
    }

    private static func request(_ target: Request) {
        let needsDrain = pending.withLockUnchecked { state -> Bool in
            state.request = target
            guard !state.draining else { return false }
            state.draining = true
            return true
        }
        guard needsDrain else { return }
        queue.async { drain() }
    }

    private static func drain() {
        var next: Request? = pending.withLockUnchecked { $0.request }
        while let target = next {
            apply(target)
            next = pending.withLockUnchecked { state -> Request? in
                guard state.request != target else {
                    state.draining = false
                    return nil
                }
                return state.request
            }
        }
    }

    private static func apply(_ request: Request) {
        let session = AVAudioSession.sharedInstance()
        switch request {
        case .inlinePlayback:
            try? session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try? session.setActive(true)
        case .fullScreenPlayback:
            try? session.setCategory(.playback, mode: .moviePlayback, options: [.duckOthers])
            try? session.setActive(true)
        case .passive:
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(.ambient, options: [.mixWithOthers])
        }
    }
}
