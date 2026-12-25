import Foundation

// ── the shared build_summary() JSON, decoded (same contract as the web client) ──
// SIBLING CLIENT: the web dashboard (dashboard/web/app.js) renders the SAME summary
// JSON. A user-facing change here usually belongs there too — see the feature map in
// docs/clients.md. New computed fields go in crates/oura-summary; new
// models get an on-device path (TorchBridge.mm + *Model.swift) AND a Python runner.

struct Trend: Codable {
    var series: [Double] = []
    var latest: Double? = nil
    var baseline: Double? = nil
    var delta_pct: Double? = nil
}
struct LatestVital: Codable {
    var latest: Double?
    var date: String?
    var hm: String?
    var at_unix: Int64?
}
struct Vitals: Codable { var hrv = Trend(); var rhr = Trend(); var hr: LatestVital? }
// per-night raw signal series (from build_summary event accumulation — present in BOTH
// the model-free and on-device builds; each covers the whole night so index→time is a
// shared axis across lanes). Feeds the polysomnograph lanes.
struct NightSeries: Codable {
    var hr: [Double] = []
    var hrv: [Double] = []
    var spo2: [Double] = []
    var temp: [Double] = []
    var motion_time: [Double]? = nil
    var temp_span: [Double]? = nil
    var motion: [Double] = []
}
// Timestamped `[unix_s, value]` pairs per signal from `build_summary` (`series_t`).
struct NightTimedSeries: Codable {
    var hr: [[Double]] = []
    var hrv: [[Double]] = []
    var spo2: [[Double]] = []
    var temp: [[Double]] = []
    var motion: [[Double]] = []
}
struct OxygenPacket: Codable {
    let ring_ds: Int64
    let captured_unix: Int64
    let unix: Double
    let percent: Double
}

struct SleepSignalGaps: Codable {
    let beats: Int
    let motion: Int
    let temperature: Int
    var hasGaps: Bool { beats > 0 || motion > 0 || temperature > 0 }
}

struct NightRow: Codable, Identifiable {
    var date: String?; var ymd: String?; var start_ds: Int64?; var end_ds: Int64?
    var raw_start_ds: Int64?; var raw_end_ds: Int64?; var bedtime_adjusted: Bool?
    var bedtime_manual: Bool?
    var raw_start: String?; var raw_end: String?
    var start: String?; var end: String?
    // supplied by the shared brain: the morning you woke (day the night belongs to),
    // absolute bounds, and how the ring clock was tied to wall time for this night.
    var wake_ymd: String?; var start_unix: Int64?; var end_unix: Int64?; var clock_source: String?
    var in_bed_h: Double?; var hrv_ms: Double?; var rhr: Double?
    var skin_temp: Double?; var spo2_mean: Double?
    var spo2_packets: [OxygenPacket]?
    // model-derived (present once the hypnogram runner is wired): per-30s stage codes
    // 1=deep 2=light 3=rem 4=wake, the stage percentages, and efficiency.
    var deep_pct: Double?; var light_pct: Double?; var rem_pct: Double?
    var wake_pct: Double?; var efficiency: Double?
    var stages: [Int]? = nil
    var stages_full: [Int]? = nil
    var staging_source: String? = nil
    var staging_issue: String? = nil
    var signal_gaps_s: SleepSignalGaps?
    /// The official app's main chart: 30 s stages folded into 5-minute blocks.
    var stages_5min: [Int]? = nil
    /// Unix time of the first 30-second interval.
    var stages_t0_unix: Double? = nil
    var staging_coverage_pct: Double? = nil
    var staging_complete: Bool? = nil
    var captured_unix: Int64? = nil
    var sleep_kind: String?
    var is_nap: Bool?
    var isNap: Bool { sleep_kind.map { $0 == "nap" } ?? (is_nap == true) }
    // A saved summary or new stages can still call a period main that no longer qualifies.
    var isOtherSleep: Bool { sleep_kind == "other" || (sleep_kind == "main" && isCredibleSleep && !isLong) }
    var isRest: Bool { sleep_kind == "rest" || (sleep_kind == "main" && !isCredibleSleep) }
    var isSideSleep: Bool { isNap || isOtherSleep || isRest }

    /// Bedtime that the ring declared or the user set, in ring time. Absent in older summaries.
    var declared_ds: Int64? = nil
    /// Set when saved stages in Apple Health must not be replaced by this partial record.
    var stages_withheld: Bool? = nil
    static let mainSleepS: Double = 3 * 3600
    private static let mainAsleepS: Double = 90 * 60
    private static let ringNapAsleepS: Double = 15 * 60
    /// The length of the period, also for older rows that only have clock times.
    private var periodS: Double {
        if durationS > 0 { return durationS }
        func minutes(_ text: String?) -> Int? {
            let parts = (text ?? "").split(separator: ":").compactMap { Int($0) }
            return parts.count == 2 ? parts[0] * 60 + parts[1] : nil
        }
        guard let from = minutes(start), let to = minutes(end) else { return 0 }
        return Double((to - from + 1440) % 1440) * 60
    }
    private var isLong: Bool { periodS >= Self.mainSleepS }
    private var declaredS: Double {
        if let declared_ds { return Double(declared_ds) / 10 }
        if bedtime_manual != true, let raw_start_ds, let raw_end_ds { return Double(raw_end_ds - raw_start_ds) / 10 }
        return periodS
    }
    /// Whether this counts as sleep outside the ring's own log. The ring declares a
    /// bedtime after any still spell, and the phone's model can read a quiet desk as
    /// light sleep, so a short period needs stages that the ring itself recorded.
    /// The rule for long periods matches `sleep_kinds` in oura-summary.
    var isCredibleSleep: Bool {
        guard sleep_kind != "rest", periodS > 0 else { return false }
        let codes = hypnogram ?? []
        let step = stageGrid(duration: periodS).step
        let asleep = Double(codes.reduce(0) { $0 + ((1...3).contains($1) ? 1 : 0) }) * step
        let scored = Double(codes.reduce(0) { $0 + ((1...4).contains($1) ? 1 : 0) }) * step
        let ringStaged = staging_source == "ring"
        guard isLong else { return ringStaged && asleep >= Self.ringNapAsleepS }
        if scored * 2 > periodS, asleep < Self.mainAsleepS { return false }
        return declaredS >= Self.mainSleepS || (ringStaged && asleep >= Self.mainAsleepS)
    }
    /// Heart rate, HRV and blood oxygen need a long sleep. A nap has sleep times only.
    var hasCredibleVitals: Bool { isLong && isCredibleSleep }
    var stagingKey: String { "\(start_ds ?? 0):\(start_unix ?? captured_unix ?? 0)" }
    var hypnogram: [Int]? { stages_full ?? stages }
    var analysisStages: [Int] {
        let st = hypnogram ?? []
        if staging_source == "xgb" || Sleep.isOuraStaging(staging_source) { return st }
        return Sleep.smooth(st, 5)
    }
    var stageLabel: String {
        switch staging_source {
        case "xgb": return "Estimated on this iPhone"
        case "ring": return "Recorded by the ring"
        case "nssa": return "Oura sleep model"
        default: return "Estimated stages"
        }
    }
    var stageMessage: String {
        switch staging_issue {
        case "no_dated_signals": return "No timed sleep signals. Sync the ring after waking."
        case "missing_beats": return "Heartbeat intervals are missing. Sync the ring after waking."
        case "missing_motion": return "Sleep movement data is missing. Sync the ring after waking."
        case "missing_temperature": return "Sleep temperature data is missing. Sync the ring after waking."
        case "pending": return "The app will check this night again at the next sync."
        case "signal_gaps": return "Some intervals lack sensor data. Sync again to check for later readings."
        default: return "The app could not estimate stages for this night. Check the overnight signals and sync again."
        }
    }
    // Older summaries can contain only chart points spread across the entire night.
    func stageGrid(duration: Double) -> (offset: Double, step: Double) {
        let count = Double(hypnogram?.count ?? 0)
        let fullGrid = abs(count * 30 - duration) < 31
        let native = stages_full != nil || stages_t0_unix != nil || fullGrid
        let offset = stages_t0_unix.flatMap { first in start_unix.map { first - Double($0) } } ?? 0
        return (fullGrid && abs(offset) >= 30 ? 0 : offset, native ? 30 : duration / max(1, count))
    }
    var stageSpan: [Double]? {
        guard durationS > 0, let stages = hypnogram else { return nil }
        let grid = stageGrid(duration: durationS)
        return [grid.offset / durationS, (grid.offset + Double(stages.count) * grid.step) / durationS]
    }
    var stagingComplete: Bool {
        guard staging_complete != false, let stages = hypnogram, !stages.isEmpty,
              stages.allSatisfy({ (1...4).contains($0) }) else { return false }
        guard durationS > 0 else { return true }
        let grid = stageGrid(duration: durationS)
        return grid.offset <= 0 && durationS - grid.offset - grid.step * Double(stages.count) < 30
    }
    var durationS: Double {
        if let start_unix, let end_unix { return Double(end_unix - start_unix) }
        return (in_bed_h ?? 0) * 3600
    }
    var series: NightSeries? = nil
    var series_t: NightTimedSeries? = nil
    var autonomic: StageAutonomic? = nil
    /// Nightly respiratory rate (breaths/min), the ring's own per-window estimate.
    var breath_rate: Double? = nil
    var sleep_score: SleepScore? = nil
    var id: String { (date ?? "") + (start ?? "") }
    var hasHypnogram: Bool { (hypnogram?.count ?? 0) > 1 }
    var isBedtimeManual: Bool { bedtime_manual ?? false }
    var hasSignals: Bool {
        !(series_t?.hr.isEmpty ?? true) || !(series?.hr.isEmpty ?? true)
            || !(series_t?.motion.isEmpty ?? true) || !(series?.motion.isEmpty ?? true)
    }
}
/// One component of the literature-based sleep score, with the paper behind it.
struct SleepScoreComponent: Codable, Identifiable {
    var key: String
    var score: Double
    var weight: Double
    var detail: [String: JSONValue]?
    var id: String { key }
    var label: String {
        switch key {
        case "duration": return "duration"
        case "efficiency": return "efficiency"
        case "onset_latency": return "time to fall asleep"
        case "waso": return "awake during the night"
        case "awakenings": return "awakenings"
        case "architecture": return "stage balance"
        case "physiology": return "heart & HRV"
        default: return key
        }
    }
    var source: String? {
        if case .string(let text)? = detail?["source"] { return text }
        return nil
    }
}

/// A sleep score computed from published norms rather than from Oura's model — every
/// threshold in it traces to a paper. See `oura-summary/src/sleep_score.rs`.
struct SleepScore: Codable {
    var score: Double
    var components: [SleepScoreComponent] = []
    var basis: String?
}

/// Minimal JSON value, so a component's `detail` can be carried through and read
/// without the app needing to know every key the Rust side might add.
enum JSONValue: Codable {
    case string(String), number(Double), bool(Bool), array([JSONValue]), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .null }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    var text: String {
        switch self {
        case .string(let v): return v
        case .number(let v): return v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
        case .bool(let v): return v ? "yes" : "no"
        case .array(let v): return v.map(\.text).joined(separator: "–")
        case .null: return "—"
        }
    }
}

struct DailyStat: Codable { var active_kcal: Double?; var total_kcal: Double?; var steps: Double?; var distance_m: Double? }
struct Profile: Codable {
    var sex: String?
    var age: Double?
    var height_m: Double?
    var weight_kg: Double?
    var ring_size: Double?
    var daytime_start_hour: Double?
    var daytime_end_hour: Double?
}
// a detected activity session (on-device automatic_activity_detection)
struct WorkoutSession: Identifiable, Codable {
    let start: String; let end: String; let durationMin: Int; let label: String; let isWorkout: Double
    var id: String { start + label }
    var dayLabel: String { String(start.prefix(10)) }      // YYYY-MM-DD
    var startHM: String { String(start.suffix(5)) }        // HH:MM
}
struct Cardio: Codable { var vascular_age: Double?; var chronological_age: Double?; var pwv_ms: Double?; var segments: Int? }
struct Fitness: Codable { var vo2max: Double? }
struct SleepDebtDay: Codable, Identifiable {
    var date: String
    var total_sleep_min: Double?
    var sleep_need_min: Double
    var shortfall_min: Double?
    var cumulative_debt_min: Double?
    var valid_days: Int
    var id: String { date }
}
struct SleepDebtSummary: Codable {
    var debt_min: Double = 0
    var recent_shortfall_min: Double = 0
    var valid: Bool = false
    var need_h: Double = 8
    var valid_days: Int = 0
    var window_days: Int = 14
    var state: String = "none"
    var days: [SleepDebtDay] = []
}
struct Device: Codable {
    var serial: String?; var firmware: String?
    var battery_pct: Int?
    var battery_v: Double?
    var battery_recorded: String?
    var battery_recorded_hm: String?
    var battery_fresh_hours: Double?
    var battery_history: [[Double]]?
    var days_of_data: Double?; var elapsed_days: Double?
    var observed_days: Int?; var observed_coverage_days: Double?
    var nights: Int?
    var total_events: Int?; var raw_events: Int?; var decoded_events: Int?
    var synced: String?; var synced_hm: String?
}
// Symptom Radar (on-device illness detection). Mirrors the web summary's `illness`
// block; computed on-device by IllnessModel so it isn't part of the FFI JSON.
struct IllnessBiomarker: Identifiable, Codable {
    let type: String        // AverageBreath | LowestHeartRate | AverageHrv | TemperatureDeviation
    let value: Double
    let lower: Double
    let upper: Double
    let indicatesSymptoms: Bool
    let reason: String?     // "ELEVATED" | "DECREASED" | nil
    var id: String { type }
}
struct IllnessResult: Codable {
    var available: Bool
    var status: String          // NO_SIGNS | MINOR_SIGNS | MAJOR_SIGNS | MISSING_LAST_NIGHT_SLEEP | MISSING_SLEEP_DATA
    var trafficLight: String     // NO_SIGNS | MINOR_SIGNS | MAJOR_SIGNS
    var score: Double
    var decision: Int
    var date: String
    var daysWithData: Int
    var biomarkers: [IllnessBiomarker]
}

/// Per-boot ring clock diagnostics from the shared brain (`clock` in the summary JSON).
struct ClockEpoch: Codable {
    var min_ds: Int64?; var max_ds: Int64?; var span_h: Double?
    var capture_min: Int64?; var capture_max: Int64?
    var anchors: Int?; var anchor_sources: [String]?; var latest_anchor_unix: Int64?
}
struct UndatedReasonEntry: Codable, Equatable {
    var reason: String?
    var count: Int?
    var span_h: Double?
    var recoverable: Bool?
    var message: String?
}
struct ClockDiag: Codable {
    var epochs: [ClockEpoch] = []
    var warnings: [String] = []
    var undated_reason_entries: [UndatedReasonEntry] = []
    var undated_nights: [UndatedNight] = []
    var undated_reasons: [String: Int]? {
        var counts: [String: Int] = [:]
        for entry in undated_reason_entries {
            guard let reason = entry.reason, let count = entry.count else { continue }
            counts[reason, default: 0] += count
        }
        return counts.isEmpty ? nil : counts
    }

    enum CodingKeys: String, CodingKey {
        case epochs, warnings, undated_reasons, undated_nights
    }

    init(epochs: [ClockEpoch] = [], warnings: [String] = [],
         undated_reasons: [UndatedReasonEntry] = [], undated_nights: [UndatedNight] = []) {
        self.epochs = epochs
        self.warnings = warnings
        self.undated_reason_entries = undated_reasons
        self.undated_nights = undated_nights
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        epochs = (try? c.decodeIfPresent([ClockEpoch].self, forKey: .epochs)) ?? []
        warnings = (try? c.decodeIfPresent([String].self, forKey: .warnings)) ?? []
        if let arr = try? c.decodeIfPresent([UndatedReasonEntry].self, forKey: .undated_reasons) {
            undated_reason_entries = arr
        } else if let dict = try? c.decodeIfPresent([String: Int].self, forKey: .undated_reasons) {
            undated_reason_entries = dict.keys.sorted().map { k in
                UndatedReasonEntry(reason: k, count: dict[k])
            }
        } else {
            undated_reason_entries = []
        }
        undated_nights = (try? c.decodeIfPresent([UndatedNight].self, forKey: .undated_nights)) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(epochs, forKey: .epochs)
        try c.encode(warnings, forKey: .warnings)
        try c.encode(undated_reason_entries, forKey: .undated_reasons)
        try c.encode(undated_nights, forKey: .undated_nights)
    }
}
struct UndatedNight: Codable {
    var start_ds: Int64?; var end_ds: Int64?; var in_bed_h: Double?
    var captured_unix: Int64?; var source: String?
    var reason: String?; var recoverable: Bool?
}
struct ReadinessContributor: Codable {
    let key: String
    let score: Int
    let weight: Int
    var label: String {
        switch key {
        case "resting_hr": return "Resting heart rate"
        case "hrv_balance": return "HRV balance"
        case "previous_night": return "Last night"
        case "previous_day_activity": return "Previous day activity"
        default: return key.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
struct ReadinessDay: Codable {
    let date: String
    let score: Int
    let provisional: Bool
    let nights_of_history: Int
    let contributors: [ReadinessContributor]
}
struct RingAlert: Codable, Hashable {
    let kind: String
    let start_unix: Int64?
    let end_unix: Int64
    let message: String
}
struct Summary: Codable {
    var analysis_digest: String? = nil
    var analysis_version: Int? = nil
    var digest: String?
    var device: Device?
    var nights: [NightRow] = []
    var clock: ClockDiag?
    var vitals = Vitals()
    var activity_profile: [String: [Double]] = [:]   // date → 96 × 15-min mean MET-above-rest
    var activity_daily: [String: DailyStat] = [:]     // date → steps / active-kcal / total-kcal
    var ring_alerts: [RingAlert] = []
    var profile: Profile?
    var cardio: Cardio?
    var fitness: Fitness?
    var sleepDebt: SleepDebtSummary?
    var readiness: [ReadinessDay]?
    var illness: IllnessResult?           // on-device only (torch Symptom Radar; not in the JSON)
    /// Model-free Symptom Radar from the shared core — same biomarkers, same shape,
    /// judged against your own baseline. Used when the torch model is not present.
    var symptoms: IllnessResult?
    var workouts: [WorkoutSession] = []   // on-device only (not in the JSON)
    var modelErrors: [String] = []        // on-device model failures (not in the JSON)
    var error: String?
    // `workouts`/`modelErrors` are filled on-device (not in the FFI JSON), so keep them
    // out of decoding.
    enum CodingKeys: String, CodingKey {
        case analysis_digest, analysis_version
        case digest, device, nights, clock, vitals, activity_profile, activity_daily, profile, cardio, fitness, error
        case symptoms, readiness, ring_alerts
        case sleepDebt = "sleep_debt"
    }
    init() {}
    init(nights: [NightRow]) { self.nights = nights }
    init(error: String) { self.error = error }
    /// Every key is optional so the core's `{"error": "…"}` payload decodes into a
    /// Summary that carries the message instead of a generic "decode failed".
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        analysis_digest = try? c.decodeIfPresent(String.self, forKey: .analysis_digest)
        analysis_version = try? c.decodeIfPresent(Int.self, forKey: .analysis_version)
        digest = try? c.decodeIfPresent(String.self, forKey: .digest)
        device = try? c.decodeIfPresent(Device.self, forKey: .device)
        nights = (try? c.decodeIfPresent([NightRow].self, forKey: .nights)) ?? []
        clock = try? c.decodeIfPresent(ClockDiag.self, forKey: .clock)
        ring_alerts = (try? c.decodeIfPresent([RingAlert].self, forKey: .ring_alerts)) ?? []
        vitals = (try? c.decodeIfPresent(Vitals.self, forKey: .vitals)) ?? Vitals()
        activity_profile = (try? c.decodeIfPresent([String: [Double]].self, forKey: .activity_profile)) ?? [:]
        activity_daily = (try? c.decodeIfPresent([String: DailyStat].self, forKey: .activity_daily)) ?? [:]
        profile = try? c.decodeIfPresent(Profile.self, forKey: .profile)
        cardio = try? c.decodeIfPresent(Cardio.self, forKey: .cardio)
        fitness = try? c.decodeIfPresent(Fitness.self, forKey: .fitness)
        sleepDebt = try? c.decodeIfPresent(SleepDebtSummary.self, forKey: .sleepDebt)
        readiness = try? c.decodeIfPresent([ReadinessDay].self, forKey: .readiness)
        symptoms = try? c.decodeIfPresent(IllnessResult.self, forKey: .symptoms)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
    }
    /// recent days (newest first) that have a movement profile.
    var activeDays: [String] { activity_profile.keys.sorted(by: >) }

    func ringAlerts(days: Int, now: Date) -> [RingAlert] {
        let end = Int64(now.timeIntervalSince1970)
        let window = (end - Int64(days) * 86_400)...end
        return ring_alerts.filter { window.contains($0.end_unix) }
    }
}

extension Summary {
    /// Whichever Symptom Radar this build has: the on-device torch model when the
    /// `.ptl` is bundled, the shared core's baseline comparison otherwise.
    var symptomRadar: IllnessResult? {
        if let illness, illness.available { return illness }
        return symptoms
    }

    // The calendar date you WOKE from a night. Nights are labelled by onset date (the
    // evening you went to bed), so an overnight sleep crossing midnight belongs to the
    // next day's morning. Pairing a day with the sleep you woke from — not the sleep you
    // started that evening — is what makes "night + activity of the day" one coherent
    // day. Kept identical to the web dashboard's wakeYmd().
    func wakeYmd(_ n: NightRow) -> String? {
        if let wake = n.wake_ymd { return wake }
        // Older cached summaries predate `wake_ymd`: infer it from the clock strings.
        guard let ymd = n.ymd else { return nil }
        guard let s = n.start, let e = n.end, e < s else { return ymd }
        let p = ymd.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return ymd }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        var comps = DateComponents(); comps.year = p[0]; comps.month = p[1]; comps.day = p[2]
        guard let base = cal.date(from: comps),
              let next = cal.date(byAdding: .day, value: 1, to: base) else { return ymd }
        let o = cal.dateComponents([.year, .month, .day], from: next)
        return String(format: "%04d-%02d-%02d", o.year ?? 0, o.month ?? 0, o.day ?? 0)
    }

    // every date with a night (by wake date) or activity — newest first; the unit both
    // the home hero and AllDaysView iterate.
    var days: [String] {
        var set = Set(activity_profile.keys)
        for n in nights { if let w = wakeYmd(n) { set.insert(w) } }
        return set.sorted(by: >)
    }

    // Older summaries have no sleep kind and sometimes no wake date.
    func night(forDay day: String) -> NightRow? {
        let periods = nights.filter { wakeYmd($0) == day }
        if let main = periods.first(where: { $0.sleep_kind == "main" && !$0.isSideSleep }) { return main }
        if !periods.isEmpty {
            return periods.filter { !$0.isSideSleep }.max { $0.durationS < $1.durationS }
        }
        return nights.first {
            !$0.isSideSleep && wakeYmd($0) == nil && ($0.date ?? "").hasSuffix(String(day.suffix(5)))
        }
    }

    func additionalSleepPeriods(forDay day: String) -> [NightRow] {
        let main = night(forDay: day)
        return nights.filter {
            wakeYmd($0) == day && ($0.isSideSleep || $0.id != main?.id)
        }.sorted {
            if let a = $0.start_unix, let b = $1.start_unix { return a < b }
            return ($0.start ?? "") < ($1.start ?? "")
        }
    }
    func workoutsOn(_ day: String) -> [WorkoutSession] {
        workouts.filter { $0.isWorkout >= 0.5 && $0.dayLabel == day }
    }

    /// One value per main sleep, oldest first.
    func nightlySeries(_ pick: (NightRow) -> Double?) -> [DatedVital] {
        var byDay: [String: (dur: Double, value: Double)] = [:]
        for night in nights where !night.isSideSleep {
            guard let value = pick(night), value.isFinite else { continue }
            guard let day = wakeYmd(night) ?? night.ymd else { continue }
            let dur = night.in_bed_h ?? 0
            if byDay[day] == nil || dur > byDay[day]!.dur {
                byDay[day] = (dur, value)
            }
        }
        return byDay.keys.sorted().map { DatedVital(date: $0, value: byDay[$0]!.value) }
    }
}

struct DatedVital: Identifiable {
    let date: String
    let value: Double
    var id: String { date }
}

enum VitalKind: String, Identifiable, CaseIterable {
    case hrv, heartRate, temp, oxygen
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hrv: return "nightly hrv"
        case .heartRate: return "heart rate"
        case .temp: return "skin temp"
        case .oxygen: return "blood o₂"
        }
    }
    var unit: String {
        switch self {
        case .hrv: return "ms"
        case .heartRate: return "bpm"
        case .temp: return "°c"
        case .oxygen: return "%"
        }
    }
    var caption: String {
        switch self {
        case .hrv: return "RMSSD from the longest sleep of each morning"
        case .heartRate: return "Hour by hour from the beats the ring recorded, plus the nightly minimum resting rate"
        case .temp: return "Nightly skin temperature"
        case .oxygen: return "Nightly average blood oxygen"
        }
    }
    var decimals: Int {
        switch self { case .temp: return 1; default: return 0 }
    }
    func series(in s: Summary) -> [DatedVital] {
        switch self {
        case .hrv: return s.nightlySeries(\.hrv_ms)
        case .heartRate: return s.nightlySeries(\.rhr)
        case .temp: return s.nightlySeries(\.skin_temp)
        case .oxygen: return s.nightlySeries(\.spo2_mean)
        }
    }
    func baseline(in s: Summary) -> Double? {
        switch self {
        case .hrv: return s.vitals.hrv.baseline
        case .heartRate: return s.vitals.rhr.baseline
        default: return nil
        }
    }
    var goodWhenPositive: Bool {
        switch self {
        case .hrv, .oxygen: return true
        case .heartRate, .temp: return false
        }
    }
}

// selects which day + which tab the full-page report opens on.
struct ReportSel: Identifiable { let day: String; let sleep: Bool; var id: String { day + (sleep ? "-s" : "-a") } }

// A calendar-day activity profile is convenient for storage, but people experience
// activity between waking and going back to bed. This view model joins the tail of
// the selected day to the next day's post-midnight buckets when necessary.
struct TimedActivityPoint: Identifiable {
    let hour: Double       // hours since the selected day's midnight; may exceed 24
    let met: Double
    var id: Double { hour }
}

struct WakingActivityTimeline {
    let startHour: Double
    let endHour: Double
    let points: [TimedActivityPoint]
    let startCaption: String
    let endCaption: String
}

extension Summary {
    func wakingActivityTimeline(for day: String, now: Date) -> WakingActivityTimeline {
        let recentMainSleeps = Array(nights.filter { !$0.isSideSleep && $0.durationS >= 10_800 }.prefix(14))
        let wake = night(forDay: day)?.end.flatMap(clockHour)
            ?? median(recentMainSleeps.compactMap { $0.end.flatMap(clockHour) })
            ?? 6

        // Prefer the sleep that actually started after this waking day. On a current
        // day it does not exist yet, so use the recent median main-sleep onset.
        let sameDaySleeps = nights.filter { !$0.isSideSleep && $0.ymd == day && $0.durationS >= 10_800 }
        let observedBed = sameDaySleeps.max { ($0.in_bed_h ?? 0) < ($1.in_bed_h ?? 0) }?
            .start.flatMap(clockHour).map { hourAfterWake($0, wake: wake) }
        let estimatedBed = median(recentMainSleeps.compactMap { n -> Double? in
            guard let start = n.start.flatMap(clockHour) else { return nil }
            return start < 12 ? start + 24 : start
        }) ?? 23

        let today = localDay(now)
        let nowHour: Double? = day == today ? {
            let c = Calendar.current.dateComponents([.hour, .minute], from: now)
            return Double(c.hour ?? 0) + Double(c.minute ?? 0) / 60
        }() : nil
        let bed = observedBed ?? hourAfterWake(estimatedBed, wake: wake)
        let end = min(30, max(wake + 4, bed, nowHour ?? 0))
        let endIsNow = nowHour.map { $0 > bed } ?? false

        let profiles: [(offset: Double, values: [Double])] = [
            (0, activity_profile[day] ?? []),
            (24, nextDay(after: day).flatMap { activity_profile[$0] } ?? []),
        ]
        var points: [TimedActivityPoint] = []
        for profile in profiles where profile.values.count > 1 {
            let bucket = 24 / Double(profile.values.count)
            for (index, value) in profile.values.enumerated() {
                let hour = profile.offset + (Double(index) + 0.5) * bucket
                if hour >= wake - bucket && hour <= end + bucket {
                    points.append(TimedActivityPoint(hour: hour, met: value))
                }
            }
        }

        return WakingActivityTimeline(
            startHour: wake,
            endHour: end,
            points: points,
            startCaption: "wake \(clockLabel(wake))",
            endCaption: endIsNow
                ? "now \(clockLabel(end))"
                : "\(observedBed == nil ? "estimated bed" : "bed") \(clockLabel(end))"
        )
    }
}

private func clockHour(_ value: String) -> Double? {
    let parts = value.split(separator: ":").compactMap { Double($0) }
    guard parts.count >= 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
    return parts[0] + parts[1] / 60
}

private func hourAfterWake(_ hour: Double, wake: Double) -> Double {
    var result = hour
    while result <= wake { result += 24 }
    return result
}

private func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count.isMultiple(of: 2)
        ? (sorted[middle - 1] + sorted[middle]) / 2
        : sorted[middle]
}

private func localDay(_ date: Date) -> String {
    let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
}

private func nextDay(after day: String) -> String? {
    let parts = day.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone.current
    var c = DateComponents(); c.year = parts[0]; c.month = parts[1]; c.day = parts[2]
    guard let date = calendar.date(from: c), let next = calendar.date(byAdding: .day, value: 1, to: date) else { return nil }
    let n = calendar.dateComponents([.year, .month, .day], from: next)
    return String(format: "%04d-%02d-%02d", n.year ?? 0, n.month ?? 0, n.day ?? 0)
}

private func clockLabel(_ hour: Double) -> String {
    let totalMinutes = Int((hour * 60).rounded())
    return String(format: "%02d:%02d", (totalMinutes / 60) % 24, totalMinutes % 60)
}

/// Persists manual bedtime and wake-up adjustments in `bedtime_overrides.json` beside
/// `oura.db` so `oura-summary` (FFI) reads the exact same format on iOS and desktop.
enum BedtimeOverrideStore {
    struct Entry: Codable, Equatable {
        var start_ds: Int64
        var end_ds: Int64
        var start: String? = nil
        var end: String? = nil
    }

    static func fileURL(for dbPath: String? = nil) -> URL {
        let path = dbPath ?? DB.readPath()
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        return dir.appendingPathComponent("bedtime_overrides.json")
    }

    static func load(dbPath: String? = nil) -> [String: Entry] {
        let url = fileURL(for: dbPath)
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return entries
    }

    private static func write(_ map: [String: Entry], dbPath: String? = nil) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(map)
        let primary = fileURL(for: dbPath)
        try data.write(to: primary, options: .atomic)
        if dbPath == nil {
            let writable = DB.url.deletingLastPathComponent().appendingPathComponent("bedtime_overrides.json")
            if writable != primary {
                try? data.write(to: writable, options: .atomic)
            }
        }
    }

    private static func hmMinutes(_ hm: String?) -> Int {
        let parts = (hm ?? "00:00").split(separator: ":").compactMap { Int($0) }
        return (parts.first ?? 0) * 60 + (parts.count > 1 ? parts[1] : 0)
    }

    static func set(startHM: String, endHM: String, forNightKey key: String, night: NightRow?, dbPath: String?) throws {
        var map = load(dbPath: dbPath)
        let baseStartDs = night?.raw_start_ds ?? night?.start_ds ?? 10_000
        let baseStartMin = hmMinutes(night?.raw_start ?? night?.start ?? "00:00")
        let newStartMin = hmMinutes(startHM)
        let newEndMin = hmMinutes(endHM)
        var deltaStartMin = (newStartMin - baseStartMin) % 1440
        if deltaStartMin > 720 { deltaStartMin -= 1440 }
        if deltaStartMin < -720 { deltaStartMin += 1440 }
        let spanMin = newEndMin > newStartMin ? (newEndMin - newStartMin) : (newEndMin + 1440 - newStartMin)
        let startDs = baseStartDs + Int64(deltaStartMin) * 600
        let minimum = night?.isSideSleep == true ? 1 : 30
        let endDs = startDs + Int64(max(minimum, min(1200, spanMin))) * 600
        let entry = Entry(start_ds: startDs, end_ds: endDs, start: startHM, end: endHM)
        map[key] = entry
        if let rawStart = night?.raw_start_ds ?? night?.start_ds {
            map["\(rawStart)"] = entry
            if let cu = night?.captured_unix {
                map["\(rawStart):\(cu)"] = entry
            }
        }
        try write(map, dbPath: dbPath)
    }

    static func clear(forNightKey key: String, night: NightRow?, dbPath: String?) throws {
        var map = load(dbPath: dbPath)
        map.removeValue(forKey: key)
        if let rawStart = night?.raw_start_ds ?? night?.start_ds {
            map.removeValue(forKey: "\(rawStart)")
            if let cu = night?.captured_unix {
                map.removeValue(forKey: "\(rawStart):\(cu)")
            }
        }
        try write(map, dbPath: dbPath)
    }
}
