import XCTest
@testable import OuraApp

final class BatteryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func sample(_ percent: Int, minutesAgo: Double) -> BatterySample {
        BatterySample(date: now.addingTimeInterval(-minutesAgo * 60), percent: percent)
    }

    private func entry(percent: Int?, volts: Double?, recorded: Date?) -> BatteryLogEntry {
        BatteryLogEntry(timestamp: now, trigger: .overnight, percent: percent, volts: volts,
                        charging: .discharging, ringRecorded: recorded, syncOK: true, eventsPulled: 42)
    }

    func testCsvLineMatchesTheHeader() {
        let full = entry(percent: 63, volts: 3.9, recorded: now.addingTimeInterval(-60)).csvLine
        XCTAssertEqual(full, "2027-01-15T08:00:00Z,overnight,63,3.90,discharging,2027-01-15T07:59:00Z,true,42")
        let empty = entry(percent: nil, volts: nil, recorded: nil).csvLine
        XCTAssertEqual(empty, "2027-01-15T08:00:00Z,overnight,,,discharging,,true,42")
        XCTAssertEqual(full.split(separator: ",", omittingEmptySubsequences: false).count,
                       BatteryLogEntry.header.split(separator: ",").count)
    }

    func testAppendWritesTheHeaderOnceAndRepairsACutLine() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("battery-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        let row = entry(percent: 50, volts: nil, recorded: nil)
        try row.append(to: url)
        try row.append(to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8),
                       "\(BatteryLogEntry.header)\n\(row.csvLine)\n\(row.csvLine)\n")
        try Data("\(BatteryLogEntry.header)\ncut".utf8).write(to: url)
        try row.append(to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8),
                       "\(BatteryLogEntry.header)\ncut\n\(row.csvLine)\n")
    }

    func testChargingFollowsTheLatestTwoReadings() {
        func state(_ recorded: [BatterySample], live: BatterySample? = nil) -> ChargingState {
            BatteryStatus.make(recorded: recorded, live: live, now: now).charging
        }
        XCTAssertEqual(state([sample(40, minutesAgo: 60), sample(45, minutesAgo: 30)]), .charging)
        XCTAssertEqual(state([sample(45, minutesAgo: 30), sample(40, minutesAgo: 60)]), .charging)
        XCTAssertEqual(state([sample(45, minutesAgo: 60), sample(40, minutesAgo: 30)]), .discharging)
        XCTAssertEqual(state([sample(40, minutesAgo: 60), sample(40, minutesAgo: 30)]), .unknown)
        XCTAssertEqual(state([sample(40, minutesAgo: 60)]), .unknown)
        XCTAssertEqual(state([]), .unknown)
        XCTAssertEqual(state([sample(40, minutesAgo: 30)], live: sample(44, minutesAgo: 0)), .charging)
    }

    func testRepeatedLiveReadKeepsTheTrendAndRefreshesTheAge() {
        let status = BatteryStatus.make(recorded: [sample(50, minutesAgo: 90), sample(48, minutesAgo: 30)],
                                        live: sample(48, minutesAgo: 0), now: now)
        XCTAssertEqual(status.charging, .discharging)
        XCTAssertEqual(status.latest?.date, now)
    }

    func testOldReadingsHaveNoTrendAndAnOldLiveReadIsIgnored() {
        let old = BatteryStatus.make(recorded: [sample(40, minutesAgo: 600), sample(45, minutesAgo: 500)],
                                     live: sample(90, minutesAgo: 900), now: now)
        XCTAssertEqual(old.charging, .unknown)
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

    func testAlertFiresBelowTwentyWhileNotCharging() {
        XCTAssertTrue(LowBatteryAlert.evaluate(percent: 19, charging: .discharging, armed: true).fire)
        XCTAssertTrue(LowBatteryAlert.evaluate(percent: 19, charging: .unknown, armed: true).fire)
        XCTAssertFalse(LowBatteryAlert.evaluate(percent: 20, charging: .discharging, armed: true).fire)
        XCTAssertFalse(LowBatteryAlert.evaluate(percent: 5, charging: .charging, armed: true).fire)
        XCTAssertFalse(LowBatteryAlert.evaluate(percent: nil, charging: .unknown, armed: true).fire)
    }

    func testAlertFiresOncePerCycleAndRearms() {
        XCTAssertFalse(LowBatteryAlert.evaluate(percent: 10, charging: .discharging, armed: false).fire)
        XCTAssertFalse(LowBatteryAlert.evaluate(percent: 30, charging: .discharging, armed: false).armed)
        XCTAssertTrue(LowBatteryAlert.evaluate(percent: 31, charging: .discharging, armed: false).armed)
        XCTAssertTrue(LowBatteryAlert.evaluate(percent: 10, charging: .charging, armed: false).armed)
        XCTAssertFalse(LowBatteryAlert.evaluate(percent: nil, charging: .unknown, armed: false).armed)
    }
}
