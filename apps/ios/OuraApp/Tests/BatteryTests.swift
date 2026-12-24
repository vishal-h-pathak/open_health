import XCTest
@testable import OuraApp

final class BatteryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func sample(_ percent: Int, minutesAgo: Double) -> BatterySample {
        BatterySample(date: now.addingTimeInterval(-minutesAgo * 60), percent: percent)
    }

    private func entry(recorded: [BatterySample], live: BatterySample? = nil,
                       raw: (progress: Int, recommended: Int)? = nil) -> BatteryLogEntry {
        BatteryLogEntry.make(at: now, trigger: .overnight, recorded: recorded, live: live, raw: raw,
                             syncOK: true, eventsPulled: 42).entry
    }

    func testCsvLineMatchesTheHeader() {
        var reading = sample(63, minutesAgo: 1)
        reading.volts = 3.9
        let recorded = entry(recorded: [reading]).csvLine
        XCTAssertEqual(recorded, "2027-01-15T08:00:00Z,overnight,63,recorded,3.90,unknown,2027-01-15T07:59:00Z,,,true,42")
        XCTAssertEqual(entry(recorded: []).csvLine, "2027-01-15T08:00:00Z,overnight,,,,unknown,,,,true,42")
        XCTAssertEqual(recorded.split(separator: ",", omittingEmptySubsequences: false).count,
                       BatteryLogEntry.header.split(separator: ",").count)
    }

    func testLiveRowHasNoVoltageAndKeepsTheRawChargingBytes() {
        var reading = sample(64, minutesAgo: 30)
        reading.volts = 3.9
        let line = entry(recorded: [reading], live: sample(63, minutesAgo: 0), raw: (7, 1)).csvLine
        XCTAssertEqual(line, "2027-01-15T08:00:00Z,overnight,63,live,,discharging,2027-01-15T07:30:00Z,7,1,true,42")
    }

    func testAppendWritesTheHeaderOnceAndRepairsACutLine() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("battery-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        let row = entry(recorded: [sample(50, minutesAgo: 1)])
        try row.append(to: url)
        try row.append(to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8),
                       "\(BatteryLogEntry.header)\n\(row.csvLine)\n\(row.csvLine)\n")
        try Data("\(BatteryLogEntry.header)\ncut".utf8).write(to: url)
        try row.append(to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8),
                       "\(BatteryLogEntry.header)\ncut\n\(row.csvLine)\n")
    }

    func testEarlyRowIsReplacedByTheCompleteOne() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("battery-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        let early = entry(recorded: [])
        let full = entry(recorded: [sample(50, minutesAgo: 1)])
        for complete in [full, early] {
            try? FileManager.default.removeItem(at: url)
            let offset = try early.append(to: url)
            try complete.replaceLastLine(at: offset, in: url)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8),
                           "\(BatteryLogEntry.header)\n\(complete.csvLine)\n")
        }
    }

    private func state(_ recorded: [BatterySample], live: BatterySample? = nil) -> ChargingState {
        BatteryStatus.make(recorded: recorded, live: live, now: now).charging
    }

    func testChargingComparesWithTheLastDifferentLevel() {
        XCTAssertEqual(state([sample(40, minutesAgo: 60), sample(45, minutesAgo: 30)]), .charging)
        XCTAssertEqual(state([sample(45, minutesAgo: 30), sample(40, minutesAgo: 60)]), .charging)
        XCTAssertEqual(state([sample(45, minutesAgo: 60), sample(40, minutesAgo: 30)]), .discharging)
        XCTAssertEqual(state([sample(45, minutesAgo: 90), sample(40, minutesAgo: 60),
                              sample(40, minutesAgo: 30)]), .discharging)
        XCTAssertEqual(state([sample(45, minutesAgo: 60), sample(44, minutesAgo: 30)],
                             live: sample(44, minutesAgo: 0)), .discharging)
        XCTAssertEqual(state([sample(40, minutesAgo: 60), sample(40, minutesAgo: 30)]), .unknown)
        XCTAssertEqual(state([sample(40, minutesAgo: 60)]), .unknown)
        XCTAssertEqual(state([]), .unknown)
        XCTAssertEqual(state([sample(40, minutesAgo: 30)], live: sample(44, minutesAgo: 0)), .charging)
    }

    func testFullRingIsNeverChargingAndAWideGapHasNoTrend() {
        XCTAssertEqual(state([sample(98, minutesAgo: 30)], live: sample(100, minutesAgo: 0)), .unknown)
        XCTAssertEqual(state([sample(80, minutesAgo: 200)], live: sample(40, minutesAgo: 0)), .unknown)
        XCTAssertEqual(state([sample(80, minutesAgo: 600), sample(40, minutesAgo: 500)]), .unknown)
    }

    func testLiveReadWinsOverASlightlyLaterRecordedDate() {
        let live = sample(48, minutesAgo: 3)
        let status = BatteryStatus.make(recorded: [sample(50, minutesAgo: 90), sample(49, minutesAgo: 1)],
                                        live: live, now: now)
        XCTAssertEqual(status.latest, live)
        let old = BatteryStatus.make(recorded: [sample(45, minutesAgo: 30)],
                                     live: sample(90, minutesAgo: 900), now: now)
        XCTAssertEqual(old.latest?.percent, 45)
    }

    func testAgeText() {
        func age(_ minutes: Double) -> String {
            BatteryStatus.ageText(of: now.addingTimeInterval(-minutes * 60), now: now)
        }
        XCTAssertEqual(age(0), "just now")
        XCTAssertEqual(age(12), "12 min ago")
        XCTAssertEqual(age(200), "3 h ago")
        XCTAssertEqual(age(3 * 24 * 60), "3 d ago")
    }

    /// Feeds readings through the alert, disarming after each delivery, and returns
    /// which of them fired.
    private func alerts(_ readings: [(percent: Int, minutesAgo: Double)],
                        charging: ChargingState = .discharging) -> [Bool] {
        var state = LowBatteryAlert.State()
        return readings.map { reading in
            let result = LowBatteryAlert.evaluate(
                reading: sample(reading.percent, minutesAgo: reading.minutesAgo), charging: charging, state: state)
            state = result.state
            if result.fire { state.armed = false }
            return result.fire
        }
    }

    func testAlertNeedsASecondLowReadingTenMinutesLater() {
        XCTAssertEqual(alerts([(19, 60)]), [false])
        XCTAssertEqual(alerts([(19, 60), (19, 55), (18, 50)]), [false, false, true])
        XCTAssertEqual(alerts([(19, 60), (19, 60)]), [false, false])
        XCTAssertEqual(alerts([(20, 60), (20, 30)]), [false, false])
        XCTAssertEqual(alerts([(15, 60), (16, 30)]), [false, false])
        XCTAssertEqual(alerts([(19, 60), (18, 30)], charging: .charging), [false, false])
        XCTAssertEqual(alerts([(19, 60), (18, 30)], charging: .unknown), [false, true])
    }

    func testSingleCriticalReadingAlertsAtOnce() {
        XCTAssertEqual(alerts([(9, 0)]), [true])
        XCTAssertEqual(alerts([(10, 0)]), [false])
        XCTAssertEqual(alerts([(9, 0)], charging: .charging), [false])
    }

    func testJitterAlertsOnlyOnce() {
        XCTAssertEqual(alerts([(18, 90), (19, 75), (18, 60), (19, 45), (18, 30), (9, 0)]),
                       [false, false, true, false, false, false])
    }

    func testOnlyALevelAboveThirtyRearms() {
        let spent = LowBatteryAlert.State(armed: false)
        func armed(_ percent: Int, _ charging: ChargingState) -> Bool {
            LowBatteryAlert.evaluate(reading: sample(percent, minutesAgo: 0), charging: charging, state: spent).state.armed
        }
        XCTAssertFalse(armed(10, .charging))
        XCTAssertFalse(armed(30, .charging))
        XCTAssertTrue(armed(31, .discharging))
        XCTAssertTrue(armed(31, .charging))
        XCTAssertFalse(LowBatteryAlert.evaluate(reading: nil, charging: .unknown, state: spent).state.armed)
    }
}
