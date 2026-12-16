import Foundation
import TickRestCore

extension UpdateJobState.Phase {
    var progressHelpKey: String {
        switch self {
        case .waiting: return "update.waiting_help"
        case .completed: return "update.completed_help"
        case .failed, .cancelled: return "update.finished_help"
        default: return "update.progress_help"
        }
    }
}

/// Only confirmed milestones advance the bar. A transfer may restart or be
/// followed by another file, so reserve the end of each range for the receipt.
struct UpdateProgressPresentation {
    private(set) var phase = UpdateJobState.Phase.preparing
    private(set) var fraction = 0.02
    private(set) var activityKey = "update.activity.checking"
    private(set) var percent: Double?
    private let started: TimeInterval
    private var phaseStarted: TimeInterval
    private var lastProgress: TimeInterval

    init(now: TimeInterval) {
        started = now
        phaseStarted = now
        lastProgress = now
    }

    mutating func begin(_ next: UpdateJobState.Phase, now: TimeInterval) {
        guard phase != next else { return }
        phase = next
        phaseStarted = now
        lastProgress = now
        percent = nil
        switch next {
        case .preparing: break
        case .refreshing: fraction = 0.05; activityKey = "update.activity.refreshing"
        case .downloading: fraction = 0.30; activityKey = "update.activity.downloading"
        case .waiting: fraction = 0.75; activityKey = "update.activity.waiting"
        case .installing: fraction = 0.80; activityKey = "update.activity.installing"
        case .verifying: fraction = 0.90; activityKey = "update.activity.checking"
        case .relaunching: fraction = 0.95; activityKey = "update.activity.relaunching"
        case .completed: fraction = 1
        case .failed, .cancelled: break
        }
    }

    mutating func receive(_ message: UpdateCommandOutput.Message, now: TimeInterval) {
        guard !phase.terminal else { return }
        switch message {
        case .command(let name):
            percent = nil
            switch (phase, name) {
            case (.refreshing, "info"): fraction = 0.29; activityKey = "update.activity.checking"
            case (.downloading, "info"): fraction = 0.74; activityKey = "update.activity.checking"
            case (.waiting, "info"): fraction = 0.78; activityKey = "update.activity.checking"
            case (.verifying, "codesign"): fraction = 0.93; activityKey = "update.activity.signature"
            default: break
            }
        case .transfer(let value):
            guard phase == .refreshing || phase == .downloading, value != percent else { return }
            percent = value
            let range = phase == .refreshing ? 0.05...0.28 : 0.30...0.72
            fraction = max(fraction, range.lowerBound + (range.upperBound - range.lowerBound) * value / 100)
        case .movingApp:
            guard phase == .installing else { return }
            fraction = 0.87
            activityKey = "update.activity.moving"
        case .diagnostic: return
        }
        lastProgress = now
    }

    mutating func awaitingLaunch(now: TimeInterval) {
        fraction = 0.99
        lastProgress = now
        activityKey = "update.activity.confirming"
    }

    var activity: String {
        if let percent {
            let value = (percent / 100).formatted(.percent.precision(.fractionLength(1)).locale(L10n.locale))
            return L10n.text("update.activity.transfer", value)
        }
        return L10n.text(activityKey)
    }

    func elapsed(at now: TimeInterval) -> String {
        guard now - started >= 10 else { return "" }
        return L10n.text("update.elapsed", L10n.clock(floor(now - started)))
    }

    func helpKey(at now: TimeInterval) -> String {
        guard !phase.terminal, phase != .waiting else { return phase.progressHelpKey }
        if now - lastProgress >= 60 { return "update.idle_help" }
        if now - phaseStarted >= 30 { return "update.slow_help" }
        return phase.progressHelpKey
    }
}
