import HealthKit
import SQLite3
import XCTest
@testable import OuraApp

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
        XCTAssertEqual(HealthExport.buildSamples(missing, types: [sleep]).count, 1)
    }

    func testPartialGridKeepsUnknownEdgesAndLegacyChartPointsUseTheFullWindow() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let start = 1_800_000_000.0
        var night = NightRow(start_ds: 100, start_unix: Int64(start), end_unix: Int64(start) + 600)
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
        var night = NightRow(start_ds: 100, start_unix: 1_800_000_000, end_unix: 1_800_001_800)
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
        night.captured_unix = 1_800_200_000
        XCTAssertTrue(HealthExport.samplesToSave(samples(night), existing: saved).isEmpty)
        XCTAssertTrue(HealthExport.staleSamples(saved, wantedIDs: inBed, summary: Summary(nights: [night])).isEmpty)
    }

    func testHealthIncludesNapsAndOtherSleepButSkipsRest() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        var nap = NightRow(start_ds: 100, start_unix: 1_800_000_000, end_unix: 1_800_001_800)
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
        var night = NightRow(start_ds: 100, start_unix: 1_800_000_005, end_unix: 1_800_000_115)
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
        var night = NightRow(start_ds: 100, spo2_mean: 98)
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
        night.spo2_packets = [packet(1_800_000_001, 97)]
        let adjusted = HealthExport.buildSamples(Summary(nights: [night]), types: [oxygen])
        XCTAssertTrue(HealthExport.samplesToSave(adjusted, existing: samples).isEmpty)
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
        var night = NightRow(ymd: "2026-10-10", start_ds: 100, start: "23:00", end: "07:00")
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
        let night = NightRow(ymd: "2026-10-10", start_ds: 100, start: "23:00", end: "07:00")
        let saved = Summary(nights: [night])
        let fingerprint = HealthExport.exportFingerprint(saved, types: [sleep])
        var next = saved
        next.device = Device(firmware: "2.1.20")
        next.nights.append(NightRow(ymd: "2026-10-11", start_ds: 900_000, start: "23:00", end: "07:00"))
        let delta = HealthExport.backgroundChanges(next, previous: fingerprint, types: [sleep])
        XCTAssertEqual(delta.nights.map(\.start_ds), [900_000])
        XCTAssertEqual(HealthExport.buildSamples(delta, types: [sleep]).first?.device?.firmwareVersion, "2.1.20")

        let repeated = HealthExport.backgroundChanges(saved, previous: fingerprint + "|pending", types: [sleep])
        XCTAssertTrue(HealthExport.buildSamples(repeated, types: [sleep]).isEmpty)
    }

    func testNewPermissionExportsUnchangedDataOnlyForAllowedTypes() throws {
        let sleep = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let rhr = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .restingHeartRate))
        var night = NightRow(ymd: "2026-10-10", start_ds: 100, start: "23:00", end: "07:00")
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
        var night = NightRow(start_ds: 100, start_unix: Int64(start), end_unix: Int64(start) + 1800)
        night.series = NightSeries(hr: [60, 58, 56, 54, 55, 57])
        var nap = night
        nap.sleep_kind = "nap"
        nap.start_ds = 40_000
        nap.start_unix = Int64(start) + 20_000
        nap.end_unix = Int64(start) + 21_800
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
        var night = NightRow(start_ds: 100, start_unix: 1_800_000_000, end_unix: 1_800_001_800)
        night.hrv_ms = 72
        night.rhr = 50
        night.series = NightSeries(hr: [60, 58, 56])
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
        var night = NightRow(start_ds: 100, start_unix: 1_800_000_000, end_unix: 1_800_001_800)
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
        var night = NightRow(ymd: "2026-10-10", start_ds: 100, start: "23:00", end: "07:00")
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
        XCTAssertTrue(stale(Summary(nights: [other])).isEmpty)
        XCTAssertTrue(stale(Summary(nights: [night, other])).isEmpty)
        full.modelErrors = ["Missing sleep data"]
        XCTAssertTrue(stale(full).isEmpty)
    }
}
