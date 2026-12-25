import Foundation
import Security
import os
import Darwin
import UIKit

// Shared debug logger for the connect + auth + sync path. View live in Console.app
// (filter subsystem `md.thomas.openoura`). Stage/progress records replace raw
// frames; authentication traffic and device identities are excluded.
let ringLog = Logger(subsystem: "md.thomas.openoura", category: "ring")
extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

/// In-app diagnostics for the connect/auth/sync pipeline. Every `dlog` line is kept
/// in a bounded in-memory transcript that the sync screen shows live and can copy to
/// the pasteboard — so a failure in the field can be pasted into a bug report as-is,
/// with no tethered Mac, no Console.app, and no rebuild with more logging.
final class RingDiag: ObservableObject, @unchecked Sendable {
    static let shared = RingDiag()

    /// Coalesced UI mirror (the last `tailCount` lines) + total, updated ≤4×/s so a
    /// chatty sync drain doesn't hammer SwiftUI from the BLE queue.
    @Published private(set) var tail: [String] = []
    @Published private(set) var totalLines = 0

    private let lock = NSLock()
    private var lines: [String] = []
    private var total = 0
    private var dropped = 0
    private var uiUpdateQueued = false
    private static let cap = 4000      // ring buffer: newest lines win
    private static let tailCount = 30

    // DateFormatter is documented thread-safe on modern OSes.
    private static let started = ProcessInfo.processInfo.systemUptime
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    func log(_ tag: String, _ msg: String) {
        let elapsed = String(format: "%.3f", ProcessInfo.processInfo.systemUptime - Self.started)
        let level = msg.lowercased().contains("fail") ? "error" : "info"
        let line = "\(Self.clock.string(from: Date())) +\(elapsed)s \(level) [\(tag)] \(msg)"
        lock.lock()
        lines.append(line)
        total += 1
        if lines.count > Self.cap {
            dropped += lines.count - Self.cap
            lines.removeFirst(lines.count - Self.cap)
        }
        let alreadyQueued = uiUpdateQueued
        uiUpdateQueued = true
        lock.unlock()
        DiagStore.shared.append(line)
        if !alreadyQueued {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.uiUpdateQueued = false
                let t = Array(self.lines.suffix(Self.tailCount))
                let n = self.total
                self.lock.unlock()
                self.tail = t
                self.totalLines = n
            }
        }
    }

    /// The full transcript, prefixed with enough environment to make it self-contained.
    func dump() -> String {
        lock.lock()
        let body = lines.joined(separator: "\n")
        let droppedNote = dropped > 0 ? "\n(oldest \(dropped) lines dropped; buffer cap \(Self.cap))" : ""
        lock.unlock()
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let v = Bundle.main.infoDictionary
        let app = "\(v?["CFBundleShortVersionString"] ?? "?") (\(v?["CFBundleVersion"] ?? "?"))"
        return "Oura Seam \(app); iOS \(os); \(Date())\(droppedNote)\n\(body)"
    }

    func summary() -> String {
        lock.lock(); defer { lock.unlock() }
        return "Oura Seam diagnostics · session=\(DiagStore.shared.sessionID)\n"
            + lines.suffix(80).joined(separator: "\n")
    }

    func clear() {
        lock.lock()
        lines = []; total = 0; dropped = 0
        lock.unlock()
        DispatchQueue.main.async { self.tail = []; self.totalLines = 0 }
    }
}

/// One call, two sinks: the in-app transcript (copy-pasteable) and os.log. The
/// `.public` privacy is deliberate — without it, os.log redacts interpolated strings
/// as `<private>` on an untethered device, which is exactly when we need them.
func dlog(_ tag: String, _ msg: String) {
    // Low-level transport chatter is summarized by stage/progress records.
    if ["send", "recv", "scan", "idle"].contains(tag) { return }
    RingDiag.shared.log(tag, msg)
    ringLog.info("[\(tag, privacy: .public)] \(msg, privacy: .public)")
}

func memLog(_ tag: String) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    let free = (try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
    dlog("mem", "\(tag) footprint=\(result == KERN_SUCCESS ? info.phys_footprint / 1_048_576 : 0)MB avail=\(os_proc_available_memory() / 1_048_576)MB diskFree=\(free / 1_048_576)MB thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
}

@MainActor
enum IdleTimerLock {
    // Match SweetBlue's Android wake-lock semantics: each acquisition owns one
    // reference and the idle timer is restored only after the final release.
    private static var reasons: [String: Int] = [:]
    private static var observers: [NSObjectProtocol] = []
    private static var heartbeat: Task<Void, Never>?

    static func acquire(_ reason: String) {
        let wasEmpty = reasons.isEmpty
        reasons[reason, default: 0] += 1
        if wasEmpty {
            startMonitoring()
        }
        apply()
        dlog("idle", "screen lock disabled (\(reason)); holders=\(holderSummary)")
    }

    static func release(_ reason: String) {
        if let count = reasons[reason] {
            if count > 1 {
                reasons[reason] = count - 1
            } else {
                reasons.removeValue(forKey: reason)
            }
        }
        apply()
        if reasons.isEmpty {
            stopMonitoring()
        }
        dlog("idle", "screen lock \(reasons.isEmpty ? "enabled" : "still disabled") after releasing \(reason)")
    }

    static func refreshIfHeld(_ reason: String) {
        if reasons[reason] != nil {
            apply()
            dlog("idle", "screen lock disabled refreshed (\(reason))")
        }
    }

    private static func apply() {
        UIApplication.shared.isIdleTimerDisabled = !reasons.isEmpty
    }

    private static var holderSummary: String {
        reasons.keys.sorted().map { reason in
            let count = reasons[reason] ?? 0
            return count == 1 ? reason : "\(reason)×\(count)"
        }.joined(separator: ",")
    }

    private static func reassertIfNeeded(_ source: String) {
        guard !reasons.isEmpty, !UIApplication.shared.isIdleTimerDisabled else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        dlog("idle", "screen lock was reset by iOS; disabled again (\(source))")
    }

    private static func startMonitoring() {
        let center = NotificationCenter.default
        observers = [
            UIApplication.didBecomeActiveNotification,
            UIApplication.willEnterForegroundNotification,
            UIApplication.protectedDataDidBecomeAvailableNotification,
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in reassertIfNeeded(name.rawValue) }
            }
        }
        heartbeat?.cancel()
        heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { break }
                reassertIfNeeded("heartbeat")
            }
        }
    }

    private static func stopMonitoring() {
        heartbeat?.cancel()
        heartbeat = nil
        let center = NotificationCenter.default
        observers.forEach(center.removeObserver)
        observers.removeAll()
    }
}

// On-device BLE sync: connect to the ring over CoreBluetooth (BLETransport), then
// drive the SAME Rust client over FFI (RingSession) to authenticate + drain history
// events into a writable SQLite DB. Mirrors `oura sync` on desktop. The actual BLE
// round-trip only works on a physical device (no Bluetooth in the simulator).

/// Where the app reads/writes its SQLite DB. The synced DB lives in Application
/// Support (writable); until a sync has happened we fall back to the bundled seed.
enum DB {
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("oura.db")
    }
    /// Absolute path of the DB to READ from (synced if present, else bundled seed).
    static func readPath() -> String {
        let p = url.path
        if FileManager.default.fileExists(atPath: p) { return p }
        return Bundle.main.path(forResource: "oura", ofType: "db") ?? p
    }

    /// Drop the writable synced DB. The bundled seed remains intact; the next sync
    /// starts from an empty local store and drains the ring from cursor 0.
    static func resetWritableStore() throws {
        try resetWritableStore(at: url)
    }

    static func resetWritableStore(at database: URL) throws {
        for suffix in ["", "-wal", "-shm", ".xgb.json", ".xgb.tmp"] {
            let file = URL(fileURLWithPath: database.path + suffix)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }
}

/// The ring auth key (exported from the desktop client) kept in the Keychain.
enum Keychain {
    static let account = "ring-auth-key"
    static let pendingAccount = "ring-auth-key-pending"
    static let previousAccount = "ring-auth-key-previous"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account]
    }

    static func accessibility(background: Bool) -> CFString {
        background ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleWhenUnlocked
    }

    static func setBackgroundAccess(_ enabled: Bool) -> OSStatus {
        let attributes = [kSecAttrAccessible as String: accessibility(background: enabled)]
        return SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
    }

    @MainActor static func saveKey(_ hex: String, account: String = Keychain.account) -> OSStatus {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(hex.utf8),
            kSecAttrAccessible as String: accessibility(background: BackgroundRingSync.shared.enabled)
        ]
        let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        return SecItemAdd(query(account).merging(attributes) { _, value in value } as CFDictionary, nil)
    }

    static func clearKey(account: String = Keychain.account) {
        SecItemDelete(query(account) as CFDictionary)
    }

    static func loadKey(account: String = Keychain.account) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data, let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }
}

extension KeySlot {
    static func keychain(_ account: String) -> KeySlot {
        KeySlot(load: { Keychain.loadKey(account: account) },
                save: { Keychain.saveKey($0, account: account) },
                clear: { Keychain.clearKey(account: account) })
    }
}

extension KeyLedger {
    static var live: KeyLedger {
        KeyLedger(current: .keychain(Keychain.account), pending: .keychain(Keychain.pendingAccount),
                  previous: .keychain(Keychain.previousAccount), defaults: .standard, keyFile: RingKeyFile.url)
    }
}

/// Bridges the Rust BleWriter callback onto BLETransport's async write. The callback is
/// synchronous (Rust's transact then waits for the response via push_frame), but a GATT
/// write-with-response must complete before the next one or CoreBluetooth rejects it as
/// busy. So writes are chained into a FIFO: each awaits the previous one's completion,
/// guaranteeing strictly sequential, non-overlapping writes.
final class RingWriter: BleWriter, @unchecked Sendable {
    private let transport: BLETransport
    private let lock = NSLock()
    private var tail: Task<Void, Never> = Task {}
    init(_ t: BLETransport) { transport = t }
    func write(data: Data) {
        let t = transport
        lock.lock()
        let prev = tail
        tail = Task {
            _ = await prev.value          // wait for the prior write to finish…
            do {
                try await t.write(data)   // …then perform (and await) this one
            } catch {
                // a failed write means the ring never got the frame — close the inbound
                // stream so the Rust drain stops waiting and the sync fails loudly
                // instead of proceeding as if the request was sent.
                dlog("write", "FAILED (\(error)); aborting inbound stream so the sync errors out")
                t.abort()
            }
        }
        lock.unlock()
    }
}

/// Bridges Rust sync-progress callbacks (arriving on a tokio thread) onto the
/// main actor for the UI. Weakly captured so a dead RingSync just drops updates.
final class SyncProgressBridge: SyncProgressListener, @unchecked Sendable {
    private let update: @MainActor (String, UInt64, UInt32) -> Void
    init(_ update: @escaping @MainActor (String, UInt64, UInt32) -> Void) {
        self.update = update
    }
    func onProgress(stage: String, bytesLeft: UInt64, eventsSynced: UInt32) {
        Task { @MainActor in self.update(stage, bytesLeft, eventsSynced) }
    }
}

/// Orchestrates a sync and exposes progress to the UI.
@MainActor
final class RingSync: ObservableObject {
    static let shared = RingSync()

    enum Source: String {
        case manual, automatic, resume, background

        var attempts: Int {
            switch self {
            case .manual: return 6
            case .resume: return 3
            case .automatic, .background: return 1
            }
        }
    }

    private(set) var backgroundRun = false
    @Published var status: String = ""
    @Published var busy = false
    @Published private(set) var exportStatus: String?
    @Published var connectionIssue: String?
    @Published var lastReport: SyncReport?
    @Published private(set) var pairing = false
    /// Mirrors of `KeyLedger`, so the pairing screen updates when they change.
    @Published private(set) var installAttempted = KeyLedger.live.installAttempted
    @Published private(set) var hasPendingKey = KeyLedger.live.pending.load() != nil
    @Published private(set) var lastSuccessfulSyncAt: Date?
    /// Serial of the ring this phone last talked to.
    @Published private(set) var knownSerial: String? = UserDefaults.standard.string(forKey: "ring.serial")

    /// A launch/foreground refresh is useful, but reconnecting twice while someone
    /// briefly switches apps is not. Manual sync remains available at any time.
    static let automaticSyncCooldown: TimeInterval = 3 * 60
    private static let lastSuccessfulSyncKey = "ring.last-successful-sync-at"
    // Set the moment a drain reports real progress, cleared only on a completed
    // sync — so it survives an app kill mid-drain and distinguishes "interrupted
    // with data on the ring" (resume eagerly) from "never reached the ring".
    private static let syncIncompleteKey = "ring.sync-incomplete"

    private var transport: BLETransport?
    private var session: RingSession?
    private var pump: Task<Void, Never>?
    private var lastProgressBytes: UInt64?
    private var lastProgressAt: Date?
    private var smoothedBytesPerSecond: Double?
    private var lastAutomaticAttemptAt: Date?
    private var markedIncompleteThisRun = false
    private var paused = false
    private var runID = ""
    private var attemptID = ""
    private var progressLogAt = 0.0
    private var progressStage = ""
    // Battery bookkeeping for the current run, filled by `transfer`.
    private var authenticatedRing = false
    private var rejectedKey = false
    private var sessionSerial: String?
    private var liveBattery: LiveBattery?
    private var liveBatteryAt = Date()
    private var runEvents = 0
    private var attemptEvents = 0
    private var lifecycleObservers: [NSObjectProtocol] = []

    func pause() {
        paused = true
        session?.cancel(reason: "paused")
        transport?.abort()
        status = pairing ? "Stopping pairing…" : "Sync paused. Return to the app to resume."
    }


    var hasIncompleteSync: Bool {
        UserDefaults.standard.bool(forKey: Self.syncIncompleteKey)
    }

    private func clearIncompleteSync() {
        UserDefaults.standard.removeObject(forKey: Self.syncIncompleteKey)
    }

    init() {
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            lifecycleObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.busy, !self.backgroundRun else { return }
                    WorkCoordinator.shared.beginCleanup()
                    self.pause()
                }
            })
        }
        let timestamp = UserDefaults.standard.double(forKey: Self.lastSuccessfulSyncKey)
        lastSuccessfulSyncAt = timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
    }

    var wasRecentlySynced: Bool {
        lastSuccessfulSyncAt.map { Date().timeIntervalSince($0) < Self.automaticSyncCooldown } ?? false
    }

    static func shouldSync(now: Date, lastSuccess: Date?, lastAttempt: Date?, paused: Bool,
                           incomplete: Bool, scheduled: Bool) -> Bool {
        if scheduled { return true }
        if !incomplete, let lastSuccess, now.timeIntervalSince(lastSuccess) < automaticSyncCooldown { return false }
        if !paused, let lastAttempt, now.timeIntervalSince(lastAttempt) < 60 { return false }
        return true
    }

    /// Opportunistic refresh used at launch and when returning to the app. It never
    /// prompts for a key. Normally a timid single attempt behind a cooldown — but
    /// when the last sync was interrupted mid-drain, the checkpointed cursor means
    /// data is sitting half-transferred on the ring, so resume eagerly with the
    /// retry loop instead of silently giving up.
    func syncAutomaticallyIfNeeded() async -> SyncReport? {
        guard WorkCoordinator.shared.available else { return nil }
        let scheduled = BackgroundRingSync.shared.due
        BackgroundRingSync.shared.prepare()
        guard !busy, RingLink.shared.user == nil, let key = Keychain.loadKey() else { return nil }
        let now = Date()
        let resuming = hasIncompleteSync
        func allowed(incomplete: Bool) -> Bool {
            Self.shouldSync(now: now, lastSuccess: lastSuccessfulSyncAt, lastAttempt: lastAutomaticAttemptAt,
                            paused: paused, incomplete: incomplete, scheduled: scheduled)
        }
        // A ring that live mode could not put back skips the cooldown a few times.
        guard allowed(incomplete: resuming)
            || (allowed(incomplete: true) && PendingRestores().takeRetry(knownSerial)) else { return nil }
        lastAutomaticAttemptAt = now
        if resuming { status = "Resuming sync…" }
        return await run(keyHex: key, source: resuming ? .resume : .automatic)
    }

    func resetLocalDatabase() async -> Bool {
        pause()
        WorkCoordinator.shared.invalidateAnalysis()
        await WorkGate.shared.acquire()
        defer { Task { await WorkGate.shared.release() } }
        guard WorkCoordinator.shared.available else { return false }
        do {
            try DB.resetWritableStore()
            lastReport = nil; lastSuccessfulSyncAt = nil
            UserDefaults.standard.removeObject(forKey: Self.lastSuccessfulSyncKey)
            clearIncompleteSync()
            SummaryCache.clear()
            BatteryMonitor.shared.reset()
            #if TORCH
            ModelCacheStore.clearAll()
            #endif
            connectionIssue = nil
            status = "local sync data reset"
            dlog("db", status)
            return true
        } catch { status = "reset failed: \(error)"; dlog("db", status); return false }
    }

    func checkDatabase() async {
        await WorkGate.shared.acquire()
        defer { Task { await WorkGate.shared.release() } }
        guard WorkCoordinator.shared.available else { return }
        connectionIssue = nil
        let path = DB.readPath()
        status = await Task.detached {
            do { return "Database check: \(try databaseIntegrity(dbPath: path))" }
            catch { return "Database check failed: \(error)" }
        }.value
        dlog("db", status)
    }

    /// Write a self-contained copy of the saved ring database to a temporary file
    /// for sharing (AirDrop/Files). Contains raw ring records only; the auth key
    /// lives in the Keychain and is never included. Returns nil on failure.
    func exportRawDatabase() async -> URL? {
        guard exportStatus == nil else { return nil }
        let started = Date()
        defer { exportStatus = nil }
        guard WorkCoordinator.shared.available else { return nil }
        // No WorkGate: a sync or analysis pass can hold it for minutes. The export is
        // a one-step SQLite backup on its own read-only connection, which in WAL mode
        // copies a consistent snapshot of everything committed so far, so it can run
        // alongside them (a sync in progress simply isn't in this copy yet).
        exportStatus = "Preparing database…"
        let source = DB.readPath()
        let stamp = { () -> String in
            let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmm"; return f.string(from: Date())
        }()
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("oura-ring-\(stamp)-\(UUID().uuidString).db")
        let result: String? = await Task.detached {
            do { try exportDatabase(dbPath: source, outPath: out.path); return nil }
            catch { return "\(error)" }
        }.value
        if let result {
            try? FileManager.default.removeItem(at: out)
            status = "Export failed: \(result)"; dlog("db", status); return nil
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
        dlog("db", "export copy=\(String(format: "%.2f", Date().timeIntervalSince(started)))s")
        dlog("db", "exported \(out.lastPathComponent) (\(size) bytes) from \(source)")
        return out
    }

    private static let preferredPeripheralKey = "ring.peripheral-uuid"

    var preferredPeripheralID: UUID? {
        UserDefaults.standard.string(forKey: Self.preferredPeripheralKey).flatMap(UUID.init(uuidString:))
    }

    var hasSavedPeripheral: Bool { preferredPeripheralID != nil }

    private func rememberPeripheral(_ id: UUID?) {
        guard let id else { return }
        UserDefaults.standard.set(id.uuidString, forKey: Self.preferredPeripheralKey)
    }

    /// Connect, wire the inbound-frame pump, and run a full sync into the writable DB.
    private func rememberSerial(_ serial: String) {
        guard !serial.isEmpty, serial != "unknown" else { return }
        knownSerial = serial
        UserDefaults.standard.set(serial, forKey: "ring.serial")
    }

    func refreshKeyState() {
        installAttempted = KeyLedger.live.installAttempted
        hasPendingKey = KeyLedger.live.pending.load() != nil
    }

    /// The ring authenticated with `key`: adopt it (see `KeyLedger`).
    @discardableResult
    private func adopt(_ key: String) -> RingKeyFile.Adoption {
        let adoption = KeyLedger.live.authenticated(with: key)
        refreshKeyState()
        return adoption
    }

    /// Adopt a **factory-reset** ring from the phone alone: connect, install a 16-byte
    /// auth key and save it to the Keychain. Returns the key as 32 hex characters.
    ///
    /// `existingKeyHex` installs a key already held. Without one, a key is minted and
    /// stored as pending before it is sent, so a failed attempt never loses it.
    ///
    /// The Rust `pair` succeeds only after the ring has authenticated with the new key,
    /// so success here is an authenticated check and the key file can be deleted.
    func pair(existingKeyHex: String? = nil) async -> String? {
        guard !busy else { return nil }
        let given = existingKeyHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let minting = (given ?? "").isEmpty
        let ledger = KeyLedger.live
        let fileAppeared = "ring.key is in this app’s Documents folder, so no new key was created."
        if minting, RingKeyFile.state(at: ledger.keyFile) != .absent {
            status = fileAppeared
            return nil
        }
        guard WorkCoordinator.shared.available else { status = "paused — open the app to pair"; return nil }
        guard RingLink.shared.claim(.sync) else { status = RingLink.shared.busyText; return nil }
        connectionIssue = nil
        lastReport = nil
        busy = true
        pairing = true
        paused = false
        await WorkGate.shared.acquire()
        IdleTimerLock.acquire("ring-pair")
        defer {
            RingLink.shared.release(.sync)
            busy = false
            pairing = false
            refreshKeyState()
            IdleTimerLock.release("ring-pair")
            Task { await WorkGate.shared.release() }
            WorkCoordinator.shared.endCleanup()
            pump?.cancel()
            pump = nil
            // free the ring's single BLE link, exactly as a sync does
            transport?.disconnect()
            transport = nil
            session = nil
        }

        dlog("pair", "start — scanning for a reset ring")
        status = "looking for a ring on its charger…"
        let t = BLETransport(preferredPeripheralID: nil, excludedPeripheralIDs: [], background: false)
        transport = t
        do {
            try await t.connect()
        } catch {
            dlog("pair", "BLE connect FAILED: \(error)")
            if paused {
                status = "Pairing cancelled. Nothing was sent to your ring."
            } else if case BLEError.poweredOff = error {
                status = "Bluetooth unavailable — check power and permission in Settings"
            } else {
                status = "couldn't connect (\(error)) — put the reset ring on its charger next to this iPhone"
            }
            return nil
        }
        guard !paused else { status = "Pairing cancelled. Nothing was sent to your ring."; return nil }

        let s = RingSession(writer: RingWriter(t))
        session = s
        let frames = t.notifications
        pump = Task {
            for await frame in frames { s.pushFrame(data: frame) }
            s.cancel(reason: "transport closed")
        }

        // Checked again here: the Mac may have copied ring.key in during the scan.
        let key: String
        if minting {
            guard let minted = ledger.keyForMinting() else {
                status = RingKeyFile.state(at: ledger.keyFile) != .absent
                    ? fileAppeared : "This iPhone could not store a new key. Nothing was sent to your ring."
                return nil
            }
            key = minted
        } else {
            key = given ?? ""
        }
        let fromFile = !minting && RingKeyFile.read(at: ledger.keyFile) == key
        if fromFile { ledger.markInstallAttempt() }
        refreshKeyState()

        status = fromFile ? "installing the key from ring.key…" : "installing a new key…"
        do {
            let report = try await s.pair(existingKeyHex: key)
            // Persist BEFORE anything else can fail: the ring now holds this key and
            // will not hand it back.
            let adoption = adopt(report.keyHex)
            BatteryMonitor.shared.reset()
            PendingRestores().clear(report.serial) // a factory reset cleared this ring's settings
            OvernightOxygen.shared.forgetReport()
            rememberSerial(report.serial)
            rememberPeripheral(t.connectedPeripheralID)
            switch adoption {
            case .notSaved:
                status = fromFile
                    ? "Paired, but this iPhone could not save the key. ring.key was kept. Unlock this iPhone, then tap Use key file for sync."
                    : "Paired, but this iPhone could not save the key. Copy the key now."
                return fromFile ? nil : report.keyHex
            case .savedButNotDeleted:
                status = "Paired with \(report.serial). Key saved to this iPhone, but ring.key could not be deleted."
            case .adopted:
                status = fromFile
                    ? "Paired with \(report.serial). Key saved to this iPhone. ring.key was deleted."
                    : "paired with \(report.serial) — key saved to this iPhone. Back it up: it can't be read off the ring."
            }
            BackgroundRingSync.shared.prepare()
            dlog("pair", "paired \(report.serial)")
            return report.keyHex
        } catch {
            dlog("pair", "FAILED: \(error)")
            if RingKeyFile.ringMayHoldKey(afterPairingError: "\(error)") {
                status = fromFile
                    ? "Pairing did not finish. Your ring may already hold the key from ring.key. Tap Use key file for sync to check."
                    : "Pairing did not finish. Your ring may already hold the new key, which is kept on this iPhone. Tap Use pending key for sync to check."
            } else {
                status = "pairing failed: \(error)" + (minting ? ". The new key is kept on this iPhone for your next attempt." : "")
            }
            return nil
        }
    }

    /// Install the key from `ring.key` on a factory-reset ring.
    func pairWithKeyFile() async -> String? {
        guard let key = RingKeyFile.read(at: RingKeyFile.url) else {
            status = "ring.key is not a valid key"
            return nil
        }
        return await pair(existingKeyHex: key)
    }

    func key(from source: RingKeyFile.Source) -> String? {
        switch source {
        case .keyFile: return RingKeyFile.read(at: RingKeyFile.url)
        case .pendingKey: return KeyLedger.live.pending.load()
        }
    }

    /// Recovery for a ring that may already hold a key: save it and sync, without
    /// sending a pair command. `ring.key` is deleted only if the ring authenticates,
    /// and a replaced key is put back otherwise. The caller confirms any replacement.
    func syncUsingKey(from source: RingKeyFile.Source) async -> SyncReport? {
        guard !busy else { return nil }
        let ledger = KeyLedger.live
        guard let key = key(from: source) else {
            status = source == .keyFile ? "ring.key is not a valid key" : "There is no pending key."
            return nil
        }
        guard ledger.beginTrial(key) else {
            status = "This iPhone could not save the key. Nothing changed."
            return nil
        }
        authenticatedRing = false
        rejectedKey = false
        let report = await run(keyHex: key, source: .manual)
        defer { refreshKeyState() }
        if authenticatedRing {
            let fileLeft = source == .keyFile && RingKeyFile.state(at: ledger.keyFile) != .absent
            let note = source == .pendingKey ? "Your ring accepted the key."
                : fileLeft ? "Your ring accepted the key, but ring.key could not be deleted."
                : "Your ring accepted the key. ring.key was deleted."
            status = "\(status) \(note)"
            return report
        }
        let restored = ledger.endTrial(key, rejected: rejectedKey)
        let kept = source == .keyFile ? "ring.key was kept." : "The pending key was kept."
        status = (rejectedKey ? "Your ring did not accept this key. " : "\(status) The key is not confirmed yet. ")
            + kept + (restored ? " Your previously saved key was restored." : "")
        if rejectedKey { connectionIssue = nil }
        return nil
    }

    @discardableResult
    func run(keyHex: String, source: Source, trigger: SyncTrigger? = nil) async -> SyncReport? {
        guard !busy else { return nil }
        let background = source == .background
        if background && !hasSavedPeripheral { return nil }
        connectionIssue = nil
        lastReport = nil   // clear any prior success so a failed retry isn't read as one
        lastProgressBytes = nil
        lastProgressAt = nil
        smoothedBytesPerSecond = nil
        let key = keyHex.trimmingCharacters(in: .whitespacesAndNewlines)
        runID = UUID().uuidString
        dlog("sync", "start run=\(runID) source=\(source)")
        guard key.utf8.count == 32, key.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            dlog("sync", "rejected key: len=\(key.count) (need 32 hex chars)")
            status = "key must be 32 hex characters"
            return nil
        }
        guard background || WorkCoordinator.shared.available else { status = "Sync paused. Open the app to resume."; return nil }
        // Skipped, not queued: the next scheduled or foreground sync picks up the same data.
        guard RingLink.shared.claim(.sync) else {
            dlog("sync", "skipped: the ring is in use")
            if !background { status = RingLink.shared.busyText }
            return nil
        }
        busy = true
        backgroundRun = background
        paused = false
        defer {
            RingLink.shared.release(.sync)
            busy = false
            backgroundRun = false
        }
        if background {
            guard await WorkGate.shared.tryAcquire() else { return nil }
        } else {
            WorkCoordinator.shared.invalidateAnalysis()
            await WorkGate.shared.acquire()
        }
        authenticatedRing = false
        sessionSerial = nil
        liveBattery = nil
        runEvents = 0
        attemptEvents = 0
        let releaseAssertion = BatteryMonitor.backgroundAssertion()
        defer { releaseAssertion() }
        let report = await transfer(key: key, source: source)
        // No row for a ring that never accepted our key: it may not be ours.
        if authenticatedRing {
            // A successful report replaces the last attempt's progress count.
            let pulled = runEvents + (report.map { Int($0.eventsSynced) } ?? attemptEvents)
            await BatteryMonitor.shared.record(
                trigger: trigger ?? (background ? .background : .foreground),
                live: liveBattery, readAt: liveBatteryAt, serial: sessionSerial ?? knownSerial,
                dbPath: DB.url.path,
                syncOK: report != nil, eventsPulled: pulled)
        }
        await WorkGate.shared.release()
        if !background { WorkCoordinator.shared.endCleanup() }
        return report
    }

    private func transfer(key: String, source: Source) async -> SyncReport? {
        let background = source == .background
        guard !paused, !Task.isCancelled, background || WorkCoordinator.shared.available else { return nil }
        markedIncompleteThisRun = false
        // A multi-hour first sync must not die because the screen locked; SyncView
        // refreshes this when the app becomes active again.
        if !background { IdleTimerLock.acquire("ring-sync") }
        defer {
            if !background { IdleTimerLock.release("ring-sync") }
            pump?.cancel()
            pump = nil
            // release the ring's single BLE link — holding it after the sync would
            // stop the ring advertising for the official app, the Mac, AND our own
            // next scan (it would look like "no ring advertisement seen").
            transport?.disconnect()
            transport = nil
            session = nil
        }

        // The drain checkpoints its cursor after every batch, so each retry RESUMES
        // where the link dropped rather than starting over — reconnect-and-retry is
        // safe and cheap. Retries cover both connect failures and mid-sync drops.
        var connectedDuringRun = source == .resume
        var excludedPeripherals = Set<UUID>()
        var attempt = 1
        var totalBudget = source.attempts
        while attempt <= totalBudget {
            if paused || Task.isCancelled || (!background && !WorkCoordinator.shared.available) {
                status = "Sync paused. Return to the app to resume."
                return nil
            }
            attemptID = UUID().uuidString
            dlog("sync", "attempt=\(attempt) id=\(attemptID) run=\(runID)")
            if attempt > 1 {
                let delayNs: UInt64 = excludedPeripherals.isEmpty ? 3_000_000_000 : 1_000_000_000
                dlog("sync", "attempt \(attempt)/\(totalBudget); resuming in \(delayNs / 1_000_000_000) s (excludedRings=\(excludedPeripherals.count))")
                if excludedPeripherals.isEmpty {
                    status = "Connection lost. Retrying (\(attempt) of \(totalBudget))…"
                }
                do { try await Task.sleep(nanoseconds: delayNs) } catch { return nil }
                guard !paused, WorkCoordinator.shared.available else { return nil }
            }

            if excludedPeripherals.isEmpty {
                status = attempt == 1 ? "Looking for your ring nearby…" : "Looking for your ring again (attempt \(attempt)/\(totalBudget))…"
            }
            // fresh transport + session per attempt: the previous link is dead and
            // BLETransport's notification stream is per-connection.
            let t = BLETransport(preferredPeripheralID: preferredPeripheralID,
                                 excludedPeripheralIDs: excludedPeripherals, background: background)
            transport = t
            do {
                try await t.connect()
            } catch {
                if paused { status = "Sync paused. Return to the app to resume."; return nil }
                dlog("sync", "BLE connect FAILED: \(error)")
                // the ring advertises reliably only ON its charger (low-power adv when
                // worn), and it has a single BLE link — a phone running the official
                // app holds it, leaving nothing to discover.
                if case BLEError.poweredOff = error { status = "Bluetooth is unavailable. Check Bluetooth and app permissions in Settings."; return nil }
                t.disconnect()
                if case BLEError.ringNotAdvertising = error, !excludedPeripherals.isEmpty {
                    connectionIssue = "Your ring wasn’t found"
                    status = "Couldn’t find your paired ring. Another Oura ring nearby rejected this key — move the other ring away or place yours on its charger."
                    clearIncompleteSync()
                    return nil
                }
                if case BLEError.ringNotAdvertising(let count) = error, !connectedDuringRun {
                    connectionIssue = "Your ring wasn’t found"
                    status = count > 0
                        ? "Place your ring on its charger nearby. Disconnect it from other phones, then try again."
                        : "Place your ring on its charger nearby. Check Bluetooth in Settings, then try again."
                    // An initial scan already waited 50 seconds. Repeating it six
                    // times hides the setup problem; retain retries for actual drops.
                    return nil
                }
                dlog("sync", "connection failed: \(error)")
                status = "Couldn’t connect. Place your ring on its charger and disconnect it from other phones."
                attempt += 1
                continue
            }
            guard !paused, !Task.isCancelled else { return nil }
            connectedDuringRun = true
            dlog("sync", "BLE link ready; creating RingSession + inbound-frame pump")

            let s = RingSession(writer: RingWriter(t))
            session = s
            s.setPendingRestore(pending: PendingRestores().all())
            runEvents += attemptEvents
            attemptEvents = 0
            liveBatteryAt = Date()
            defer {
                if s.authenticated() {
                    authenticatedRing = true
                    adopt(key)
                }
                if let serial = s.ringSerial(), serial != "unknown" { sessionSerial = serial }
                if let reading = s.liveBattery() { liveBattery = reading }
                if let mode = s.oxygenMode() { OvernightOxygen.shared.ringReported(mode) }
                if let remaining = s.restoreOutcome() { PendingRestores().update(remaining) }
            }
            UserDefaults.standard.set(true, forKey: Self.syncIncompleteKey)
            pump?.cancel()
            let frames = t.notifications
            pump = Task {
                for await frame in frames { s.pushFrame(data: frame) }
                s.cancel(reason: "transport closed")
            }

            status = "Syncing…"
            dlog("sync", "starting FFI sync(); authenticate, app stream, then event drain")
            do {
                let expectedAttempt = attemptID
                let progress = SyncProgressBridge { [weak self] stage, bytesLeft, events in
                    guard self?.attemptID == expectedAttempt, self?.busy == true, self?.paused == false else { return }
                    // The live read finishes just before the clock is set.
                    if stage == "time" { self?.liveBatteryAt = Date() }
                    if events > 0 { self?.attemptEvents = max(self?.attemptEvents ?? 0, Int(events)) }
                    // "setup" follows a successful authentication.
                    if stage == "setup" {
                        if source == .manual { self?.saveManualKey(key) }
                        self?.adopt(key)
                    }
                    if events > 0 {
                        self?.rememberPeripheral(t.connectedPeripheralID)
                    }
                    self?.showProgress(stage: stage, bytesLeft: bytesLeft, events: events)
                }
                let report = try await withTaskCancellationHandler {
                    try await s.sync(dbPath: DB.url.path, keyHex: key, progress: progress)
                } onCancel: {
                    if background { t.abort() }
                }
                if source == .manual { saveManualKey(key) }
                rememberSerial(report.serial)
                rememberPeripheral(t.connectedPeripheralID)

                lastReport = report
                let completedAt = Date()
                lastSuccessfulSyncAt = completedAt
                UserDefaults.standard.set(completedAt.timeIntervalSince1970,
                                          forKey: Self.lastSuccessfulSyncKey)
                clearIncompleteSync()
                if !background { BackgroundRingSync.shared.prepare() }
                dlog("sync", "OK run=\(runID) inserted=\(report.inserted) events=\(report.eventsSynced) cursor=\(report.nextCursor)")
                status = "Sync complete."
                return report
            } catch {
                // the Rust layer packs the diagnostic detail (auth state, missing
                // summary, cursor) into this message — log it verbatim.
                if paused { status = "Sync paused. Return to the app to resume."; return nil }
                dlog("sync", "attempt \(attempt) FAILED: \(error)")
                if case SyncError.Storage(_, _, _, _, _, _) = error {
                    status = "Couldn’t save ring data. See Help & diagnostics for details."
                    memLog("storage failure")
                    return nil
                }
                pump?.cancel()
                pump = nil
                t.disconnect() // release the (possibly half-dead) link before retrying
                if background { return nil }
                if Self.isAuthenticationFailure(error) {
                    rejectedKey = true
                    if let badID = t.connectedPeripheralID,
                       excludedPeripherals.count < 2,
                       excludedPeripherals.insert(badID).inserted {
                        if badID == preferredPeripheralID {
                            UserDefaults.standard.removeObject(forKey: Self.preferredPeripheralKey)
                        }
                        totalBudget = max(totalBudget, attempt + 1)
                        dlog("sync", "ring id=\(badID.uuidString.suffix(12)) rejected auth key; excluding and scanning for another nearby ring")
                        status = "Another Oura ring answered first; scanning for your paired ring…"
                        attempt += 1
                        continue
                    }
                    status = "Your ring rejected this pairing key. Use the key from the phone that originally set up this ring."
                    dlog("sync", "not retrying: auth rejection is deterministic")
                    // Deterministic rejection — an eager resume would just re-fail.
                    clearIncompleteSync()
                    return nil
                }
                status = "Sync interrupted. Try connecting again."
                attempt += 1
            }
        }
        dlog("sync", "failed run=\(runID) attempts=\(totalBudget) reason=\(status)")
        return nil
    }

    private func saveManualKey(_ key: String) {
        let result = Keychain.saveKey(key)
        if result != errSecSuccess {
            connectionIssue = "Could not save your key. Keep a copy and try again."
            dlog("sync", "Could not save the pairing key. Keychain status \(result).")
        }
    }

    /// Render Rust-side progress into the status line.
    private func showProgress(stage: String, bytesLeft: UInt64, events: UInt32) {
        let now = ProcessInfo.processInfo.systemUptime
        if stage != progressStage || now - progressLogAt >= 10 || (bytesLeft == 0 && events > 0) {
            dlog("progress", "run=\(runID) stage=\(stage) bytesLeft=\(bytesLeft) committedEvents=\(events)")
            progressStage = stage; progressLogAt = now
        }
        // Real drain progress means data is mid-transfer: from here until the sync
        // completes, an interruption should resume eagerly on return to the app.
        if events > 0, !markedIncompleteThisRun {
            markedIncompleteThisRun = true
            UserDefaults.standard.set(true, forKey: Self.syncIncompleteKey)
        }
        switch stage {
        case "auth":
            status = "Checking pairing key…"
        case "setup":
            status = "Preparing your ring…"
        case "rebase":
            status = "Recovering ring history…"
            dlog("sync", "saved cursor is absent on ring; rebasing to the new boot epoch")
        default:
            if bytesLeft > 0 {
                let now = Date()
                if let previousBytes = lastProgressBytes,
                   let previousAt = lastProgressAt,
                   previousBytes > bytesLeft {
                    let elapsed = now.timeIntervalSince(previousAt)
                    if elapsed > 0.05 {
                        let instant = Double(previousBytes - bytesLeft) / elapsed
                        smoothedBytesPerSecond = smoothedBytesPerSecond
                            .map { $0 * 0.65 + instant * 0.35 } ?? instant
                    }
                } else if let previousBytes = lastProgressBytes, bytesLeft > previousBytes {
                    smoothedBytesPerSecond = nil // a rebase/new drain starts a new estimate
                }
                lastProgressBytes = bytesLeft
                lastProgressAt = now
                let eta = smoothedBytesPerSecond.flatMap { rate -> String? in
                    guard rate > 0 else { return nil }
                    return Self.fmtDuration(Double(bytesLeft) / rate)
                }
                status = "syncing… ~\(Self.fmtBytes(bytesLeft)) left · \(events) events"
                    + (eta.map { " · about \($0)" } ?? "")
            } else if events > 0 {
                status = "syncing… \(events) events · finishing up"
            } else {
                status = "Syncing…"
            }
        }
    }

    private static func fmtBytes(_ b: UInt64) -> String {
        b >= 1_048_576
            ? String(format: "%.1f MB", Double(b) / 1_048_576)
            : String(format: "%.0f KB", Double(b) / 1024)
    }

    private static func fmtDuration(_ seconds: Double) -> String {
        let s = max(1, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        let minutes = Int((Double(s) / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return String(format: "%.1f h", Double(minutes) / 60)
    }

    private static func isAuthenticationFailure(_ error: Error) -> Bool {
        let s = String(describing: error).lowercased()
        return s.contains("authentication failed") || s.contains("ring rejected auth")
    }
}
