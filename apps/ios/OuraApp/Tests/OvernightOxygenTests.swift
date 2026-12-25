import UIKit
import XCTest
@testable import OuraApp

private final class FakeOxygenSession: OxygenSession {
    var connectError: Error?
    var connectDelay = Duration.zero
    var result: Result<OxygenReport, Error> = .failure(SyncError.Failed("unset"))
    private(set) var log: [String] = []
    private var dropped = false

    func connect() async throws {
        log.append("connect")
        dropped = false
        try await Task.sleep(for: connectDelay)
        if dropped { throw SyncError.Interrupted(reason: "disconnected") }
        if let connectError { throw connectError }
    }
    func set(on: Bool, key: String, serial: String?) async throws -> OxygenReport {
        log.append("\(on ? "on" : "off") \(serial ?? "-")")
        return try result.get()
    }
    func disconnect() { log.append("disconnect"); dropped = true }
}

@MainActor
final class OvernightOxygenTests: XCTestCase {
    private var link = RingLink()
    private var rows: [(trigger: SyncTrigger, percent: Int?, ok: Bool)] = []
    private var made = 0
    private let suite = "overnight-oxygen-tests"
    private let now = Date()

    override func setUp() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        link = RingLink(); rows = []; made = 0
    }

    private func make(_ session: FakeOxygenSession, key: String? = "k") -> OvernightOxygen {
        OvernightOxygen(.init(
            link: link, defaults: UserDefaults(suiteName: suite)!,
            makeSession: { self.made += 1; return session }, key: { key }, available: { true }, knownSerial: { "S1" },
            record: { trigger, battery, _, _, ok in self.rows.append((trigger, battery.map { Int($0.percent) }, ok)) }))
    }

    private func report(_ after: OxygenMode?, refusal: String? = nil) -> Result<OxygenReport, Error> {
        .success(OxygenReport(serial: "S1", before: .off, after: after, refusal: refusal,
                              battery: LiveBattery(percent: 57, chargingProgress: 0, chargingRecommended: 0)))
    }

    func testOnAndOffAreConfirmedLoggedAndRemembered() async {
        let ring = FakeOxygenSession()
        ring.result = report(.automatic)
        let oxygen = make(ring)
        XCTAssertFalse(oxygen.isOn)
        XCTAssertEqual(oxygen.status(now: now), "Not read from your ring yet. The next sync reads it.")
        await oxygen.set(true)
        XCTAssertTrue(oxygen.isOn)
        XCTAssertEqual(oxygen.status(now: Date()), "On — confirmed by the ring just now.")
        XCTAssertNil(oxygen.message)
        XCTAssertEqual(ring.log, ["connect", "on S1", "disconnect"])
        XCTAssertNil(link.user)

        let again = make(ring)
        XCTAssertTrue(again.isOn)
        XCTAssertEqual(again.wanted, true)
        XCTAssertEqual(again.status(now: Date().addingTimeInterval(7200)), "On — confirmed by the ring 2 h ago.")
        ring.result = report(.off)
        await again.set(false)
        XCTAssertFalse(again.isOn)
        XCTAssertEqual(again.status(now: Date()), "Off — confirmed by the ring just now.")
        XCTAssertEqual(rows.map(\.trigger), [.spo2On, .spo2Off])
        XCTAssertEqual(rows.map(\.ok), [true, true])
        XCTAssertEqual(rows.first?.percent, 57)
        XCTAssertEqual([SyncTrigger.spo2On.rawValue, SyncTrigger.spo2Off.rawValue], ["spo2_on", "spo2_off"])
    }

    func testAnUnreadAnswerIsNotShownAsOn() async {
        let ring = FakeOxygenSession()
        ring.result = report(nil)
        let oxygen = make(ring)
        await oxygen.set(true)
        XCTAssertFalse(oxygen.isOn)
        XCTAssertTrue(oxygen.message?.hasPrefix("Could not confirm.") == true)
        XCTAssertEqual(rows.map(\.ok), [false], "the ring may have changed")
        oxygen.ringReported(.automatic)
        XCTAssertNil(oxygen.message, "a sync settles it")
        XCTAssertTrue(oxygen.isOn)
    }

    func testARefusalGivesTheRingsReason() async {
        let ring = FakeOxygenSession()
        ring.result = report(.off, refusal: "ring battery too low")
        let oxygen = make(ring)
        await oxygen.set(true)
        XCTAssertFalse(oxygen.isOn)
        XCTAssertEqual(oxygen.message, "Your ring did not change the setting: ring battery too low.")
        XCTAssertEqual(rows.map(\.ok), [false])
    }

    func testErrorsChangeNothingAndFreeTheRing() async {
        let ring = FakeOxygenSession()
        let oxygen = make(ring)
        ring.result = .failure(SyncError.Failed("this is a different ring"))
        await oxygen.set(true)
        XCTAssertEqual(oxygen.message, "Another ring answered instead of yours. Nothing was changed.")
        ring.connectError = BLEError.ringNotAdvertising(otherDevices: 0)
        await oxygen.set(true)
        XCTAssertTrue(oxygen.message?.hasPrefix("Your ring wasn’t found.") == true)
        XCTAssertTrue(rows.isEmpty, "no battery row for a ring that was not changed")
        XCTAssertNil(link.user)
        XCTAssertEqual(oxygen.phase, .idle)
        XCTAssertEqual(ring.log.last, "disconnect")
    }

    func testABusyRingRefusesTheSwitch() async {
        let oxygen = make(FakeOxygenSession())
        for user in [RingLink.User.sync, .live] {
            XCTAssertTrue(link.claim(user))
            await oxygen.set(true)
            XCTAssertEqual(oxygen.message, link.busyText)
            XCTAssertEqual(link.user, user)
            link.release(user)
        }
        XCTAssertEqual(made, 0)
        XCTAssertNil(oxygen.wanted, "a refused tap is not a choice")
        let unpaired = make(FakeOxygenSession(), key: nil)
        await unpaired.set(true)
        XCTAssertEqual(unpaired.message, "Pair your ring first.")
    }

    func testASyncSurfacesAMismatchWithoutWriting() async {
        let ring = FakeOxygenSession()
        ring.result = report(.automatic)
        let oxygen = make(ring)
        oxygen.ringReported(.off, at: now)
        XCTAssertEqual(oxygen.status(now: now), "Off — confirmed by the ring just now.", "no choice, no mismatch")
        await oxygen.set(true)
        oxygen.ringReported(.off, at: now)
        XCTAssertFalse(oxygen.isOn, "so that a tap turns it on")
        XCTAssertEqual(oxygen.status(now: now), "Your ring reports off (just now). Tap to turn on.")
        XCTAssertEqual(made, 1, "the report wrote nothing")
        oxygen.forgetReport()
        XCTAssertNil(make(ring).confirmed)
        XCTAssertEqual(make(ring).wanted, true)
    }

    func testTheRingIsHeldWhileChangingAndLeavingBeforeThatSendsNothing() async {
        let ring = FakeOxygenSession()
        ring.connectDelay = .milliseconds(50)
        let oxygen = make(ring)
        let task = Task { await oxygen.set(true) }
        for _ in 0..<400 where oxygen.phase != .connecting { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(link.user, .settings)
        XCTAssertFalse(link.claim(.sync))
        XCTAssertTrue(oxygen.isOn, "shows the choice while it is applied")
        await oxygen.set(false)
        XCTAssertEqual(oxygen.wanted, true, "a second tap is ignored")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await task.value
        XCTAssertFalse(ring.log.contains("on S1"))
        XCTAssertNil(link.user)
        XCTAssertTrue(rows.isEmpty)
    }
}
