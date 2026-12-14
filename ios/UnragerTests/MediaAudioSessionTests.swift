import AVFoundation
import Testing
@testable import Unrager

@Suite("Media audio session", .serialized)
struct MediaAudioSessionTests {
    @Test("A burst of requests settles on the newest one")
    func newestRequestWins() async throws {
        MediaAudioSession.activateFullScreen()
        MediaAudioSession.deactivate()
        MediaAudioSession.activateFullScreen()
        try await waitForCategory(.playback)

        MediaAudioSession.deactivate()
        try await waitForCategory(.ambient)
    }

    @Test("Returning to the passive session leaves the app mixable")
    func passiveStaysMixable() async throws {
        MediaAudioSession.activatePlayback()
        try await waitForCategory(.playback)

        MediaAudioSession.deactivate()
        try await waitForCategory(.ambient)
        #expect(AVAudioSession.sharedInstance().categoryOptions.contains(.mixWithOthers))
    }

    @Test("Asking for the session costs the caller nothing on the main thread")
    func requestsDoNotBlock() async throws {
        let started = ContinuousClock.now
        MediaAudioSession.activateFullScreen()
        MediaAudioSession.deactivate()
        MediaAudioSession.configureMixable()
        #expect(started.duration(to: .now) < .milliseconds(50))
    }

    private func waitForCategory(_ expected: AVAudioSession.Category) async throws {
        let session = AVAudioSession.sharedInstance()
        for _ in 0..<100 {
            if session.category == expected { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.category == expected)
    }
}
