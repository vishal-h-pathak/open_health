import XCTest
@testable import OuraApp

final class SleepPeriodTests: XCTestCase {
    private let day = "2026-03-01"

    private func period(_ kind: String, _ start: String, _ hours: Double) -> NightRow {
        var row = NightRow(ymd: day, start: start, wake_ymd: day, in_bed_h: hours)
        row.sleep_kind = kind
        row.stages_full = Array(repeating: 2, count: Int(hours * 120))
        return row
    }

    func testMainSleepDrivesTrendsAndAllSleepCountsTowardTheDay() {
        var main = period("main", "01:00", 4)
        main.hrv_ms = 56
        var nap = period("nap", "10:00", 6)
        nap.hrv_ms = 88
        let other = period("other", "22:30", 0.5)
        var rest = period("rest", "18:00", 0.1)
        rest.stages_full = nil
        let summary = Summary(nights: [other, rest, nap, main])
        XCTAssertEqual(summary.night(forDay: day)?.start, main.start)
        XCTAssertEqual(summary.nightlySeries(\.hrv_ms).map(\.value), [56])
        XCTAssertEqual(summary.additionalSleepPeriods(forDay: day).compactMap(\.sleep_kind), ["nap", "rest", "other"])
        XCTAssertEqual(summary.stagedSleepDebt()?.days.last?.total_sleep_min, 630)
        nap.stages_full = [0, 2]
        XCTAssertNil(Summary(nights: [main, nap, rest]).stagedSleepDebt())
    }

    func testRejectedMainSleepIsShownAsRest() {
        // A summary saved before the rule changed.
        var row = period("main", "14:03", 38.0 / 60)
        row.staging_source = "xgb"
        row.hrv_ms = 48
        let summary = Summary(nights: [row])
        XCTAssertNil(summary.night(forDay: day))
        XCTAssertEqual(summary.additionalSleepPeriods(forDay: day).map(\.isRest), [true])
        XCTAssertTrue(summary.nightlySeries(\.hrv_ms).isEmpty)
        XCTAssertNil(summary.stagedSleepDebt())
    }

    func testShortEstimatesStayOutOfSleepDebt() {
        func judged(_ kind: String, _ start: String, _ hours: Double, _ verdict: String) -> NightRow {
            var row = period(kind, start, hours)
            row.sleep_export = verdict
            return row
        }
        let main = judged("main", "01:00", 4, "sleep")
        let short = [judged("nap", "14:00", 0.5, "remove"), judged("other", "22:30", 1, "hold")]
        XCTAssertEqual(Summary(nights: [main] + short).stagedSleepDebt()?.days.last?.total_sleep_min, 240)
        // An uncertain night leaves the day unknown.
        XCTAssertNil(Summary(nights: [main, judged("nap", "14:00", 3.5, "hold")]).stagedSleepDebt())
    }

    func testRestOnlyDayRemainsVisibleWithoutMainSleep() {
        let summary = Summary(nights: [period("rest", "14:00", 0.1)])
        XCTAssertNil(summary.night(forDay: day))
        XCTAssertEqual(summary.days, [day])
        XCTAssertEqual(summary.additionalSleepPeriods(forDay: day).count, 1)
        XCTAssertNil(summary.stagedSleepDebt())
    }

    func testEditingAShortNapPreservesItsDuration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = directory.appendingPathComponent("nap.db").path
        var nap = period("nap", "14:00", 0.5)
        nap.start_ds = 40000
        nap.captured_unix = 1800000000
        try BedtimeOverrideStore.set(startHM: "14:02", endHM: "14:22", forNightKey: day, night: nap, dbPath: db)
        let entry = try XCTUnwrap(BedtimeOverrideStore.load(dbPath: db)["40000:1800000000"])
        XCTAssertEqual(entry.end_ds - entry.start_ds, 20 * 600)
        try BedtimeOverrideStore.clear(forNightKey: day, night: nap, dbPath: db)
        XCTAssertTrue(BedtimeOverrideStore.load(dbPath: db).isEmpty)
    }

    func testOlderSummariesKeepTheLongestSleepAndHonorNapFlags() throws {
        let data = Data(#"{"nights":[{"ymd":"2026-03-01","start":"12:00","in_bed_h":7,"is_nap":true},{"ymd":"2026-03-01","start":"01:00","in_bed_h":5}]}"#.utf8)
        let summary = try JSONDecoder().decode(Summary.self, from: data)
        XCTAssertEqual(summary.night(forDay: day)?.start, "01:00")
        XCTAssertEqual(summary.additionalSleepPeriods(forDay: day).first?.isNap, true)
    }
}
