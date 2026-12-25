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
    private(set) var pendingSeen: HeartRateBaseline?
    private var ended: CheckedContinuation<LiveEnd?, Never>?
    private var early = false

    static let info = RingInfo(serial: "S1", hardware: "BLB_04", firmware: "3.4.3", apiVersion: nil, bootloader: nil,
                               capabilities: [RingCapability(name: "Daytime heart rate", version: 1)],
                               features: [RingFeature(name: "Daytime heart rate", mode: "automatic", state: "idle",
                                                      subscribed: false)],
                               cachedBpm: 61, cachedSpo2: nil)

    func connect() async throws {
        log.append("connect")
        try await Task.sleep(for: connectDelay)
        if let connectError { throw connectError }
    }
    func run(key: String, stream: Bool, pending: HeartRateBaseline?, listener: LiveListener) async throws -> LiveReport {
        log.append(stream ? "stream" : "info")
        pendingSeen = pending
        if pending != nil, confirmsRestore { listener.baselineRestored() }
        listener.onEvent(event: .battery(battery: LiveBattery(percent: 57, chargingProgress: 0, chargingRecommended: 0)))
        listener.onEvent(event: .info(info: Self.info))
        guard stream else { return LiveReport(end: .infoOnly, restored: true) }
        XCTAssertTrue(listener.saveBaseline(baseline: HeartRateBaseline(serial: "S1", mode: 1, subscription: 0)))
        listener.onEvent(event: .beat(ibiMs: 1000, bpm: 60))
        listener.onEvent(event: .motion(x: 1, y: 2, z: 1000, spreadPercent: 1))
        let end = early ? .stopped : await withCheckedContinuation { ended = $0 }
        if let runError { throw runError }
        guard let end else { throw SyncError.Interrupted(reason: "disconnected") }
        if confirmsRestore { listener.baselineRestored() }
        return LiveReport(end: end, restored: confirmsRestore)
    }
    func finish(_ end: LiveEnd?) { ended?.resume(returning: end); ended = nil }
    func drain() async throws -> UInt32 { log.append("drain"); return 3 }
    func extend() { log.append("extend") }
    func stop() {
        log.append("stop")
        if ignoresStop { return }
        if ended == nil { early = true }
        finish(.stopped)
    }
    func requestSignal() {}
    func disconnect() { log.append("disconnect"); finish(nil) }
}

@MainActor
final class RingLiveTests: XCTestCase {
    private var link = RingLink()
    private var pending = PendingRestore()
    private var sessions: [FakeSession] = []
    private var made: [FakeSession] = []
    private var rows: [(trigger: SyncTrigger, percent: Int?, ok: Bool, events: Int)] = []
    private var available = true
    private let suite = "ring-live-tests"

    override func setUp() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        link = RingLink()
        pending = PendingRestore(defaults: UserDefaults(suiteName: suite)!)
        sessions = []; made = []; rows = []; available = true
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
                LatestRecorded(skinTempC: nil, beats: nil, wear: nil, state: nil, motionSeconds: nil,
                               spo2Percent: nil, spo2Estimated: false, lastHour: [])
            },
            stopLimit: .milliseconds(100)))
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
        XCTAssertNotNil(pending.load(), "saved while the ring is changed")
        live.stop()
        await task.value
        XCTAssertEqual(live.phase, .idle)
        XCTAssertNil(live.clock)
        XCTAssertNil(pending.load())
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
        XCTAssertNil(pending.load())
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
        XCTAssertEqual(second.pendingSeen, HeartRateBaseline(serial: "S1", mode: 1, subscription: 0))
        XCTAssertTrue(second.log.contains("info"), "the second connection does not stream")
        XCTAssertNil(pending.load())
        XCTAssertEqual(live.message, "The connection to your ring was lost.")
        XCTAssertEqual(rows.map(\.ok), [true, false])
    }

    func testAnUnrestoredRingStaysPendingForTheNextSync() async {
        let lost = FakeSession(), unreachable = FakeSession()
        unreachable.connectError = BLEError.ringNotAdvertising(otherDevices: 0)
        let live = makeLive(lost, unreachable)
        let task = await stream(live)
        lost.finish(nil)
        await task.value
        XCTAssertEqual(made.count, 2)
        XCTAssertNotNil(pending.load())
        XCTAssertTrue(live.message?.contains("The next sync puts it back") == true)
        XCTAssertNil(link.user)
    }

    func testASilentRingIsDroppedAfterTheStopLimit() async {
        let silent = FakeSession()
        silent.ignoresStop = true
        let live = makeLive(silent)
        let task = await stream(live)
        available = false
        live.stop(background: true)
        await task.value
        XCTAssertEqual(live.phase, .idle)
        XCTAssertNotNil(pending.load(), "kept for the next connection")
        XCTAssertEqual(rows.last?.ok, false)
    }

    func testOpeningReadsTheRingWithoutStreamingOrBatteryRows() async {
        let live = makeLive(FakeSession())
        await live.refresh()
        XCTAssertEqual(live.info?.firmware, "3.4.3")
        XCTAssertEqual(made.first?.log.prefix(3), ["connect", "info", "drain"])
        XCTAssertTrue(rows.isEmpty)
        XCTAssertNil(pending.load())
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
        XCTAssertNil(pending.load())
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

    func testPendingRestoreRoundTrips() {
        let baseline = HeartRateBaseline(serial: "S9", mode: 2, subscription: 1)
        XCTAssertTrue(pending.save(baseline))
        XCTAssertEqual(pending.load(), baseline)
        pending.clear()
        XCTAssertNil(pending.load())
    }

    func testWordsAreHonestAboutMissingValues() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(LiveText.age(now.timeIntervalSince1970 - 185, now: now), "3 min ago")
        XCTAssertEqual(LiveText.missingBeat(reason: "ring not worn", rejectedAt: now, now: now), "ring not worn")
        XCTAssertTrue(LiveText.missingBeat(reason: nil, rejectedAt: now, now: now).contains("unreliable"))
        XCTAssertEqual(LiveText.missingBeat(reason: nil, rejectedAt: now.addingTimeInterval(-60), now: now),
                       "no beat yet; the ring must be worn")
        XCTAssertEqual(LiveText.eventName("green_ibi_quality_event"), "green ibi quality")
        XCTAssertEqual(LiveText.movement(0.5), "still")
        XCTAssertEqual(LiveText.movement(40), "moving a lot")
        XCTAssertEqual(LiveText.state(RecordedState(code: 1, text: "chg. stopped", unixS: 0)), "chg. stopped")
        XCTAssertEqual(LiveText.state(RecordedState(code: 2, text: "", unixS: 0)), "code 2")
    }
}
