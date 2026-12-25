import Foundation

// Pure battery logic: the CSV log, the charging state and the low-battery threshold.

enum SyncTrigger: String {
    case foreground, background, overnight, shortcut
    // Live mode drains the ring faster. Leave the time between these two rows out of
    // discharge analysis; a start without a stop means the app was killed.
    case liveStart = "live_start", liveStop = "live_stop"
    /// The ring was put back to normal by a second connection, after a stop it had not confirmed.
    case liveRestore = "live_restore"
    /// Overnight blood oxygen was switched on the ring, which changes its drain from then on.
    /// `sync_ok` means the ring confirmed it.
    case spo2On = "spo2_on", spo2Off = "spo2_off"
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

    /// The longest a reading stays current, and the widest gap a trend may span.
    static let trendMaxAge: TimeInterval = 3 * 3600
    /// Ring events are dated by estimate and can land slightly after a live read.
    static let clockSlack: TimeInterval = 5 * 60

    /// Combines the ring's recorded readings with a live read and compares the newest
    /// level with the last different one.
    static func make(recorded: [BatterySample], live: BatterySample?, now: Date) -> BatteryStatus {
        var points = recorded.sorted { $0.date < $1.date }
        if let live, live.date >= (points.last?.date ?? .distantPast).addingTimeInterval(-clockSlack) {
            points.removeAll { $0.date > live.date }
            points.append(live)
        }
        guard let newest = points.last, now.timeIntervalSince(newest.date) <= trendMaxAge,
              let previous = points.last(where: { $0.percent != newest.percent }),
              newest.date.timeIntervalSince(previous.date) <= trendMaxAge else {
            return BatteryStatus(latest: points.last)
        }
        return BatteryStatus(latest: newest, charging: trend(previous: previous.percent, latest: newest.percent))
    }

    /// A full ring is never reported as charging from its trend.
    static func trend(previous: Int, latest: Int) -> ChargingState {
        if latest > previous { return latest >= 100 ? .unknown : .charging }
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
    static let critical = 10
    static let rearmAbove = 30
    /// Right after docking the trend still points down, so a low level needs a second,
    /// later reading that has not risen.
    static let confirmAfter: TimeInterval = 10 * 60

    struct State: Equatable {
        var armed = true
        /// The last low level seen, dated from the start of its run without a rise.
        var low: BatterySample? = nil
    }

    /// `fire` asks for a notification. The caller disarms only after it is delivered,
    /// so a refused or impossible delivery is tried again at the next sync.
    static func evaluate(reading: BatterySample?, charging: ChargingState, state: State) -> (fire: Bool, state: State) {
        guard let reading else { return (false, state) }
        if reading.percent > rearmAbove { return (false, State()) }
        var next = state
        if charging == .charging {
            next.low = nil
            return (false, next)
        }
        guard reading.percent < threshold else { return (false, next) }
        var confirmed = reading.percent < critical
        if let low = state.low, reading.percent <= low.percent {
            confirmed = confirmed || reading.date.timeIntervalSince(low.date) >= confirmAfter
            next.low = BatterySample(date: low.date, percent: reading.percent)
        } else {
            next.low = reading
        }
        return (state.armed && confirmed, next)
    }
}

enum PercentSource: String {
    case live, recorded
}

struct BatteryLogEntry: Equatable {
    var timestamp: Date
    var trigger: SyncTrigger
    var percent: Int?
    var source: PercentSource?
    var volts: Double?
    var charging: ChargingState
    var ringRecorded: Date?
    var rawChargingProgress: Int?
    var rawChargingRecommended: Int?
    var syncOK: Bool
    var eventsPulled: Int

    static let header = "timestamp_iso,trigger,battery_pct,pct_source,battery_v,charging,ring_recorded_iso,"
        + "raw_charging_progress,raw_charging_recommended,sync_ok,events_pulled"

    /// The row for a sync. A voltage appears only when it belongs to the same reading
    /// as the percentage, which a live read never has.
    static func make(at timestamp: Date, trigger: SyncTrigger, recorded: [BatterySample], live: BatterySample?,
                     raw: (progress: Int, recommended: Int)?, syncOK: Bool,
                     eventsPulled: Int) -> (entry: BatteryLogEntry, status: BatteryStatus) {
        let status = BatteryStatus.make(recorded: recorded, live: live, now: timestamp)
        let source: PercentSource? = status.latest.map { $0 == live ? .live : .recorded }
        let entry = BatteryLogEntry(
            timestamp: timestamp, trigger: trigger, percent: status.latest?.percent, source: source,
            volts: source == .recorded ? status.latest?.volts : nil, charging: status.charging,
            ringRecorded: recorded.map(\.date).max(),
            rawChargingProgress: raw?.progress, rawChargingRecommended: raw?.recommended,
            syncOK: syncOK, eventsPulled: eventsPulled)
        return (entry, status)
    }

    static func iso(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    /// Every field is a number, a date or a fixed word, so none needs quoting.
    var csvLine: String {
        [Self.iso(timestamp),
         trigger.rawValue,
         percent.map(String.init) ?? "",
         source?.rawValue ?? "",
         volts.map { String(format: "%.2f", $0) } ?? "",
         charging.rawValue,
         ringRecorded.map(Self.iso) ?? "",
         rawChargingProgress.map(String.init) ?? "",
         rawChargingRecommended.map(String.init) ?? "",
         syncOK ? "true" : "false",
         String(eventsPulled)].joined(separator: ",")
    }

    /// Appends one line, writing the header first when the file is new or empty.
    /// Returns where the line starts, for `replaceLastLine`.
    @discardableResult
    func append(to url: URL) throws -> UInt64 {
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url)
        }
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        var lead = end == 0 ? Self.header + "\n" : ""
        // A line cut short by a kill must not swallow the next one.
        if end > 0 {
            try file.seek(toOffset: end - 1)
            if try file.read(upToCount: 1) != Data("\n".utf8) { lead = "\n" }
        }
        try file.seekToEnd()
        try file.write(contentsOf: Data((lead + csvLine + "\n").utf8))
        return end + UInt64(lead.utf8.count)
    }

    /// Completes a row written before the slow history query.
    func replaceLastLine(at offset: UInt64, in url: URL) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        try file.seek(toOffset: offset)
        let data = Data((csvLine + "\n").utf8)
        try file.write(contentsOf: data)
        try file.truncate(atOffset: offset + UInt64(data.count))
    }
}
