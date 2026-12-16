import Foundation

public struct SavedData: Codable {
    public var version = 3
    public var settings = Settings()
    public var records: [Record] = []
    public var snapshot = Snapshot()
    public init() {}
}

public final class DataStore {
    public static let recordRetention: TimeInterval = 90 * 86400
    private static let maximumStateFileSize: UInt64 = 32 * 1024 * 1024
    public let url: URL
    public private(set) var loadErrorKey: String?
    public var loadError: String? { loadErrorKey.map { L10n.text($0) } }
    public init(url: URL? = nil) {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.url = url ?? directory.appendingPathComponent(AppIdentity.dataDirectory, isDirectory: true).appendingPathComponent("state.json")
    }
    public func load() -> SavedData {
        guard FileManager.default.fileExists(atPath: url.path) else { return SavedData() }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let fileSize = (attributes[.size] as? NSNumber)?.uint64Value,
                  fileSize <= Self.maximumStateFileSize else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let data = try Data(contentsOf: url)
            guard data.count <= Self.maximumStateFileSize else { throw CocoaError(.fileReadCorruptFile) }
            var result = try JSONDecoder().decode(SavedData.self, from: data)
            guard (1...3).contains(result.version) else { throw CocoaError(.fileReadCorruptFile) }
            if result.version < 3 {
                result.records = result.records.map(Self.migrateCalendarDay)
            }
            guard result.settings.validationError == nil,
                  Self.validSnapshot(result.snapshot, settings: result.settings),
                  result.records.allSatisfy(Self.validRecord),
                  Set(result.records.map(\.id)).count == result.records.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if result.version < 3 {
                let backup = url.deletingLastPathComponent().appendingPathComponent("state-v\(result.version)-backup.json")
                if !FileManager.default.fileExists(atPath: backup.path) { try FileManager.default.copyItem(at: url, to: backup) }
                result.version = 3
            }
            return result
        } catch {
            loadErrorKey = "error.load"
            let backup = url.deletingLastPathComponent().appendingPathComponent("state-damaged-\(Int(Date().timeIntervalSince1970)).json")
            // If preserving the file fails, saving must not overwrite the only copy.
            do { try FileManager.default.copyItem(at: url, to: backup) }
            catch { loadErrorKey = "error.load_preserve"; canWrite = false }
            return SavedData()
        }
    }
    private var canWrite = true
    /// Versions 1/2 used Calendar.current but did not persist its identifier.
    /// Recognize a legacy key against its timestamp and original UTC offset,
    /// rather than interpreting an arbitrary invalid date as recoverable data.
    private static func migrateCalendarDay(_ record: Record) -> Record {
        guard record.date.timeIntervalSinceReferenceDate.isFinite,
              let zone = TimeZone(secondsFromGMT: record.timeZoneOffset) else { return record }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let canonical = Record.dayKey(record.date, calendar: calendar)
        guard record.day != canonical else { return record }
        let identifiers: [Calendar.Identifier] = [.buddhist, .chinese, .coptic,
            .ethiopicAmeteMihret, .ethiopicAmeteAlem, .hebrew, .indian, .islamic,
            .islamicCivil, .japanese, .persian, .republicOfChina, .islamicTabular, .islamicUmmAlQura]
        for identifier in identifiers {
            var legacy = Calendar(identifier: identifier); legacy.timeZone = zone
            let parts = legacy.dateComponents([.year, .month, .day], from: record.date)
            let key = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            if key == record.day {
                var migrated = record; migrated.day = canonical
                return migrated
            }
        }
        return record
    }
    private static func validSnapshot(_ snapshot: Snapshot, settings: Settings) -> Bool {
        let durations = [snapshot.shortElapsed, snapshot.longElapsed,
                         snapshot.shortCooldown, snapshot.longCooldown]
        guard durations.allSatisfy({ $0.isFinite && $0 >= 0 }),
              snapshot.savedAt.timeIntervalSinceReferenceDate.isFinite,
              snapshot.activeReminder == nil || snapshot.deferredReminder == nil,
              (snapshot.deferredReminder == nil) == (snapshot.deferredRemaining == nil),
              snapshot.completedRounds.map({ (0...12).contains($0) }) ?? true else { return false }
        if let delay = snapshot.deferredRemaining, !delay.isFinite || delay < 0 { return false }
        if let id = snapshot.pausedRestID, snapshot.deferredReminder?.id != id { return false }
        if case .until(let date) = snapshot.pause, !date.timeIntervalSinceReferenceDate.isFinite { return false }
        if let kind = snapshot.roundRestKind,
           settings.timingModel != .rounds || !settings.enabled(kind) { return false }
        for reminder in [snapshot.activeReminder, snapshot.deferredReminder].compactMap({ $0 }) {
            guard settings.enabled(reminder.kind), reminder.target.isFinite, reminder.target > 0,
                  reminder.elapsed.isFinite, (0...reminder.target).contains(reminder.elapsed),
                  (0...10).contains(reminder.postponements), (0..<5).contains(reminder.ideaIndex) else { return false }
            // Targets and budgets may predate an edit to duration or postpone limit.
            // Legacy reminders also have no plan metadata.
        }
        if let pending = snapshot.pendingPlan {
            var future = settings; future.restPlan = pending
            guard future.validationErrorKey == nil else { return false }
        }
        return true
    }
    private static func validRecord(_ record: Record) -> Bool {
        guard record.seconds.isFinite, record.seconds >= 0,
              record.date.timeIntervalSinceReferenceDate.isFinite else { return false }
        // Saved day keys retain their original calendar date across time zones;
        // validate the date itself without deriving it from today's time zone.
        let bytes = Array(record.day.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45,
              bytes.enumerated().allSatisfy({ [4, 7].contains($0.offset) || (48...57).contains($0.element) }) else { return false }
        let parts = record.day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (1...9999).contains(parts[0]) else { return false }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return false }
        return Record.dayKey(date, calendar: calendar) == record.day
    }
    public func save(_ data: SavedData) throws {
        guard canWrite else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(data).write(to: url, options: .atomic)
    }
    public static func append(_ additions: [Record], to records: inout [Record], now: Date) {
        for item in additions {
            if item.outcome == .usage, let last = records.last,
               last.outcome == .usage, last.day == item.day, last.kind == item.kind,
               last.reminderID == item.reminderID, last.planID == item.planID,
               last.timingModel == item.timingModel, last.basePlanID == item.basePlanID,
               item.date >= last.date,
               abs(item.date.timeIntervalSince(last.date) - item.seconds) < 0.002 {
                records[records.count - 1].seconds += item.seconds
                records[records.count - 1].date = item.date
            } else { records.append(item) }
        }
        let oldest = now.addingTimeInterval(-recordRetention)
        records.removeAll { $0.date < oldest }
        for index in records.indices where records[index].outcome == .usage || records[index].outcome == .natural {
            // Duration records end at `date`; trim the part before the cutoff.
            // Point events at the exact cutoff retain their identity and counts.
            records[index].seconds = min(records[index].seconds, max(0, records[index].date.timeIntervalSince(oldest)))
        }
    }
}

public struct StatisticsSummary {
    public var usage: Double = 0
    public var rest: Double = 0
    public var natural: Double = 0
    public var completed = 0
    public var skipped = 0
    public var ended = 0
    public var focusCompleted = 0
    public private(set) var hasRecords = false
    public init(records: [Record], range: StatisticsDateRange) {
        for item in records where range.contains(day: item.day) {
            hasRecords = true
            switch item.outcome {
            case .usage: if item.reminderID == nil { usage += item.seconds } else { rest += item.seconds }
            case .completed: completed += 1
            case .skipped: skipped += 1
            case .ended: ended += 1
            case .focusCompleted: focusCompleted += 1
            case .natural: natural += item.seconds
            default: break
            }
        }
    }
    public init(records: [Record], now: Date = Date()) {
        self.init(records: records, range: StatisticsDateRange(start: now, end: now))
    }
}

// Keep the existing single-day API for clients and reminder tests.
public typealias TodaySummary = StatisticsSummary
