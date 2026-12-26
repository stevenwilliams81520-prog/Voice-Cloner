#if os(iOS)
import UIKit
#else
import Foundation
#endif

/// Keeps the screen on while a model is downloading, generating or transcribing.
///
/// Why: the models use several GB of memory and the iPhone's GPU, which iOS doesn't let apps
/// use in the background. If the phone auto-locks mid-generation, iOS tries to snapshot the app
/// while it's under heavy load and its watchdog kills it (crash 0x8BADF00D, 18 Dec 2026).
/// On the Mac it stops the Mac going to sleep instead (the display may still turn off).
@MainActor
enum ScreenAwake {
    private static var reasons: Set<String> = []
    #if os(macOS)
    private static var activity: NSObjectProtocol?
    #endif

    static func set(_ reason: String, _ on: Bool) {
        if on { reasons.insert(reason) } else { reasons.remove(reason) }
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = !reasons.isEmpty
        #else
        if !reasons.isEmpty && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Voice Cloner is making audio")
        } else if reasons.isEmpty, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
        #endif
    }

    static var isBusy: Bool { !reasons.isEmpty }
}
