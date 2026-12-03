#if DEBUG
import QuartzCore
import UIKit
import UnragerKit

/// Sweeps the peek carousel at a steady speed and records how evenly the frames
/// came, so the 120 Hz path can be measured on a phone without a debugger. It
/// only runs when the app is launched with `UNRAGER_BENCH_PEEK`, and writes its
/// result to the app log in the same shape as the feed's scroll benchmark.
@MainActor
final class PeekBenchmark: NSObject {
    static var isRequested: Bool { ProcessInfo.processInfo.environment["UNRAGER_BENCH_PEEK"] != nil }

    private static let seconds: Double = 6
    private static let speed: CGFloat = 1100

    private weak var scrollView: UIScrollView?
    private var link: CADisplayLink?
    private var intervals: [Double] = []
    private var last: CFTimeInterval = 0
    private var startedAt: CFTimeInterval = 0
    private var direction: CGFloat = 1
    private var finished = false

    func start(on scrollView: UIScrollView) {
        guard link == nil else { return }
        self.scrollView = scrollView
        startedAt = CACurrentMediaTime()
        last = 0
        intervals.removeAll()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard !finished else { return }
        guard let scrollView else { return finish() }
        if last > 0 { intervals.append((link.timestamp - last) * 1000) }
        last = link.timestamp
        let dt = link.targetTimestamp - link.timestamp
        let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        var x = scrollView.contentOffset.x + direction * Self.speed * CGFloat(dt)
        if x >= maxX {
            x = maxX
            direction = -1
        } else if x <= 0 {
            x = 0
            direction = 1
        }
        scrollView.contentOffset.x = x
        if CACurrentMediaTime() - startedAt >= Self.seconds { finish() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        link?.invalidate()
        link = nil
        guard !intervals.isEmpty else { return }
        let sorted = intervals.sorted()
        let refresh = sorted[sorted.count / 2]
        let report = ScrollBenchmark.report(phase: "peek", intervals: intervals, refreshMs: refresh,
                                            seconds: Self.seconds, probes: [:])
        AppLogger.shared.info(report, category: .ui)
        print(report)
    }
}
#endif
