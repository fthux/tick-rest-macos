import AppKit

/// Interpolate only to milestones we have already observed.
@MainActor final class UpdateProgressBar: NSProgressIndicator {
    private var animation: Timer?
    private var destination = 0.0

    func show(_ value: Double, animated: Bool) {
        destination = value
        let initial = doubleValue
        guard animated, window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              value > initial else {
            animation?.invalidate()
            doubleValue = value
            return
        }
        // Bursts of output should retarget the running animation, not postpone its first frame.
        guard animation?.isValid != true else { return }
        let start = ProcessInfo.processInfo.systemUptime
        animation = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let t = min(1, (ProcessInfo.processInfo.systemUptime - start) / 0.22)
                self.doubleValue = initial + (self.destination - initial) * (1 - (1 - t) * (1 - t))
                if t >= 1 { timer.invalidate() }
            }
        }
    }
}
