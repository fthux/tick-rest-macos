import Foundation
import TickRestCore

/// One helper runs commands serially. Decode on the worker, keeping the two pipes
/// separate even when a progress line or a UTF-8 character spans multiple reads.
final class UpdateCommandOutput {
    enum Message: Equatable {
        case command(String)
        case transfer(Double)
        case movingApp
        case diagnostic(String)
    }

    private let store: UpdateJobStore
    private let send: (Message) -> Void
    private var command = ""
    private var stdout = Data(), stderr = Data()
    private var previousPercent: Double?

    init(store: UpdateJobStore, send: @escaping (Message) -> Void) {
        self.store = store
        self.send = send
    }

    func receive(_ event: BrewProcessRunner.Event) {
        switch event {
        case .started(let name):
            command = name
            previousPercent = nil
            store.appendLog("\n[\(name)]\n")
            send(.command(name))
        case .output(let data, let isStderr):
            store.appendLog(data)
            // The caller parses the JSON receipt separately. Keep it out of the window.
            guard command != "info" || isStderr else { return }
            if isStderr { consume(data, buffer: &stderr) }
            else { consume(data, buffer: &stdout) }
        case .finished(let duration, let status):
            consume(Data([10]), buffer: &stdout)
            consume(Data([10]), buffer: &stderr)
            let result = status.map(String.init) ?? "interrupted"
            let seconds = String(format: "%.2f", duration)
            store.appendLog("\n[\(command)] \(seconds)s (\(result))\n")
        }
    }

    private func consume(_ data: Data, buffer: inout Data) {
        for byte in data {
            if byte == 13 || byte == 10 {
                if !buffer.isEmpty { parse(String(decoding: buffer, as: UTF8.self)) }
                buffer.removeAll(keepingCapacity: true)
            } else if buffer.count < 4096 {
                buffer.append(byte)
                // curl redraws with a leading CR. Don't wait for the next redraw.
                if byte == 37 { parseProgress(String(decoding: buffer, as: UTF8.self)) }
            }
        }
    }

    private func parse(_ line: String) {
        if line.hasPrefix("Error:") || line.hasPrefix("Warning:") || line.hasPrefix("curl:") ||
            line.hasPrefix("fatal:") || command == "codesign" {
            send(.diagnostic(line))
        } else if command == "upgrade", line.hasPrefix("==> Moving App") {
            send(.movingApp)
        }
    }

    private func parseProgress(_ line: String) {
        guard command == "update" || command == "fetch",
              let match = line.wholeMatch(of: #/[ \t#]*([0-9]{1,3}(?:\.[0-9]+)?)%/#),
              let percent = Double(match.1), percent <= 100, percent != previousPercent else { return }
        previousPercent = percent
        send(.transfer(percent))
    }
}
