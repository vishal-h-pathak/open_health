import SwiftUI

// The "Overnight blood oxygen" switch. The ring measures by itself once its SpO2 mode is
// automatic; the one command is in crates/oura-core/src/oxygen.rs.

/// One connection that sets the mode. An error means that nothing was changed. Tests replace it.
protocol OxygenSession: AnyObject {
    func connect() async throws
    func set(on: Bool, key: String, serial: String?) async throws -> OxygenReport
    /// Drops the link at once and ends `connect` and `set`.
    func disconnect()
}

final class RingOxygenSession: OxygenSession {
    private let transport: BLETransport
    private let session: RingSession
    private var pump: Task<Void, Never>?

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
    func set(on: Bool, key: String, serial: String?) async throws -> OxygenReport {
        try await session.setOvernightOxygen(keyHex: key, on: on, expectedSerial: serial)
    }
    func disconnect() {
        session.cancel(reason: "disconnected")
        transport.disconnect()
        pump?.cancel()
    }
}

@MainActor
final class OvernightOxygen: ObservableObject {
    static let shared = OvernightOxygen(.live)

    struct Dependencies {
        var link: RingLink
        var defaults: UserDefaults
        var makeSession: @MainActor () -> OxygenSession
        var key: @MainActor () -> String?
        var available: @MainActor () -> Bool
        var knownSerial: @MainActor () -> String?
        var record: @MainActor (_ trigger: SyncTrigger, _ battery: LiveBattery?, _ readAt: Date, _ serial: String,
                                _ ok: Bool) async -> Void

        @MainActor static var live: Dependencies {
            Dependencies(
                link: .shared, defaults: .standard,
                makeSession: { RingOxygenSession(preferred: RingSync.shared.preferredPeripheralID) },
                key: { Keychain.loadKey() },
                available: { WorkCoordinator.shared.available },
                knownSerial: { RingSync.shared.knownSerial },
                record: { trigger, battery, readAt, serial, ok in
                    await BatteryMonitor.shared.record(trigger: trigger, live: battery, readAt: readAt, serial: serial,
                                                       dbPath: DB.url.path, syncOK: ok, eventsPulled: 0)
                })
        }
    }

    enum Phase: Equatable { case idle, connecting, setting }
    /// What the ring itself last reported.
    struct Confirmed: Equatable { let mode: OxygenMode; let at: Date }

    private static let wantedKey = "oxygen.wanted"
    private static let modeKey = "oxygen.confirmed.mode"
    private static let dateKey = "oxygen.confirmed.date"

    @Published private(set) var phase = Phase.idle
    /// The user's last choice; nil until the switch is used.
    @Published private(set) var wanted: Bool?
    @Published private(set) var confirmed: Confirmed?
    @Published private(set) var message: String?

    private let deps: Dependencies
    private var session: OxygenSession?
    private var observer: NSObjectProtocol?

    init(_ deps: Dependencies) {
        self.deps = deps
        wanted = deps.defaults.object(forKey: Self.wantedKey) as? Bool
        if let mode = (deps.defaults.string(forKey: Self.modeKey)).flatMap(OxygenMode.init(saved:)),
           let at = deps.defaults.object(forKey: Self.dateKey) as? Date {
            confirmed = Confirmed(mode: mode, at: at)
        }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    // Nothing was sent yet. A change under way is short and may finish.
                    if self?.phase == .connecting { self?.session?.disconnect() }
                }
            }
    }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    /// The switch shows the ring, not the wish, so a tap always asks for the opposite.
    var isOn: Bool { phase == .idle ? confirmed?.mode == .automatic : wanted == true }

    func status(now: Date) -> String {
        switch phase {
        case .connecting: return "Looking for your ring…"
        case .setting: return "Changing the setting on your ring…"
        case .idle: break
        }
        guard let confirmed else { return "Not read from your ring yet. The next sync reads it." }
        let age = BatteryStatus.ageText(of: confirmed.at, now: now)
        switch (confirmed.mode, wanted) {
        case (.automatic, false): return "You turned this off, but your ring reports on (\(age)). Tap to turn off."
        case (.off, true): return "Your ring reports off (\(age)). Tap to turn on."
        case (.other, _): return "Your ring reports a mode this app does not set (\(age)). Tap to turn on."
        case (.automatic, _): return "On — confirmed by the ring \(age)."
        case (.off, _): return "Off — confirmed by the ring \(age)."
        }
    }

    /// A sync or the Live screen read the mode. It is only shown; nothing is written back.
    func ringReported(_ mode: OxygenMode, at date: Date = Date()) {
        confirmed = Confirmed(mode: mode, at: date)
        message = nil
        deps.defaults.set(mode.saved, forKey: Self.modeKey)
        deps.defaults.set(date, forKey: Self.dateKey)
    }

    /// A newly paired ring was reset, so what the last one reported no longer counts.
    func forgetReport() {
        confirmed = nil
        deps.defaults.removeObject(forKey: Self.modeKey)
        deps.defaults.removeObject(forKey: Self.dateKey)
    }

    /// One tap, one write.
    func set(_ on: Bool) async {
        guard phase == .idle else { return }
        guard let key = deps.key() else { message = "Pair your ring first."; return }
        guard deps.available() else { return }
        guard deps.link.claim(.settings) else {
            message = deps.link.busyText
            return
        }
        message = nil
        phase = .connecting
        wanted = on
        deps.defaults.set(on, forKey: Self.wantedKey)
        let releaseAssertion = BatteryMonitor.backgroundAssertion()
        // Its own task: closing the sheet must not end a change half way.
        await Task {
            await self.perform(on, key: key)
            self.deps.link.release(.settings)
            releaseAssertion()
        }.value
    }

    private func perform(_ on: Bool, key: String) async {
        let session = deps.makeSession()
        self.session = session
        var result: OxygenReport?
        var failure: String?
        do {
            try await session.connect()
            phase = .setting
            result = try await session.set(on: on, key: key, serial: deps.knownSerial())
        } catch {
            dlog("oxygen", "not changed: \(error)")
            failure = Self.explain(error)
        }
        session.disconnect()
        self.session = nil
        let now = Date()
        if let report = result {
            if let mode = report.after { ringReported(mode, at: now) }
            let ok = report.after == (on ? .automatic : .off)
            if !ok {
                failure = report.refusal.map { "Your ring did not change the setting: \($0)." }
                    ?? (report.after == nil ? "Could not confirm. The next sync reads the setting from your ring."
                        : "Your ring kept its old setting. Try again.")
            }
            dlog("oxygen", "wanted=\(on) before=\(report.before) after=\(report.after.map { "\($0)" } ?? "unread") ok=\(ok)")
            phase = .idle
            message = failure
            // `sync_ok` in this row means that the ring confirmed the change.
            await deps.record(on ? .spo2On : .spo2Off, report.battery, now, report.serial, ok)
        } else {
            phase = .idle
            message = failure
        }
    }

    static func explain(_ error: Error) -> String {
        let reason: String
        switch error {
        case BLEError.poweredOff:
            reason = "Bluetooth is unavailable. Check Bluetooth and app permissions in Settings."
        case BLEError.ringNotAdvertising, BLEError.timedOut:
            reason = "Your ring wasn’t found. Keep it close, or place it on its charger, and disconnect it from other phones."
        case SyncError.Interrupted:
            reason = "The connection to your ring was lost."
        default:
            let text = String(describing: error).lowercased()
            reason = text.contains("ring rejected auth") ? "Your ring did not accept the saved key."
                : text.contains("different ring") ? "Another ring answered instead of yours."
                : text.contains("did not report") ? "Your ring did not report its blood oxygen setting."
                : "Your ring did not answer as expected."
        }
        return reason + " Nothing was changed."
    }
}

extension OxygenMode {
    var saved: String {
        switch self {
        case .off: return "off"
        case .automatic: return "automatic"
        case .other: return "other"
        }
    }
    init?(saved: String) {
        guard let mode = [OxygenMode.off, .automatic, .other].first(where: { $0.saved == saved }) else { return nil }
        self = mode
    }
}

/// The profile sheet's "Ring settings" section.
struct RingSettingsSection: View {
    @ObservedObject private var oxygen = OvernightOxygen.shared

    var body: some View {
        Section {
            Toggle("Overnight blood oxygen", isOn: Binding(
                get: { oxygen.isOn }, set: { on in Task { await oxygen.set(on) } }
            ))
            .disabled(oxygen.phase != .idle)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(oxygen.status(now: context.date)).font(.footnote).foregroundStyle(Obs.ink2)
            }
            if let message = oxygen.message {
                Text(message).font(.footnote).foregroundStyle(Obs.bad)
            }
        } header: {
            Text("Ring settings")
        } footer: {
            Text("Your ring measures blood oxygen while you sleep. This uses extra ring battery overnight.")
        }
    }
}
