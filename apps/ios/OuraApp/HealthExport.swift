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
    private static let recordingSyncWindow: Int64 = 14 * 86_400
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
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }
    @Published var status: String = ""

    private let store = HKHealthStore()
    private let queue = DispatchQueue(label: "md.thomas.openoura.health", qos: .utility)

    private init() {
        enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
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
            let group = DispatchGroup()
            var errorText: String?
            for type in Self.reconciliationTypes(canShare: self.canShare) {
                group.enter()
                self.allOurs(type) { samples, error in
                    if let error { errorText = error.localizedDescription; group.leave(); return }
                    guard !samples.isEmpty else { group.leave(); return }
                    self.store.delete(samples) { _, err in
                        if let err { errorText = err.localizedDescription }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) {
                UserDefaults.standard.removeObject(forKey: Self.fingerprintKey)
                self.status = errorText ?? "Removed Oura Seam samples from Apple Health. Export is off."
                dlog("health", self.status)
            }
        }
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
            DispatchQueue.main.async { self.status = "Nothing to export. Check Apple Health permissions for Oura Seam." }
            return
        }
        let freshSamples = Self.samplesToSave(samples, existing: ours)

        guard UserDefaults.standard.bool(forKey: Self.enabledKey) else { return }
        var writeError = saveSamples(freshSamples)
        if writeError == nil, !stale.isEmpty {
            guard DispatchQueue.main.sync(execute: { WorkCoordinator.shared.available && self.enabled }),
                  types.allSatisfy(canShare) else { return }
            group.enter()
            store.delete(stale) { _, error in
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

    private func saveSamples(_ samples: [HKObject]) -> Error? {
        guard !samples.isEmpty else { return nil }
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
        let staged = existing.compactMap { sample -> String? in
            guard let stage = sample as? HKCategorySample,
                  stage.value != HKCategoryValueSleepAnalysis.inBed.rawValue else { return nil }
            return stage.metadata?[recordingKey] as? String
        }
        var result = summary
        for i in result.nights.indices {
            let night = result.nights[i]
            if !night.stagingComplete, staged.contains(where: { sameRecording($0, recording(night)) }) {
                result.nights[i].stages = nil
                result.nights[i].stages_full = nil
            }
        }
        return result
    }

    /// Our samples that the current analysis of the same recording no longer wants.
    /// A sample goes only if the recording still has data of that kind, or the
    /// period no longer qualifies for it, so missing inputs never erase history.
    static func staleSamples(_ existing: [HKObject], wantedIDs: Set<String>, summary: Summary) -> [HKObject] {
        guard summary.error == nil, summary.modelErrors.isEmpty else { return [] }
        let rows = summary.nights.map { (night: $0, recording: recording($0)) }
        return existing.filter { sample in
            guard let id = syncID(sample), id.hasPrefix(syncPrefix), !wantedIDs.contains(id) else { return false }
            let quantity = (sample as? HKQuantitySample)?.quantityType.identifier
            if quantity == HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue {
                return id.hasPrefix(syncPrefix + "hrv.")
            }
            let matches = rows.filter { sameRecording(sample.metadata?[recordingKey], $0.recording) }
            guard matches.count == 1, let night = matches.first?.night else { return false }
            if night.isRest { return true }
            if let stage = sample as? HKCategorySample {
                // Wait for the replacement in-bed sample, and for complete staging
                // before dropping stages.
                guard wantedIDs.contains(syncPrefix + "sleep.inbed.\(recordingID(night))") else { return false }
                return stage.value == HKCategoryValueSleepAnalysis.inBed.rawValue
                    || (night.stagingComplete && night.hasHypnogram)
            }
            if id.hasPrefix(syncPrefix + "hr.") { return !(night.series_t?.hr.isEmpty ?? true) }
            if id.hasPrefix(syncPrefix + "hrv.") { return night.hrv_ms != nil }
            if id.hasPrefix(syncPrefix + "rhr.") { return night.isSideSleep || night.rhr != nil }
            if id.hasPrefix(syncPrefix + "spo2.") { return !(night.spo2_packets ?? []).isEmpty }
            return false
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
            let same = sameRecording(prior.metadata?[recordingKey], new.metadata?[recordingKey] as? String)
            let moved = new.startDate != prior.startDate || new.endDate != prior.endDate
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
                guard same, moved || value.quantity.compare(before.quantity) != .orderedSame else { continue }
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

    private static func nightFingerprint(_ night: NightRow) -> String {
        var digest = SHA256()
        let bounds = "\(night.start_unix ?? 0):\(night.end_unix ?? 0):\(night.stages_t0_unix ?? 0):\(night.isRest):\(night.isSideSleep)"
        digest.update(data: Data(bounds.utf8))
        digest.update(data: Data((night.staging_source ?? "").utf8))
        digest.update(data: Data((recording(night) ?? "").utf8))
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
        var parts = ["hrv-rmssd-v1:\(ringHRVType?.identifier ?? "unavailable")"]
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
                changes.nights[i].stages = nil
                changes.nights[i].stages_full = nil
            }
        }
        return changes
    }

    static func buildSamples(_ s: Summary, types: Set<HKSampleType>) -> [HKObject] {
        var out: [HKObject] = []
        let device = ringDevice(firmware: s.device?.firmware)
        for night in s.nights { out.append(contentsOf: sleepSamples(night, device: device, canShare: types.contains)) }
        if let type = HKObjectType.quantityType(forIdentifier: .oxygenSaturation), types.contains(type) {
            for night in s.nights where !night.isRest {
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
        values[recordingKey] = recording(night)
        return values
    }

    /// The part of an identifier that names a recording. The ring's own start
    /// time does not move when bedtime is adjusted or the clock is corrected.
    private static func recordingID(_ night: NightRow) -> String {
        "\(night.raw_start_ds ?? night.start_ds ?? 0)"
    }

    private static func recording(_ night: NightRow) -> String? {
        guard let start = night.raw_start_ds ?? night.start_ds else { return nil }
        let end = max(start, night.raw_end_ds ?? night.end_ds ?? start)
        return "\(start).\(end).\(night.captured_unix ?? 0)"
    }

    /// Overlapping ring-clock ranges, captured close together. The capture time
    /// guards against the ring clock repeating after a restart.
    private static func sameRecording(_ saved: Any?, _ current: String?) -> Bool {
        func parse(_ text: String?) -> [Int64]? {
            let parts = text?.split(separator: ".").compactMap { Int64($0) }
            return parts?.count == 3 ? parts : nil
        }
        guard let a = parse(saved as? String), let b = parse(current) else { return false }
        return a[0] <= b[1] && b[0] <= a[1] && abs(a[2] - b[2]) <= recordingSyncWindow
    }

    private static func origin(_ sample: HKObject) -> String? {
        sample.metadata?[originKey] as? String
    }

    /// Main sleep, other sleep and naps. Rest is not recorded sleep.
    static func recordedSleepPeriods(_ nights: [NightRow]) -> [DateInterval] {
        nights.filter { !$0.isRest }.compactMap { night in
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
        guard !night.isRest, let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis),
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
        guard let stages = night.hypnogram, stages.count > 1 else { return out }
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
        guard !night.isRest, let (start, end) = Self.nightInterval(night) else { return out }
        let key = recordingID(night)
        if let type = ringHRVType,
           canShare(type), let hrv = night.hrv_ms, hrv.isFinite, hrv > 0 {
            let q = HKQuantity(unit: .secondUnit(with: .milli), doubleValue: hrv)
            out.append(HKQuantitySample(type: type, quantity: q, start: end, end: end,
                                        device: device, metadata: meta("hrv.rmssd.\(key)", night: night)))
        }
        // Main sleep only, so a nap cannot skew the day's resting heart rate.
        if !night.isSideSleep, let type = HKObjectType.quantityType(forIdentifier: .restingHeartRate),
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
