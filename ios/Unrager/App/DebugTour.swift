#if DEBUG && targetEnvironment(simulator)
import UIKit

/// Screenshot QA without a launch per screen: walks the `UNRAGER_SCREEN` routes
/// named in `UNRAGER_TOUR` (`name=route[=seconds]`, a space between them), each
/// on a window started afresh. Once a screen has had its seconds to settle, the
/// tour writes `<name>.ready` into `UNRAGER_TOUR_DIR` and waits for the script
/// taking the pictures to delete it; `done` follows the last one.
@MainActor
enum DebugTour {
    private struct Stop {
        let name: String
        let route: String
        let seconds: Double

        init?(_ text: Substring) {
            let parts = text.split(separator: "=", maxSplits: 2).map(String.init)
            guard parts.count >= 2 else { return nil }
            name = parts[0]
            route = parts[1]
            seconds = parts.count > 2 ? Double(parts[2]) ?? 3 : 3
        }
    }

    /// Starts the tour when one is asked for and says whether it did. `show`
    /// puts a fresh root on the window and opens the route on it.
    static func runIfRequested(show: @escaping (String) -> Void) -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard let tour = environment["UNRAGER_TOUR"], let folder = environment["UNRAGER_TOUR_DIR"] else { return false }
        let stops = tour.split(separator: " ").compactMap(Stop.init)
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        Task {
            for stop in stops {
                show(stop.route)
                try? await Task.sleep(for: .seconds(stop.seconds))
                await hold(directory.appendingPathComponent("\(stop.name).ready"))
            }
            try? Data().write(to: directory.appendingPathComponent("done"))
        }
        return true
    }

    private static func hold(_ flag: URL) async {
        try? Data().write(to: flag)
        while FileManager.default.fileExists(atPath: flag.path) {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}
#endif
