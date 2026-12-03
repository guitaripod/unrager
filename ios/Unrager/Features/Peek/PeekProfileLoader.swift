import UIKit
import UnragerKit

/// Reads the profile behind a peek card a couple at a time. The carousel only
/// asks for the pages around the one on screen, so swiping through a group
/// never turns into a burst of profile requests; a failure is remembered for a
/// while and can be tried again when its card comes back.
@MainActor
final class PeekProfileLoader {
    var onProfile: ((User, Bool?) -> Void)?

    private static let maxConcurrent = 2
    private static let retryAfter: TimeInterval = 30

    private let social = SocialAPI(baseURL: { AppSettings.serverURL })
    private var queue: [(restID: String, handle: String)] = []
    private var requested: Set<String> = []
    private var failedAt: [String: Date] = [:]
    private var inFlight = 0

    func request(restID: String, handle: String) {
        if let failed = failedAt[restID], Date().timeIntervalSince(failed) > Self.retryAfter {
            failedAt[restID] = nil
            requested.remove(restID)
        }
        guard !requested.contains(restID) else { return }
        requested.insert(restID)
        queue.append((restID, handle))
        pump()
    }

    private func pump() {
        while inFlight < Self.maxConcurrent, !queue.isEmpty {
            let next = queue.removeFirst()
            inFlight += 1
            Task { [weak self] in
                guard let self else { return }
                do {
                    let view = try await self.social.profile(handle: next.handle, includeTweets: false)
                    ProfileCache.shared.save(user: view.user, followedByMe: view.followedByMe,
                                             handle: view.user.handle)
                    self.finish(next.restID)
                    self.onProfile?(view.user, view.followedByMe)
                } catch {
                    AppLogger.shared.warn("peek profile unavailable: \(error)", category: .timeline)
                    self.failedAt[next.restID] = Date()
                    self.requested.remove(next.restID)
                    self.finish(next.restID)
                }
            }
        }
    }

    private func finish(_ restID: String) {
        inFlight = max(0, inFlight - 1)
        pump()
    }
}
