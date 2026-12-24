import Foundation

// Pure battery logic: the CSV log, the charging state and the low-battery threshold.

enum SyncTrigger: String {
    case foreground, background, overnight, shortcut
}

enum ChargingState: String {
    case charging, discharging, unknown
}

struct BatterySample: Equatable {
    let date: Date
    let percent: Int
    var volts: Double? = nil
}

/// What is known about the battery now: the newest reading and the direction of travel.
struct BatteryStatus: Equatable {
    var latest: BatterySample?
    var charging: ChargingState = .unknown

    /// A trend older than this says nothing about what the ring is doing now.
    static let trendMaxAge: TimeInterval = 3 * 3600

    /// Combines the ring's recorded readings with the last live read. A live read that
    /// repeats the previous level adds no direction, so it only refreshes the age.
    static func make(recorded: [BatterySample], live: BatterySample?, now: Date) -> BatteryStatus {
        var points = recorded.sorted { $0.date < $1.date }
        var latest = points.last
        if let live, live.date >= (latest?.date ?? .distantPast) {
            if live.percent != latest?.percent { points.append(live) }
            latest = live
        }
        guard points.count >= 2, let newest = points.last,
              now.timeIntervalSince(newest.date) <= trendMaxAge else {
            return BatteryStatus(latest: latest)
        }
        return BatteryStatus(latest: latest,
                             charging: trend(previous: points[points.count - 2].percent, latest: newest.percent))
    }

    static func trend(previous: Int, latest: Int) -> ChargingState {
        if latest > previous { return .charging }
        if latest < previous { return .discharging }
        return .unknown
    }

    static func ageText(of date: Date, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes) min ago" }
        if minutes < 48 * 60 { return "\(minutes / 60) h ago" }
        return "\(minutes / (24 * 60)) d ago"
    }
}

/// One alert per discharge cycle.
enum LowBatteryAlert {
    static let threshold = 20
    static let rearmAbove = 30

    /// `fire` asks for a notification. The caller disarms only after it is delivered,
    /// so a refused or impossible delivery is tried again at the next sync.
    static func evaluate(percent: Int?, charging: ChargingState, armed: Bool) -> (fire: Bool, armed: Bool) {
        if charging == .charging { return (false, true) }
        guard let percent else { return (false, armed) }
        if percent > rearmAbove { return (false, true) }
        return (armed && percent < threshold, armed)
    }
}

struct BatteryLogEntry: Equatable {
    var timestamp: Date
    var trigger: SyncTrigger
    var percent: Int?
    var volts: Double?
    var charging: ChargingState
    var ringRecorded: Date?
    var syncOK: Bool
    var eventsPulled: Int

    static let header = "timestamp_iso,trigger,battery_pct,battery_v,charging,ring_recorded_iso,sync_ok,events_pulled"

    static func iso(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    /// Every field is a number, a date or a fixed word, so none needs quoting.
    var csvLine: String {
        [Self.iso(timestamp),
         trigger.rawValue,
         percent.map(String.init) ?? "",
         volts.map { String(format: "%.2f", $0) } ?? "",
         charging.rawValue,
         ringRecorded.map(Self.iso) ?? "",
         syncOK ? "true" : "false",
         String(eventsPulled)].joined(separator: ",")
    }

    /// Appends one line, writing the header first when the file is new or empty.
    func append(to url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url)
        }
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        var text = end == 0 ? Self.header + "\n" : ""
        // A line cut short by a kill must not swallow the next one.
        if end > 0 {
            try file.seek(toOffset: end - 1)
            if try file.read(upToCount: 1) != Data("\n".utf8) { text = "\n" }
        }
        try file.seekToEnd()
        try file.write(contentsOf: Data((text + csvLine + "\n").utf8))
    }
}
