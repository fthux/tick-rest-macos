import AppKit
import TickRestCore

@MainActor final class UpdaterDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private(set) var window: NSWindow!
    let heading = NSTextField(wrappingLabelWithString: "")
    let detail = NSTextField(wrappingLabelWithString: "")
    let progress = UpdateProgressBar()
    let activity = NSTextField(labelWithString: "")
    let elapsed = NSTextField(labelWithString: "")
    let details = NSButton()
    private let spinner = NSProgressIndicator()
    private let statusRow = NSStackView()
    private var presentation = UpdateProgressPresentation(now: ProcessInfo.processInfo.systemUptime)
    private let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
    let action = NSButton()
    let logView = NSTextView()
    private var logScroll: NSScrollView!
    private var logText = ""
    private var transferLine = ""
    private var store: UpdateJobStore?
    private var job: UpdateJob?
    private var parent: NSRunningApplication?
    private var state = UpdateJobState(.preparing)
    private let runner = BrewProcessRunner()
    private var task: Task<Void, Never>?
    private var timer: Timer?
    private var lockFD: Int32 = -1
    private var instanceFD: Int32 = -1
    private var completionTask: Task<Void, Never>?
    private let completionDelay: TimeInterval
    private let terminate: @MainActor () -> Void

    init(completionDelay: TimeInterval = 1.5, terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }) {
        self.completionDelay = completionDelay; self.terminate = terminate
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--update-job" else {
                throw HomebrewUpgradeFailure.invalidJob
            }
            let store = UpdateJobStore(directory: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
            let job = try store.validatedJob()
            self.store = store; self.job = job
            L10n.language = job.language
            guard !store.hasSignal("cancel.json") else { throw HomebrewUpgradeFailure.cancelled }
            parent = NSRunningApplication(processIdentifier: job.parentPID)
            guard let parent, !parent.isTerminated,
                  parent.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == job.installation.app.standardizedFileURL.resolvingSymlinksInPath() else {
                throw HomebrewUpgradeFailure.parentGone
            }
            lockFD = open(UpdateJobStore.root.appendingPathComponent("update.lock").path, O_CREAT | O_RDWR, 0o600)
            guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw HomebrewUpgradeFailure.ambiguous }
            makeWindow()
            let output = UpdateCommandOutput(store: store) { [weak self] message in
                DispatchQueue.main.async { self?.receive(message) }
            }
            runner.onEvent = output.receive
            timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.state.phase.terminal else { return }
                    self.refreshTime()
                    guard self.state.phase.canCancel, self.store?.hasSignal("cancel.json") == true else { return }
                    self.runner.cancel(); self.task?.cancel()
                }
            }
            task = Task { await run(job) }
        } catch { finish(error) }
    }

    private func run(_ job: UpdateJob) async {
        do {
            let engine = HomebrewUpgradeEngine(runner: runner)
            var matches: [(HomebrewInstallation, BrewCaskSnapshot)] = []
            for brew in HomebrewInstallation.brewCandidates where FileManager.default.isExecutableFile(atPath: brew.path) {
                let candidate = HomebrewInstallation(brew: brew, channel: job.installation.channel, app: job.installation.app,
                                                     architecture: job.installation.architecture, current: job.installation.current)
                do { matches.append((candidate, try await engine.snapshot(candidate))) }
                catch { try Task.checkCancellation() }
            }
            guard matches.count == 1, let (installation, detected) = matches.first else {
                throw matches.isEmpty ? HomebrewUpgradeFailure.notManaged : HomebrewUpgradeFailure.ambiguous
            }
            let prepared = try await engine.prepare(installation, required: job.required, detected: detected, stage: stage)
            try Task.checkCancellation()
            guard parent?.isTerminated == false else { throw HomebrewUpgradeFailure.parentGone }
            guard setState(UpdateJobState(.waiting)) else { throw HomebrewUpgradeFailure.permissions }
            // A running parent must explicitly approve installation after saving its state.
            let end = Date().addingTimeInterval(1800)
            while store?.hasSignal("approved.json") != true {
                try Task.checkCancellation()
                guard parent?.isTerminated == false else { throw HomebrewUpgradeFailure.parentGone }
                guard Date() < end else { throw HomebrewUpgradeFailure.timeout }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            let exitDeadline = Date().addingTimeInterval(30)
            while parent?.isTerminated == false {
                try Task.checkCancellation()
                guard Date() < exitDeadline else { throw HomebrewUpgradeFailure.timeout }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try Task.checkCancellation()
            // Close the gap in which another launch could start a scheduler during replacement.
            instanceFD = open(UpdateJobStore.root.deletingLastPathComponent().appendingPathComponent("instance.lock").path,
                              O_CREAT | O_RDWR, 0o600)
            guard instanceFD >= 0, flock(instanceFD, LOCK_EX | LOCK_NB) == 0 else { throw HomebrewUpgradeFailure.ambiguous }
            try await engine.install(installation, prepared: prepared, stage: stage)
            // Verify Apple/ad-hoc code integrity before asking LaunchServices to execute it.
            let signed = try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
                                               arguments: ["--verify", "--deep", "--strict", installation.app.path],
                                               environment: installation.environment(), timeout: 30)
            guard signed.status == 0 else { throw HomebrewUpgradeFailure.verification }
            guard setState(UpdateJobState(.relaunching)) else { throw HomebrewUpgradeFailure.permissions }
            releaseInstanceLock()
            try await relaunch(installation.app, acknowledge: true)
            presentation.awaitingLaunch(now: ProcessInfo.processInfo.systemUptime)
            renderActivity()
            let launchDeadline = Date().addingTimeInterval(30)
            while store?.hasSignal("started.json") != true {
                guard Date() < launchDeadline else { throw HomebrewUpgradeFailure.launch }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            try complete(automatic: job.automatic)
        } catch { finish(error) }
    }

    private func stage(_ key: String) throws {
        if let name = key.components(separatedBy: ".").last, let phase = UpdateJobState.Phase(rawValue: name) {
            guard setState(UpdateJobState(phase)) else { throw HomebrewUpgradeFailure.permissions }
        }
    }

    /// Called only after the replacement app has acknowledged a successful relaunch.
    func complete(automatic: Bool) throws {
        guard setState(UpdateJobState(.completed)) else { throw HomebrewUpgradeFailure.permissions }
        if automatic { terminate(); return }
        // Briefly show the full progress bar before dismissing a manual update.
        completionTask = Task { @MainActor [weak self, completionDelay] in
            do { try await Task.sleep(nanoseconds: UInt64(completionDelay * 1_000_000_000)) }
            catch { return }
            guard let self, self.state.phase == .completed else { return }
            self.terminate()
        }
    }

    @discardableResult func setState(_ value: UpdateJobState) -> Bool {
        completionTask?.cancel(); completionTask = nil
        state = value
        presentation.begin(value.phase, now: ProcessInfo.processInfo.systemUptime)
        if value.phase.terminal { record(value.message) }
        var written = true
        do { try store?.write(value, named: "state.json") }
        catch { written = false; store?.appendLog("State write failed: \(error.localizedDescription)\n") }
        if value.phase.terminal {
            timer?.invalidate(); timer = nil
            releaseInstanceLock()
            if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
        }
        renderState()
        if value.phase == .failed { showWindow() }
        return written
    }

    private func renderState() {
        guard window != nil else { return }
        heading.stringValue = state.message
        statusRow.isHidden = state.phase.terminal
        if state.phase.terminal { spinner.stopAnimation(nil) }
        else { spinner.startAnimation(nil) }
        refreshTime()
        renderActivity()
        action.title = L10n.text(state.phase.terminal ? "common.close" : "common.cancel")
        action.isEnabled = state.phase.canCancel || state.phase.terminal
    }

    func receive(_ message: UpdateCommandOutput.Message) {
        guard !state.phase.terminal else { return }
        if case .diagnostic(let line) = message { record(line); return }
        presentation.receive(message, now: ProcessInfo.processInfo.systemUptime)
        renderActivity()
    }

    private func renderActivity() {
        progress.show(presentation.fraction, animated: !state.phase.terminal)
        guard !state.phase.terminal else { return }
        let label = presentation.activity
        if label != activity.stringValue {
            activity.stringValue = label
            record(label, transfer: presentation.percent != nil)
        }
    }

    func refreshTime(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let help = L10n.text(presentation.helpKey(at: now))
        if detail.stringValue != help { detail.stringValue = help }
        let time = presentation.elapsed(at: now)
        if elapsed.stringValue != time { elapsed.stringValue = time }
    }

    private func releaseInstanceLock() {
        if instanceFD >= 0 { flock(instanceFD, LOCK_UN); close(instanceFD); instanceFD = -1 }
    }

    private func finish(_ error: Error) {
        let failure = error is CancellationError ? HomebrewUpgradeFailure.cancelled : (error as? HomebrewUpgradeFailure ?? .command)
        if window == nil { makeWindow() }
        store?.appendLog(error.localizedDescription + "\n")
        if !(error is HomebrewUpgradeFailure) { record(error.localizedDescription) }
        setState(UpdateJobState(failure == .cancelled ? .cancelled : .failed, failure: failure))
        // Best effort only: never overwrite Homebrew's installation to simulate a rollback.
        if parent?.isTerminated == true, let job,
           (try? HomebrewUpgradeEngine.verifyApplication(job.installation.app, required: job.installation.current,
                                                         architecture: job.installation.architecture,
                                                         channel: job.installation.channel)) != nil {
            Task {
                let verifier = BrewProcessRunner()
                let signed = try? await verifier.run(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
                    arguments: ["--verify", "--deep", "--strict", job.installation.app.path],
                    environment: job.installation.environment(), timeout: 30)
                if signed?.status == 0 { try? await relaunch(job.installation.app, acknowledge: false) }
            }
        }
    }

    private func relaunch(_ url: URL, acknowledge: Bool) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if acknowledge, let store { configuration.arguments = ["--tickrest-update-job", store.directory.path] }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { running, error in
                if let error { continuation.resume(throwing: error) }
                else if running != nil { continuation.resume() }
                else { continuation.resume(throwing: HomebrewUpgradeFailure.launch) }
            }
        }
    }

    func makeWindow(show: Bool = true) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 250),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = L10n.text("update.prompt_window_title")
        window.isReleasedWhenClosed = false; window.delegate = self
        let root = NSView(); window.contentView = root
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        heading.stringValue = state.message; heading.font = .boldSystemFont(ofSize: 16)
        detail.stringValue = L10n.text("update.progress_help"); detail.textColor = .secondaryLabelColor
        progress.style = .bar; progress.isIndeterminate = false
        progress.minValue = 0; progress.maxValue = 1
        spinner.style = .spinning; spinner.controlSize = .small
        spinner.isIndeterminate = true
        statusRow.orientation = .horizontal
        statusRow.spacing = 6
        activity.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        elapsed.font = activity.font; elapsed.textColor = .secondaryLabelColor
        for view in [spinner, activity, NSView(), elapsed] { statusRow.addArrangedSubview(view) }
        details.title = L10n.text("update.show_log")
        details.target = self; details.action = #selector(toggleLog)
        details.bezelStyle = .rounded
        action.title = L10n.text("common.cancel"); action.bezelStyle = .rounded
        action.target = self; action.action = #selector(performAction)
        let buttons = NSStackView(views: [details, NSView(), action]); buttons.orientation = .horizontal
        let content = NSStackView(views: [heading, detail, progress, statusRow, buttons])
        content.setCustomSpacing(8, after: progress)
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 18
        content.translatesAutoresizingMaskIntoConstraints = false
        logScroll = NSScrollView(); logScroll.hasVerticalScroller = true
        logView.isEditable = false; logView.isSelectable = true
        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.isVerticallyResizable = true
        logView.autoresizingMask = [.width]; logView.textContainer?.widthTracksTextView = true
        logScroll.documentView = logView; logScroll.isHidden = true
        logScroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(icon); root.addSubview(content); root.addSubview(logScroll)
        NSLayoutConstraint.activate([
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            icon.widthAnchor.constraint(equalToConstant: 64), icon.heightAnchor.constraint(equalToConstant: 64),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            content.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            heading.widthAnchor.constraint(equalTo: content.widthAnchor), detail.widthAnchor.constraint(equalTo: content.widthAnchor),
            statusRow.widthAnchor.constraint(equalTo: content.widthAnchor),
            progress.widthAnchor.constraint(equalTo: content.widthAnchor), buttons.widthAnchor.constraint(equalTo: content.widthAnchor),
            logScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            logScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            logScroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 230),
            logScroll.heightAnchor.constraint(equalToConstant: 230)
        ])
        renderState()
        window.center()
        if show, job?.automatic != true { showWindow() }
    }
    private func showWindow() { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if window != nil { showWindow() }
        return false
    }
    private func record(_ text: String, transfer: Bool = false) {
        let line = timestamp.string(from: Date()) + "  " + text + "\n"
        if transfer {
            transferLine = line
        } else {
            logText = String((logText + transferLine + line).suffix(32 * 1024))
            transferLine = ""
        }
        renderLog()
    }

    private func renderLog() {
        guard logScroll?.isHidden == false else { return }
        logView.string = logText + transferLine
        logView.scrollToEndOfDocument(nil)
    }

    @objc private func toggleLog() {
        logScroll.isHidden.toggle()
        details.title = L10n.text(logScroll.isHidden ? "update.show_log" : "update.hide_log")
        renderLog()
        let height: CGFloat = logScroll.isHidden ? 250 : 490
        var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 600, height: height))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(frame, display: true, animate: true)
    }
    @objc private func performAction() {
        if state.phase.terminal { terminate() }
        else if state.phase.canCancel { runner.cancel(); task?.cancel() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if state.phase.terminal { terminate(); return true }
        if state.phase.canCancel { performAction() }
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if state.phase.terminal { return .terminateNow }
        if state.phase.canCancel { performAction() }
        return .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        completionTask?.cancel()
        releaseInstanceLock()
        if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD) }
    }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = UpdaterDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.accessory)
    application.run()
}
