import UIKit

/// Keeps the screen on while a model is downloading, generating or transcribing.
///
/// Why: the models use several GB of memory and the iPhone's GPU, which iOS doesn't let apps
/// use in the background. If the phone auto-locks mid-generation, iOS tries to snapshot the app
/// while it's under heavy load and its watchdog kills it (crash 0x8BADF00D, 18 Dec 2026).
@MainActor
enum ScreenAwake {
    private static var reasons: Set<String> = []

    static func set(_ reason: String, _ on: Bool) {
        if on { reasons.insert(reason) } else { reasons.remove(reason) }
        UIApplication.shared.isIdleTimerDisabled = !reasons.isEmpty
    }

    static var isBusy: Bool { !reasons.isEmpty }
}

