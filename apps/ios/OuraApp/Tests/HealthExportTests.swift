import HealthKit
import SQLite3
import XCTest
@testable import OuraApp

private extension NightRow {
    /// With the core's verdict that this is sleep and everything may be written.
    var credible: NightRow { judged("sleep", vitals: true) }

    func judged(_ export: String?, vitals: Bool = false, recovery: Bool? = nil) -> NightRow {
        var row = self
        row.sleep_export = export
        row.export_vitals = vitals
        row.export_recovery = recovery ?? vitals
        return row
    }
}

/// Constructs samples only: no HealthKit permissions, queries, saves or deletes.
final class HealthExportTests: XCTestCase {
    func testPhoneSummaryProducesSleepAndOxygenSamplesWithoutTorch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("night.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE events(id INTEGER PRIMARY KEY, serial TEXT DEFAULT 'TEST', name TEXT DEFAULT 'test',
          body BLOB DEFAULT X'01', captured_unix INTEGER DEFAULT 1709359200,
          tag INTEGER, ring_timestamp INTEGER, decoded_json TEXT);
        INSERT INTO events(tag, ring_timestamp, decoded_json) VALUES
          (0x42, 0, '{"unix_time":1709330400}'),
          (0x6f, 900, '{"spo2_percent":[95,97]}'),
          (0x76, 288000, '{"bedtime_start_ds":0,"bedtime_end_ds":288000}');
        WITH RECURSIVE ticks(t) AS (SELECT 0 UNION ALL SELECT t+60 FROM ticks WHERE t<288000)
        INSERT INTO events(tag, ring_timestamp, decoded_json)
          SELECT 0x60,t,'{"ibi_ms":[990,1010,990,1010,990,1010],"amplitude":[120,120,120,120,120,120]}' FROM ticks WHERE t>0
          UNION ALL SELECT 0x72,t,'{"acm_mad":[0.1,0.02,0.1,0.01,0.02,0.01]}' FROM ticks WHERE t%300=0 AND t<288000
          UNION ALL SELECT 0x75,t,'{"temps_c":[34.1]}' FROM ticks WHERE t%300=0 AND t<288000;
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let json = summaryJson(dbPath: file.path, tzOffset: 0)
        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        XCTAssertNil(summary.error)
        let night = try XCTUnwrap(summary.nights.first)
        XCTAssertEqual(night.staging_source, "xgb")
        XCTAssertEqual(night.analysisStages.count, 960)
        XCTAssertTrue(night.stagingComplete)
        XCTAssertEqual(night.spo2_packets?.first?.percent, 96)
        XCTAssertNotNil(summary.readiness?.first)
        let oxygen = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .oxygenSaturation))
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let samples = HealthExport.buildSamples(summary, types: [sleep, oxygen])
        let stages = samples.compactMap { $0 as? HKCategorySample }.dropFirst()
        XCTAssertEqual(stages.reduce(0.0) { $0 + $1.endDate.timeIntervalSince($1.startDate) }, 28_800)
        XCTAssertEqual(samples.compactMap { $0 as? HKQuantitySample }.count, 1)

        XCTAssertEqual(night.signal_gaps_s?.hasGaps, false)
        let remove = "DELETE FROM events WHERE tag = 0x72 AND ring_timestamp >= 36000 AND ring_timestamp < 39000"
        XCTAssertEqual(sqlite3_exec(db, remove, nil, nil, nil), SQLITE_OK)
        let partialJSON = summaryJson(dbPath: file.path, tzOffset: 0)
        let partial = try JSONDecoder().decode(Summary.self, from: Data(partialJSON.utf8))
        let gap = try XCTUnwrap(partial.nights.first)
        XCTAssertEqual(gap.signal_gaps_s?.motion, 300)
        XCTAssertEqual(gap.signal_gaps_s?.beats, 0)
        XCTAssertEqual(gap.signal_gaps_s?.temperature, 0)
        XCTAssertEqual(Array(gap.analysisStages.dropFirst(120).prefix(10)), Array(repeating: 0, count: 10))
        XCTAssertFalse(gap.stagingComplete)
        XCTAssertNil(gap.stages_5min)
        XCTAssertNil(gap.efficiency)
        let exported = HealthExport.buildSamples(partial, types: [sleep]).compactMap { $0 as? HKCategorySample }.dropFirst()
        let from = Date(timeIntervalSince1970: 1_709_330_400 + 3600)
        XCTAssertTrue(exported.allSatisfy { $0.endDate <= from || $0.startDate >= from.addingTimeInterval(300) })
        XCTAssertEqual(exported.reduce(0.0) { $0 + $1.endDate.timeIntervalSince($1.startDate) }, 28_500)

        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM events WHERE tag = 0x60", nil, nil, nil), SQLITE_OK)
        let incomplete = summaryJson(dbPath: file.path, tzOffset: 0)
        let missing = try JSONDecoder().decode(Summary.self, from: Data(incomplete.utf8))
        let row = try XCTUnwrap(missing.nights.first)
        XCTAssertFalse(row.hasHypnogram)
        XCTAssertTrue(row.stageMessage.contains("Heartbeat intervals"))
        XCTAssertEqual(row.signal_gaps_s?.beats, 28_800)
        // No pulse means no proof that the ring was worn. Nothing is written or deleted.
        XCTAssertEqual(row.sleep_kind, "rest")
        XCTAssertEqual(row.sleep_export, "hold")
        XCTAssertTrue(HealthExport.buildSamples(missing, types: HealthExport.shareTypes).isEmpty)
        XCTAssertTrue(HealthExport.staleSamples(samples, wantedIDs: [], summary: missing).isEmpty)
    }

    func testPartialGridKeepsUnknownEdgesAndLegacyChartPointsUseTheFullWindow() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let start = 1_800_000_000.0
        var night = NightRow(start_ds: 100, start_unix: Int64(start), end_unix: Int64(start) + 600).credible
        night.stages_full = [1, 2, 0, 3]
        night.stages_t0_unix = start + 300
        XCTAssertEqual(night.stageSpan, [0.5, 0.7])
        XCTAssertFalse(night.stagingComplete)
        let partial = HealthExport.buildSamples(Summary(nights: [night]), types: [sleep])
            .compactMap { $0 as? HKCategorySample }.dropFirst()
        XCTAssertEqual(partial.map { $0.startDate.timeIntervalSince1970 - start }, [300, 330, 390])
        XCTAssertEqual(partial.map { $0.endDate.timeIntervalSince1970 - start }, [330, 360, 420])
        night.stages_t0_unix = nil
        night.stages_full = [1, 2]
        XCTAssertFalse(night.stagingComplete)
        XCTAssertEqual(night.stageSpan, [0, 0.1])
        night.stages = night.stages_full
        night.stages_full = nil
        XCTAssertTrue(night.stagingComplete)
        XCTAssertEqual(night.stageSpan, [0, 1])
        let legacy = HealthExport.buildSamples(Summary(nights: [night]), types: [sleep])
        XCTAssertEqual((legacy.last as? HKCategorySample)?.endDate.timeIntervalSince1970, start + 600)
    }

    func testClockCorrectionMovesOnlyTheSameRecordingAndKeepsItsIdentifiers() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        var night = NightRow(start_ds: 100, start_unix: 1_800_000_000, end_unix: 1_800_001_800).credible
        night.captured_unix = 1_800_100_000
        night.stages_full = Array(repeating: 2, count: 60)
        func samples(_ row: NightRow) -> [HKObject] {
            HealthExport.buildSamples(Summary(nights: [row]), types: [sleep])
        }
        let saved = samples(night)
        night.start_unix = 1_799_964_000
        night.end_unix = 1_799_965_800
        let wanted = samples(night)
        let changed = HealthExport.samplesToSave(wanted, existing: saved)
        XCTAssertEqual(changed.count, 2)
        XCTAssertTrue(changed.allSatisfy { $0.metadata?[HKMetadataKeySyncVersion] as? Int == 2 })
        XCTAssertTrue(HealthExport.samplesToSave(wanted, existing: changed).isEmpty)
        let ids = Set(wanted.compactMap { $0.metadata?[HKMetadataKeySyncIdentifier] as? String })
        XCTAssertEqual(ids, Set(saved.compactMap { $0.metadata?[HKMetadataKeySyncIdentifier] as? String }))
        let inBed: Set<String> = ["openoura.sleep.inbed.100"]
        XCTAssertEqual(HealthExport.staleSamples(saved, wantedIDs: inBed, summary: Summary(nights: [night])).count, 1)
        night.captured_unix = 1_800_100_000 + 90 * 86_400
        XCTAssertTrue(HealthExport.samplesToSave(samples(night), existing: saved).isEmpty)
        XCTAssertTrue(HealthExport.staleSamples(saved, wantedIDs: inBed, summary: Summary(nights: [night])).isEmpty)
    }

    func testHealthIncludesNapsAndOtherSleepButSkipsRest() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        var nap = NightRow(start_ds: 100, start_unix: 1_800_000_000, end_unix: 1_800_001_800).credible
        nap.sleep_kind = "nap"
        nap.stages_full = Array(repeating: 2, count: 60)
        var rest = nap
        rest.sleep_kind = "rest"
        XCTAssertNotEqual(HealthExport.fingerprint(Summary(nights: [nap])), HealthExport.fingerprint(Summary(nights: [rest])))
        XCTAssertTrue(HealthExport.buildSamples(Summary(nights: [rest]), types: [sleep]).isEmpty)
        var other = nap
        other.sleep_kind = "other"
        other.start_ds = 40000
        other.start_unix = 1_800_004_000
        other.end_unix = 1_800_005_800
        let samples = HealthExport.buildSamples(Summary(nights: [nap, other]), types: [sleep])
        XCTAssertEqual(samples.count, 4)
        XCTAssertTrue(HealthExport.samplesToSave(samples, existing: samples).isEmpty)
    }

    func testEstimatedStagesExtendBedTimeAndCorrectIntervalsOnce() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        var night = NightRow(start_ds: 100, start_unix: 1_800_000_005, end_unix: 1_800_000_115).credible
        let first = Summary(nights: [night])
        let previous = HealthExport.exportFingerprint(first, types: [sleep])
        let bed = HealthExport.buildSamples(first, types: [sleep])
        XCTAssertEqual(bed.count, 1)

        night.stages_full = [1, 2, 3, 4]
        night.staging_source = "xgb"
        night.stages_t0_unix = 1_800_000_000
        night.staging_complete = true
        XCTAssertEqual(night.analysisStages, [1, 2, 3, 4])
        let summary = Summary(nights: [night])
        let delta = HealthExport.backgroundChanges(summary, previous: previous, types: [sleep])
        let stages = HealthExport.buildSamples(delta, types: [sleep]).compactMap { $0 as? HKCategorySample }
        let values: [HKCategoryValueSleepAnalysis] = [.inBed, .asleepDeep, .asleepCore, .asleepREM, .awake]
        XCTAssertEqual(stages.map(\.value), values.map(\.rawValue))
        XCTAssertEqual(stages.dropFirst().map { $0.startDate.timeIntervalSince1970 - 1_800_000_000 }, [5, 30, 60, 90])
        XCTAssertEqual(stages.dropFirst().map { $0.endDate.timeIntervalSince1970 - 1_800_000_000 }, [30, 60, 90, 115])
        XCTAssertEqual(HealthExport.samplesToSave(stages, existing: bed).count, 4)
        XCTAssertTrue(HealthExport.buildSamples(summary, types: []).isEmpty)

        night.stages_full = [2, 1, 3, 4]
        let corrected = Summary(nights: [night])
        XCTAssertNotEqual(HealthExport.fingerprint(summary), HealthExport.fingerprint(corrected))
        let staged = HealthExport.exportFingerprint(summary, types: [sleep])
        let locked = HealthExport.backgroundChanges(corrected, previous: staged, types: [sleep])
        XCTAssertEqual(HealthExport.buildSamples(locked, types: [sleep]).count, 1)
        let wanted = HealthExport.buildSamples(corrected, types: [sleep])
        let updates = HealthExport.samplesToSave(wanted, existing: stages)
        XCTAssertEqual(updates.count, 2)
        XCTAssertTrue(updates.allSatisfy { $0.metadata?[HKMetadataKeySyncVersion] as? Int == 2 })
        XCTAssertTrue(HealthExport.samplesToSave(wanted, existing: stages + updates).isEmpty)
    }

    func testOnlyDirectOxygenPacketsCreatePercentSamplesWithPermission() throws {
        let oxygen = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .oxygenSaturation))
        XCTAssertTrue(HealthExport.shareTypes.contains(oxygen))
        var night = NightRow(start_ds: 100, spo2_mean: 98).credible
        let first = Summary(nights: [night])
        XCTAssertTrue(HealthExport.buildSamples(first, types: [oxygen]).isEmpty)
        let previous = HealthExport.exportFingerprint(first, types: [oxygen])
        func packet(_ unix: Double, _ percent: Double) -> OxygenPacket {
            OxygenPacket(ring_ds: 120, captured_unix: 1_800_000_500, unix: unix, percent: percent)
        }
        night.spo2_packets = [packet(1_800_000_000, 97), packet(0, 98), packet(.infinity, 99),
                             packet(1, 101), packet(2, 69)]
        let summary = Summary(nights: [night])
        let delta = HealthExport.backgroundChanges(summary, previous: previous, types: [oxygen])
        let samples = HealthExport.buildSamples(delta, types: [oxygen])
        XCTAssertEqual(samples.count, 1)
        let sample = try XCTUnwrap(samples.first as? HKQuantitySample)
        XCTAssertEqual(sample.quantityType, oxygen)
        XCTAssertEqual(sample.quantity.doubleValue(for: .percent()), 0.97, accuracy: 0.0001)
        XCTAssertEqual(sample.startDate.timeIntervalSince1970, 1_800_000_000)
        XCTAssertEqual(sample.metadata?[HKMetadataKeySyncIdentifier] as? String, "openoura.spo2.120.1800000500")
        night.spo2_packets = [packet(1_800_000_002, 97)]
        let adjusted = HealthExport.buildSamples(Summary(nights: [night]), types: [oxygen])
        let moved = HealthExport.samplesToSave(adjusted, existing: samples)
        XCTAssertEqual(moved.first?.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
        XCTAssertTrue(HealthExport.samplesToSave(samples, existing: samples).isEmpty)
        XCTAssertTrue(HealthExport.buildSamples(summary, types: []).isEmpty)
    }

    func testReadinessContributorsDecodeFromTheSummary() throws {
        let json = """
        {"readiness":[{"date":"2026-10-10","score":83,"provisional":true,"nights_of_history":4,
        "contributors":[{"key":"resting_hr","score":80,"weight":10}]}]}
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        let readiness = try XCTUnwrap(summary.readiness?.first)
        XCTAssertEqual(readiness.score, 83)
        XCTAssertTrue(readiness.provisional)
        XCTAssertEqual(readiness.contributors.first?.label, "Resting heart rate")
    }

    func testRingRmssdIsNeverExportedAsSdnn() {
        var night = NightRow(ymd: "2026-10-10", start_ds: 100, start: "23:00", end: "07:00").credible
        night.hrv_ms = 72
        night.rhr = 50
        let samples = HealthExport.heartSamples(night, canShare: { _ in true })
            .compactMap { $0 as? HKQuantitySample }
        XCTAssertFalse(samples.contains { $0.quantityType.identifier == HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue })
        XCTAssertTrue(samples.contains { $0.quantityType.identifier == HKQuantityTypeIdentifier.restingHeartRate.rawValue })
        let hrv = samples.first { ($0.metadata?[HKMetadataKeySyncIdentifier] as? String)?.hasPrefix("openoura.hrv.") == true }
        if let expectedType = HealthExport.ringHRVType {
            XCTAssertEqual(hrv?.quantityType, expectedType)
            XCTAssertEqual(hrv?.quantity.doubleValue(for: .secondUnit(with: .milli)), 72)
            XCTAssertEqual(hrv?.metadata?[HKMetadataKeySyncIdentifier] as? String, "openoura.hrv.rmssd.100")
        } else {
            XCTAssertNil(hrv)
        }
        XCTAssertTrue(HealthExport.heartSamples(night, canShare: { _ in false }).isEmpty)
    }

    func testAuthorizationNeverRequestsSdnn() throws {
        let sdnn = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN))
        XCTAssertFalse(HealthExport.shareTypes.contains(sdnn))
        XCTAssertFalse(HealthExport.reconciliationTypes(canShare: { _ in false }).contains(sdnn))
        XCTAssertTrue(HealthExport.reconciliationTypes(canShare: { $0 == sdnn }).contains(sdnn))
        if let rmssd = HealthExport.ringHRVType { XCTAssertTrue(HealthExport.shareTypes.contains(rmssd)) }
    }

    func testLegacyCleanupSelectsOnlyOurTaggedSdnnRecords() throws {
        let sdnn = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN))
        let rhr = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .restingHeartRate))
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        func sample(_ type: HKQuantityType, _ id: String?) -> HKQuantitySample {
            HKQuantitySample(type: type, quantity: HKQuantity(unit: type == sdnn ? .secondUnit(with: .milli) : .count().unitDivided(by: .minute()),
                                                           doubleValue: 60), start: at, end: at,
                             metadata: id.map { [HKMetadataKeySyncIdentifier: $0, HKMetadataKeySyncVersion: 1] })
        }
        let legacy = sample(sdnn, "openoura.hrv.100")
        let legitimate = sample(sdnn, "another-export.sdnn.100")
        let untagged = sample(sdnn, nil)
        let otherMetric = sample(rhr, "openoura.hrv.100")
        XCTAssertEqual(HealthExport.legacyHRVSamples([legacy, legitimate, untagged, otherMetric]).map(\.uuid), [legacy.uuid])
    }

    func testHrvMigrationInvalidatesOldExportFingerprint() {
        // Before this fix an empty summary had an empty fingerprint, so an
        // unchanged dataset could skip the cleanup forever after an app upgrade.
        XCTAssertNotEqual(HealthExport.fingerprint(Summary()), "")
        XCTAssertEqual(HealthExport.fingerprint(Summary()), HealthExport.fingerprint(Summary()))
    }

    func testBackgroundChangesExcludeSavedNightsAndKeepTheDevice() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let night = NightRow(ymd: "2026-10-10", start_ds: 100, start: "23:00", end: "07:00").credible
        let saved = Summary(nights: [night])
        let fingerprint = HealthExport.exportFingerprint(saved, types: [sleep])
        var next = saved
        next.device = Device(firmware: "2.1.20")
        next.nights.append(NightRow(ymd: "2026-10-11", start_ds: 900_000, start: "23:00", end: "07:00").credible)
        let delta = HealthExport.backgroundChanges(next, previous: fingerprint, types: [sleep])
        XCTAssertEqual(delta.nights.map(\.start_ds), [900_000])
        XCTAssertEqual(HealthExport.buildSamples(delta, types: [sleep]).first?.device?.firmwareVersion, "2.1.20")

        let repeated = HealthExport.backgroundChanges(saved, previous: fingerprint + "|pending", types: [sleep])
        XCTAssertTrue(HealthExport.buildSamples(repeated, types: [sleep]).isEmpty)
    }

    func testNewPermissionExportsUnchangedDataOnlyForAllowedTypes() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let rhr = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .restingHeartRate))
        var night = NightRow(ymd: "2026-10-10", start_ds: 100, start: "23:00", end: "07:00").credible
        night.rhr = 50
        let summary = Summary(nights: [night])
        let previous = HealthExport.exportFingerprint(summary, types: [sleep])
        let changes = HealthExport.backgroundChanges(summary, previous: previous, types: [rhr])
        let samples = HealthExport.buildSamples(changes, types: [rhr])
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual((samples.first as? HKQuantitySample)?.quantityType, rhr)
        XCTAssertTrue(HealthExport.buildSamples(summary, types: []).isEmpty)
        XCTAssertTrue(HealthExport.reconciliationTypes(canShare: { _ in false }).isEmpty)
    }

    func testRequestsOnlySleepAndOvernightVitals() throws {
        var expected: Set<String> = [HKCategoryTypeIdentifier.sleepAnalysis.rawValue,
                                     HKQuantityTypeIdentifier.oxygenSaturation.rawValue,
                                     HKQuantityTypeIdentifier.heartRate.rawValue,
                                     HKQuantityTypeIdentifier.restingHeartRate.rawValue]
        if let rmssd = HealthExport.ringHRVType { expected.insert(rmssd.identifier) }
        // An exact match keeps out workouts, steps, energy, distance and wrist
        // temperature. HealthKit crashes an app that asks to share the last one.
        XCTAssertEqual(Set(HealthExport.shareTypes.map(\.identifier)), expected)
    }

    func testActivityDataIsNeverExported() throws {
        var summary = Summary()
        summary.activity_daily["2026-10-10"] = DailyStat(active_kcal: 125, steps: 700, distance_m: 500)
        summary.workouts = [WorkoutSession(start: "2026-10-10 10:00", end: "11:00", durationMin: 60,
                                           label: "walking", isWorkout: 1)]
        XCTAssertTrue(HealthExport.buildSamples(summary, types: HealthExport.shareTypes).isEmpty)
        XCTAssertEqual(HealthExport.fingerprint(summary), HealthExport.fingerprint(Summary()))
    }

    func testHeartRateStaysInsideRecordedSleepPeriods() throws {
        let heart = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .heartRate))
        let start = 1_800_000_000.0
        var night = NightRow(start_ds: 100, start_unix: Int64(start), end_unix: Int64(start) + 1800).credible
        night.series_t = NightTimedSeries(hr: (0..<6).map { [start + Double($0) * 360, 55] })
        var nap = night
        nap.sleep_kind = "nap"
        nap.start_ds = 40_000
        nap.start_unix = Int64(start) + 20_000
        nap.end_unix = Int64(start) + 21_800
        nap.series_t = NightTimedSeries(hr: (0..<6).map { [start + 20_000 + Double($0) * 360, 55] })
        var rest = nap
        rest.sleep_kind = "rest"
        rest.start_ds = 90_000
        rest.start_unix = Int64(start) + 40_000
        rest.end_unix = Int64(start) + 41_800

        let periods = HealthExport.recordedSleepPeriods([night, nap, rest])
        XCTAssertEqual(periods.map { $0.start.timeIntervalSince1970 - start }, [0, 20_000])
        func inside(_ offset: Double) -> Bool {
            HealthExport.isDuringSleep(Date(timeIntervalSince1970: start + offset), periods: periods)
        }
        XCTAssertEqual([-1, 0, 900, 1800, 1801, 10_000, 20_900, 40_900].map(inside),
                       [false, true, true, true, false, false, true, false])
        XCTAssertFalse(HealthExport.isDuringSleep(Date(timeIntervalSince1970: start), periods: []))

        let samples = HealthExport.buildSamples(Summary(nights: [night, nap, rest]), types: [heart])
        XCTAssertEqual(samples.count, 12)
        XCTAssertTrue(samples.compactMap { $0 as? HKQuantitySample }.allSatisfy {
            HealthExport.isDuringSleep($0.startDate, periods: periods)
        })
    }

    func testEverySampleCarriesTheRingDeviceAndOrigin() throws {
        var night = NightRow(start_ds: 100, start_unix: 1_800_000_000, end_unix: 1_800_001_800).credible
        night.hrv_ms = 72
        night.rhr = 50
        night.series_t = NightTimedSeries(hr: [[1_800_000_000, 60], [1_800_000_300, 58], [1_800_000_600, 56]])
        night.spo2_packets = [OxygenPacket(ring_ds: 120, captured_unix: 1_800_000_500,
                                           unix: 1_800_000_100, percent: 97)]
        night.stages_full = Array(repeating: 2, count: 60)
        night.staging_source = "ring"
        var summary = Summary(nights: [night])
        summary.device = Device(firmware: "2.1.20")
        let samples = HealthExport.buildSamples(summary, types: HealthExport.shareTypes)
            .compactMap { $0 as? HKSample }
        XCTAssertEqual(Set(samples.map(\.sampleType)), HealthExport.shareTypes)
        for sample in samples {
            XCTAssertEqual(sample.device?.name, "Oura Ring 4")
            XCTAssertEqual(sample.device?.manufacturer, "Oura")
            XCTAssertEqual(sample.device?.model, "Ring 4")
            XCTAssertEqual(sample.device?.firmwareVersion, "2.1.20")
            XCTAssertEqual(sample.device?.softwareVersion,
                           Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            XCTAssertEqual(sample.metadata?[HealthExport.originKey] as? String, "ring")
            XCTAssertNotNil(sample.metadata?[HKMetadataKeySyncIdentifier])
            XCTAssertNotNil(sample.metadata?[HKMetadataKeySyncVersion])
        }
    }

    func testStagesEstimatedOnThePhoneAreMarkedAndReplacedByRingStages() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        var night = NightRow(start_ds: 100, start_unix: 1_800_000_000, end_unix: 1_800_001_800).credible
        night.stages_full = Array(repeating: 2, count: 60)
        night.staging_source = "xgb"
        func origins(_ samples: [HKObject]) -> [String?] {
            samples.map { $0.metadata?[HealthExport.originKey] as? String }
        }
        let estimated = HealthExport.buildSamples(Summary(nights: [night]), types: [sleep])
        XCTAssertEqual(origins(estimated), ["ring", "ring-estimated"])
        let before = HealthExport.fingerprint(Summary(nights: [night]))
        night.staging_source = "ring"
        XCTAssertNotEqual(HealthExport.fingerprint(Summary(nights: [night])), before)
        let recorded = HealthExport.buildSamples(Summary(nights: [night]), types: [sleep])
        let updates = HealthExport.samplesToSave(recorded, existing: estimated)
        XCTAssertEqual(origins(updates), ["ring"])
        XCTAssertEqual((updates.first as? HKSample)?.device?.name, "Oura Ring 4")
        XCTAssertEqual(updates.first?.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
    }

    func testCancelledJobCannotStartAQueuedHealthExport() async {
        let success = await HealthExport.shared.pushInBackground(Summary()) { false }
        XCTAssertFalse(success)
    }

    func testIncompleteSummaryCannotRemoveSavedSleepStages() throws {
        let type = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        var night = NightRow(ymd: "2026-10-10", start_ds: 100, start: "23:00", end: "07:00").credible
        night.stages = [1, 2]
        let saved = HealthExport.buildSamples(Summary(nights: [night]), types: [type])
        XCTAssertEqual(saved.count, 3)
        let wanted: Set<String> = ["openoura.sleep.inbed.100", "openoura.sleep.100.0.2"]
        func stale(_ summary: Summary) -> [HKObject] {
            HealthExport.staleSamples(saved, wantedIDs: wanted, summary: summary)
        }
        XCTAssertTrue(stale(Summary()).isEmpty)
        night.stages = [1, 0]
        XCTAssertTrue(stale(Summary(nights: [night])).isEmpty)
        let partial = Summary(nights: [night])
        let protected = HealthExport.protectExistingStages(partial, existing: saved)
        XCTAssertEqual(HealthExport.buildSamples(protected, types: [type]).count, 1)
        let first = HealthExport.protectExistingStages(partial, existing: [])
        XCTAssertEqual(HealthExport.buildSamples(first, types: [type]).count, 2)
        night.stages = [1, 1]
        var full = Summary(nights: [night])
        XCTAssertEqual(stale(full).count, 2)
        var other = night
        other.ymd = "2026-10-12"
        other.captured_unix = 90 * 86_400
        XCTAssertTrue(stale(Summary(nights: [other])).isEmpty)
        full.modelErrors = ["Missing sleep data"]
        XCTAssertTrue(stale(full).isEmpty)
    }

    private func night(start: Double, hours: Double, rawStart: Int64 = 100) -> NightRow {
        var row = NightRow(start_ds: rawStart, start_unix: Int64(start), end_unix: Int64(start + hours * 3600)).credible
        row.raw_start_ds = rawStart
        row.raw_end_ds = rawStart + Int64(hours * 36_000)
        row.captured_unix = 1_800_100_000
        return row
    }

    private func id(_ sample: HKObject) -> String {
        sample.metadata?[HKMetadataKeySyncIdentifier] as? String ?? ""
    }

    private func full(_ row: NightRow, hr: [Double], rhr: Double, hrv: Double) -> NightRow {
        var row = row
        let start = Double(row.start_unix ?? 0)
        row.series_t = NightTimedSeries(hr: hr.map { [start + $0, 55] })
        row.rhr = rhr
        row.hrv_ms = hrv
        row.stages_full = Array(repeating: 2, count: Int(row.durationS / 30))
        row.staging_source = "ring"
        row.spo2_packets = [OxygenPacket(ring_ds: 700, captured_unix: 1_800_000_500,
                                         unix: start + 600, percent: 97)]
        return row
    }

    /// What Health holds after one reconciliation: deletes, then upserts by identifier.
    private func reconcile(_ saved: [HKObject], _ row: NightRow) -> (stored: [HKObject], stale: [HKObject]) {
        let summary = Summary(nights: [row])
        let protected = HealthExport.protectExistingStages(summary, existing: saved)
        let wanted = HealthExport.buildSamples(protected, types: HealthExport.shareTypes)
        let stale = HealthExport.staleSamples(saved, wantedIDs: Set(wanted.map(id)), summary: summary)
        var stored = Dictionary(uniqueKeysWithValues: saved.map { (id($0), $0) })
        for sample in stale { stored[id(sample)] = nil }
        for sample in HealthExport.samplesToSave(wanted, existing: saved) { stored[id(sample)] = sample }
        return (Array(stored.values), stale)
    }

    func testRestPeriodsWriteNothing() {
        var rest = full(night(start: 1_800_000_000, hours: 4), hr: [0, 300], rhr: 50, hrv: 70)
        XCTAssertFalse(HealthExport.buildSamples(Summary(nights: [rest]), types: HealthExport.shareTypes).isEmpty)
        rest.sleep_kind = "rest"
        XCTAssertTrue(HealthExport.buildSamples(Summary(nights: [rest]), types: HealthExport.shareTypes).isEmpty)
        XCTAssertTrue(HealthExport.heartSamples(rest, canShare: { _ in true }).isEmpty)
    }

    func testRestingHeartRateIsMainSleepOnlyAndHrvCoversEverySleep() throws {
        let rhr = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .restingHeartRate))
        var types: Set<HKSampleType> = [rhr]
        if let hrv = HealthExport.ringHRVType { types.insert(hrv) }
        let rows = ["main", "nap", "other", "rest"].enumerated().map { index, kind in
            var row = full(night(start: 1_800_000_000 + Double(index) * 20_000, hours: 1,
                                 rawStart: Int64(index + 1) * 100_000), hr: [], rhr: 50, hrv: 70)
            row.sleep_kind = kind
            return row
        }
        let ids = Set(HealthExport.buildSamples(Summary(nights: rows), types: types).map(id))
        var expected: Set<String> = ["openoura.rhr.100000"]
        if HealthExport.ringHRVType != nil {
            expected.formUnion(["openoura.hrv.rmssd.100000", "openoura.hrv.rmssd.200000",
                                "openoura.hrv.rmssd.300000"])
        }
        XCTAssertEqual(ids, expected)
        // A main sleep that becomes a nap gives up its resting heart rate.
        let before = HealthExport.buildSamples(Summary(nights: [rows[0]]), types: types)
        var nap = rows[0]
        nap.sleep_kind = "nap"
        XCTAssertEqual(reconcile(before, nap).stale.map(id), ["openoura.rhr.100000"])
    }

    func testMovedRecordingLeavesNoDuplicates() {
        let original = full(night(start: 1_800_000_000, hours: 2), hr: [900, 1200], rhr: 50, hrv: 70)
        let saved = reconcile([], original).stored

        // A partial sync moves the ring's own start, so every identifier changes.
        // The new recording time and packet identity are later than the old ones.
        var shifted = full(night(start: 1_800_000_600, hours: 2, rawStart: 6_100), hr: [900, 1200], rhr: 50, hrv: 70)
        shifted.captured_unix = 1_800_186_400
        shifted.spo2_packets = [OxygenPacket(ring_ds: 6_700, captured_unix: 1_800_000_900,
                                             unix: 1_800_001_200, percent: 97)]
        let replaced = reconcile(saved, shifted)
        XCTAssertEqual(Set(replaced.stale.map(id)), Set(saved.map(id)))
        XCTAssertEqual(Set(replaced.stored.map(id)),
                       Set(HealthExport.buildSamples(Summary(nights: [shifted]),
                                                     types: HealthExport.shareTypes).map(id)))

        // A bedtime adjustment keeps the ring's start: corrected in place or removed.
        var adjusted = shifted
        adjusted.start_ds = 12_100
        adjusted.start_unix = 1_800_001_200
        adjusted.stages_full = Array(repeating: 2, count: Int(adjusted.durationS / 30))
        let result = reconcile(replaced.stored, adjusted)
        let wanted = HealthExport.buildSamples(Summary(nights: [adjusted]), types: HealthExport.shareTypes)
        XCTAssertEqual(Set(result.stored.map(id)), Set(wanted.map(id)))
        let inBed = result.stored.compactMap { $0 as? HKCategorySample }
            .filter { $0.value == HKCategoryValueSleepAnalysis.inBed.rawValue }
        XCTAssertEqual(inBed.map { $0.startDate.timeIntervalSince1970 }, [1_800_001_200])
        XCTAssertTrue(reconcile(result.stored, adjusted).stale.isEmpty)
    }

    func testGrowingNightUpdatesSavedValues() throws {
        let start = 1_800_000_000.0
        let early = stride(from: 300.0, to: 10_800, by: 300).map { $0 }
        let late = stride(from: 300.0, to: 28_800, by: 300).map { $0 }
        let partial = full(night(start: start, hours: 3), hr: early, rhr: 55, hrv: 60)
        let saved = reconcile([], partial).stored
        var grown = full(night(start: start, hours: 8), hr: late, rhr: 49, hrv: 72)
        grown.captured_unix = 1_800_120_000
        let result = reconcile(saved, grown)

        func quantity(_ prefix: String) -> [HKQuantitySample] {
            result.stored.filter { id($0).hasPrefix("openoura." + prefix) }.compactMap { $0 as? HKQuantitySample }
        }
        let rhr = try XCTUnwrap(quantity("rhr.").first)
        XCTAssertEqual(quantity("rhr.").count, 1)
        XCTAssertEqual(rhr.quantity.doubleValue(for: .count().unitDivided(by: .minute())), 49)
        XCTAssertEqual(rhr.endDate.timeIntervalSince1970, start + 28_800)
        XCTAssertEqual(rhr.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
        if HealthExport.ringHRVType != nil {
            let hrv = try XCTUnwrap(quantity("hrv.").first)
            XCTAssertEqual(quantity("hrv.").count, 1)
            XCTAssertEqual(hrv.quantity.doubleValue(for: .secondUnit(with: .milli)), 72)
            XCTAssertEqual(hrv.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
        }
        XCTAssertEqual(quantity("hr.").map { $0.startDate.timeIntervalSince1970 - start }.sorted(), late)
        XCTAssertEqual(quantity("spo2.").count, 1)
        // Only the shorter stage block goes. The longer block replaces it.
        XCTAssertEqual(result.stale.map(id), ["openoura.sleep.100.0.360"])
        XCTAssertTrue(HealthExport.samplesToSave(HealthExport.buildSamples(Summary(nights: [grown]),
                                                                          types: HealthExport.shareTypes),
                                                 existing: result.stored).isEmpty)
    }

    func testHeartRateUsesRecordedTimes() throws {
        let heart = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .heartRate))
        let start = 1_800_000_000.0
        var row = night(start: start, hours: 8)
        let end = start + 28_800
        // Readings stop 90 minutes early. The two outside the period are dropped.
        let times = stride(from: start, through: end - 5400, by: 300).map { $0 }
        row.series_t = NightTimedSeries(hr: ([start - 300] + times + [end + 300]).map { [$0, 55] })
        row.series = NightSeries(hr: Array(repeating: 55, count: 50))
        let samples = HealthExport.buildSamples(Summary(nights: [row]), types: [heart])
            .compactMap { $0 as? HKQuantitySample }
        XCTAssertEqual(samples.map { $0.startDate.timeIntervalSince1970 }, times)
        XCTAssertEqual(samples.last?.endDate.timeIntervalSince1970, end - 5400)
        XCTAssertEqual(samples.first.map(id), "openoura.hr.100.1800000000")
        row.series_t = nil
        XCTAssertTrue(HealthExport.buildSamples(Summary(nights: [row]), types: [heart]).isEmpty)
    }

    func testRemovingSamplesTurnsExportOff() throws {
        // Even a mistake here cannot reach the phone's Health data.
        XCTAssertTrue(HealthExport.storeWritesBlocked)
        let suite = "HealthExportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "health.export.enabled")
        let removed = expectation(description: "injected remover")
        let export = HealthExport(defaults: defaults) { done in
            removed.fulfill()
            done(nil)
        }
        XCTAssertTrue(export.enabled)
        export.removeExportedSamples()
        XCTAssertFalse(export.enabled)
        XCTAssertFalse(defaults.bool(forKey: "health.export.enabled"))
        wait(for: [removed], timeout: 5)
    }

    func testRingClockRestartDeletesNothing() {
        // The same ring-clock range, captured five days apart, on different dates.
        let old = full(night(start: 1_800_000_000, hours: 8), hr: [900, 1200], rhr: 50, hrv: 70)
        let saved = reconcile([], old).stored
        var later = full(night(start: 1_800_432_000, hours: 8), hr: [1500, 1800], rhr: 52, hrv: 65)
        later.captured_unix = 1_800_100_000 + 5 * 86_400
        later.spo2_packets = [OxygenPacket(ring_ds: 800, captured_unix: 1_800_432_500,
                                           unix: 1_800_432_600, percent: 96)]
        let result = reconcile(saved, later)
        XCTAssertTrue(result.stale.isEmpty)
        // Its partial staging is not suppressed by the older night either.
        var partial = later
        partial.stages_full = [2, 2]
        let protected = HealthExport.protectExistingStages(Summary(nights: [partial]), existing: saved)
        XCTAssertEqual(protected.nights.first?.stages_full, [2, 2])
    }

    func testSplitRecordingLeavesNoDuplicates() {
        let start = 1_800_000_000.0
        // Stages change every half hour, so old blocks cross the future gap.
        var whole = full(night(start: start, hours: 8),
                         hr: stride(from: 300.0, to: 28_800, by: 300).map { $0 }, rhr: 50, hrv: 70)
        whole.stages_full = (0..<960).map { ($0 / 60) % 2 == 0 ? 2 : 3 }
        let saved = reconcile([], whole).stored

        var first = full(night(start: start, hours: 3),
                         hr: stride(from: 300.0, to: 10_800, by: 300).map { $0 }, rhr: 50, hrv: 70)
        var second = full(night(start: start + 14_400, hours: 4, rawStart: 144_100),
                          hr: stride(from: 300.0, to: 14_400, by: 300).map { $0 }, rhr: 51, hrv: 68)
        first.captured_unix = 1_800_120_000
        second.captured_unix = 1_800_120_000
        second.sleep_kind = "other"
        second.spo2_packets = []

        let summary = Summary(nights: [first, second])
        let wanted = HealthExport.buildSamples(summary, types: HealthExport.shareTypes)
        let stale = HealthExport.staleSamples(saved, wantedIDs: Set(wanted.map(id)), summary: summary)
        var stored = Dictionary(uniqueKeysWithValues: saved.map { (id($0), $0) })
        for sample in stale { stored[id(sample)] = nil }
        for sample in HealthExport.samplesToSave(wanted, existing: saved) { stored[id(sample)] = sample }
        XCTAssertEqual(Set(stored.keys), Set(wanted.map(id)))
        // Readings from the gap between the two periods are gone.
        let gap = Date(timeIntervalSince1970: start + 10_800)...Date(timeIntervalSince1970: start + 14_400)
        XCTAssertTrue(stale.compactMap { $0 as? HKSample }.contains {
            id($0).hasPrefix("openoura.hr.") && gap.contains($0.startDate)
        })
        XCTAssertFalse(stored.values.compactMap { $0 as? HKSample }.contains {
            $0.startDate > gap.lowerBound && $0.startDate < gap.upperBound
        })
    }

    /// A stored sample as HealthKit might hand it back.
    private func roundTripped(_ object: HKObject, metadata: [String: Any]? = nil) -> HKObject {
        let shift = 0.4
        if let stage = object as? HKCategorySample {
            return HKCategorySample(type: stage.categoryType, value: stage.value,
                                    start: stage.startDate + shift, end: stage.endDate + shift,
                                    device: stage.device, metadata: metadata ?? stage.metadata)
        }
        let sample = object as! HKQuantitySample
        let unit = [HKUnit.percent(), .count().unitDivided(by: .minute()), .secondUnit(with: .milli)]
            .first { sample.quantity.is(compatibleWith: $0) }!
        let value = sample.quantity.doubleValue(for: unit) * (1 + 1e-9)
        return HKQuantitySample(type: sample.quantityType, quantity: HKQuantity(unit: unit, doubleValue: value),
                                start: sample.startDate + shift, end: sample.endDate + shift,
                                device: sample.device, metadata: metadata ?? sample.metadata)
    }

    func testSecondExportOfTheSameDataChangesNothing() {
        let row = full(night(start: 1_800_000_000, hours: 8), hr: [900, 1200, 1500], rhr: 50, hrv: 70)
        let saved = reconcile([], row).stored.map { roundTripped($0) }
        let summary = Summary(nights: [row])
        let wanted = HealthExport.buildSamples(HealthExport.protectExistingStages(summary, existing: saved),
                                               types: HealthExport.shareTypes)
        XCTAssertEqual(wanted.count, saved.count)
        XCTAssertTrue(HealthExport.samplesToSave(wanted, existing: saved).isEmpty)
        XCTAssertTrue(HealthExport.staleSamples(saved, wantedIDs: Set(wanted.map(id)), summary: summary).isEmpty)
    }

    func testUnreadableRecordingMetadataIsNeverDeleted() {
        let row = full(night(start: 1_800_000_000, hours: 8), hr: [900], rhr: 50, hrv: 70)
        let saved = reconcile([], row).stored
        let huge = String(Int64.max)
        for value in ["100.1800100000", "100.288100.1800100000.7", "100..1800100000", "a.b.c", "",
                      "100.288100.\(Int64.min)", "\(huge).\(huge).\(huge)"] {
            let legacy = saved.map { object -> HKObject in
                var metadata = object.metadata ?? [:]
                metadata["OpenOuraSleepCapture"] = value
                return roundTripped(object, metadata: metadata)
            }
            let summary = Summary(nights: [row])
            XCTAssertTrue(HealthExport.staleSamples(legacy, wantedIDs: [], summary: summary).isEmpty, value)
            _ = HealthExport.samplesToSave(saved, existing: legacy)
            _ = HealthExport.protectExistingStages(summary, existing: legacy)
        }
    }

    // MARK: verdicts

    private func desk() -> NightRow {
        var row = full(night(start: 1_800_000_000, hours: 38.0 / 60), hr: [300, 900], rhr: 70, hrv: 48)
        row.staging_source = "xgb"
        row.sleep_kind = "main"
        return row
    }

    private func samples(_ rows: NightRow...) -> [HKObject] {
        HealthExport.buildSamples(Summary(nights: rows), types: HealthExport.shareTypes)
    }

    private func stale(_ saved: [HKObject], _ rows: NightRow...) -> Set<UUID> {
        let summary = Summary(nights: rows)
        let wanted = Set(HealthExport.buildSamples(summary, types: HealthExport.shareTypes).map(id))
        return Set(HealthExport.staleSamples(saved, wantedIDs: wanted, summary: summary).map(\.uuid))
    }

    func testAnEmptyExportBlamesPermissionsOnlyWhenOneIsMissing() {
        let held = Summary(nights: [desk().judged("hold")])
        XCTAssertEqual(HealthExport.emptyStatus(held, allAllowed: false),
                       "Nothing to export. Check Apple Health permissions for Oura Seam.")
        XCTAssertEqual(HealthExport.emptyStatus(held, allAllowed: true),
                       "Nothing to export yet. 1 period held: not confirmed as sleep.")
        let two = Summary(nights: [desk().judged("hold"), desk().judged("hold"), desk().judged("remove")])
        XCTAssertEqual(HealthExport.emptyStatus(two, allAllowed: true),
                       "Nothing to export yet. 2 periods held: not confirmed as sleep.")
        XCTAssertEqual(HealthExport.emptyStatus(Summary(nights: []), allAllowed: true), "Nothing to export yet.")
    }

    func testOnlyAVerdictOfSleepWrites() {
        XCTAssertFalse(samples(desk()).isEmpty)
        // No verdict means an old core. It must not fall back to a guess.
        for verdict in ["hold", "remove", "future", nil] {
            XCTAssertTrue(samples(desk().judged(verdict, vitals: true)).isEmpty, verdict ?? "none")
            XCTAssertTrue(HealthExport.recordedSleepPeriods([desk().judged(verdict)]).isEmpty)
        }
    }

    func testOnlyARemoveVerdictDeletesAndOnlyOurSamples() throws {
        let saved = samples(desk())
        XCTAssertEqual(Set(saved.compactMap { ($0 as? HKSample)?.sampleType }), HealthExport.shareTypes)
        let rhr = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .restingHeartRate))
        let at = Date(timeIntervalSince1970: 1_800_001_000)
        let others = [nil, [HKMetadataKeySyncIdentifier: "watch.rhr.100", HKMetadataKeySyncVersion: 1,
                            "OpenOuraSleepCapture": "100.22900.1800100000"]].map { (metadata: [String: Any]?) in
            HKQuantitySample(type: rhr, quantity: HKQuantity(unit: .count().unitDivided(by: .minute()), doubleValue: 60),
                             start: at, end: at, metadata: metadata)
        }
        XCTAssertEqual(stale(saved + others, desk().judged("remove")), Set(saved.map(\.uuid)))
        for verdict in ["hold", nil] {
            XCTAssertTrue(stale(saved, desk().judged(verdict)).isEmpty, verdict ?? "none")
        }
    }

    func testARemovedPeriodCannotDeleteAnotherNightAfterTheRingClockRestarts() {
        // Seven hours of real sleep, then a restart. The desk period reuses its counters
        // 13 hours later. The night is no longer in the summary.
        let night = full(self.night(start: 1_799_950_000, hours: 7), hr: [900, 1200], rhr: 50, hrv: 70)
        let saved = samples(night)
        XCTAssertTrue(stale(saved, desk().judged("remove")).isEmpty)
        // A real nap there cannot delete it either.
        XCTAssertTrue(stale(saved, desk().judged("sleep")).isEmpty)
        // And a period inside a longer saved night cannot take the whole night with it.
        let inside = full(self.night(start: 1_800_000_000, hours: 7), hr: [], rhr: 50, hrv: 70)
        let whole = samples(inside).filter { ($0 as? HKCategorySample) != nil }
        XCTAssertTrue(stale(whole, desk().judged("remove")).isEmpty)
    }

    func testARestartedCounterCannotDeleteAMissingNight() {
        // The first night left the summary. The next one, 20 hours later, reuses its counters.
        let saved = samples(full(night(start: 1_800_000_000, hours: 7), hr: [900, 1200], rhr: 50, hrv: 70))
        let next = full(night(start: 1_800_072_000, hours: 7, rawStart: 5_100), hr: [900], rhr: 51, hrv: 69)
        XCTAssertTrue(stale(saved, next).isEmpty)
    }

    /// Runs the core on invented packets, as the app does after a sync.
    private func summary(tz: Int64, _ statements: String) throws -> Summary {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("night.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE events(id INTEGER PRIMARY KEY, serial TEXT DEFAULT 'TEST', name TEXT DEFAULT 'test',
          body BLOB DEFAULT X'01', captured_unix INTEGER DEFAULT 1709359200,
          tag INTEGER, ring_timestamp INTEGER, decoded_json TEXT);
        INSERT INTO events(tag, ring_timestamp, decoded_json) VALUES (0x42, 0, '{"unix_time":1709334000}');
        \(statements)
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let summary = try JSONDecoder().decode(Summary.self, from: Data(summaryJson(dbPath: file.path, tzOffset: tz).utf8))
        XCTAssertNil(summary.error)
        return summary
    }

    /// Five-minute averages of a worn ring, and the bedtime that the ring declared.
    private func worn(_ start: Int, _ end: Int) -> String {
        """
        INSERT INTO events(tag, ring_timestamp, decoded_json) VALUES
          (0x76, \(end), '{"bedtime_start_ds":\(start),"bedtime_end_ds":\(end)}');
        WITH RECURSIVE ticks(t) AS (SELECT \(start) UNION ALL SELECT t+3000 FROM ticks WHERE t<\(end))
        INSERT INTO events(tag, ring_timestamp, decoded_json)
          SELECT 0x5d, t, '{"interval_min":5,"hr_bpm":[54],"rmssd_ms":[61]}' FROM ticks;
        """
    }

    func testANightKeepsItsSamplesWhenTheRingIsPutOnATable() throws {
        // 23:00 to 07:00, then the ring sends cold sleep packets from a table until 16:00.
        let night = worn(0, 288_000) + """
        ;WITH RECURSIVE ticks(t) AS (SELECT 0 UNION ALL SELECT t+300 FROM ticks WHERE t<288000)
        INSERT INTO events(tag, ring_timestamp, decoded_json) SELECT 0x75, t, '{"temps_c":[34.0]}' FROM ticks;
        """
        let before = try summary(tz: 0, night)
        let saved = HealthExport.buildSamples(before, types: HealthExport.shareTypes)
        XCTAssertTrue(saved.contains { id($0) == "openoura.rhr.0" })
        let after = try summary(tz: 0, night + """
        ;WITH RECURSIVE ticks(t) AS (SELECT 288300 UNION ALL SELECT t+300 FROM ticks WHERE t<612000)
        INSERT INTO events(tag, ring_timestamp, decoded_json)
          SELECT 0x72, t, '{"acm_mad":[0,0,0,0,0,0]}' FROM ticks UNION ALL
          SELECT 0x75, t, '{"temps_c":[21.0]}' FROM ticks;
        """)
        // The pulse is counted in 5-minute blocks, so the end can move by one.
        let end = try XCTUnwrap(after.nights.first?.end_ds)
        XCTAssertTrue((288_000...291_000).contains(end), "\(end)")
        XCTAssertEqual(Set(HealthExport.buildSamples(after, types: HealthExport.shareTypes).map(id)), Set(saved.map(id)))
        let wanted = Set(HealthExport.buildSamples(after, types: HealthExport.shareTypes).map(id))
        XCTAssertTrue(HealthExport.staleSamples(saved, wantedIDs: wanted, summary: after).isEmpty)
        XCTAssertTrue(HealthExport.staleSamples(saved, wantedIDs: [], summary: Summary(nights: [
            try XCTUnwrap(after.nights.first).judged("hold")])).isEmpty)
    }

    func testAFlightDeletesNothingFromASplitNight() throws {
        // 00:10 to 03:00 and 04:10 to 07:00 at home.
        let parts = worn(42_000, 144_000) + worn(186_000, 288_000)
        let home = try summary(tz: 0, parts)
        XCTAssertEqual(home.nights.map(\.sleep_export), ["sleep", "sleep"])
        let saved = HealthExport.buildSamples(home, types: HealthExport.shareTypes)
        XCTAssertTrue(saved.contains { id($0).hasPrefix("openoura.rhr.") })
        for tz in Int64(-12)...14 {
            let away = try summary(tz: tz, parts)
            let wanted = Set(HealthExport.buildSamples(away, types: HealthExport.shareTypes).map(id))
            XCTAssertTrue(HealthExport.staleSamples(saved, wantedIDs: wanted, summary: away).isEmpty, "\(tz)")
        }
        XCTAssertEqual(try summary(tz: 9, parts).nights.map(\.sleep_export), ["hold", "hold"])
    }

    func testAFlightDeletesNothingFromANightThatClosedEarly() throws {
        // 23:00 to 06:00. The ring closed the bedtime after an hour and kept recording.
        let packets = worn(0, 36_000) + """
        ;WITH RECURSIVE ticks(t) AS (SELECT 0 UNION ALL SELECT t+60 FROM ticks WHERE t<252000)
        INSERT INTO events(tag, ring_timestamp, decoded_json)
          SELECT 0x60,t,'{"ibi_ms":[990,1010,990,1010,990,1010],"amplitude":[120,120,120,120,120,120]}' FROM ticks WHERE t>0
          UNION ALL SELECT 0x5d,t,'{"interval_min":5,"hr_bpm":[54],"rmssd_ms":[61]}' FROM ticks WHERE t%3000=0 AND t>36000
          UNION ALL SELECT 0x72,t,'{"acm_mad":[0.1,0.02,0.1,0.01,0.02,0.01]}' FROM ticks WHERE t%300=0
          UNION ALL SELECT 0x75,t,'{"temps_c":[34.1]}' FROM ticks WHERE t%300=0;
        """
        let home = try summary(tz: 0, packets)
        let night = try XCTUnwrap(home.nights.first)
        XCTAssertEqual(night.sleep_export, "sleep")
        XCTAssertGreaterThan(night.durationS, 6.9 * 3600)
        let saved = HealthExport.buildSamples(home, types: HealthExport.shareTypes)
        XCTAssertGreaterThan(saved.count, 80)
        for tz in Int64(-12)...14 {
            let away = try summary(tz: tz, packets)
            XCTAssertEqual(away.nights.map(\.end_unix), [night.end_unix], "\(tz)")
            let wanted = Set(HealthExport.buildSamples(away, types: HealthExport.shareTypes).map(id))
            XCTAssertTrue(HealthExport.staleSamples(saved, wantedIDs: wanted, summary: away).isEmpty, "\(tz)")
        }
    }

    func testANightExportedAtThreeHasOneRestingHeartRateInTheMorning() throws {
        // 23:00 to 03:00, exported then. Up for 80 minutes, and asleep again until 09:00.
        let first = worn(0, 144_000), second = worn(192_000, 360_000)
        let early = try summary(tz: 0, first)
        let saved = HealthExport.buildSamples(early, types: HealthExport.shareTypes)
        XCTAssertTrue(saved.contains { id($0) == "openoura.rhr.0" })
        let morning = try summary(tz: 0, first + second)
        let wanted = HealthExport.buildSamples(morning, types: HealthExport.shareTypes)
        let gone = Set(HealthExport.staleSamples(saved, wantedIDs: Set(wanted.map(id)), summary: morning).map(id))
        let stored = Set(saved.map(id)).subtracting(gone).union(wanted.map(id))
        XCTAssertEqual(stored.filter { $0.hasPrefix("openoura.rhr.") }, ["openoura.rhr.192000"])
        if HealthExport.ringHRVType != nil {
            XCTAssertEqual(stored.filter { $0.hasPrefix("openoura.hrv.") }, ["openoura.hrv.rmssd.192000"])
        }
        // The sleep and heart rate of the first part stay.
        XCTAssertTrue(gone.allSatisfy { $0.hasPrefix("openoura.rhr.") || $0.hasPrefix("openoura.hrv.") })
        XCTAssertTrue(stored.contains("openoura.sleep.inbed.0"))
    }

    func testRingStagedNapKeepsItsSleepWhateverModelStagesIt() {
        for source in ["ring", "xgb", "nssa"] {
            var nap = desk().judged("sleep")
            nap.sleep_kind = "nap"
            nap.staging_source = source
            let ids = Set(samples(nap).map(id))
            XCTAssertEqual(ids, ["openoura.sleep.inbed.100", "openoura.sleep.100.0.76"])
            // Heart samples from an older version go. The sleep stays.
            XCTAssertEqual(Set(reconcile(samples(desk()), nap).stored.map(id)), ids)
        }
    }

    func testAManualBedtimeKeepsItsEarlierSamples() {
        let earlier = full(night(start: 1_800_000_000, hours: 2.5), hr: [300, 900], rhr: 60, hrv: 50)
        var manual = earlier.judged("sleep")
        manual.sleep_kind = "other"
        manual.bedtime_manual = true
        XCTAssertEqual(Set(samples(manual).map(id)), ["openoura.sleep.inbed.100", "openoura.sleep.100.0.300"])
        // Only the resting heart rate goes, because this is not the main sleep.
        XCTAssertEqual(reconcile(samples(earlier), manual).stale.map(id), ["openoura.rhr.100"])
    }

    func testAMainSleepWithoutRingEvidenceByDayWritesNoRecoveryValues() {
        let day = full(night(start: 1_800_000_000, hours: 4), hr: [300], rhr: 60, hrv: 50)
            .judged("sleep", vitals: true, recovery: false)
        let ids = samples(day).map(id)
        XCTAssertTrue(ids.contains { $0.hasPrefix("openoura.hr.") })
        XCTAssertFalse(ids.contains { $0.hasPrefix("openoura.rhr.") || $0.hasPrefix("openoura.hrv.") })
    }

    func testAChangedVerdictExportsAgain() throws {
        let types = HealthExport.shareTypes
        let held = Summary(nights: [desk().judged("hold")])
        let previous = HealthExport.exportFingerprint(held, types: types)
        var changes = [desk(), desk().judged("sleep"), desk().judged("remove"), desk().judged("sleep", vitals: true, recovery: false)]
        var evidence = desk().judged("hold")
        evidence.sleep_evidence = SleepEvidence(ring_asleep_ds: 9_000)
        changes.append(evidence)
        let prints = changes.map { HealthExport.exportFingerprint(Summary(nights: [$0]), types: types) }
        XCTAssertEqual(Set(prints + [previous]).count, 6)
        // The background export sees the change too, and writes the same samples.
        let now = Summary(nights: [desk()])
        let delta = HealthExport.backgroundChanges(now, previous: previous, types: types)
        XCTAssertEqual(delta.nights.count, 1)
        XCTAssertTrue(HealthExport.buildSamples(delta, types: types).contains { id($0) == "openoura.sleep.inbed.100" })
    }

    func testUpgradeCleansUpWithoutNewData() {
        // The old version recorded a fingerprint and wrote these samples. The night itself
        // is unchanged, so only the new rule can start the export that removes them.
        let types = HealthExport.shareTypes
        let current = Summary(nights: [desk().judged("remove")])
        let fingerprint = HealthExport.exportFingerprint(current, types: types)
        let old = fingerprint.replacingOccurrences(of: "|credible-sleep-v2", with: "")
        XCTAssertNotEqual(fingerprint, old)
        // A locked phone writes nothing. The next export with the app open cleans up.
        XCTAssertTrue(HealthExport.buildSamples(HealthExport.backgroundChanges(current, previous: old, types: types),
                                                types: types).isEmpty)
        let saved = samples(desk())
        XCTAssertEqual(Set(reconcile(saved, desk().judged("remove")).stale.map(\.uuid)), Set(saved.map(\.uuid)))
        XCTAssertTrue(reconcile([], desk().judged("remove")).stored.isEmpty)
    }
}
