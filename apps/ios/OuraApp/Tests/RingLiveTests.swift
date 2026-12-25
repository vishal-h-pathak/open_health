import UIKit
import XCTest
@testable import OuraApp

/// Stands in for the ring: `run` waits until the test, or `stop`, ends it.
private final class FakeSession: LiveSession {
    var onSignal: ((Int) -> Void)?
    var connectError: Error?
    var connectDelay = Duration.zero
    var runError: Error?
    /// The ring confirms its old setting when a stream ends.
    var confirmsRestore = true
    /// The link stays silent after `stop`, so only `disconnect` ends `run`.
    var ignoresStop = false
    private(set) var log: [String] = []
    private(set) var pendingSeen: [RingRestore] = []
    private(set) var listener: LiveListener?
    /// `run` waits even when it is not streaming.
    var holds = false
    var refuses = false
    var drainError: Error?
    var extends = true
    static let changed = RingRestore(serial: "S1", heartRate: HeartRateSetting(mode: 1, subscription: 0), accelerometer: true)
    private var ended: CheckedContinuation<LiveEnd?, Never>?
    private var early = false

    static let info = RingInfo(serial: "S1", hardware: "BLB_04", firmware: "3.4.3", apiVersion: nil, bootloader: nil,
                               capabilities: [RingCapability(name: "Daytime heart rate", version: 1)],
                               features: [RingFeature(name: "Daytime heart rate", mode: "automatic", state: "idle",
                                                      subscribed: false)],
                               cachedBpm: 61, cachedSpo2: nil, oxygenMode: .off)

    func connect() async throws {
        log.append("connect")
        try await Task.sleep(for: connectDelay)
        if let connectError { throw connectError }
    }
    func run(key: String, mode: LiveMode, pending: [RingRestore], listener: LiveListener) async throws -> LiveReport {
        log.append("\(mode)")
        self.listener = listener
        pendingSeen = pending
        let clean = RingRestore(serial: "S1", heartRate: nil, accelerometer: false)
        if !pending.isEmpty, confirmsRestore { listener.restoreRemaining(remaining: clean) }
        listener.onEvent(event: .battery(battery: LiveBattery(percent: 57, chargingProgress: 0, chargingRecommended: 0)))
        if mode == .restore, !holds { return LiveReport(end: .done, restored: confirmsRestore) }
        if mode != .restore { listener.onEvent(event: .info(info: Self.info)) }
        if let runError { throw runError }
        if mode == .info, !holds { return LiveReport(end: .done, restored: true) }
        if refuses { return LiveReport(end: .refused, restored: true) }
        if mode == .stream {
            XCTAssertTrue(listener.saveRestore(restore: Self.changed))
            listener.onEvent(event: .streaming)
            listener.onEvent(event: .streamStarted(stream: .heartRate))
            listener.onEvent(event: .beat(ibiMs: 1000, bpm: 60))
            listener.onEvent(event: .motion(x: 1, y: 2, z: 1000, spreadPercent: 1))
        }
        let end = early ? .stopped : await withCheckedContinuation { ended = $0 }
        guard let end else { throw SyncError.Interrupted(reason: "disconnected") }
        if confirmsRestore { listener.restoreRemaining(remaining: clean) }
        return LiveReport(end: end, restored: confirmsRestore)
    }
    func finish(_ end: LiveEnd?) { ended?.resume(returning: end); ended = nil }
    func drain() async throws -> UInt32 {
        log.append("drain")
        if let drainError { throw drainError }
        return 3
    }
    func extend() -> Bool { log.append("extend"); return extends }
    func stop() {
        log.append("stop")
        if ignoresStop { return }
        if ended == nil { early = true }
        finish(.stopped)
    }
    func requestSignal() {}
    func disconnect() { log.append("disconnect"); onDisconnect(); finish(nil) }
    var onDisconnect: () -> Void = {}
}

@MainActor
final class RingLiveTests: XCTestCase {
    private var link = RingLink()
    private var pending = PendingRestores()
    private var sessions: [FakeSession] = []
    private var made: [FakeSession] = []
    private var rows: [(trigger: SyncTrigger, percent: Int?, ok: Bool, events: Int)] = []
    private var available = true
    private var oxygen: [OxygenMode] = []
    /// Ring and database steps, in order.
    private var order: [String] = []
    private var drainEvery = Duration.milliseconds(20)
    private let suite = "ring-live-tests"

    override func setUp() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        link = RingLink()
        pending = PendingRestores(defaults: UserDefaults(suiteName: suite)!)
        sessions = []; made = []; rows = []; available = true; order = []
        drainEvery = .milliseconds(20)
    }

    private func makeLive(_ sessions: FakeSession..., key: String? = "k") -> RingLive {
        self.sessions = sessions
        return RingLive(.init(
            link: link, pending: pending,
            makeSession: {
                let next = self.sessions.isEmpty ? FakeSession() : self.sessions.removeFirst()
                self.made.append(next)
                return next
            },
            key: { key }, available: { self.available }, knownSerial: { "S1" },
            record: { trigger, battery, _, _, ok, events in
                self.rows.append((trigger, battery.map { Int($0.percent) }, ok, events))
            },
            latest: { _ in
                self.order.append("latest")
                return LatestRecorded(skinTempC: nil, beats: nil, wear: nil, state: nil, motionSeconds: nil,
                               spo2Percent: nil, spo2Estimated: false, lastHour: [])
            },
            oxygen: { self.oxygen.append($0) },
            drainEvery: drainEvery, stopLimit: .milliseconds(100), leaveLimit: .milliseconds(100)))
    }

    private func wait(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what)
    }

    /// Starts streaming and returns the task that ends with the connection.
    private func stream(_ live: RingLive) async -> Task<Void, Never> {
        let task = Task { await live.start() }
        await wait("streaming with a drain") { live.phase == .streaming && live.beat != nil && self.made.last!.log.contains("drain") }
        return task
    }

    func testStopRestoresAndWritesBothBatteryRows() async {
        let ring = FakeSession()
        let live = makeLive(ring)
        let task = await stream(live)
        XCTAssertEqual(link.user, .live)
        XCTAssertEqual(live.beat?.bpm, 60)
        XCTAssertTrue(pending.has("S1"), "saved while the ring is changed")
        live.stop()
        await task.value
        XCTAssertEqual(live.phase, .idle)
        XCTAssertNil(live.clock)
        XCTAssertFalse(pending.has("S1"))
        XCTAssertNil(link.user)
        XCTAssertEqual(ring.log.filter { $0 == "disconnect" }.count, 1)
        XCTAssertEqual(rows.map(\.trigger), [.liveStart, .liveStop])
        XCTAssertEqual(rows.map(\.percent), [57, 57])
        XCTAssertEqual(rows.last?.ok, true)
        XCTAssertEqual(rows.last?.events, 3)
    }

    func testBatteryRowsHaveTheirOwnTriggers() {
        XCTAssertEqual(SyncTrigger.liveStart.rawValue, "live_start")
        XCTAssertEqual(SyncTrigger.liveStop.rawValue, "live_stop")
        XCTAssertEqual(SyncTrigger.liveRestore.rawValue, "live_restore")
    }

    func testBackgroundingStopsTheStream() async {
        let live = makeLive(FakeSession())
        let task = await stream(live)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(live.phase, .stopping, "requested before iOS can suspend the app")
        await task.value
        XCTAssertEqual(rows.map(\.trigger), [.liveStart, .liveStop])
    }

    func testTimeLimitEndsTheStreamAndSaysSo() async {
        let ring = FakeSession()
        let live = makeLive(ring)
        let task = await stream(live)
        ring.finish(.timeLimit)
        await task.value
        XCTAssertEqual(live.message, "Live mode stopped after 5 minutes to save ring battery.")
        XCTAssertFalse(pending.has("S1"))
    }

    func testClockOffersMoreInTheLastMinuteAndRestarts() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = LiveClock(now: now)
        XCTAssertEqual(clock.text(now: now), "5:00")
        XCTAssertFalse(clock.offersMore(now: now.addingTimeInterval(239)))
        XCTAssertTrue(clock.offersMore(now: now.addingTimeInterval(240)))
        XCTAssertEqual(clock.text(now: now.addingTimeInterval(290.5)), "0:10")
        XCTAssertEqual(clock.remaining(now: now.addingTimeInterval(400)), 0)
        clock.extend(now: now.addingTimeInterval(270))
        XCTAssertEqual(clock.text(now: now.addingTimeInterval(270)), "5:00")
    }

    func testKeepGoingExtendsTheRingSession() async {
        let ring = FakeSession()
        let live = makeLive(ring)
        let task = await stream(live)
        live.keepGoing()
        XCTAssertTrue(ring.log.contains("extend"))
        live.stop()
        await task.value
        live.keepGoing()
        XCTAssertEqual(ring.log.filter { $0 == "extend" }.count, 1)
    }

    func testLiveAndSyncExcludeEachOther() async {
        XCTAssertTrue(link.claim(.sync))
        let live = makeLive()
        await live.start()
        XCTAssertTrue(made.isEmpty)
        XCTAssertEqual(live.message, "A sync is using the ring. Try again when it finishes.")
        link.release(.live)
        XCTAssertEqual(link.user, .sync, "only its owner releases the ring")
        link.release(.sync)
        XCTAssertTrue(link.claim(.live))
        XCTAssertFalse(link.claim(.sync))
    }

    func testSyncIsSkippedWhileLiveModeHoldsTheRing() async {
        XCTAssertTrue(RingLink.shared.claim(.live))
        defer { RingLink.shared.release(.live) }
        // A background request needs a saved ring; without one it is refused earlier.
        let name = "ring.peripheral-uuid"
        let saved = UserDefaults.standard.string(forKey: name)
        UserDefaults.standard.set(UUID().uuidString, forKey: name)
        defer { UserDefaults.standard.set(saved, forKey: name) }
        let report = await RingSync.shared.run(keyHex: String(repeating: "a", count: 32), source: .background)
        XCTAssertNil(report)
        XCTAssertFalse(RingSync.shared.busy)
        XCTAssertEqual(RingLink.shared.user, .live)
    }

    func testALostLinkReconnectsOnceToRestoreTheRing() async {
        let lost = FakeSession(), second = FakeSession()
        let live = makeLive(lost, second)
        let task = await stream(live)
        lost.finish(nil)
        await task.value
        XCTAssertEqual(second.pendingSeen, [FakeSession.changed])
        XCTAssertEqual(second.log.prefix(2), ["connect", "restore"])
        XCTAssertFalse(second.log.contains("drain"), "it only restores")
        XCTAssertFalse(pending.has("S1"))
        XCTAssertEqual(live.message, "The connection to your ring was lost.")
        XCTAssertEqual(rows.map(\.trigger), [.liveStart, .liveStop, .liveRestore])
        XCTAssertEqual(rows.map(\.ok), [true, false, true])
    }

    func testAnUnrestoredRingStaysPendingForTheNextSync() async {
        let lost = FakeSession(), unreachable = FakeSession()
        unreachable.connectError = BLEError.ringNotAdvertising(otherDevices: 0)
        let live = makeLive(lost, unreachable)
        let task = await stream(live)
        lost.finish(nil)
        await task.value
        XCTAssertEqual(made.count, 2)
        XCTAssertTrue(pending.has("S1"))
        XCTAssertTrue(live.message?.contains("The next sync puts it back") == true)
        XCTAssertEqual(rows.map(\.trigger), [.liveStart, .liveStop], "no restore row without a restore")
        XCTAssertNil(link.user)
    }

    func testASilentRingIsDroppedAfterTheStopLimit() async {
        let silent = FakeSession()
        silent.ignoresStop = true
        let live = makeLive(silent)
        let task = await stream(live)
        available = false
        live.stop()
        await task.value
        XCTAssertEqual(live.phase, .idle)
        XCTAssertTrue(pending.has("S1"), "kept for the next connection")
        XCTAssertEqual(rows.last?.ok, false)
    }

    func testOpeningReadsTheRingWithoutStreamingOrBatteryRows() async {
        let live = makeLive(FakeSession())
        await live.refresh()
        XCTAssertEqual(live.info?.firmware, "3.4.3")
        XCTAssertEqual(oxygen, [.off])
        XCTAssertEqual(made.first?.log.prefix(3), ["connect", "info", "drain"])
        XCTAssertTrue(rows.isEmpty)
        XCTAssertFalse(pending.has("S1"))
    }

    func testStartWhileConnectingUsesThatConnection() async {
        let ring = FakeSession()
        ring.connectDelay = .milliseconds(50)
        let live = makeLive(ring)
        let opening = Task { await live.refresh() }
        await wait("connecting") { live.phase == .connecting }
        await live.start()
        await wait("streaming") { live.phase == .streaming }
        XCTAssertEqual(made.count, 1)
        live.stop()
        await opening.value
        XCTAssertFalse(pending.has("S1"))
    }

    func testLeavingWhileConnectingSendsNothing() async {
        let ring = FakeSession()
        ring.connectDelay = .milliseconds(50)
        let live = makeLive(ring)
        let opening = Task { await live.start() }
        await wait("connecting") { live.phase == .connecting }
        live.stop()
        await opening.value
        XCTAssertFalse(ring.log.contains("stream"))
        XCTAssertTrue(rows.isEmpty)
        XCTAssertNil(live.message)
        XCTAssertNil(link.user)
    }

    func testUnpairedRingNeverConnects() async {
        let live = makeLive(key: nil)
        await live.start()
        XCTAssertTrue(made.isEmpty)
        XCTAssertNil(link.user)
        XCTAssertEqual(live.message, "Pair your ring to use live mode.")
    }

    // ── leaving, recovery and ordering ──

    func testStartDuringRecoveryExplainsAndLeavingEndsIt() async {
        let lost = FakeSession(), second = FakeSession()
        second.holds = true
        second.confirmsRestore = false
        let live = makeLive(lost, second)
        let task = await stream(live)
        lost.finish(nil)
        await wait("restoring") { live.restoring && live.phase == .reading }
        await live.start()
        XCTAssertTrue(live.message?.contains("put back to normal first") == true)
        XCTAssertFalse(live.startQueued)
        live.closed()
        XCTAssertFalse(second.log.contains("stop"), "a restore under way may finish")
        await task.value
        XCTAssertEqual(live.phase, .idle, "but only for a moment")
        XCTAssertTrue(pending.has("S1"))
    }

    func testLeavingCancelsTheScanOfARecovery() async {
        let lost = FakeSession(), second = FakeSession()
        second.connectDelay = .milliseconds(80)
        let live = makeLive(lost, second)
        let task = await stream(live)
        lost.finish(nil)
        await wait("scanning again") { live.restoring && live.phase == .connecting }
        live.closed()
        XCTAssertTrue(second.log.contains("disconnect"))
        await task.value
        XCTAssertFalse(second.log.contains("restore"))
    }

    func testNothingConnectsForAScreenThatIsGone() async {
        let live = makeLive(FakeSession())
        live.closed()
        await live.refresh()
        XCTAssertTrue(made.isEmpty)
        live.opened()
        let cancelled = Task { await live.refresh() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertTrue(made.isEmpty)
        await live.refresh()
        XCTAssertEqual(made.count, 1)
    }

    func testClosingTheScreensTaskStillRestoresTheRing() async {
        let ring = FakeSession()
        ring.connectDelay = .milliseconds(30)
        let live = makeLive(ring)
        // Start tapped while the screen's own task is still connecting.
        let screen = Task { await live.refresh() }
        await wait("connecting") { live.phase == .connecting }
        await live.start()
        await wait("streaming") { live.phase == .streaming }
        screen.cancel()
        live.closed()
        await screen.value
        XCTAssertFalse(pending.has("S1"))
        XCTAssertEqual(rows.map(\.ok), [true, true])
    }

    func testTheLinkIsFreedBeforeTheDatabaseIsRead() async {
        let ring = FakeSession()
        ring.onDisconnect = { self.order.append("disconnect") }
        let live = makeLive(ring)
        await live.refresh()
        XCTAssertEqual(order, ["latest", "disconnect", "latest"])
    }

    func testDrainsWaitAndBackOffAfterAFailure() async throws {
        drainEvery = .milliseconds(100)
        let ring = FakeSession()
        ring.drainError = SyncError.Failed("the ring's history took too long")
        let live = makeLive(ring)
        let task = Task { await live.start() }
        await wait("streaming") { live.phase == .streaming }
        XCTAssertFalse(ring.log.contains("drain"), "none at the start")
        // Tries at 0.1 s and 0.3 s, then not before 0.7 s. Without backing off: six or more.
        try await Task.sleep(for: .milliseconds(600))
        let tries = ring.log.filter { $0 == "drain" }.count
        XCTAssertTrue((1...2).contains(tries), "\(tries)")
        live.stop()
        await task.value
    }

    func testKeepGoingIsRefusedOnceTheRingIsBeingRestored() async {
        let ring = FakeSession()
        let live = makeLive(ring)
        let task = await stream(live)
        let clock = live.clock
        // The core is over its limit, but its event has not arrived yet.
        ring.extends = false
        live.keepGoing()
        XCTAssertEqual(live.clock, clock)
        ring.listener?.onEvent(event: .stopping)
        await wait("stopping") { live.phase == .stopping }
        XCTAssertNil(live.clock)
        let asked = ring.log.filter { $0 == "extend" }.count
        live.keepGoing()
        XCTAssertEqual(ring.log.filter { $0 == "extend" }.count, asked)
        ring.finish(.timeLimit)
        await task.value
    }

    func testARefusalIsExplainedAndWritesNoRows() async {
        let ring = FakeSession()
        ring.refuses = true
        let live = makeLive(ring)
        await live.start()
        XCTAssertTrue(live.message?.contains("Nothing was changed") == true)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(made.count, 1)
    }

    func testOnlyARejectedKeyIsCalledOne() {
        let silent = SyncError.Failed("authentication failed: no nonce response (expected ext 0x2c). ring sent 0 packet(s)")
        XCTAssertEqual(RingLive.explain(silent), "Live mode could not talk to your ring. Try again.")
        let rejected = SyncError.Failed("authentication failed: ring rejected auth: state=0x01")
        XCTAssertTrue(RingLive.explain(rejected).contains("did not accept the saved key"))
    }

    func testLiveFramesAreNotLogged() {
        XCTAssertTrue(BLETransport.isLiveFrame(Data([0x33, 0x0e, 0x32])))
        XCTAssertTrue(BLETransport.isLiveFrame(Data([0x2f, 0x0f, 0x28, 0x02])))
        XCTAssertFalse(BLETransport.isLiveFrame(Data([0x2f, 0x06, 0x21, 0x02])))
        XCTAssertFalse(BLETransport.isLiveFrame(Data([0x0d, 0x03, 0x28])))
        XCTAssertFalse(BLETransport.isLiveFrame(Data()))
    }

    // ── one user of the ring at a time ──

    func testPairingIsRefusedWhileLiveModeHoldsTheRing() async throws {
        try XCTSkipUnless(WorkCoordinator.shared.available, "the test host is not active")
        XCTAssertTrue(RingLink.shared.claim(.live))
        defer { RingLink.shared.release(.live) }
        let key = await RingSync.shared.pair(existingKeyHex: String(repeating: "a", count: 32))
        XCTAssertNil(key)
        XCTAssertEqual(RingSync.shared.status, "Live mode is using your ring. Stop it, then try again.")
        XCTAssertFalse(RingSync.shared.pairing)
        XCTAssertEqual(RingLink.shared.user, .live)
    }

    func testTheShortcutIsRefusedWhileLiveModeHoldsTheRing() async {
        XCTAssertTrue(RingLink.shared.claim(.live))
        defer { RingLink.shared.release(.live) }
        do {
            _ = try await BackgroundRingSync.shared.syncFromShortcut()
            XCTFail("the shortcut ran")
        } catch { XCTAssertEqual(error as? BackgroundRingSync.ShortcutError, .busy) }
        XCTAssertEqual(RingLink.shared.user, .live)
    }

    // ── what is still to be restored ──

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func restore(_ serial: String, mode: UInt8 = 1) -> RingRestore {
        RingRestore(serial: serial, heartRate: HeartRateSetting(mode: mode, subscription: 0), accelerometer: true)
    }

    func testRecordsAreKeptPerRing() {
        XCTAssertTrue(pending.save(restore("A", mode: 0), now: now))
        XCTAssertTrue(pending.save(restore("B"), now: now))
        XCTAssertEqual(pending.all(now: now), [restore("A", mode: 0), restore("B")])
        pending.update(RingRestore(serial: "B", heartRate: nil, accelerometer: true), now: now)
        XCTAssertEqual(pending.all(now: now).last, RingRestore(serial: "B", heartRate: nil, accelerometer: true))
        pending.update(RingRestore(serial: "B", heartRate: nil, accelerometer: false), now: now)
        XCTAssertEqual(pending.all(now: now), [restore("A", mode: 0)])
    }

    func testClearingOneRingKeepsTheOthers() {
        XCTAssertTrue(pending.save(restore("A")))
        XCTAssertTrue(pending.save(restore("B")))
        pending.clear("A")
        XCTAssertFalse(pending.has("A"))
        XCTAssertTrue(pending.has("B"))
    }

    func testRecordsExpireADayAfterTheFirstSave() {
        XCTAssertTrue(pending.save(restore("A"), now: now))
        // A partial restore does not make the record younger.
        pending.update(RingRestore(serial: "A", heartRate: nil, accelerometer: true), now: now.addingTimeInterval(20 * 3600))
        XCTAssertEqual(pending.all(now: now.addingTimeInterval(24 * 3600)).count, 1)
        XCTAssertTrue(pending.all(now: now.addingTimeInterval(24 * 3600 + 1)).isEmpty)
        XCTAssertTrue(pending.all(now: now).isEmpty, "deleted, not only hidden")
    }

    func testCorruptSettingsAreDroppedButTheAccelerometerIsKept() {
        for (mode, subscription) in [(3, 0), (300, 0), (-1, 0), (1, 77)] {
            pending.defaults.set(["A": ["mode": mode, "subscription": subscription, "accelerometer": true,
                                        "saved": now, "retries": 0] as [String: Any],
                                  "B": ["mode": mode, "subscription": subscription, "accelerometer": false,
                                        "saved": now, "retries": 0] as [String: Any]], forKey: PendingRestores.key)
            XCTAssertEqual(pending.all(now: now), [RingRestore(serial: "A", heartRate: nil, accelerometer: true)])
        }
    }

    func testEarlySyncsAreCappedAndOnlyForTheSameRing() {
        XCTAssertFalse(pending.takeRetry("A", now: now))
        XCTAssertTrue(pending.save(restore("A"), now: now))
        XCTAssertFalse(pending.takeRetry("B", now: now))
        XCTAssertFalse(pending.takeRetry(nil, now: now))
        XCTAssertEqual((0..<5).map { _ in pending.takeRetry("A", now: now) }, [true, true, true, false, false])
    }

    func testWordsAreHonestAboutMissingValues() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(LiveText.age(now.timeIntervalSince1970 - 185, now: now), "3 min ago")
        XCTAssertEqual(LiveText.missingBeat(reason: "ring not worn", rejectedAt: now, acceptedAt: now, frameAt: now, now: now), "ring not worn")
        XCTAssertTrue(LiveText.missingBeat(reason: nil, rejectedAt: now, acceptedAt: now, frameAt: now, now: now).contains("unreliable"))
        XCTAssertEqual(LiveText.missingBeat(reason: nil, rejectedAt: now.addingTimeInterval(-60),
                                            acceptedAt: now.addingTimeInterval(-90), frameAt: now.addingTimeInterval(-60), now: now),
                       "no beat yet; the ring must be worn")
        func silent(_ seconds: Double) -> String {
            LiveText.missingBeat(reason: nil, rejectedAt: nil, acceptedAt: now.addingTimeInterval(-seconds), frameAt: nil, now: now)
        }
        XCTAssertEqual(silent(29), "no beat yet; the ring must be worn")
        XCTAssertEqual(silent(30), "the ring accepted live mode but sent no beats")
        XCTAssertEqual(LiveText.eventName("green_ibi_quality_event"), "green ibi quality")
        XCTAssertEqual(LiveText.movement(0.5), "still")
        XCTAssertEqual(LiveText.movement(40), "moving a lot")
        XCTAssertEqual(LiveText.state(RecordedState(code: 1, text: "chg. stopped", unixS: 0)), "chg. stopped")
        XCTAssertEqual(LiveText.state(RecordedState(code: 2, text: "", unixS: 0)), "code 2")
    }
}
