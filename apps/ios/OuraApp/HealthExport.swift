import Foundation
import Combine
import CryptoKit
import HealthKit
import Darwin

/// Writes ring-derived sleep and overnight vitals to Apple Health and removes
/// samples we previously saved that a re-analysed recording no longer contains.
/// Off unless the user turns it on in Profile. All samples are tagged with a
/// sync identifier so Health can replace them and we can find them to delete.
/// Workouts, steps, energy and distance belong to the Watch and iPhone and are
/// never written. See docs/SOURCE_RULE.md for how readers should merge sources.
final class HealthExport: ObservableObject {
    static let shared = HealthExport()
    private static let enabledKey = "health.export.enabled"
    private static let fingerprintKey = "health.export.fp"
    private static let pending = "|pending"
    private static let syncPrefix = "openoura."
    /// On every sample: the ring recording it came from, "rawStart.rawEnd.captured".
    private static let recordingKey = "OpenOuraSleepCapture"
    /// Later syncs of one recording are captured within this long of each other.
    private static let recordingSyncWindow: Double = 14 * 86_400
    /// How far a saved sample may sit from the recording that replaces it.
    private static let wallClockSlack: TimeInterval = 86_400
    /// Bedtime edges move a little when the clock is corrected.
    private static let ownTimeSlack: TimeInterval = 600
    /// Tests must never change the Health data of the phone they run on.
    static let storeWritesBlocked = NSClassFromString("XCTestCase") != nil
    /// Marks every sample as ours: "ring", or "ring-estimated" for sleep stages
    /// that were estimated on this iPhone.
    static let originKey = "OuraSeamOrigin"

    /// RMSSD and SDNN are different measurements. SDKs before iOS 27 do not
    /// declare RMSSD, so resolve the public constant only on supporting systems.
    static let ringHRVType: HKQuantityType? = {
        guard #available(iOS 27, *), let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"),
              let value = symbol.assumingMemoryBound(to: UnsafeRawPointer?.self).pointee else { return nil }
        let identifier = Unmanaged<NSString>.fromOpaque(value).takeUnretainedValue() as String
        return HKObjectType.quantityType(forIdentifier: HKQuantityTypeIdentifier(rawValue: identifier))
    }()

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Self.enabledKey) }
    }
    @Published var status: String = ""

    private let store = HKHealthStore()
    private let queue = DispatchQueue(label: "md.thomas.openoura.health", qos: .utility)

    typealias Remover = (@escaping (Error?) -> Void) -> Void
    private let defaults: UserDefaults
    private let remover: Remover?

    /// The app uses `shared`. Tests pass their own defaults and remover.
    init(defaults: UserDefaults = .standard, remover: Remover? = nil) {
        self.defaults = defaults
        self.remover = remover
        enabled = defaults.bool(forKey: Self.enabledKey)
    }

    // appleSleepingWristTemperature is deliberately absent. HealthKit does not let
    // apps share it and raises an Objective-C exception if asked, which Swift
    // cannot catch.
    static var shareTypes: Set<HKSampleType> {
        var types: Set<HKSampleType> = []
        if let t = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { types.insert(t) }
        if let t = HKObjectType.quantityType(forIdentifier: .oxygenSaturation) { types.insert(t) }
        if let t = HKObjectType.quantityType(forIdentifier: .heartRate) { types.insert(t) }
        if let t = ringHRVType { types.insert(t) }
        if let t = HKObjectType.quantityType(forIdentifier: .restingHeartRate) { types.insert(t) }
        return types
    }

    /// Previously authorized SDNN is queried only to remove this exporter's old
    /// RMSSD records. Do not request new SDNN write access for that cleanup.
    static func reconciliationTypes(canShare: (HKSampleType) -> Bool) -> Set<HKSampleType> {
        var types = shareTypes.filter(canShare)
        if let legacy = HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN), canShare(legacy) {
            types.insert(legacy)
        }
        return types
    }

    static func legacyHRVSamples(_ samples: [HKObject]) -> [HKObject] {
        samples.filter { sample in
            guard let quantity = sample as? HKQuantitySample,
                  quantity.quantityType.identifier == HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue,
                  let id = syncID(sample) else { return false }
            return id.hasPrefix(syncPrefix + "hrv.")
        }
    }

    func setEnabled(_ on: Bool, summary: Summary?) {
        enabled = on
        guard on else {
            status = "Export paused. Samples already in Health are left in place."
            return
        }
        authorize { [weak self] ok, error in
            guard let self else { return }
            if let error {
                DispatchQueue.main.async { self.status = error.localizedDescription }
                return
            }
            guard ok else {
                DispatchQueue.main.async { self.status = "Apple Health write access was not granted." }
                return
            }
            if let summary { self.push(summary, force: true) }
            else if let cached = SummaryCache.load() { self.push(cached, force: true) }
            else { DispatchQueue.main.async { self.status = "On. Data will export after the next analysis." } }
        }
    }

    func push(_ summary: Summary) {
        push(summary, force: false)
    }

    private func push(_ summary: Summary, force: Bool) {
        guard summary.error == nil else { return }
        guard HKHealthStore.isHealthDataAvailable() else { return }
        queue.async {
            let defaults = UserDefaults.standard
            guard defaults.bool(forKey: Self.enabledKey) else { return }
            let types = Self.reconciliationTypes(canShare: self.canShare)
            let fp = Self.exportFingerprint(summary, types: types)
            if !force, fp == defaults.string(forKey: Self.fingerprintKey) { return }
            guard DispatchQueue.main.sync(execute: { WorkCoordinator.shared.available }) else { return }
            self.authorizeAndWrite(summary)
        }
    }

    func pushInBackground(_ summary: Summary, isActive: @escaping @MainActor () -> Bool) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await withCheckedContinuation { completion in
            let work = DispatchWorkItem {
                completion.resume(returning: self.saveInBackground(summary, isActive: isActive))
            }
            queue.async(execute: work)
        }
    }

    private func saveInBackground(_ summary: Summary, isActive: @MainActor () -> Bool) -> Bool {
        guard DispatchQueue.main.sync(execute: { isActive() }) else { return false }
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.enabledKey) else { return true }
        guard summary.error == nil, summary.modelErrors.isEmpty, HKHealthStore.isHealthDataAvailable() else { return false }
        let types = Self.reconciliationTypes(canShare: canShare)
        guard !types.isDisjoint(with: Self.shareTypes) else { return false }
        let fp = Self.exportFingerprint(summary, types: types)
        let last = defaults.string(forKey: Self.fingerprintKey)
        if fp == last || fp + Self.pending == last { return true }

        // HealthKit accepts saves while locked. Only the foreground can reconcile earlier samples.
        let changes = Self.backgroundChanges(summary, previous: last, types: types)
        let samples = Self.samplesToSave(Self.buildSamples(changes, types: types), existing: [])
        guard defaults.bool(forKey: Self.enabledKey) else { return true }
        guard DispatchQueue.main.sync(execute: { isActive() }) else { return false }
        if let error = saveSamples(samples) {
            dlog("health", "Background export failed. Retry after unlock. \(error)")
            return false
        }
        defaults.set(fp + Self.pending, forKey: Self.fingerprintKey)
        dlog("health", "Background export submitted \(samples.count) samples.")
        return true
    }

    func removeExportedSamples() {
        // Export goes off first, or the next sync would write everything back.
        enabled = false
        queue.async { [weak self] in
            guard let self else { return }
            let finish: (Error?) -> Void = { error in
                DispatchQueue.main.async {
                    self.defaults.removeObject(forKey: Self.fingerprintKey)
                    self.status = error?.localizedDescription
                        ?? "Removed Oura Seam samples from Apple Health. Export is off."
                    dlog("health", self.status)
                }
            }
            if let remover = self.remover { remover(finish) } else { self.removeFromStore(completion: finish) }
        }
    }

    private func removeFromStore(completion: @escaping (Error?) -> Void) {
        let group = DispatchGroup()
        var failure: Error?
        for type in Self.reconciliationTypes(canShare: canShare) {
            group.enter()
            allOurs(type) { samples, error in
                if let error { failure = error; group.leave(); return }
                guard !samples.isEmpty else { group.leave(); return }
                self.delete(samples) { error in
                    if let error { failure = error }
                    group.leave()
                }
            }
        }
        group.notify(queue: queue) { completion(failure) }
    }

    private static let blockedWrite = NSError(domain: "open_oura", code: 4,
        userInfo: [NSLocalizedDescriptionKey: "Apple Health changes are disabled during tests."])

    /// The only path to a HealthKit delete.
    private func delete(_ samples: [HKObject], completion: @escaping (Error?) -> Void) {
        guard !Self.storeWritesBlocked else { completion(Self.blockedWrite); return }
        store.delete(samples) { _, error in completion(error) }
    }

    private func authorize(completion: @escaping (Bool, Error?) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else {
            completion(false, NSError(domain: "open_oura", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "Apple Health is unavailable on this device."]))
            return
        }
        store.requestAuthorization(toShare: Self.shareTypes, read: []) { ok, error in
            completion(ok, error)
        }
    }

    private func authorizeAndWrite(_ summary: Summary) {
        let group = DispatchGroup()
        var authError: Error?
        var authOK = false
        group.enter()
        authorize { ok, error in
            authOK = ok
            authError = error
            group.leave()
        }
        group.wait()
        if let authError {
            DispatchQueue.main.async { self.status = authError.localizedDescription }
            return
        }
        guard authOK else {
            DispatchQueue.main.async { self.status = "Apple Health write access was not granted." }
            return
        }

        let types = Self.reconciliationTypes(canShare: canShare)
        let collect = DispatchGroup()
        let collectionLock = NSLock()
        var ours: [HKObject] = []
        var queryError: Error?
        for type in types {
            collect.enter()
            allOurs(type) { found, error in
                collectionLock.lock()
                if let error { queryError = error }
                ours.append(contentsOf: found)
                collectionLock.unlock()
                collect.leave()
            }
        }
        collect.wait()
        if let queryError {
            DispatchQueue.main.async { self.status = queryError.localizedDescription }
            return
        }
        let protected = Self.protectExistingStages(summary, existing: ours)
        let samples = Self.buildSamples(protected, types: types)
        let wantedIDs = Set(samples.compactMap(Self.syncID))
        let stale = Self.staleSamples(ours, wantedIDs: wantedIDs, summary: summary)
        if wantedIDs.isEmpty, stale.isEmpty {
            let text = Self.emptyStatus(summary, allAllowed: Self.shareTypes.allSatisfy(canShare))
            DispatchQueue.main.async { self.status = text }
            return
        }
        let freshSamples = Self.samplesToSave(samples, existing: ours)

        guard UserDefaults.standard.bool(forKey: Self.enabledKey) else { return }
        var writeError = saveSamples(freshSamples)
        if writeError == nil, !stale.isEmpty {
            guard DispatchQueue.main.sync(execute: { WorkCoordinator.shared.available && self.enabled }),
                  types.allSatisfy(canShare) else { return }
            group.enter()
            delete(stale) { error in
                writeError = error
                group.leave()
            }
            group.wait()
        }
        if writeError == nil, summary.modelErrors.isEmpty {
            let fp = Self.exportFingerprint(summary, types: types)
            UserDefaults.standard.set(fp, forKey: Self.fingerprintKey)
        }
        let added = freshSamples.count
        DispatchQueue.main.async {
            if let writeError {
                self.status = writeError.localizedDescription
                dlog("health", "export failed: \(writeError)")
            } else {
                self.status = "Apple Health saved \(added) samples. It removed \(stale.count) old samples."
                dlog("health", self.status)
            }
        }
    }

    /// What to say when an export had nothing to write or remove.
    static func emptyStatus(_ summary: Summary, allAllowed: Bool) -> String {
        guard allAllowed else { return "Nothing to export. Check Apple Health permissions for Oura Seam." }
        let held = summary.nights.filter { $0.sleep_export == "hold" }.count
        guard held > 0 else { return "Nothing to export yet." }
        return "Nothing to export yet. \(held) \(held == 1 ? "period" : "periods") held: not confirmed as sleep."
    }

    private func saveSamples(_ samples: [HKObject]) -> Error? {
        guard !samples.isEmpty else { return nil }
        guard !Self.storeWritesBlocked else { return Self.blockedWrite }
        let group = DispatchGroup()
        var failure: Error?
        group.enter()
        store.save(samples) { success, error in
            if !success {
                failure = error ?? NSError(domain: "open_oura", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Apple Health could not save the samples. Try again."])
            }
            group.leave()
        }
        group.wait()
        return failure
    }

    static func protectExistingStages(_ summary: Summary, existing: [HKObject]) -> Summary {
        let staged = existing.compactMap { sample -> (recording: Recording, stage: HKCategorySample)? in
            guard let stage = sample as? HKCategorySample,
                  stage.value != HKCategoryValueSleepAnalysis.inBed.rawValue,
                  let recording = Recording(saved: stage.metadata?[recordingKey]) else { return nil }
            return (recording, stage)
        }
        var result = summary
        for i in result.nights.indices {
            let night = result.nights[i]
            guard !night.stagingComplete, let recording = Recording(night),
                  let (start, end) = nightInterval(night) else { continue }
            if staged.contains(where: { $0.recording.matches(recording) && isNear($0.stage, start: start, end: end) }) {
                result.nights[i].stages_withheld = true
            }
        }
        return result
    }

    /// Our samples that the current analysis of the same recording no longer wants.
    /// "The same recording" needs matching ring-clock ranges and wall-clock times,
    /// because the ring clock starts again after a reset. A recording may now be
    /// split into several periods. A sample goes only if the periods it touches
    /// (all of them, if it lies between two) still have data of that kind, or no
    /// longer qualify for it, so missing inputs never erase history. A period that is
    /// not sleep loses only what lies inside its own time. A held period loses nothing.
    static func staleSamples(_ existing: [HKObject], wantedIDs: Set<String>, summary: Summary) -> [HKObject] {
        guard summary.error == nil, summary.modelErrors.isEmpty else { return [] }
        let rows = summary.nights.compactMap { night -> (night: NightRow, recording: Recording, start: Date, end: Date)? in
            guard let recording = Recording(night), let (start, end) = nightInterval(night) else { return nil }
            return (night, recording, start, end)
        }
        return existing.filter { object in
            guard let id = syncID(object), id.hasPrefix(syncPrefix), !wantedIDs.contains(id),
                  let sample = object as? HKSample else { return false }
            let quantity = (sample as? HKQuantitySample)?.quantityType.identifier
            if quantity == HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue {
                return id.hasPrefix(syncPrefix + "hrv.")
            }
            guard let saved = Recording(saved: sample.metadata?[recordingKey]) else { return false }
            let matches = rows.filter {
                saved.matches($0.recording) && isNear(sample, start: $0.start, end: $0.end)
            }
            let touched = matches.filter { sample.startDate <= $0.end && sample.endDate >= $0.start }
            // The ring clock can restart, so another period may only look like the same
            // recording. Sleep can replace a sample outside its own time in two cases: a
            // clock correction moved the recording, which keeps its ring start, or the
            // sample lies between two parts of a recording that was split.
            let sleeps = matches.filter { $0.night.isCredibleSleep }
            let covered = sleeps.reduce(Int64(0)) { $0 + saved.overlap($1.recording) } * 2 >= saved.end - saved.start
            let corrected = sleeps.contains { $0.recording.start == saved.start }
            let between = sleeps.contains { $0.end <= sample.startDate } && sleeps.contains { $0.start >= sample.endDate }
            let judges = touched.isEmpty && covered && (corrected || between) ? sleeps : touched
            return !judges.isEmpty && judges.allSatisfy { match in
                let night = match.night
                guard night.isCredibleSleep else {
                    return night.isRuledOutAsSleep
                        && sample.startDate >= match.start.addingTimeInterval(-ownTimeSlack)
                        && sample.endDate <= match.end.addingTimeInterval(ownTimeSlack)
                }
                let kept = Set(night.export_keep ?? [])
                if id.hasPrefix(syncPrefix + "rhr.") {
                    if night.isSideSleep || !night.hasCredibleRecovery { return !kept.contains("rhr") }
                } else if sample is HKQuantitySample {
                    let isHRV = id.hasPrefix(syncPrefix + "hrv.")
                    // The user vouched for this period, so what it already has stays.
                    if !(isHRV ? night.hasCredibleRecovery : night.hasCredibleVitals) {
                        return !night.isBedtimeManual && !kept.contains(isHRV ? "hrv" : "vitals")
                    }
                }
                if let stage = sample as? HKCategorySample {
                    // Wait for the replacement in-bed sample, and for complete
                    // staging before dropping stages.
                    guard wantedIDs.contains(syncPrefix + "sleep.inbed.\(recordingID(night))") else { return false }
                    return stage.value == HKCategoryValueSleepAnalysis.inBed.rawValue
                        || (night.stagingComplete && night.hasHypnogram)
                }
                if id.hasPrefix(syncPrefix + "hr.") { return !(night.series_t?.hr.isEmpty ?? true) }
                if id.hasPrefix(syncPrefix + "hrv.") { return night.hrv_ms != nil }
                if id.hasPrefix(syncPrefix + "rhr.") { return night.rhr != nil }
                if id.hasPrefix(syncPrefix + "spo2.") { return !(night.spo2_packets ?? []).isEmpty }
                return false
            }
        }
    }

    /// New samples, plus corrections to saved ones at the next sync version.
    static func samplesToSave(_ samples: [HKObject], existing: [HKObject]) -> [HKObject] {
        var saved: [String: HKObject] = [:]
        for sample in existing {
            if let id = syncID(sample) { saved[id] = sample }
        }
        var pending: [String: HKObject] = [:]
        for sample in samples {
            guard let id = syncID(sample) else { continue }
            guard let old = pending[id] ?? saved[id] else {
                pending[id] = sample
                continue
            }
            guard let new = sample as? HKSample, let prior = old as? HKSample,
                  new.sampleType == prior.sampleType else { continue }
            var same = false
            if let a = Recording(saved: prior.metadata?[recordingKey]),
               let b = Recording(saved: new.metadata?[recordingKey]) {
                same = a.matches(b) && isNear(prior, start: new.startDate, end: new.endDate)
            }
            // HealthKit may not return dates and numbers bit for bit.
            let moved = abs(new.startDate.timeIntervalSince(prior.startDate)) > 1
                || abs(new.endDate.timeIntervalSince(prior.endDate)) > 1
            var metadata = new.metadata ?? [:]
            metadata[HKMetadataKeySyncVersion] = (prior.metadata?[HKMetadataKeySyncVersion] as? Int ?? 1) + 1
            if let stage = new as? HKCategorySample, let before = prior as? HKCategorySample {
                guard moved || stage.value != before.value || origin(stage) != origin(before) else { continue }
                // A different recording may only correct an overlapping interval.
                guard same || (stage.startDate < before.endDate && before.startDate < stage.endDate) else { continue }
                pending[id] = HKCategorySample(type: stage.categoryType, value: stage.value,
                                               start: stage.startDate, end: stage.endDate,
                                               device: stage.device, metadata: metadata)
            } else if let value = new as? HKQuantitySample, let before = prior as? HKQuantitySample {
                guard same, moved || differs(value.quantity, before.quantity) else { continue }
                pending[id] = HKQuantitySample(type: value.quantityType, quantity: value.quantity,
                                               start: value.startDate, end: value.endDate,
                                               device: value.device, metadata: metadata)
            }
        }
        return Array(pending.values)
    }

    private func allOurs(_ type: HKSampleType, completion: @escaping ([HKObject], Error?) -> Void) {
        let pred = HKQuery.predicateForObjects(from: HKSource.default())
        let query = HKSampleQuery(sampleType: type, predicate: pred, limit: HKObjectQueryNoLimit,
                                  sortDescriptors: nil) { _, samples, error in
            let ours: [HKObject] = samples ?? []
            completion(type.identifier == HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue
                ? Self.legacyHRVSamples(ours) : ours, error)
        }
        store.execute(query)
    }

    private static func differs(_ a: HKQuantity, _ b: HKQuantity) -> Bool {
        let units: [HKUnit] = [.percent(), HKUnit.count().unitDivided(by: .minute()), .secondUnit(with: .milli)]
        guard let unit = units.first(where: { a.is(compatibleWith: $0) && b.is(compatibleWith: $0) }) else {
            return a.compare(b) != .orderedSame
        }
        let x = a.doubleValue(for: unit), y = b.doubleValue(for: unit)
        return abs(x - y) > 1e-6 * max(abs(x), abs(y))
    }

    private static func nightFingerprint(_ night: NightRow) -> String {
        var digest = SHA256()
        let bounds = "\(night.start_unix ?? 0):\(night.end_unix ?? 0):\(night.stages_t0_unix ?? 0):\(night.isRest):\(night.isSideSleep)"
        digest.update(data: Data(bounds.utf8))
        digest.update(data: Data((night.staging_source ?? "").utf8))
        let evidence = night.sleep_evidence
        let verdict = "\(night.sleep_export ?? ""):\(night.isCredibleSleep):\(night.hasCredibleVitals)"
            + ":\(night.hasCredibleRecovery):\(evidence?.declared_ds ?? 0):\(evidence?.ring_asleep_ds ?? 0)"
        digest.update(data: Data(verdict.utf8))
        digest.update(data: Data((Recording(night)?.text ?? "").utf8))
        for point in night.series_t?.hr ?? [] {
            digest.update(data: Data("|\(point)".utf8))
        }
        digest.update(data: Data((night.hypnogram ?? []).map { UInt8(clamping: $0) }))
        for packet in night.spo2_packets ?? [] {
            digest.update(data: Data("|\(packet.ring_ds):\(packet.captured_unix):\(packet.percent)".utf8))
        }
        let key = Data(digest.finalize()).base64EncodedString()
        return "n\(recordingID(night)):\(night.hypnogram?.count ?? 0):\(key):\(night.hrv_ms ?? 0):\(night.rhr ?? 0)"
    }

    static func fingerprint(_ s: Summary) -> String {
        // Force one reconciliation after upgrading from the mislabeled SDNN
        // writer, and another when the OS first supports the proper RMSSD type.
        // The last entry does the same for samples from before the credible sleep rule.
        var parts = ["hrv-rmssd-v1:\(ringHRVType?.identifier ?? "unavailable")", "credible-sleep-v2"]
        parts.append(contentsOf: s.nights.map(nightFingerprint))
        return parts.joined(separator: "|")
    }

    private static func permissions(_ types: Set<HKSampleType>) -> String {
        types.map(\.identifier).sorted().joined(separator: ",") + "|"
    }

    static func exportFingerprint(_ summary: Summary, types: Set<HKSampleType>) -> String {
        permissions(types) + fingerprint(summary)
    }

    static func backgroundChanges(_ summary: Summary, previous: String?, types: Set<HKSampleType>) -> Summary {
        guard let previous else { return summary }
        let entries = previous.split(separator: "|")
        let saved = previous.hasPrefix(permissions(types)) ? Set(entries.map(String.init)) : []
        let staged = Set(entries.compactMap { entry -> Int64? in
            guard entry.first == "n" else { return nil }
            let parts = entry.dropFirst().split(separator: ":", maxSplits: 2)
            guard parts.count == 3, let count = Int(parts[1]), count > 1 else { return nil }
            return Int64(parts[0])
        })
        let hadSleepAccess = entries.first?.contains(HKCategoryTypeIdentifier.sleepAnalysis.rawValue) == true
        var changes = Summary(nights: summary.nights.filter { !saved.contains(nightFingerprint($0)) })
        changes.device = summary.device
        // A locked phone cannot compare earlier intervals. Reconcile them after unlock.
        if hadSleepAccess {
            for i in changes.nights.indices where staged.contains(Int64(recordingID(changes.nights[i])) ?? 0) {
                changes.nights[i].stages_withheld = true
            }
        }
        return changes
    }

    static func buildSamples(_ s: Summary, types: Set<HKSampleType>) -> [HKObject] {
        var out: [HKObject] = []
        let device = ringDevice(firmware: s.device?.firmware)
        for night in s.nights { out.append(contentsOf: sleepSamples(night, device: device, canShare: types.contains)) }
        if let type = HKObjectType.quantityType(forIdentifier: .oxygenSaturation), types.contains(type) {
            for night in s.nights where night.hasCredibleVitals {
                for packet in night.spo2_packets ?? [] {
                    guard packet.unix.isFinite, packet.unix > 0, (70...100).contains(packet.percent) else { continue }
                    let date = Date(timeIntervalSince1970: packet.unix)
                    let value = HKQuantity(unit: .percent(), doubleValue: packet.percent / 100)
                    // Clock corrections can change the date of the same packet.
                    let metadata = meta("spo2.\(packet.ring_ds).\(packet.captured_unix)", night: night)
                    out.append(HKQuantitySample(type: type, quantity: value, start: date, end: date,
                                                device: device, metadata: metadata))
                }
            }
        }
        for night in s.nights { out.append(contentsOf: heartSamples(night, device: device, canShare: types.contains)) }
        return out
    }

    static func ringDevice(firmware: String?) -> HKDevice {
        HKDevice(name: "Oura Ring 4", manufacturer: "Oura", model: "Ring 4", hardwareVersion: nil,
                 firmwareVersion: firmware,
                 softwareVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                 localIdentifier: nil, udiDeviceIdentifier: nil)
    }

    private static func meta(_ id: String, night: NightRow, origin: String = "ring") -> [String: Any] {
        var values: [String: Any] = [HKMetadataKeySyncIdentifier: Self.syncPrefix + id,
                                     HKMetadataKeySyncVersion: 1,
                                     originKey: origin]
        values[recordingKey] = Recording(night)?.text
        return values
    }

    /// The part of an identifier that names a recording. The ring's own start
    /// time does not move when bedtime is adjusted or the clock is corrected.
    private static func recordingID(_ night: NightRow) -> String {
        "\(night.raw_start_ds ?? night.start_ds ?? 0)"
    }

    /// A ring-clock range and when it was last captured.
    private struct Recording {
        let start: Int64
        let end: Int64
        let captured: Int64

        init?(_ night: NightRow) {
            guard let start = night.raw_start_ds ?? night.start_ds else { return nil }
            self.start = start
            end = max(start, night.raw_end_ds ?? night.end_ds ?? start)
            captured = night.captured_unix ?? 0
        }

        /// Anything but three whole numbers is ignored.
        init?(saved value: Any?) {
            guard let parts = (value as? String)?.split(separator: ".", omittingEmptySubsequences: false),
                  parts.count == 3, let start = Int64(parts[0]), let end = Int64(parts[1]),
                  let captured = Int64(parts[2]) else { return nil }
            self.start = start
            self.end = end
            self.captured = captured
        }

        var text: String { "\(start).\(end).\(captured)" }

        func overlap(_ other: Recording) -> Int64 {
            max(0, min(end, other.end) - max(start, other.start))
        }

        func matches(_ other: Recording) -> Bool {
            start <= other.end && other.start <= end
                && abs(Double(captured) - Double(other.captured)) <= HealthExport.recordingSyncWindow
        }
    }

    private static func isNear(_ sample: HKSample, start: Date, end: Date) -> Bool {
        sample.startDate >= start.addingTimeInterval(-wallClockSlack)
            && sample.endDate <= end.addingTimeInterval(wallClockSlack)
    }

    private static func origin(_ sample: HKObject) -> String? {
        sample.metadata?[originKey] as? String
    }

    /// Main sleep, other sleep and naps with enough evidence. Rest is not recorded sleep.
    static func recordedSleepPeriods(_ nights: [NightRow]) -> [DateInterval] {
        nights.filter(\.isCredibleSleep).compactMap { night in
            nightInterval(night).map { DateInterval(start: $0.0, end: $0.1) }
        }
    }

    /// Heart rate is exported only for times that this accepts. Both ends count.
    static func isDuringSleep(_ date: Date, periods: [DateInterval]) -> Bool {
        periods.contains { $0.contains(date) }
    }

    private static func syncID(_ sample: HKObject) -> String? {
        sample.metadata?[HKMetadataKeySyncIdentifier] as? String
    }

    private static func sleepSamples(_ night: NightRow, device: HKDevice,
                                     canShare: (HKSampleType) -> Bool) -> [HKObject] {
        guard night.isCredibleSleep, let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis),
              canShare(type),
              let (start, end) = Self.nightInterval(night) else { return [] }
        var out: [HKObject] = []
        let key = recordingID(night)
        // In bed is the ring's own bedtime window. Stages count as the ring's only
        // when the ring recorded them; any other source was computed on this iPhone.
        let stageOrigin = night.staging_source == "ring" ? "ring" : "ring-estimated"
        func sleepMetadata(_ id: String, origin: String = "ring") -> [String: Any] {
            meta(id, night: night, origin: origin)
        }
        out.append(HKCategorySample(type: type, value: HKCategoryValueSleepAnalysis.inBed.rawValue,
                                    start: start, end: end, device: device,
                                    metadata: sleepMetadata("sleep.inbed.\(key)")))
        guard night.stages_withheld != true, let stages = night.hypnogram, stages.count > 1 else { return out }
        let grid = night.stageGrid(duration: end.timeIntervalSince(start))
        let origin = start.addingTimeInterval(grid.offset)
        let epoch = grid.step
        var i = 0
        while i < stages.count {
            let code = stages[i]
            if !(1...4).contains(code) { i += 1; continue }
            var j = i + 1
            while j < stages.count, stages[j] == code { j += 1 }
            let value: HKCategoryValueSleepAnalysis
            switch code {
            case 1: value = .asleepDeep
            case 2: value = .asleepCore
            case 3: value = .asleepREM
            default: value = .awake
            }
            let a = max(start, origin.addingTimeInterval(Double(i) * epoch))
            let b = min(end, origin.addingTimeInterval(Double(j) * epoch))
            if a < b {
                out.append(HKCategorySample(type: type, value: value.rawValue, start: a, end: b, device: device,
                                            metadata: sleepMetadata("sleep.\(key).\(i).\(j)", origin: stageOrigin)))
            }
            i = j
        }
        return out
    }

    /// Sample construction is separate from HealthKit authorization and writes.
    static func heartSamples(_ night: NightRow, device: HKDevice = ringDevice(firmware: nil),
                             canShare: (HKSampleType) -> Bool) -> [HKObject] {
        var out: [HKObject] = []
        guard night.hasCredibleVitals, let (start, end) = Self.nightInterval(night) else { return out }
        let key = recordingID(night)
        if night.hasCredibleRecovery, let type = ringHRVType,
           canShare(type), let hrv = night.hrv_ms, hrv.isFinite, hrv > 0 {
            let q = HKQuantity(unit: .secondUnit(with: .milli), doubleValue: hrv)
            out.append(HKQuantitySample(type: type, quantity: q, start: end, end: end,
                                        device: device, metadata: meta("hrv.rmssd.\(key)", night: night)))
        }
        // Main sleep only, so a nap cannot skew the day's resting heart rate.
        if night.hasCredibleRecovery, !night.isSideSleep, let type = HKObjectType.quantityType(forIdentifier: .restingHeartRate),
           canShare(type), let rhr = night.rhr, rhr > 0 {
            let q = HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: rhr)
            out.append(HKQuantitySample(type: type, quantity: q, start: end, end: end,
                                        device: device, metadata: meta("rhr.\(key)", night: night)))
        }
        if let type = HKObjectType.quantityType(forIdentifier: .heartRate), canShare(type) {
            // Only timed readings. The untimed series would need invented times.
            let points = night.series_t?.hr ?? []
            if points.isEmpty {
                dlog("health", "No timed heart rate for the sleep starting \(start). Skipped it.")
            }
            let unit = HKUnit.count().unitDivided(by: .minute())
            let periods = recordedSleepPeriods([night])
            for point in points where point.count == 2 && point[0].isFinite {
                let t = Date(timeIntervalSince1970: point[0])
                let bpm = point[1]
                guard bpm > 20, bpm < 220, isDuringSleep(t, periods: periods) else { continue }
                let q = HKQuantity(unit: unit, doubleValue: bpm)
                out.append(HKQuantitySample(type: type, quantity: q, start: t, end: t, device: device,
                                            metadata: meta("hr.\(key).\(Int64(point[0].rounded()))", night: night)))
            }
        }
        return out
    }

    private func canShare(_ type: HKSampleType) -> Bool {
        store.authorizationStatus(for: type) == .sharingAuthorized
    }

    private static func nightInterval(_ n: NightRow) -> (Date, Date)? {
        if let start = n.start_unix, let end = n.end_unix, end > start {
            return (Date(timeIntervalSince1970: Double(start)), Date(timeIntervalSince1970: Double(end)))
        }
        guard let ymd = n.ymd, let startHM = n.start, let endHM = n.end else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm"
        guard let start = f.date(from: "\(ymd) \(startHM)") else { return nil }
        var end = f.date(from: "\(ymd) \(endHM)") ?? start
        if end <= start { end = Calendar.current.date(byAdding: .day, value: 1, to: end) ?? end }
        return (start, end)
    }
}
