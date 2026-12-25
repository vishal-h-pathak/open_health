import SwiftUI
import UIKit

// Live mode: an opt-in stream of heart rate and motion, plus the ring's own state and the
// newest recorded values. The commands and the restore logic are in crates/oura-core/src/live.rs.

/// The ring takes one connection. Whoever cannot claim it gives up, so a sync, live mode
/// and a change of ring settings never wait for each other.
@MainActor
final class RingLink {
    static let shared = RingLink()
    enum User { case sync, live, settings }
    private(set) var user: User?

    func claim(_ new: User) -> Bool {
        guard user == nil else { return false }
        user = new
        return true
    }
    func release(_ old: User) {
        if user == old { user = nil }
    }
    /// Why a claim was refused.
    var busyText: String {
        switch user {
        case .live: return "Live mode is using your ring. Stop it, then try again."
        case .settings: return "A ring setting is being changed. Try again in a moment."
        case .sync, nil: return "A sync is using the ring. Try again when it finishes."
        }
    }
}

/// What live mode still has to undo, per ring, until that ring confirms it. It survives a
/// lost link or a killed app; the next connection to the same ring restores it.
struct PendingRestores {
    static let key = "live.pending-restores"
    /// The ring reverts by itself long before this, and the user may have used other apps
    /// with it since.
    static let maxAge: TimeInterval = 24 * 3600
    /// How often a record may make a foreground sync run earlier than it would.
    static let maxRetries = 3
    // The core saves from its own thread.
    private static let lock = NSLock()
    var defaults = UserDefaults.standard

    private typealias Records = [String: [String: Any]]

    /// Every usable record. Old and unreadable ones are deleted.
    func all(now: Date = Date()) -> [RingRestore] {
        Self.lock.withLock { read(now).map { Self.restore($0.key, $0.value) }.sorted { $0.serial < $1.serial } }
    }
    func has(_ serial: String?) -> Bool { all().contains { $0.serial == serial } }

    /// Called just before the ring is changed.
    func save(_ restore: RingRestore, now: Date = Date()) -> Bool {
        Self.lock.withLock {
            var records = read(now)
            records[restore.serial] = Self.record(restore, savedAt: now, retries: 0)
            defaults.set(records, forKey: Self.key)
            return read(now)[restore.serial].map { Self.restore(restore.serial, $0) } == restore
        }
    }
    /// After a restore: keep what the ring did not confirm, with its first date.
    func update(_ remaining: RingRestore, now: Date = Date()) {
        Self.lock.withLock {
            var records = read(now)
            let old = records[remaining.serial]
            records[remaining.serial] = remaining.heartRate == nil && !remaining.accelerometer ? nil
                : Self.record(remaining, savedAt: old?["saved"] as? Date ?? now, retries: old?["retries"] as? Int ?? 0)
            defaults.set(records, forKey: Self.key)
        }
    }
    func clear(_ serial: String) {
        update(RingRestore(serial: serial, heartRate: nil, accelerometer: false))
    }
    /// Uses up one early sync for `serial`. False without a record or after `maxRetries`.
    func takeRetry(_ serial: String?, now: Date = Date()) -> Bool {
        Self.lock.withLock {
            var records = read(now)
            guard let serial, let retries = records[serial]?["retries"] as? Int, retries < Self.maxRetries else { return false }
            records[serial]?["retries"] = retries + 1
            defaults.set(records, forKey: Self.key)
            return true
        }
    }

    private func read(_ now: Date) -> Records {
        let stored = defaults.dictionary(forKey: Self.key) as? Records ?? [:]
        var kept: Records = [:]
        for (serial, var record) in stored {
            guard let saved = record["saved"] as? Date, abs(now.timeIntervalSince(saved)) <= Self.maxAge else {
                dlog("live", "discarded a saved ring setting older than 24 hours")
                continue
            }
            if record["mode"] != nil || record["subscription"] != nil, Self.setting(record) == nil {
                dlog("live", "discarded an unreadable saved heart-rate setting")
                record["mode"] = nil
                record["subscription"] = nil
            }
            let restore = Self.restore(serial, record)
            if restore.heartRate != nil || restore.accelerometer { kept[serial] = record }
        }
        if kept.count != stored.count { defaults.set(kept, forKey: Self.key) }
        return kept
    }
    private static func setting(_ record: [String: Any]) -> HeartRateSetting? {
        guard let mode = (record["mode"] as? Int).flatMap(UInt8.init(exactly:)),
              let subscription = (record["subscription"] as? Int).flatMap(UInt8.init(exactly:)) else { return nil }
        let setting = HeartRateSetting(mode: mode, subscription: subscription)
        return isRestorable(setting: setting) ? setting : nil
    }
    private static func restore(_ serial: String, _ record: [String: Any]) -> RingRestore {
        RingRestore(serial: serial, heartRate: setting(record), accelerometer: record["accelerometer"] as? Bool ?? false)
    }
    private static func record(_ restore: RingRestore, savedAt: Date, retries: Int) -> [String: Any] {
        var record: [String: Any] = ["accelerometer": restore.accelerometer, "saved": savedAt, "retries": retries]
        if let setting = restore.heartRate {
            record["mode"] = Int(setting.mode)
            record["subscription"] = Int(setting.subscription)
        }
        return record
    }
}

/// The five-minute limit as the screen shows it. The core enforces it.
struct LiveClock: Equatable {
    static let limit: TimeInterval = 5 * 60
    /// "Keep going" is offered for the last minute.
    static let offer: TimeInterval = 60
    private(set) var endsAt: Date

    init(now: Date) { endsAt = now.addingTimeInterval(Self.limit) }
    mutating func extend(now: Date) { endsAt = now.addingTimeInterval(Self.limit) }
    func remaining(now: Date) -> TimeInterval { max(0, endsAt.timeIntervalSince(now)) }
    func offersMore(now: Date) -> Bool { remaining(now: now) <= Self.offer }
    func text(now: Date) -> String {
        let seconds = Int(remaining(now: now).rounded(.up))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// One connection to the ring. Tests replace it.
protocol LiveSession: AnyObject {
    var onSignal: ((Int) -> Void)? { get set }
    func connect() async throws
    func run(key: String, mode: LiveMode, pending: [RingRestore], listener: LiveListener) async throws -> LiveReport
    func drain() async throws -> UInt32
    /// False once streaming is over.
    func extend() -> Bool
    /// Ends `run` and `drain`. `run` restores the ring before it returns.
    func stop()
    func requestSignal()
    /// Drops the link at once. Nothing can be restored after this.
    func disconnect()
}

final class RingLiveSession: LiveSession {
    private let transport: BLETransport
    private let session: RingSession
    private var pump: Task<Void, Never>?
    var onSignal: ((Int) -> Void)? {
        didSet { transport.onRSSI = onSignal }
    }

    init(preferred: UUID?) {
        transport = BLETransport(preferredPeripheralID: preferred, excludedPeripheralIDs: [], background: false)
        session = RingSession(writer: RingWriter(transport))
    }
    func connect() async throws {
        try await transport.connect()
        let (frames, session) = (transport.notifications, session)
        pump = Task {
            for await frame in frames { session.pushFrame(data: frame) }
            session.cancel(reason: "transport closed")
        }
    }
    func run(key: String, mode: LiveMode, pending: [RingRestore], listener: LiveListener) async throws -> LiveReport {
        try await session.live(keyHex: key, mode: mode, limitSeconds: UInt32(LiveClock.limit),
                               pending: pending, listener: listener)
    }
    func drain() async throws -> UInt32 { try await session.drainLive(dbPath: DB.url.path) }
    func extend() -> Bool { session.extendLive() }
    func stop() { session.stopLive() }
    func requestSignal() { transport.requestRSSI() }
    func disconnect() {
        session.cancel(reason: "disconnected")
        transport.disconnect()
        pump?.cancel()
    }
}

/// Hands core callbacks to the main queue in order. The saved setting is written at once,
/// because the core changes the ring as soon as `saveRestore` returns.
final class LiveBridge: LiveListener, @unchecked Sendable {
    private let pending: PendingRestores
    private let handle: @MainActor (LiveEvent) -> Void
    init(pending: PendingRestores, handle: @escaping @MainActor (LiveEvent) -> Void) {
        self.pending = pending
        self.handle = handle
    }
    func onEvent(event: LiveEvent) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.handle(event) } }
    }
    func saveRestore(restore: RingRestore) -> Bool { pending.save(restore) }
    func restoreRemaining(remaining: RingRestore) { pending.update(remaining) }
}

@MainActor
final class RingLive: ObservableObject {
    static let shared = RingLive(.live)

    struct Dependencies {
        var link: RingLink
        var pending: PendingRestores
        var makeSession: @MainActor () -> LiveSession
        var key: @MainActor () -> String?
        var available: @MainActor () -> Bool
        var knownSerial: @MainActor () -> String?
        var record: @MainActor (_ trigger: SyncTrigger, _ battery: LiveBattery?, _ readAt: Date, _ serial: String?,
                                _ ok: Bool, _ events: Int) async -> Void
        var latest: @MainActor (_ serial: String) async -> LatestRecorded
        /// The ring's blood oxygen mode, when the ring's state was read.
        var oxygen: @MainActor (OxygenMode) -> Void = { _ in }
        /// How often the ring's new history is saved while streaming.
        var drainEvery: Duration = .seconds(60)
        /// How long the ring gets to confirm its old setting before the link is dropped.
        var stopLimit: Duration = .seconds(20)
        /// The same when the user leaves while a lost session is being restored.
        var leaveLimit: Duration = .seconds(5)

        @MainActor static var live: Dependencies {
            Dependencies(
                link: .shared, pending: PendingRestores(),
                makeSession: { RingLiveSession(preferred: RingSync.shared.preferredPeripheralID) },
                key: { Keychain.loadKey() },
                available: { WorkCoordinator.shared.available },
                knownSerial: { RingSync.shared.knownSerial },
                record: { trigger, battery, readAt, serial, ok, events in
                    await BatteryMonitor.shared.record(trigger: trigger, live: battery, readAt: readAt, serial: serial,
                                                       dbPath: DB.url.path, syncOK: ok, eventsPulled: events)
                },
                latest: { serial in
                    await Task.detached(priority: .utility) {
                        latestRecorded(dbPath: DB.readPath(), serial: serial, nowUnix: Date().timeIntervalSince1970)
                    }.value
                },
                oxygen: { OvernightOxygen.shared.ringReported($0) })
        }
    }

    enum Phase: Equatable { case idle, connecting, reading, streaming, stopping }
    struct Beat: Equatable { let bpm: Int; let ibi: Int; let at: Date }
    struct Motion: Equatable { let x, y, z: Int; let spread: Double; let at: Date }

    @Published private(set) var phase = Phase.idle
    /// True while the connection is only putting a lost session's setting back.
    @Published private(set) var restoring = false
    /// True when the current connection streams, or will once it is ready.
    @Published private(set) var streamWanted = false
    @Published private(set) var startQueued = false
    @Published private(set) var clock: LiveClock?
    @Published private(set) var message: String?
    @Published private(set) var beat: Beat?
    @Published private(set) var rejectedBeatAt: Date?
    /// When the ring accepted the heart-rate stream, and when it last sent any beat.
    @Published private(set) var acceptedAt: Date?
    @Published private(set) var beatFrameAt: Date?
    @Published private(set) var motion: Motion?
    @Published private(set) var battery: LiveBattery?
    @Published private(set) var batteryAt: Date?
    @Published private(set) var signal: Int?
    @Published private(set) var unavailable: [LiveStream: String] = [:]
    @Published private(set) var info: RingInfo?
    @Published private(set) var infoAt: Date?
    @Published private(set) var recorded: LatestRecorded?

    private let deps: Dependencies
    private var session: LiveSession?
    private var stopRequested = false
    /// Nothing connects for a screen that is gone.
    private var visible = true
    private var pulled = 0
    private var startRow: Task<Void, Never>?
    private var drains: Task<Void, Never>?
    private var signals: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var releaseAssertion: (@MainActor () -> Void)?
    private var observers: [NSObjectProtocol] = []

    init(_ deps: Dependencies) {
        self.deps = deps
        for name in [UIApplication.didEnterBackgroundNotification,
                     UIApplication.protectedDataWillBecomeUnavailableNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // Not deferred: iOS may suspend the app as soon as this returns.
                MainActor.assumeIsolated { self?.stop() }
            })
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    // ── actions ──

    func opened() { visible = true }
    func closed() {
        visible = false
        stop()
    }

    /// Read the ring's state once, and save its new history.
    func refresh() async {
        await reloadRecorded()
        await connect(stream: false)
    }

    /// Start streaming. A connection that is still being made is used for it; one that is
    /// already reading the ring's state is ended first.
    func start() async {
        if restoring {
            message = "Your ring is being put back to normal first. Start live again in a moment."
            return
        }
        if phase != .idle {
            guard !streamWanted, !stopRequested else { return }
            if phase == .connecting { streamWanted = true }
            else {
                startQueued = true
                session?.stop()
            }
            return
        }
        await connect(stream: true)
    }

    func keepGoing() {
        guard phase == .streaming, session?.extend() == true else { return }
        clock?.extend(now: Date())
    }

    /// Stop and restore the ring.
    func stop() {
        startQueued = false
        guard phase != .idle, !stopRequested else { return }
        stopRequested = true
        holdAssertion()
        guard phase != .connecting else {
            session?.disconnect()   // nothing was sent yet
            return
        }
        // A restore-only connection is doing what a stop would do, so it may finish.
        if !restoring {
            phase = .stopping
            session?.stop()
        }
        watchdog = Task { [limit = restoring ? deps.leaveLimit : deps.stopLimit, weak session] in
            do { try await Task.sleep(for: limit) } catch { return }
            dlog("live", "the ring did not confirm the stop in time; dropping the link")
            session?.disconnect()
        }
    }

    // ── one connection ──

    private func connect(stream: Bool) async {
        guard phase == .idle, visible, !Task.isCancelled else { return }
        guard let key = deps.key() else { message = "Pair your ring to use live mode."; return }
        guard deps.available() else { return }
        guard deps.link.claim(.live) else {
            message = deps.link.busyText
            return
        }
        // Its own task: the screen's task is cancelled when it closes, and the ring must
        // still be restored then.
        await Task {
            await self.perform(key: key, stream: stream)
            // Held until the battery rows are written, so a sync cannot write in between.
            self.deps.link.release(.live)
            self.releaseAssertion?()
            self.releaseAssertion = nil
        }.value
    }

    private func perform(key: String, stream: Bool) async {
        message = nil
        await run(key: key, stream: stream)
        if startQueued, deps.available() { await run(key: key, stream: true) }
        startQueued = false
        guard streamWanted, let serial, deps.pending.has(serial) else { return }
        // The link died before the ring confirmed. Try once now; otherwise the next
        // connection of any kind restores it.
        if deps.available(), visible {
            let reason = message
            restoring = true
            await run(key: key, stream: false)
            restoring = false
            message = reason
            if !deps.pending.has(serial) {
                await deps.record(.liveRestore, battery, batteryAt ?? Date(), serial, true, 0)
            }
        }
        if deps.pending.has(serial) {
            message = "Live mode ended, but the ring has not confirmed that it is back to normal. The next sync puts it back."
        }
    }

    private func run(key: String, stream: Bool) async {
        let session = deps.makeSession()
        self.session = session
        streamWanted = stream
        startQueued = false
        stopRequested = false
        phase = .connecting
        pulled = 0
        session.onSignal = { [weak self] value in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.signal = value } }
        }
        var report: LiveReport?
        do {
            try await session.connect()
            if !stopRequested {
                phase = .reading
                if streamWanted {
                    beat = nil; rejectedBeatAt = nil; motion = nil; unavailable = [:]
                    acceptedAt = nil; beatFrameAt = nil
                }
                let mode: LiveMode = restoring ? .restore : streamWanted ? .stream : .info
                let bridge = LiveBridge(pending: deps.pending) { [weak self, weak session] event in
                    guard let self, let session, self.session === session else { return }
                    self.receive(event)
                }
                dlog("live", "connected; mode=\(mode) pendingRestores=\(deps.pending.all().count)")
                report = try await session.run(key: key, mode: mode, pending: deps.pending.all(), listener: bridge)
                if mode == .info, report?.end == .done { _ = await drainOnce(session) }
                if report?.end == .timeLimit { message = "Live mode stopped after 5 minutes to save ring battery." }
                if report?.end == .refused {
                    message = "Live mode did not start: this app could not save your ring’s current heart-rate setting, or does not know it. Nothing was changed."
                }
            }
        } catch {
            dlog("live", "ended: \(error)")
            if !stopRequested { message = Self.explain(error) }
        }
        holdAssertion()
        phase = .stopping
        clock = nil
        // The ring's link is freed before anything slow: the core has ended by now, and
        // reading the database can take a while.
        session.stop()
        signals?.cancel()
        drains?.cancel()
        watchdog?.cancel()
        session.disconnect()
        await drains?.value
        drains = nil
        if pulled > 0 { await reloadRecorded() }
        if let row = startRow {
            startRow = nil
            IdleTimerLock.release("ring-live")
            // The start row is completed in place, so it has to be finished first.
            await row.value
            let ok = report?.restored == true
            dlog("live", "stream ended; restored=\(ok) events=\(pulled)")
            await deps.record(.liveStop, battery, batteryAt ?? Date(), serial, ok, pulled)
        }
        self.session = nil
        signal = nil
        phase = .idle
    }

    private var serial: String? { info?.serial ?? deps.knownSerial() }

    private func receive(_ event: LiveEvent) {
        let now = Date()
        switch event {
        case .battery(let reading):
            battery = reading
            batteryAt = now
        case .info(let ring):
            info = ring
            infoAt = now
            if let mode = ring.oxygenMode { deps.oxygen(mode) }
        case .streaming:
            if phase == .reading { streamingBegan(now) }
        case .stopping:
            phase = .stopping
            clock = nil
        case .beat(let ibi, let bpm):
            beatFrameAt = now
            if let bpm {
                beat = Beat(bpm: Int(bpm), ibi: Int(ibi), at: now)
                unavailable[.heartRate] = nil
            } else {
                rejectedBeatAt = now
            }
        case .motion(let x, let y, let z, let spread):
            motion = Motion(x: Int(x), y: Int(y), z: Int(z), spread: spread, at: now)
        case .streamStarted(let stream):
            unavailable[stream] = nil
            if stream == .heartRate { acceptedAt = now }
        case .streamUnavailable(let stream, let reason):
            unavailable[stream] = reason
            dlog("live", "\(stream) unavailable: \(reason)")
        }
    }

    private func streamingBegan(_ now: Date) {
        guard let session else { return }
        phase = .streaming
        clock = LiveClock(now: now)
        IdleTimerLock.acquire("ring-live")
        let (battery, readAt, serial) = (battery, batteryAt ?? now, serial)
        startRow = Task { [deps] in await deps.record(.liveStart, battery, readAt, serial, true, 0) }
        drains = Task { [weak self, deps] in
            // Not at the start, where it would compete with the stream. A failed drain asks
            // for the same history again, so each failure doubles the wait.
            var wait = deps.drainEvery
            while true {
                do { try await Task.sleep(for: wait) } catch { return }
                guard let self else { return }
                wait = await self.drainOnce(session) ? deps.drainEvery : wait * 2
                if Task.isCancelled { return }
                await self.reloadRecorded()
            }
        }
        signals = Task {
            while !Task.isCancelled {
                session.requestSignal()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    /// Save the ring's new history. False when the ring did not deliver it. Skipped while
    /// an analysis or export holds the database.
    private func drainOnce(_ session: LiveSession) async -> Bool {
        guard await WorkGate.shared.tryAcquire() else { return true }
        var delivered = true
        do { pulled += Int(try await session.drain()) }
        catch {
            dlog("live", "history not saved this time: \(error)")
            delivered = false
        }
        await WorkGate.shared.release()
        return delivered
    }

    func reloadRecorded() async {
        guard let serial else { return }
        recorded = await deps.latest(serial)
    }

    private func holdAssertion() {
        if releaseAssertion == nil { releaseAssertion = BatteryMonitor.backgroundAssertion() }
    }

    static func explain(_ error: Error) -> String {
        switch error {
        case BLEError.poweredOff:
            return "Bluetooth is unavailable. Check Bluetooth and app permissions in Settings."
        case BLEError.ringNotAdvertising, BLEError.timedOut:
            return "Your ring wasn’t found. Keep it close, or place it on its charger, and disconnect it from other phones."
        case SyncError.Interrupted:
            return "The connection to your ring was lost."
        default:
            return String(describing: error).lowercased().contains("ring rejected auth")
                ? "Your ring did not accept the saved key. Sync once in Your ring to check it."
                : "Live mode could not talk to your ring. Try again."
        }
    }
}
