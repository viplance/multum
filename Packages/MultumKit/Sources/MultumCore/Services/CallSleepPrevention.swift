import Foundation
#if os(macOS)
import IOKit.pwr_mgt
#elseif os(iOS)
import UIKit
#endif

@MainActor
protocol CallSleepPreventing: AnyObject {
    func setCallActive(_ active: Bool)
}

/// Owned by the call coordinator, so closing or hiding call UI cannot release it.
@MainActor
final class CallSleepPrevention: CallSleepPreventing {
    private var isActive = false
    #if os(macOS)
    private var activity: NSObjectProtocol?
    private var userActivityAssertion = IOPMAssertionID(0)
    private var userActivityTimer: Timer?
    #elseif os(iOS)
    private var previousIdleTimerDisabled = false
    #endif

    func setCallActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        #if os(macOS)
        if active {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                reason: "Multum audio or video call"
            )
            // Display sleep assertions alone do not postpone the idle screen saver/lock.
            declareUserActivity()
            let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    self.declareUserActivity()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            userActivityTimer = timer
        } else {
            userActivityTimer?.invalidate()
            userActivityTimer = nil
            if userActivityAssertion != 0 {
                IOPMAssertionRelease(userActivityAssertion)
                userActivityAssertion = 0
            }
            if let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
        }
        #elseif os(iOS)
        if active {
            previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        } else {
            UIApplication.shared.isIdleTimerDisabled = previousIdleTimerDisabled
        }
        #endif
    }

    #if os(macOS)
    private func declareUserActivity() {
        IOPMAssertionDeclareUserActivity(
            "Multum audio or video call" as CFString,
            kIOPMUserActiveLocal,
            &userActivityAssertion
        )
    }
    #endif
}
