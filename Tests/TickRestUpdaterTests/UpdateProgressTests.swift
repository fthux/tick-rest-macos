import AppKit
import TickRestCore
import XCTest
@testable import TickRestUpdater

final class UpdateProgressTests: XCTestCase {
    func testReadsSplitCurlProgressImmediatelyAndKeepsRawLog() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UpdateJobStore(directory: directory)
        var events: [UpdateCommandOutput.Message] = []
        let monitor = UpdateCommandOutput(store: store) { events.append($0) }
        monitor.receive(.started("update"))
        monitor.receive(.output(Data("\r####      6.".utf8), isStderr: true))
        monitor.receive(.output(Data("unrelated 96%\n".utf8), isStderr: false))
        monitor.receive(.output(Data("7%\r#### 6.7%\r#### 7.1%".utf8), isStderr: true))
        XCTAssertEqual(events, [.command("update"), .transfer(6.7), .transfer(7.1)])
        monitor.receive(.output(Data("\r### 101%\r### 100%\r  0.1%".utf8), isStderr: true))
        XCTAssertEqual(events.suffix(2), [.transfer(100), .transfer(0.1)])
        monitor.receive(.finished(duration: 1.5, status: 0))
        monitor.receive(.started("info"))
        monitor.receive(.output(Data("{\"key\":\"100%\"}".utf8), isStderr: false))
        monitor.receive(.output(Data("Error: download failed".utf8), isStderr: true))
        monitor.receive(.finished(duration: 1, status: 1))
        XCTAssertEqual(events.suffix(2), [.command("info"), .diagnostic("Error: download failed")])
        let log = try String(contentsOf: store.file("update.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("{\"key\":\"100%\"}"))
        XCTAssertTrue(log.contains("[update] 1.50s (0)"))
    }

    func testRunnerStreamsFetchProgressAndRecordsTheCommandDuration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("brew")
        try Data(#"""
        #!/bin/sh
        printf '\r#### 6.7%%\r##### 7.1%%' >&2
        printf 'ok'
        """#.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let runner = BrewProcessRunner()
        let store = UpdateJobStore(directory: directory)
        var events: [UpdateCommandOutput.Message] = []
        let monitor = UpdateCommandOutput(store: store) { events.append($0) }
        runner.onEvent = monitor.receive
        let result = try await runner.run(executable: script, arguments: ["fetch"], environment: [:], timeout: 5)
        XCTAssertEqual(result.output, Data("ok".utf8))
        XCTAssertEqual(events, [.command("fetch"), .transfer(6.7), .transfer(7.1)])
        let log = try String(contentsOf: store.file("update.log"), encoding: .utf8)
        XCTAssertTrue(log.hasSuffix("s (0)\n"))
    }

    func testTransfersCannotFinishOrReverseOverallProgress() {
        var model = UpdateProgressPresentation(now: 0)
        for phase in [UpdateJobState.Phase.refreshing, .downloading] {
            model.begin(phase, now: 1)
            let initial = model.fraction
            model.receive(.transfer(7.1), now: 2)
            XCTAssertGreaterThan(model.fraction, initial)
            model.receive(.transfer(100), now: 3)
            let peak = model.fraction
            XCTAssertLessThan(peak, phase == .refreshing ? 0.30 : 0.75)
            model.receive(.transfer(1.2), now: 4)
            XCTAssertEqual(model.percent, 1.2)
            XCTAssertEqual(model.fraction, peak)
            model.receive(.command("info"), now: 5)
            XCTAssertNil(model.percent)
            XCTAssertGreaterThan(model.fraction, peak)
        }
        model.begin(.waiting, now: 6)
        model.receive(.transfer(50), now: 7)
        XCTAssertNil(model.percent)
        XCTAssertEqual(model.fraction, 0.75)
    }

    func testLongWaitHintsUseLastProgressAndRespectHandoffAndCompletion() {
        var model = UpdateProgressPresentation(now: 100)
        model.begin(.downloading, now: 102)
        XCTAssertEqual(model.elapsed(at: 109), "")
        XCTAssertTrue(model.elapsed(at: 110).contains("00:10"))
        XCTAssertEqual(model.helpKey(at: 131), "update.progress_help")
        XCTAssertEqual(model.helpKey(at: 132), "update.slow_help")
        model.receive(.transfer(42), now: 150)
        model.receive(.transfer(42), now: 180)
        XCTAssertEqual(model.helpKey(at: 209), "update.slow_help")
        XCTAssertEqual(model.helpKey(at: 210), "update.idle_help")
        model.receive(.transfer(43), now: 211)
        XCTAssertEqual(model.helpKey(at: 211), "update.slow_help")
        model.begin(.waiting, now: 212)
        XCTAssertEqual(model.helpKey(at: 300), "update.waiting_help")
        model.begin(.relaunching, now: 301)
        model.awaitingLaunch(now: 302)
        XCTAssertLessThan(model.fraction, 1)
        model.begin(.completed, now: 303)
        XCTAssertEqual(model.fraction, 1)
        XCTAssertEqual(model.helpKey(at: 400), "update.completed_help")
    }

    @MainActor func testDetailsOnlyRenderWhenExpandedAndShowLatestTransfer() throws {
        _ = NSApplication.shared
        let updater = UpdaterDelegate(terminate: {})
        updater.makeWindow(show: false)
        defer { updater.window.close() }
        updater.setState(UpdateJobState(.downloading))
        updater.receive(.transfer(6.7))
        updater.receive(.transfer(7.1))
        XCTAssertTrue(updater.logView.string.isEmpty)
        updater.details.performClick(nil)
        XCTAssertEqual(updater.details.title, L10n.text("update.hide_log"))
        XCTAssertFalse(updater.logView.string.contains("6.7%"))
        XCTAssertTrue(updater.logView.string.contains("7.1%"))
        updater.receive(.transfer(8.3))
        XCTAssertFalse(updater.logView.string.contains("7.1%"))
        XCTAssertTrue(updater.logView.string.contains("8.3%"))
        updater.details.performClick(nil)
        XCTAssertEqual(updater.details.title, L10n.text("update.show_log"))
    }

    @MainActor func testActiveWindowLayoutInEveryLanguage() throws {
        _ = NSApplication.shared
        let language = L10n.language
        let icon = NSApp.applicationIconImage
        defer { L10n.language = language; NSApp.applicationIconImage = icon }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        NSApp.applicationIconImage = NSImage(contentsOf: root.appendingPathComponent("packaging/AppIcon.icns"))
        let output = root.appendingPathComponent(".build/updater-progress")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for language in ["en", "zh-Hans", "zh-Hant", "ja", "ko"] {
            L10n.language = language
            for (state, expected) in [("refresh", 0.06633), ("download", 0.53646), ("idle", 0.74)] {
                let updater = UpdaterDelegate(terminate: {})
                updater.makeWindow(show: false)
                defer { updater.window.close() }
                updater.window.appearance = NSAppearance(named: .aqua)
                updater.setState(UpdateJobState(.refreshing))
                updater.receive(.transfer(7.1))
                if state != "refresh" {
                    updater.receive(.command("info"))
                    updater.setState(UpdateJobState(.downloading))
                    updater.receive(.transfer(56.3))
                }
                if state == "idle" { updater.receive(.command("info")) }
                else { updater.details.performClick(nil) }
                updater.refreshTime(at: ProcessInfo.processInfo.systemUptime + (state == "idle" ? 90 : 23))
                XCTAssertEqual(updater.progress.doubleValue, expected, accuracy: 0.0001)
                let view = try XCTUnwrap(updater.window.contentView?.superview)
                view.layoutSubtreeIfNeeded()
                XCTAssertFalse(updater.activity.stringValue.contains("update.activity."))
                XCTAssertGreaterThanOrEqual(updater.elapsed.frame.width, updater.elapsed.intrinsicContentSize.width - 1)
                XCTAssertGreaterThanOrEqual(updater.activity.frame.width, updater.activity.intrinsicContentSize.width - 1)
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: output.appendingPathComponent("\(language)-\(state).png"))
            }
        }
    }
}
