import SwiftUI

/// What the live screen says about each value. Only streamed values are called live;
/// everything else shows its age or why it is missing.
enum LiveText {
    /// A beat or sample older than this is no longer "live".
    static let fresh: TimeInterval = 10

    static func age(_ unix: Double, now: Date) -> String {
        BatteryStatus.ageText(of: Date(timeIntervalSince1970: unix), now: now)
    }

    /// Thresholds are ours, on the spread of the raw vector length. Oura publishes none.
    static func movement(_ spread: Double) -> String {
        switch spread {
        case ..<2: return "still"
        case ..<15: return "moving"
        default: return "moving a lot"
        }
    }

    static func signal(_ dBm: Int) -> String {
        let word = dBm >= -65 ? "strong" : dBm >= -80 ? "fair" : "weak"
        return "\(dBm) dBm · \(word)"
    }

    /// The ring gets this long to send a first beat.
    static let beatPatience: TimeInterval = 30

    static func missingBeat(reason: String?, rejectedAt: Date?, acceptedAt: Date?, frameAt: Date?, now: Date) -> String {
        if let reason { return reason }
        if frameAt == nil, let acceptedAt, now.timeIntervalSince(acceptedAt) >= beatPatience {
            return "the ring accepted live mode but sent no beats"
        }
        if let rejectedAt, now.timeIntervalSince(rejectedAt) < fresh {
            return "the ring sees a pulse but marks it unreliable; keep your hand still"
        }
        return "no beat yet; the ring must be worn"
    }

    static func state(_ state: RecordedState) -> String {
        state.text.isEmpty ? "code \(state.code)" : state.text
    }

    /// `green_ibi_quality_event` → `green ibi quality`
    static func eventName(_ name: String) -> String {
        let base = name.hasSuffix("_event") ? String(name.dropLast(6)) : name
        return base.replacingOccurrences(of: "_", with: " ")
    }
}

/// The home screen's way in, disabled until a ring is paired.
struct LiveEntryRow: View {
    let action: () -> Void
    @ObservedObject private var ring = RingSync.shared
    @State private var paired = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Live").font(Obs.mono(13, .medium)).foregroundStyle(paired ? Obs.ink : Obs.muted)
                    Text(paired ? "Heart rate, motion and ring state now" : "Pair your ring first")
                        .font(Obs.mono(11)).foregroundStyle(Obs.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Obs.muted)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!paired)
        .onAppear { paired = Keychain.loadKey() != nil }
        .onChange(of: ring.busy) { _, _ in paired = Keychain.loadKey() != nil }
    }
}

struct RingLiveView: View {
    @ObservedObject var live: RingLive
    @ObservedObject private var ring = RingSync.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor init(live: RingLive? = nil) { self.live = live ?? .shared }

    var body: some View {
        ScrollView {
            // Ages and the countdown move on their own; streamed values publish themselves.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(alignment: .leading, spacing: 20) {
                    controls(context.date)
                    ObsRule()
                    liveSection(context.date)
                    ObsRule()
                    recordedSection(context.date)
                    ObsRule()
                    stateSection(context.date)
                }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .background(Obs.paper)
        .navigationTitle("Live")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            live.opened()
            await live.refresh()
        }
        .onChange(of: ring.busy) { _, busy in
            // The sync at launch may have held the ring when this screen opened.
            if !busy, live.info == nil { Task { await live.refresh() } }
        }
        .onDisappear { live.closed() }
    }

    // ── controls ──

    private var statusText: String {
        if live.restoring { return "Putting your ring back to normal…" }
        switch live.phase {
        case .idle: return "Not connected"
        case .connecting: return "Looking for your ring…"
        case .reading: return "Reading your ring…"
        case .streaming: return "Live"
        case .stopping: return "Stopping and restoring your ring…"
        }
    }

    @ViewBuilder
    private func controls(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Circle().fill(live.phase == .streaming ? Obs.good : Obs.rule).frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(statusText).font(Obs.mono(13, .medium)).foregroundStyle(Obs.ink)
                Spacer(minLength: 8)
                if let clock = live.clock {
                    Text("stops in \(clock.text(now: now))").font(Obs.mono(12)).monospacedDigit()
                        .foregroundStyle(Obs.ink2)
                }
            }
            if live.streamWanted, live.phase != .idle {
                if live.phase == .streaming, live.clock?.offersMore(now: now) == true {
                    button("Keep going", filled: true) { live.keepGoing() }
                }
                button("Stop live", filled: false) { live.stop() }
                    .disabled(live.phase == .stopping)
                    .opacity(live.phase == .stopping ? 0.45 : 1)
            } else {
                button(live.startQueued ? "Starting…" : "Start live", filled: true) { Task { await live.start() } }
                    .disabled(live.startQueued || ring.busy)
                    .opacity(live.startQueued || ring.busy ? 0.45 : 1)
            }
            if ring.busy {
                Text("A sync is using the ring. Live mode can start when it finishes.")
                    .font(.footnote).foregroundStyle(Obs.ink2).fixedSize(horizontal: false, vertical: true)
            }
            if let message = live.message {
                Text(message).font(.footnote).foregroundStyle(Obs.bad).fixedSize(horizontal: false, vertical: true)
            }
            Label {
                Text("Live mode uses extra ring battery. It stops after 5 minutes, or when you leave this screen.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "battery.50percent")
            }
            .font(.footnote).foregroundStyle(Obs.ink2)
        }
    }

    private func button(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 50)
                .foregroundStyle(filled ? Obs.paper : Obs.ink)
                .background(filled ? Obs.ink : .clear, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(filled ? .clear : Obs.rule))
        }
        .buttonStyle(.plain)
    }

    // ── live ──

    @ViewBuilder
    private func liveSection(_ now: Date) -> some View {
        let streaming = live.phase == .streaming
        let beat = live.beat.flatMap { streaming && now.timeIntervalSince($0.at) < LiveText.fresh ? $0 : nil }
        let motion = live.motion.flatMap { streaming && now.timeIntervalSince($0.at) < LiveText.fresh ? $0 : nil }
        VStack(alignment: .leading, spacing: 14) {
            ObsTag("live", icon: "waveform.path.ecg")
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(beat.map { "\($0.bpm)" } ?? "—").font(Obs.serif(56)).monospacedDigit()
                    .foregroundStyle(beat == nil ? Obs.muted : Obs.ink)
                Text("bpm").font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(beat.map { "Heart rate \($0.bpm) beats per minute" } ?? "No heart rate")
            LiveRow("beat interval", beat.map { "\($0.ibi) ms" },
                    note: beat != nil ? "one beat, marked valid by the ring"
                        : streaming ? LiveText.missingBeat(reason: live.unavailable[.heartRate],
                                                           rejectedAt: live.rejectedBeatAt, acceptedAt: live.acceptedAt,
                                                           frameAt: live.beatFrameAt, now: now)
                        : "start live to stream")
            LiveRow("motion", motion.map { LiveText.movement($0.spread) },
                    note: motion != nil ? nil
                        : streaming ? live.unavailable[.accelerometer] ?? "no motion samples yet" : "start live to stream")
            if let motion {
                ProgressView(value: min(motion.spread, 50), total: 50).tint(Obs.chart)
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: motion.spread)
                    .accessibilityHidden(true)
                LiveRow("x / y / z", "\(motion.x) / \(motion.y) / \(motion.z)", note: "raw accelerometer counts")
            }
            LiveRow("battery", live.battery.map { "\($0.percent)%" },
                    note: live.batteryAt.map { "read \(BatteryStatus.ageText(of: $0, now: now))"
                        + (streaming ? ", again every minute" : "") } ?? "read when the ring connects")
            LiveRow("signal", live.signal.map(LiveText.signal), note: live.signal == nil ? "not connected" : nil)
        }
    }

    // ── recorded ──

    @ViewBuilder
    private func recordedSection(_ now: Date) -> some View {
        let r = live.recorded
        VStack(alignment: .leading, spacing: 14) {
            ObsTag("latest recorded", icon: "clock")
            Text("From the ring’s history, not live. Updated when this screen opens and every minute while live mode runs.")
                .font(.footnote).foregroundStyle(Obs.ink2).fixedSize(horizontal: false, vertical: true)
            LiveRow("skin temp", r?.skinTempC.map { String(format: "%.2f °C", $0.value) },
                    note: r?.skinTempC.map { LiveText.age($0.unixS, now: now) } ?? "recorded during sleep only")
            LiveRow("heart beat", r?.beats.map { "\($0.bpm) bpm · \($0.ibiMs) ms" },
                    note: r?.beats.map { "\(LiveText.age($0.unixS, now: now)) · \($0.good) of \($0.total) beats good" }
                        ?? "no good beat recorded")
            LiveRow("motion", r?.motionSeconds.map { "\(Int($0.value)) s moving" },
                    note: r?.motionSeconds.map { LiveText.age($0.unixS, now: now) } ?? "none recorded")
            LiveRow("blood oxygen", r?.spo2Percent.map { "\(Int($0.value))%" },
                    note: r?.spo2Percent.map {
                        LiveText.age($0.unixS, now: now) + (r?.spo2Estimated == true ? " · estimated from the ring’s ratio" : "")
                    } ?? "recorded during sleep only")
            LiveRow("wear", r?.wear.map(LiveText.state),
                    note: r?.wear.map { LiveText.age($0.unixS, now: now) + ($0.text.isEmpty ? " · meaning not documented" : "") }
                        ?? "no wear change recorded")
            LiveRow("ring status", r?.state.map(LiveText.state),
                    note: r?.state.map { LiveText.age($0.unixS, now: now) } ?? "no status change recorded")
            if let counts = r?.lastHour, !counts.isEmpty {
                Text("Events in the last hour").font(Obs.mono(13)).foregroundStyle(Obs.ink2).padding(.top, 4)
                ForEach(counts, id: \.name) { row in
                    ObsStat(label: LiveText.eventName(row.name), value: "\(row.count)")
                }
            } else {
                LiveRow("events, last hour", r == nil ? nil : "0", note: r == nil ? "nothing synced yet" : nil)
            }
        }
    }

    // ── ring state ──

    @ViewBuilder
    private func stateSection(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                ObsTag("ring state · read-only", icon: "cpu")
                Spacer(minLength: 8)
                Button("Refresh") { Task { await live.refresh() } }
                    .font(Obs.mono(12)).foregroundStyle(live.phase == .idle ? Obs.ink : Obs.muted)
                    .frame(minHeight: 44)
                    .disabled(live.phase != .idle || ring.busy)
            }
            if let info = live.info {
                if let at = live.infoAt {
                    Text("Read \(BatteryStatus.ageText(of: at, now: now))").font(.footnote).foregroundStyle(Obs.ink2)
                }
                LiveRow("serial", info.serial)
                LiveRow("hardware", info.hardware, note: info.hardware == nil ? "the ring did not answer" : nil)
                LiveRow("firmware", info.firmware, note: info.firmware == nil ? "the ring did not answer" : nil)
                LiveRow("last cached pulse", info.cachedBpm.map { "\($0) bpm" }, note: "the ring does not say how old it is")
                LiveRow("last cached oxygen", info.cachedSpo2.map { "\($0)%" }, note: "the ring does not say how old it is")
                Text("Feature modes").font(Obs.mono(13)).foregroundStyle(Obs.ink2).padding(.top, 4)
                ForEach(info.features, id: \.name) { feature in
                    LiveRow(feature.name, feature.mode,
                            note: feature.mode == nil ? "the ring did not report it" : feature.state)
                }
                Text("Capabilities").font(Obs.mono(13)).foregroundStyle(Obs.ink2).padding(.top, 4)
                if info.capabilities.isEmpty {
                    Text("The ring did not report any.").font(.footnote).foregroundStyle(Obs.muted)
                }
                ForEach(Array(info.capabilities.enumerated()), id: \.offset) { _, capability in
                    ObsStat(label: capability.name, value: "v\(capability.version)")
                }
            } else {
                LiveRow("ring", nil, note: live.phase == .idle ? "not read yet" : "reading…")
            }
        }
    }
}

/// A label, its value or "—", and where the value comes from or why it is missing.
private struct LiveRow: View {
    let label: String
    let value: String?
    let note: String?
    init(_ label: String, _ value: String?, note: String? = nil) {
        self.label = label
        self.value = value
        self.note = note
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                Spacer(minLength: 12)
                Text(value ?? "—").font(Obs.mono(15, .medium)).monospacedDigit()
                    .foregroundStyle(value == nil ? Obs.muted : Obs.ink)
                    .multilineTextAlignment(.trailing)
            }
            if let note {
                Text(note).font(Obs.mono(11)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
