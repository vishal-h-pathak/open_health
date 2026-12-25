//! Live mode: opt-in streaming of heart rate and the accelerometer, plus read-only
//! ring state.
//!
//! # What is written to the ring
//!
//! Frames come from `oura_protocol::protocol` builders; the only feature written is
//! `feature::DAYTIME_HR`, and no function here takes a feature id from a caller.
//!
//! Start: `2f 02 20 02` (read daytime HR mode and subscription, which is saved by the
//! app *before* anything changes), `2f 03 22 02 03` (mode CONNECTED_LIVE),
//! `2f 03 26 02 02` (subscription LATEST), `06 07 20 00 00 00 <minutes u16> 00`
//! (accelerometer, time-boxed by the ring itself).
//! While running: the two heart-rate writes every 15 s (the ring reverts after about
//! 20 s) and `0c 00` (battery) every 60 s.
//! Stop: `06 04 00 00 00 00`, `2f 03 22 02 <saved mode>`, `2f 03 26 02 <saved
//! subscription>`, then `2f 02 20 02` to check that the ring reports the saved state.
//!
//! `OuraClient::live_heart_rate` is deliberately not used. It also sends
//! `1c 01 bf` (notification flags), which the ring cannot report and so nobody can
//! restore, and it always leaves the mode at AUTOMATIC instead of what it was.

use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Mutex;
use std::time::Duration;

use oura_link::client::{AcmSample, FeatureStatus, LIVE_HR_BURST_EVERY};
use oura_link::transport::{transact_until, Transport};
use oura_link::OuraClient;
use oura_protocol::device::Battery;
use oura_protocol::protocol::{self, feature, feature_mode, realtime, subscription_mode, Packet};
use oura_store::storage::Store;
use tokio::sync::watch;
use tokio::time::Instant;

use crate::{
    clock_rows, drain_into_store, parse_key, read_live_battery, storage_failure, FfiTransport,
    LiveBattery, RingSession, SyncError, SyncProgressListener,
};

/// Daytime heart-rate state of one ring, as it was before live mode changed it.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct HeartRateBaseline {
    pub serial: String,
    pub mode: u8,
    pub subscription: u8,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct RingCapability {
    pub name: String,
    pub version: u8,
}

/// One data feature's mode as the ring reports it. `mode` is `None` when the ring did
/// not answer for that feature.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct RingFeature {
    pub name: String,
    pub mode: Option<String>,
    pub state: Option<String>,
    pub subscribed: bool,
}

/// Read-only ring state, read once per connection.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct RingInfo {
    pub serial: String,
    pub hardware: Option<String>,
    pub firmware: Option<String>,
    pub api_version: Option<String>,
    pub bootloader: Option<String>,
    pub capabilities: Vec<RingCapability>,
    pub features: Vec<RingFeature>,
    /// The ring's last automatic values. It does not say when it measured them.
    pub cached_bpm: Option<u16>,
    pub cached_spo2: Option<u8>,
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum LiveStream {
    HeartRate,
    Accelerometer,
}

#[derive(uniffi::Enum, Clone, Debug)]
pub enum LiveEvent {
    Info { info: RingInfo },
    Battery { battery: LiveBattery },
    /// One beat. `bpm` is set only when the ring marked the interval valid.
    Beat { ibi_ms: u16, bpm: Option<u16> },
    /// The newest raw sample, with the spread of the vector length over the last
    /// quarter second in percent (0 = still).
    Motion { x: i16, y: i16, z: i16, spread_percent: f64 },
    StreamStarted { stream: LiveStream },
    StreamUnavailable { stream: LiveStream, reason: String },
}

/// Swift implements this to receive live mode.
#[uniffi::export(callback_interface)]
pub trait LiveListener: Send + Sync {
    fn on_event(&self, event: LiveEvent);
    /// Called before the ring is changed. Heart rate starts only if this returns true,
    /// so an app killed mid-stream can still restore the ring on its next connection.
    fn save_baseline(&self, baseline: HeartRateBaseline) -> bool;
    /// The ring has confirmed the saved state; the saved baseline can be deleted.
    fn baseline_restored(&self);
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum LiveEnd {
    /// Only the ring state was requested.
    InfoOnly,
    Stopped,
    TimeLimit,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct LiveReport {
    pub end: LiveEnd,
    /// True when everything live mode changed was confirmed restored by the ring.
    pub restored: bool,
}

/// Intervals, shortened by tests.
#[derive(Clone, Copy)]
struct Timing {
    burst: Duration,
    battery: Duration,
    motion: Duration,
    reply: Duration,
    retry: Duration,
}

const TIMING: Timing = Timing {
    burst: LIVE_HR_BURST_EVERY,
    battery: Duration::from_secs(60),
    motion: Duration::from_millis(250),
    reply: Duration::from_secs(3),
    retry: Duration::from_millis(300),
};
const RESTORE_ATTEMPTS: u32 = 3;
const DRAIN_TIMEOUT: Duration = Duration::from_secs(45);

/// Stop and extend signals of a session.
pub(crate) struct LiveControl {
    stop: watch::Sender<bool>,
    extend: watch::Sender<u32>,
}

impl LiveControl {
    pub(crate) fn new() -> Self {
        Self { stop: watch::channel(false).0, extend: watch::channel(0).0 }
    }
    async fn stopped(&self) {
        // The sender lives in `self`, so this cannot fail while it is awaited.
        let _ = self.stop.subscribe().wait_for(|stop| *stop).await;
    }
}

/// One request with a bounded wait. Safe while the ring is streaming, where the
/// client's quiet window would never elapse.
async fn ask<T: Transport>(
    transport: &T,
    request: &[u8],
    wait: Duration,
    is_reply: impl Fn(&Packet) -> bool,
) -> Option<Packet> {
    let terminal = |frame: &[u8]| Packet::parse_many(frame).iter().any(&is_reply);
    let frames = tokio::time::timeout(wait, transact_until(transport, request, wait, terminal))
        .await
        .ok()?
        .ok()?;
    frames.iter().flat_map(|f| Packet::parse_many(f)).find(|p| is_reply(p))
}

/// Read-only. `id` is always one of `protocol::CAPTURE_FEATURES`.
async fn feature_status<T: Transport>(transport: &T, id: u8, wait: Duration) -> Option<FeatureStatus> {
    let is_status = |p: &Packet| p.ext_tag() == Some(0x21) && p.payload.get(1) == Some(&id);
    let p = ask(transport, &protocol::req_feature_status(id), wait, |p| {
        // `00` is "unsupported", `2f` is "not authenticated".
        is_status(p) || matches!(p.ext_tag(), Some(0x00) | Some(0x2f))
    })
    .await?;
    (is_status(&p) && p.payload.len() >= 6).then(|| FeatureStatus {
        feature: p.payload[1],
        mode: p.payload[2],
        status: p.payload[3],
        state: p.payload[4],
        subscription: p.payload[5],
    })
}

/// Set daytime HR's mode and subscription. Returns the first non-zero result code.
async fn set_daytime_hr<T: Transport>(
    transport: &T,
    mode: u8,
    subscription: u8,
    wait: Duration,
) -> Result<(), Option<u8>> {
    let id = feature::DAYTIME_HR;
    for (request, reply) in [
        (protocol::req_set_feature_mode(id, mode), 0x23),
        (protocol::req_set_feature_subscription(id, subscription), 0x27),
    ] {
        let answer = ask(transport, &request, wait, |p| {
            p.ext_tag() == Some(reply) && p.payload.get(1) == Some(&id)
        })
        .await
        .and_then(|p| p.payload.get(2).copied());
        if answer != Some(0) {
            return Err(answer);
        }
    }
    Ok(())
}

/// The state to go back to. A ring already in CONNECTED_LIVE was left there by a client
/// that did not clean up, so it goes back to the normal background state.
fn baseline_from(serial: &str, status: &FeatureStatus) -> HeartRateBaseline {
    let (mode, subscription) = if status.mode == feature_mode::CONNECTED_LIVE {
        (feature_mode::AUTOMATIC, subscription_mode::OFF)
    } else {
        (status.mode, status.subscription)
    };
    HeartRateBaseline { serial: serial.into(), mode, subscription }
}

/// Put the saved state back and check it by reading it from the ring.
async fn restore_heart_rate<T: Transport>(transport: &T, saved: &HeartRateBaseline, timing: Timing) -> bool {
    if saved.mode > feature_mode::REQUESTED {
        return false; // never a state this module saves
    }
    for attempt in 0..RESTORE_ATTEMPTS {
        if attempt > 0 {
            tokio::time::sleep(timing.retry).await;
        }
        let _ = set_daytime_hr(transport, saved.mode, saved.subscription, timing.reply).await;
        if let Some(now) = feature_status(transport, feature::DAYTIME_HR, timing.reply).await {
            if (now.mode, now.subscription) == (saved.mode, saved.subscription) {
                return true;
            }
        }
    }
    false
}

async fn stop_accelerometer<T: Transport>(transport: &T, timing: Timing) -> bool {
    for _ in 0..RESTORE_ATTEMPTS {
        let reply = ask(transport, &protocol::req_realtime_off(), timing.reply, |p| p.tag == 0x07).await;
        if reply.is_some_and(|p| p.payload.first() == Some(&0)) {
            return true;
        }
    }
    false
}

/// Result codes as named by open_oura's CLI for the feature commands.
fn result_reason(code: Option<u8>) -> String {
    match code {
        Some(1) => "this ring does not support it".into(),
        Some(2) => "the ring says it is not available now".into(),
        Some(3) => "ring not worn".into(),
        Some(5) => "ring battery too low".into(),
        Some(code) => format!("the ring refused (code {code})"),
        None => "the ring did not answer".into(),
    }
}

/// One daytime-HR push: `28 02 <status> <state> <time u16> <ibi word>`. The word holds a
/// 12-bit interval and a 4-bit validity where 1 is valid.
fn parse_beat(p: &Packet) -> Option<LiveEvent> {
    if p.ext_tag() != Some(0x28) || p.payload.get(1) != Some(&feature::DAYTIME_HR) || p.payload.len() < 8 {
        return None;
    }
    let word = u16::from_le_bytes([p.payload[6], p.payload[7]]);
    let ibi_ms = word & 0x0fff;
    let valid = word >> 12 == 1 && (300..=2000).contains(&ibi_ms);
    Some(LiveEvent::Beat { ibi_ms, bpm: valid.then(|| 60_000 / ibi_ms) })
}

/// Standard deviation of the vector length, in percent of its mean.
fn spread_percent(magnitudes: &[f64]) -> f64 {
    let n = magnitudes.len() as f64;
    let mean = magnitudes.iter().sum::<f64>() / n.max(1.0);
    if mean <= 0.0 {
        return 0.0;
    }
    let variance = magnitudes.iter().map(|m| (m - mean).powi(2)).sum::<f64>() / n;
    variance.sqrt() / mean * 100.0
}

/// What live mode has changed on the ring so far. Written before the change is sent.
#[derive(Default)]
struct Changed {
    heart_rate: Option<HeartRateBaseline>,
    accelerometer: bool,
}

fn minutes(limit: Duration) -> u16 {
    limit.as_secs().div_ceil(60).clamp(1, 60) as u16
}

/// What to stream from and to.
struct Streaming<'a, T: Transport> {
    transport: &'a T,
    serial: &'a str,
    limit: Duration,
    control: &'a LiveControl,
    listener: &'a dyn LiveListener,
    /// A state from an earlier session that could not be restored yet. It stays the one
    /// to go back to.
    unresolved: Option<HeartRateBaseline>,
    timing: Timing,
}

/// Stream until the time limit. Returning or being dropped leaves the ring changed; the
/// caller restores it from `changed`.
async fn stream<T: Transport>(s: &Streaming<'_, T>, changed: &Mutex<Changed>) {
    let Streaming { transport, serial, limit, control, listener, unresolved, timing } = s;
    let (transport, limit, timing) = (*transport, *limit, *timing);
    let mut frames = transport.subscribe();
    let mut extend = control.extend.subscribe();
    let unavailable = |stream, reason| listener.on_event(LiveEvent::StreamUnavailable { stream, reason });

    let mut heart_rate = false;
    match feature_status(transport, feature::DAYTIME_HR, timing.reply).await {
        None => unavailable(
            LiveStream::HeartRate,
            "the ring did not report its heart-rate mode, so nothing was changed".into(),
        ),
        Some(status) => {
            let saved = unresolved.clone().unwrap_or_else(|| baseline_from(serial, &status));
            if listener.save_baseline(saved.clone()) {
                changed.lock().unwrap().heart_rate = Some(saved);
                let started =
                    set_daytime_hr(transport, feature_mode::CONNECTED_LIVE, subscription_mode::LATEST, timing.reply)
                        .await;
                // Not worn (3) can change while the screen is open, so keep asking.
                heart_rate = matches!(started, Ok(()) | Err(Some(3)));
                match started {
                    Ok(()) => listener.on_event(LiveEvent::StreamStarted { stream: LiveStream::HeartRate }),
                    Err(code) => unavailable(LiveStream::HeartRate, result_reason(code)),
                }
            } else {
                unavailable(
                    LiveStream::HeartRate,
                    "this iPhone could not save the ring's current setting, so nothing was changed".into(),
                );
            }
        }
    }

    changed.lock().unwrap().accelerometer = true;
    let request = |limit| protocol::req_set_realtime(realtime::ACM, minutes(limit), 0);
    match ask(transport, &request(limit), timing.reply, |p| p.tag == 0x07).await {
        Some(p) if p.payload.first() == Some(&0) => {
            listener.on_event(LiveEvent::StreamStarted { stream: LiveStream::Accelerometer })
        }
        Some(p) => unavailable(
            LiveStream::Accelerometer,
            format!("the ring refused (code {})", p.payload.first().copied().unwrap_or(255)),
        ),
        None => unavailable(LiveStream::Accelerometer, "the ring did not answer".into()),
    }

    let mut deadline = Instant::now() + limit;
    let mut next_burst = Instant::now() + timing.burst;
    let mut next_battery = Instant::now() + timing.battery;
    let mut next_motion = Instant::now();
    let mut magnitudes = Vec::new();
    loop {
        tokio::select! {
            _ = tokio::time::sleep_until(deadline) => return,
            _ = extend.changed() => {
                deadline = Instant::now() + limit;
                let _ = transport.write(&request(limit)).await;
            }
            _ = tokio::time::sleep_until(next_burst) => {
                next_burst = Instant::now() + timing.burst;
                if heart_rate {
                    let id = feature::DAYTIME_HR;
                    let _ = transport.write(&protocol::req_set_feature_mode(id, feature_mode::CONNECTED_LIVE)).await;
                    let _ = transport
                        .write(&protocol::req_set_feature_subscription(id, subscription_mode::LATEST))
                        .await;
                }
            }
            _ = tokio::time::sleep_until(next_battery) => {
                next_battery = Instant::now() + timing.battery;
                // The reply is picked up with the other frames below.
                let _ = transport.write(&protocol::req_battery()).await;
            }
            frame = frames.recv() => {
                // Lagged: older frames were dropped, newer ones follow.
                let Ok(frame) = frame else { continue };
                for p in Packet::parse_many(&frame) {
                    if let Some(beat) = parse_beat(&p) {
                        listener.on_event(beat);
                    } else if let Some(battery) = Battery::parse(&p).and_then(LiveBattery::checked) {
                        listener.on_event(LiveEvent::Battery { battery });
                    } else if p.tag == realtime::ACM_RESPONSE_TAG {
                        let samples = AcmSample::parse_frame(&p.encode());
                        magnitudes.extend(samples.iter().map(AcmSample::magnitude));
                        if let (Some(s), true) = (samples.last(), Instant::now() >= next_motion) {
                            next_motion = Instant::now() + timing.motion;
                            listener.on_event(LiveEvent::Motion {
                                x: s.x, y: s.y, z: s.z, spread_percent: spread_percent(&magnitudes),
                            });
                            magnitudes.clear();
                        }
                    }
                }
            }
        }
    }
}

/// Undo everything in `changed`. True when the ring confirmed all of it.
async fn restore<T: Transport>(
    transport: &T,
    changed: &Mutex<Changed>,
    listener: &dyn LiveListener,
    timing: Timing,
) -> bool {
    let (saved, accelerometer) = {
        let changed = changed.lock().unwrap();
        (changed.heart_rate.clone(), changed.accelerometer)
    };
    // First, because it silences the busiest stream.
    let still = !accelerometer || stop_accelerometer(transport, timing).await;
    let heart_rate = match saved {
        None => true,
        Some(saved) => {
            let restored = restore_heart_rate(transport, &saved, timing).await;
            if restored {
                listener.baseline_restored();
            }
            restored
        }
    };
    still && heart_rate
}

/// Stream until stopped or out of time, then always restore the ring.
async fn stream_and_restore<T: Transport>(s: Streaming<'_, T>) -> LiveReport {
    let changed = Mutex::new(Changed::default());
    let end = tokio::select! {
        biased;
        _ = s.control.stopped() => LiveEnd::Stopped,
        _ = stream(&s, &changed) => LiveEnd::TimeLimit,
    };
    let restored = restore(s.transport, &changed, s.listener, s.timing).await;
    LiveReport { end, restored }
}

fn mode_name(mode: u8) -> String {
    match mode {
        feature_mode::OFF => "off".into(),
        feature_mode::AUTOMATIC => "automatic".into(),
        feature_mode::REQUESTED => "on request".into(),
        feature_mode::CONNECTED_LIVE => "live".into(),
        other => format!("mode {other}"),
    }
}

fn state_name(state: u8) -> String {
    match state {
        0 => "idle".into(),
        1 => "scanning".into(),
        2 => "measuring".into(),
        3 => "processing".into(),
        other => format!("state {other}"),
    }
}

/// Display names only; unknown ids stay numeric.
fn capability_name(id: u8) -> String {
    match id {
        0x00 => "Firmware update".into(),
        feature::RESEARCH_DATA => "Research data".into(),
        0x0c => "Experimental".into(),
        feature::CHARGING_CONTROL => "Charging control".into(),
        protocol::capability::AMBIENT_LIGHT => "Ambient light".into(),
        protocol::capability::RAW_DATA_SAMPLER => "Raw data sampler".into(),
        protocol::capability::ATLAS => "Atlas (bioZ)".into(),
        id => protocol::CAPTURE_FEATURES
            .iter()
            .find(|f| f.0 == id)
            .map(|f| f.1.to_string())
            .unwrap_or_else(|| format!("Feature 0x{id:02x}")),
    }
}

async fn read_info<T: Transport>(client: &OuraClient<T>, serial: String, timing: Timing) -> RingInfo {
    let firmware = client.firmware().await.ok();
    let hardware = client.hardware_id().await.ok();
    let capabilities = client.capabilities().await.unwrap_or_default();
    let mut features = Vec::new();
    for (id, name) in protocol::CAPTURE_FEATURES {
        let status = feature_status(client.transport(), id, timing.reply).await;
        features.push(RingFeature {
            name: name.into(),
            mode: status.map(|s| mode_name(s.mode)),
            state: status.map(|s| state_name(s.state)),
            subscribed: status.is_some_and(|s| s.subscription != subscription_mode::OFF),
        });
    }
    let hr = client.feature_latest(feature::DAYTIME_HR).await.unwrap_or_default();
    let oxygen = client.feature_latest(feature::SPO2).await.unwrap_or_default();
    RingInfo {
        serial,
        hardware,
        api_version: firmware.as_ref().map(|i| i.api_version.clone()),
        bootloader: firmware.as_ref().map(|i| i.bootloader_version.clone()),
        firmware: firmware.map(|i| i.firmware_version),
        capabilities: capabilities
            .into_iter()
            .map(|c| RingCapability { name: capability_name(c.feature), version: c.value })
            .collect(),
        features,
        cached_bpm: hr.bpm,
        cached_spo2: oxygen.spo2_percent.filter(|p| (70..=100).contains(p)),
    }
}

/// Restore a state left behind by a live session that lost its link. Does nothing when
/// the saved state belongs to another ring.
pub(crate) async fn restore_pending<T: Transport>(
    transport: &T,
    serial: &str,
    pending: Option<&HeartRateBaseline>,
) -> bool {
    match pending {
        Some(saved) if saved.serial == serial => restore_heart_rate(transport, saved, TIMING).await,
        _ => false,
    }
}

struct Quiet;
impl SyncProgressListener for Quiet {
    fn on_progress(&self, _: String, _: u64, _: u32) {}
}

#[uniffi::export(async_runtime = "tokio")]
impl RingSession {
    /// Authenticate and read the ring's state; with `stream`, then stream heart rate and
    /// the accelerometer for up to `limit_seconds`.
    ///
    /// `stop_live` ends it at any point and the ring is restored before this returns.
    /// `cancel` is only for a dead link: nothing can be restored over it, so the saved
    /// baseline stays with the app, which passes it as `pending` next time (or to a
    /// sync through `set_pending_restore`).
    pub async fn live(
        &self,
        key_hex: String,
        stream: bool,
        limit_seconds: u32,
        pending: Option<HeartRateBaseline>,
        listener: Box<dyn LiveListener>,
    ) -> Result<LiveReport, SyncError> {
        let mut cancelled = self.stop.subscribe();
        tokio::select! {
            biased;
            reason = cancelled.wait_for(Option::is_some) => Err(SyncError::Interrupted {
                reason: reason.ok().and_then(|r| r.clone()).unwrap_or_else(|| "cancelled".into()) }),
            result = self.live_inner(key_hex, stream, limit_seconds, pending, listener) => result,
        }
    }

    /// End live mode cleanly: the ring is restored before `live` returns.
    pub fn stop_live(&self) {
        self.live_control.stop.send_replace(true);
    }

    /// Restart the time limit.
    pub fn extend_live(&self) {
        self.live_control.extend.send_modify(|n| *n = n.wrapping_add(1));
    }

    /// Save the history recorded since the last sync, over the live connection. A short
    /// incremental drain only: recovering a stale cursor is left to a full sync.
    /// Returns the number of new events.
    pub async fn drain_live(&self, db_path: String) -> Result<u32, SyncError> {
        let mut cancelled = self.stop.subscribe();
        tokio::select! {
            biased;
            _ = cancelled.wait_for(Option::is_some) => Err(SyncError::Interrupted { reason: "cancelled".into() }),
            _ = self.live_control.stopped() => Err(SyncError::Interrupted { reason: "live mode stopped".into() }),
            _ = tokio::time::sleep(DRAIN_TIMEOUT) => Err(SyncError::Failed("the ring's history took too long".into())),
            result = self.drain_live_inner(db_path) => result,
        }
    }

    /// Have the next `sync` restore this state after it authenticates.
    pub fn set_pending_restore(&self, baseline: HeartRateBaseline) {
        *self.pending_restore.lock().unwrap() = Some(baseline);
    }

    /// True once `sync` has restored the state from `set_pending_restore`.
    pub fn pending_restored(&self) -> bool {
        self.pending_restored.load(Ordering::Relaxed)
    }
}

impl RingSession {
    fn live_transport(&self) -> FfiTransport {
        FfiTransport { tx: self.tx.clone(), writer: self.writer.clone() }
    }

    async fn live_inner(
        &self,
        key_hex: String,
        stream: bool,
        limit_seconds: u32,
        pending: Option<HeartRateBaseline>,
        listener: Box<dyn LiveListener>,
    ) -> Result<LiveReport, SyncError> {
        let key = parse_key(&key_hex)
            .ok_or_else(|| SyncError::Failed("auth key must be 32 hex chars".into()))?;
        let client = OuraClient::new(self.live_transport());
        let listener = listener.as_ref();
        let prepare = async {
            client.authenticate(&key).await.map_err(|e| SyncError::Failed(e.to_string()))?;
            self.authenticated.store(true, Ordering::Relaxed);
            // The same registration every sync sends; it lasts for this connection.
            let _ = client.setup_app_stream().await;
            let serial = client.serial().await.map_err(|e| SyncError::Failed(e.to_string()))?;
            *self.ring_serial.lock().unwrap() = Some(serial.clone());
            let mut unresolved = pending.filter(|p| p.serial == serial);
            if restore_pending(client.transport(), &serial, unresolved.as_ref()).await {
                listener.baseline_restored();
                unresolved = None;
            }
            if let Some(battery) = read_live_battery(&client).await {
                listener.on_event(LiveEvent::Battery { battery });
            }
            let info = read_info(&client, serial.clone(), TIMING).await;
            listener.on_event(LiveEvent::Info { info });
            Ok::<_, SyncError>((serial, unresolved))
        };
        let (serial, unresolved) = tokio::select! {
            biased;
            _ = self.live_control.stopped() => {
                return Ok(LiveReport { end: LiveEnd::Stopped, restored: true });
            }
            prepared = prepare => prepared?,
        };
        if !stream {
            return Ok(LiveReport { end: LiveEnd::InfoOnly, restored: true });
        }
        let limit = Duration::from_secs(limit_seconds.clamp(1, 3600).into());
        let report = stream_and_restore(Streaming {
            transport: client.transport(),
            serial: &serial,
            limit,
            control: &self.live_control,
            listener,
            unresolved,
            timing: TIMING,
        })
        .await;
        // The closing level, for the battery log.
        if let Some(battery) = read_live_battery(&client).await {
            listener.on_event(LiveEvent::Battery { battery });
        }
        Ok(report)
    }

    async fn drain_live_inner(&self, db_path: String) -> Result<u32, SyncError> {
        let serial = self
            .ring_serial()
            .ok_or_else(|| SyncError::Failed("the ring is not connected yet".into()))?;
        let store = Mutex::new(Store::open(&db_path).map_err(|e| storage_failure("open", e, 0))?);
        let cursor = {
            let store = store.lock().unwrap();
            store.upsert_device(&serial, None, None).map_err(|e| storage_failure("upsert_device", e, 0))?;
            store.cursor(&serial).map_err(|e| storage_failure("read_cursor", e, 0))?
        };
        let client = OuraClient::new(self.live_transport());
        let inserted = AtomicU32::new(0);
        drain_into_store(&client, cursor, &serial, &store, &inserted, &Mutex::new(None), &Quiet).await?;
        Ok(inserted.into_inner())
    }
}

// ── latest recorded values ──────────────────────────────────────────────────

#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct RecordedValue {
    pub value: f64,
    pub unix_s: f64,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct RecordedBeats {
    pub ibi_ms: u16,
    pub bpm: u16,
    /// Beats of that record the ring marked good, out of all of them.
    pub good: u32,
    pub total: u32,
    pub unix_s: f64,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct RecordedState {
    pub code: u8,
    /// The ring's own wording, often empty.
    pub text: String,
    pub unix_s: f64,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct RecordedCount {
    pub name: String,
    pub count: u32,
}

/// The newest stored value of each kind, and the events of the last hour by type.
#[derive(uniffi::Record, Clone, Debug, Default, PartialEq)]
pub struct LatestRecorded {
    /// From `sleep_temp_event`, the only skin-temperature series; night only.
    pub skin_temp_c: Option<RecordedValue>,
    pub beats: Option<RecordedBeats>,
    pub wear: Option<RecordedState>,
    pub state: Option<RecordedState>,
    /// Seconds of motion in the last motion record.
    pub motion_seconds: Option<RecordedValue>,
    pub spo2_percent: Option<RecordedValue>,
    /// The oxygen value was computed here from the ring's R ratio.
    pub spo2_estimated: bool,
    pub last_hour: Vec<RecordedCount>,
}

/// Read the newest recorded values of ring `serial`. Empty when there is no database.
#[uniffi::export]
pub fn latest_recorded(db_path: String, serial: String, now_unix: f64) -> LatestRecorded {
    read_latest(&db_path, &serial, now_unix).unwrap_or_default()
}

fn read_latest(db_path: &str, serial: &str, now: f64) -> Result<LatestRecorded, String> {
    let conn = rusqlite::Connection::open_with_flags(db_path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(|e| e.to_string())?;
    let clock = oura_summary::ring_time::RingClock::from_events(&clock_rows(&conn)?);
    let mut stmt = conn
        .prepare(
            "SELECT ring_timestamp, captured_unix, decoded_json FROM events \
             WHERE serial = ?1 AND name = ?2 AND decoded_json IS NOT NULL \
             ORDER BY captured_unix DESC, id DESC LIMIT 50",
        )
        .map_err(|e| e.to_string())?;
    // The last 50 records of a type, newest first.
    let mut newest = |name: &str| -> Result<Vec<(f64, serde_json::Value)>, String> {
        let rows = stmt
            .query_map([serial, name], |r| {
                Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?, r.get::<_, String>(2)?))
            })
            .map_err(|e| e.to_string())?
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())?;
        let mut rows: Vec<_> = rows
            .into_iter()
            .filter_map(|(ds, captured, json)| {
                Some((clock.unix_s(ds, captured), serde_json::from_str(&json).ok()?))
            })
            .collect();
        rows.sort_by(|a, b| b.0.total_cmp(&a.0));
        Ok(rows)
    };
    let last_number = |v: &serde_json::Value| v.as_array()?.last()?.as_f64();
    let state = |rows: Vec<(f64, serde_json::Value)>| {
        rows.into_iter().find_map(|(unix_s, v)| {
            Some(RecordedState {
                code: v["state"].as_u64()? as u8,
                text: v["text"].as_str().unwrap_or_default().into(),
                unix_s,
            })
        })
    };

    let mut out = LatestRecorded {
        skin_temp_c: newest("sleep_temp_event")?
            .into_iter()
            .find_map(|(unix_s, v)| Some(RecordedValue { value: last_number(&v["temps_c"])?, unix_s })),
        beats: newest("green_ibi_quality_event")?.into_iter().find_map(|(unix_s, v)| {
            let (ibi, quality) = (v["ibi_ms"].as_array()?, v["quality"].as_array()?);
            let good: Vec<u16> = ibi
                .iter()
                .zip(quality)
                .filter(|(_, q)| q.as_u64() == Some(1))
                .filter_map(|(i, _)| i.as_u64().filter(|i| (300..=2000).contains(i)).map(|i| i as u16))
                .collect();
            let ibi_ms = *good.last()?;
            Some(RecordedBeats {
                ibi_ms,
                bpm: 60_000 / ibi_ms,
                good: good.len() as u32,
                total: ibi.len() as u32,
                unix_s,
            })
        }),
        wear: state(newest("wear_event")?),
        state: state(newest("state_change")?),
        motion_seconds: newest("motion_event")?
            .into_iter()
            .find_map(|(unix_s, v)| Some(RecordedValue { value: v["motion_seconds"].as_f64()?, unix_s })),
        ..Default::default()
    };
    let direct = newest("spo2_event")?.into_iter().find_map(|(unix_s, v)| {
        let value = last_number(&v["spo2_percent"]).filter(|p| (70.0..=100.0).contains(p))?;
        Some(RecordedValue { value, unix_s })
    });
    let ratio = newest("spo2_r_pi_event")?.into_iter().find_map(|(unix_s, v)| {
        Some(RecordedValue { value: oura_summary::spo2_pct(last_number(&v["r"])?).round(), unix_s })
    });
    let date = |v: &Option<RecordedValue>| v.as_ref().map(|v| v.unix_s);
    out.spo2_estimated = date(&ratio) > date(&direct);
    out.spo2_percent = if out.spo2_estimated { ratio } else { direct };

    // Nothing recorded in the last hour can have been captured before it.
    let mut stmt = conn
        .prepare("SELECT name, ring_timestamp, captured_unix FROM events WHERE serial = ?1 AND captured_unix >= ?2")
        .map_err(|e| e.to_string())?;
    let rows = stmt
        .query_map(rusqlite::params![serial, (now - 3600.0) as i64], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?))
        })
        .map_err(|e| e.to_string())?;
    let mut counts = std::collections::BTreeMap::<String, u32>::new();
    for row in rows {
        let (name, ds, captured) = row.map_err(|e| e.to_string())?;
        if clock.unix_s(ds, captured) >= now - 3600.0 {
            *counts.entry(name).or_default() += 1;
        }
    }
    out.last_hour = counts.into_iter().map(|(name, count)| RecordedCount { name, count }).collect();
    out.last_hour.sort_by(|a, b| b.count.cmp(&a.count));
    Ok(out)
}

#[cfg(test)]
#[path = "live_tests.rs"]
mod tests;
