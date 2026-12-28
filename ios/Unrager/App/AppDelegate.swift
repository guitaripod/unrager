import MidgarUI
import UIKit
import UnragerKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        AppMenu.install()
        MidgarTheme.install(DesignSystem.midgarTheme)
        #if DEBUG
        if let server = ProcessInfo.processInfo.environment["UNRAGER_SERVER"], !server.isEmpty {
            AppSettings.serverURLString = server
        }
        #endif
        Task { _ = await ImagePipeline.shared.diskUsage() }
        MediaAudioSession.configureMixable()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            ImagePipeline.shared.purgeMemory()
        }
        NotificationCenterService.shared.registerLaunchHandlers()
        installCrashBreadcrumb()
        AppLogger.shared.info("app launched · server=\(AppSettings.serverURLString)", category: .app)
        return true
    }

    /// An uncaught exception otherwise leaves nothing behind: the process dies
    /// before the file logger's queue can flush. Recording the name, the reason
    /// and the stack on the way out puts the one line that says what happened
    /// in the device's system log, and in the app's own log when it can still
    /// be written.
    private func installCrashBreadcrumb() {
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.joined(separator: "\n")
            let line = "uncaught \(exception.name.rawValue): \(exception.reason ?? "no reason")\n\(stack)"
            NSLog("UNRAGER_CRASH %@", line)
            UserDefaults.standard.set("\(Date().timeIntervalSince1970)|\(line)", forKey: "unrager.lastCrash")
            UserDefaults.standard.synchronize()
            if let url = AppLogger.shared.currentLogFileURL,
               let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data("[CRASH] \(line)\n".utf8))
                try? handle.close()
            }
            AppLogger.shared.error(line, category: .app)
        }
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        AppMenu.buildLegacy(builder)
    }
}
