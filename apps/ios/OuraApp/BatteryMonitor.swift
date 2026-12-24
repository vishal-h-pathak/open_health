import SwiftUI
import UserNotifications

/// Without a delegate iOS drops a notification that arrives while the app is on screen.
private final class ForegroundPresenter: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

/// Records the battery after each sync that reached the ring and raises the low-battery alert.
@MainActor
final class BatteryMonitor: ObservableObject {
    static let shared = BatteryMonitor()

    static var logURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("battery_log.csv")
    }

    private static let livePercentKey = "battery.live.percent"
    private static let liveDateKey = "battery.live.date"
    private static let armedKey = "battery.alert.armed"
    private static let lowPercentKey = "battery.alert.low.percent"
    private static let lowDateKey = "battery.alert.low.date"
    private static let enabledKey = "battery.alert.enabled"

    /// The last level read from the ring over the link.
    @Published private(set) var live: BatterySample?
    @Published private(set) var alertsEnabled: Bool
    @Published private(set) var permission: UNAuthorizationStatus = .notDetermined

    private let presenter = ForegroundPresenter()

    private init() {
        let defaults = UserDefaults.standard
        alertsEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        if let percent = defaults.object(forKey: Self.livePercentKey) as? Int,
           let date = defaults.object(forKey: Self.liveDateKey) as? Date {
            live = BatterySample(date: date, percent: percent)
        }
    }

    /// Forget the saved level, for example when another ring is paired.
    func reset() {
        live = nil
        let defaults = UserDefaults.standard
        for key in [Self.livePercentKey, Self.liveDateKey, Self.armedKey,
                    Self.lowPercentKey, Self.lowDateKey] {
            defaults.removeObject(forKey: key)
        }
    }

    /// Keeps the app running long enough to write the row after a background task or
    /// shortcut has ended. Call the result to release it.
    static func backgroundAssertion() -> @MainActor () -> Void {
        var id = UIBackgroundTaskIdentifier.invalid
        let end: @MainActor () -> Void = {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        id = UIApplication.shared.beginBackgroundTask(withName: "ring-battery-log") {
            MainActor.assumeIsolated { end() }
        }
        return end
    }

    func record(trigger: SyncTrigger, live reading: LiveBattery?, readAt: Date, serial: String?,
                dbPath: String, syncOK: Bool, eventsPulled: Int) async {
        let enteredAt = Date()
        let fresh = reading.map { BatterySample(date: readAt, percent: Int($0.percent)) }
        if let fresh {
            live = fresh
            UserDefaults.standard.set(fresh.percent, forKey: Self.livePercentKey)
            UserDefaults.standard.set(fresh.date, forKey: Self.liveDateKey)
        }
        func row(_ recorded: [BatterySample]) -> (entry: BatteryLogEntry, status: BatteryStatus) {
            // Only this sync's live read counts here; an earlier one could pose as current.
            BatteryLogEntry.make(
                at: enteredAt, trigger: trigger, recorded: recorded, live: fresh,
                raw: reading.map { (Int($0.chargingProgress), Int($0.chargingRecommended)) },
                syncOK: syncOK, eventsPulled: eventsPulled)
        }
        // Write what is already known first: the history query is slow, and iOS may
        // suspend the app before it returns.
        let offset = try? row([]).entry.append(to: Self.logURL)
        let recorded = await Task.detached(priority: .utility) { () -> [BatterySample] in
            guard let serial else { return [] }
            return recordedBattery(dbPath: dbPath, serial: serial).map {
                BatterySample(date: Date(timeIntervalSince1970: $0.unixS), percent: Int($0.percent),
                              volts: $0.voltageMv.map { Double($0) / 1000 })
            }
        }.value
        let (entry, status) = row(recorded)
        dlog("battery", entry.csvLine)
        do {
            if let offset { try entry.replaceLastLine(at: offset, in: Self.logURL) }
            else { try entry.append(to: Self.logURL) }
        } catch {
            dlog("battery", "could not write battery_log.csv: \(error.localizedDescription)")
        }

        let current = status.latest.flatMap {
            enteredAt.timeIntervalSince($0.date) <= BatteryStatus.trendMaxAge ? $0 : nil
        }
        await alertIfLow(reading: current, charging: status.charging)
    }

    private var alertState: LowBatteryAlert.State {
        get {
            let defaults = UserDefaults.standard
            var state = LowBatteryAlert.State(armed: defaults.object(forKey: Self.armedKey) as? Bool ?? true)
            if let percent = defaults.object(forKey: Self.lowPercentKey) as? Int,
               let date = defaults.object(forKey: Self.lowDateKey) as? Date {
                state.low = BatterySample(date: date, percent: percent)
            }
            return state
        }
        set {
            let defaults = UserDefaults.standard
            defaults.set(newValue.armed, forKey: Self.armedKey)
            defaults.set(newValue.low?.percent, forKey: Self.lowPercentKey)
            defaults.set(newValue.low?.date, forKey: Self.lowDateKey)
        }
    }

    private func alertIfLow(reading: BatterySample?, charging: ChargingState) async {
        let result = LowBatteryAlert.evaluate(reading: reading, charging: charging, state: alertState)
        alertState = result.state
        guard result.fire, alertsEnabled, let percent = reading?.percent else { return }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        switch status {
        case .authorized, .provisional, .ephemeral:
            await deliver(percent: percent)
        case .notDetermined where UIApplication.shared.applicationState == .active:
            // iOS can only show the prompt while the app is on screen. The sync
            // does not wait for the answer.
            Task {
                await requestPermission()
                if permission == .authorized { await deliver(percent: percent) }
            }
        default:
            break
        }
    }

    private func deliver(percent: Int) async {
        let center = UNUserNotificationCenter.current()
        center.delegate = presenter
        let content = UNMutableNotificationContent()
        content.title = "Ring battery is low"
        content.body = "Ring battery at \(percent)%"
        content.sound = .default
        do {
            try await center.add(UNNotificationRequest(identifier: "ring.battery.low", content: content, trigger: nil))
            UserDefaults.standard.set(false, forKey: Self.armedKey)
            dlog("battery", "low-battery alert sent at \(percent)%")
        } catch {
            dlog("battery", "could not send the low-battery alert: \(error.localizedDescription)")
        }
    }

    func setAlertsEnabled(_ value: Bool) {
        alertsEnabled = value
        UserDefaults.standard.set(value, forKey: Self.enabledKey)
        if value { Task { await requestPermission() } }
    }

    func requestPermission() async {
        do { _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        catch { dlog("battery", "notification permission request: \(error.localizedDescription)") }
        await refreshPermission()
    }

    func refreshPermission() async {
        permission = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}

/// Battery rows and the alert toggle of the home screen's device section.
struct DeviceBatteryRows: View {
    let device: Device?
    @ObservedObject private var monitor = BatteryMonitor.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let status = BatteryStatus.make(recorded: device?.recordedBattery ?? [],
                                            live: monitor.live, now: context.date)
            let percent = status.latest?.percent ?? device?.battery_pct
            VStack(spacing: 10) {
                ObsStat(label: "battery",
                        value: percent.map { pct in
                            status.charging == .unknown ? "\(pct)%" : "\(pct)% · \(status.charging.rawValue)"
                        } ?? "–",
                        accent: (percent ?? 100) < LowBatteryAlert.threshold ? Obs.bad : Obs.ink)
                ObsStat(label: "battery read",
                        value: status.latest.map { BatteryStatus.ageText(of: $0.date, now: context.date) }
                            ?? device?.battery_recorded ?? "–")
            }
        }
        Toggle(isOn: Binding(get: { monitor.alertsEnabled }, set: { monitor.setAlertsEnabled($0) })) {
            Text("low-battery alert").font(Obs.mono(13)).foregroundStyle(Obs.ink2)
        }
        .tint(Obs.ink)
        .task { await monitor.refreshPermission() }
        if monitor.alertsEnabled {
            if monitor.permission == .notDetermined {
                Button("Allow Oura Seam notifications") { Task { await monitor.requestPermission() } }
                    .font(Obs.mono(11)).foregroundStyle(Obs.ink2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if monitor.permission == .denied {
                Text("Notifications for Oura Seam are off in Settings.")
                    .font(Obs.mono(11)).foregroundStyle(Obs.bad)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

extension Device {
    var recordedBattery: [BatterySample] {
        (battery_history ?? []).compactMap { point in
            point.count == 2 ? BatterySample(date: Date(timeIntervalSince1970: point[0]), percent: Int(point[1])) : nil
        }
    }
}
