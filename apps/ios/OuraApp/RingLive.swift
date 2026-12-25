import SwiftUI
import UIKit

// Live mode: an opt-in stream of heart rate and motion, plus the ring's own state and the
// newest recorded values. The commands and the restore logic are in crates/oura-core/src/live.rs.

/// The ring takes one connection. Whoever cannot claim it gives up, so a sync and live
/// mode never wait for each other.
@MainActor
final class RingLink {
    static let shared = RingLink()
    enum User { case sync, live }
    private(set) var user: User?

    func claim(_ new: User) -> Bool {
        guard user == nil else { return false }
        user = new
        return true
    }
    func release(_ old: User) {
        if user == old { user = nil }
    }
}

/// The ring's heart-rate setting from before live mode, kept until the ring confirms it is
/// back. It survives a lost link or a killed app; the next connection restores it.
struct PendingRestore {
    static let key = "live.pending-restore"
    var defaults = UserDefaults.standard

    func load() -> HeartRateBaseline? {
        guard let saved = defaults.dictionary(forKey: Self.key), let serial = saved["serial"] as? String,
              let mode = (saved["mode"] as? Int).flatMap(UInt8.init(exactly:)),
              let subscription = (saved["subscription"] as? Int).flatMap(UInt8.init(exactly:)) else { return nil }
        return HeartRateBaseline(serial: serial, mode: mode, subscription: subscription)
    }
    func save(_ baseline: HeartRateBaseline) -> Bool {
        defaults.set(["serial": baseline.serial, "mode": Int(baseline.mode),
                      "subscription": Int(baseline.subscription)], forKey: Self.key)
        return load() == baseline
    }
    func clear() { defaults.removeObject(forKey: Self.key) }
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
    func run(key: String, stream: Bool, pending: HeartRateBaseline?, listener: LiveListener) async throws -> LiveReport
    func drain() async throws -> UInt32
    func extend()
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
    func run(key: String, stream: Bool, pending: HeartRateBaseline?, listener: LiveListener) async throws -> LiveReport {
        try await session.live(keyHex: key, stream: stream, limitSeconds: UInt32(LiveClock.limit),
                               pending: pending, listener: listener)
    }
    func drain() async throws -> UInt32 { try await session.drainLive(dbPath: DB.url.path) }
    func extend() { session.extendLive() }
    func stop() { session.stopLive() }
    func requestSignal() { transport.requestRSSI() }
    func disconnect() {
        session.cancel(reason: "disconnected")
        transport.disconnect()
        pump?.cancel()
    }
}

/// Hands core callbacks to the main queue in order. The saved setting is written at once,
/// because the core changes the ring as soon as `saveBaseline` returns.
final class LiveBridge: LiveListener, @unchecked Sendable {
    private let pending: PendingRestore
    private let handle: @MainActor (LiveEvent) -> Void
    init(pending: PendingRestore, handle: @escaping @MainActor (LiveEvent) -> Void) {
        self.pending = pending
        self.handle = handle
    }
    func onEvent(event: LiveEvent) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.handle(event) } }
    }
    func saveBaseline(baseline: HeartRateBaseline) -> Bool { pending.save(baseline) }
    func baselineRestored() { pending.clear() }
}

@MainActor
final class RingLive: ObservableObject {
    static let shared = RingLive(.live)

    struct Dependencies {
        var link: RingLink
        var pending: PendingRestore
        var makeSession: @MainActor () -> LiveSession
        var key: @MainActor () -> String?
        var available: @MainActor () -> Bool
        var knownSerial: @MainActor () -> String?
        var record: @MainActor (_ trigger: SyncTrigger, _ battery: LiveBattery?, _ readAt: Date, _ serial: String?,
                                _ ok: Bool, _ events: Int) async -> Void
        var latest: @MainActor (_ serial: String) async -> LatestRecorded
        /// How often the ring's new history is saved while streaming.
        var drainEvery: Duration = .seconds(60)
        /// How long the ring gets to confirm its old setting before the link is dropped.
        var stopLimit: Duration = .seconds(20)

        @MainActor static var live: Dependencies {
            Dependencies(
                link: .shared, pending: PendingRestore(),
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
                })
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
                MainActor.assumeIsolated { self?.stop(background: true) }
            })
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    // ── actions ──

    /// Read the ring's state once, and save its new history.
    func refresh() async {
        await reloadRecorded()
        await connect(stream: false)
    }

    /// Start streaming. A connection that is still being made is used for it; one that is
    /// already reading the ring's state is ended first.
    func start() async {
        if phase != .idle {
            guard !streamWanted, !stopRequested else { return }
            if phase == .connecting, !restoring { streamWanted = true }
            else {
                startQueued = true
                if !restoring { session?.stop() }
            }
            return
        }
        await connect(stream: true)
    }

    func keepGoing() {
        guard phase == .streaming, clock != nil else { return }
        clock?.extend(now: Date())
        session?.extend()
    }

    /// Stop and restore the ring. `background` also gives up on restoring a lost session,
    /// which the next connection repeats.
    func stop(background: Bool = false) {
        startQueued = false
        guard phase != .idle, !stopRequested, !restoring || background else { return }
        stopRequested = true
        holdAssertion()
        guard phase != .connecting else {
            session?.disconnect()   // nothing was sent yet
            return
        }
        phase = .stopping
        session?.stop()
        watchdog = Task { [deps, weak session] in
            do { try await Task.sleep(for: deps.stopLimit) } catch { return }
            dlog("live", "the ring did not confirm the stop in time; dropping the link")
            session?.disconnect()
        }
    }

    // ── one connection ──

    private func connect(stream: Bool) async {
        guard phase == .idle else { return }
        guard let key = deps.key() else { message = "Pair your ring to use live mode."; return }
        guard deps.available() else { return }
        guard deps.link.claim(.live) else {
            message = "A sync is using the ring. Try again when it finishes."
            return
        }
        // Held until the battery rows are written, so a sync cannot write in between.
        defer {
            deps.link.release(.live)
            releaseAssertion?()
            releaseAssertion = nil
        }
        message = nil
        await run(key: key, stream: stream)
        if startQueued, deps.available() {
            startQueued = false
            await run(key: key, stream: true)
        }
        startQueued = false
        guard streamWanted, deps.pending.load() != nil else { return }
        // The link died before the ring confirmed. Try once now; otherwise the next
        // connection of any kind restores it.
        if deps.available() {
            let reason = message
            restoring = true
            await run(key: key, stream: false)
            restoring = false
            startQueued = false
            message = reason
        }
        if deps.pending.load() != nil {
            message = "Live mode ended, but the ring has not confirmed its normal heart-rate setting. The next sync puts it back."
        }
    }

    private func run(key: String, stream: Bool) async {
        let session = deps.makeSession()
        self.session = session
        streamWanted = stream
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
                if streamWanted { beat = nil; rejectedBeatAt = nil; motion = nil; unavailable = [:] }
                session.requestSignal()
                let bridge = LiveBridge(pending: deps.pending) { [weak self, weak session] event in
                    guard let self, let session, self.session === session else { return }
                    self.receive(event)
                }
                dlog("live", "connected; stream=\(streamWanted) pendingRestore=\(deps.pending.load() != nil)")
                report = try await session.run(key: key, stream: streamWanted, pending: deps.pending.load(),
                                               listener: bridge)
                if report?.end == .infoOnly { await drainOnce(session) }
                if report?.end == .timeLimit {
                    message = "Live mode stopped after 5 minutes to save ring battery."
                }
            }
        } catch {
            dlog("live", "ended: \(error)")
            if !stopRequested { message = Self.explain(error) }
        }
        holdAssertion()
        phase = .stopping
        clock = nil
        // Ends a drain that is still running after a time limit or a lost link.
        session.stop()
        signals?.cancel()
        drains?.cancel()
        await drains?.value
        drains = nil
        watchdog?.cancel()
        session.disconnect()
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
            if streamWanted, phase == .reading { streamingBegan(now) }
        case .beat(let ibi, let bpm):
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
            while !Task.isCancelled {
                await self?.drainOnce(session)
                do { try await Task.sleep(for: deps.drainEvery) } catch { return }
            }
        }
        signals = Task {
            while !Task.isCancelled {
                session.requestSignal()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    /// Save the ring's new history. Skipped while an analysis or export holds the database.
    private func drainOnce(_ session: LiveSession) async {
        if await WorkGate.shared.tryAcquire() {
            do { pulled += Int(try await session.drain()) }
            catch { dlog("live", "history not saved this time: \(error)") }
            await WorkGate.shared.release()
        }
        await reloadRecorded()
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
            return String(describing: error).lowercased().contains("auth")
                ? "Your ring did not accept the saved key. Sync once in Your ring to check it."
                : "Live mode could not talk to your ring. Try again."
        }
    }
}
