//! Live mode: opt-in streaming of heart rate and the accelerometer, plus read-only
//! ring state.
//!
//! # What is sent to the ring
//!
//! Frames come from `oura_protocol::protocol` builders. The only feature whose setting is
//! written is `feature::DAYTIME_HR`, and no function here takes a feature id from a caller.
//!
//! Every connection: `2f 01 2b` and `2f .. 2d <encrypted nonce>` (auth), then
//! `18 03 08 00 10` (serial). If an earlier session left something to restore, the restore
//! writes below follow. `0c 00` reads the battery.
//!
//! Reading the ring's state, also before streaming: `18 03 18 00 10` (hardware id),
//! `16 01 02` (stream registration for this connection, as in every sync; a Ring 5 gets the
//! further registrations of `OuraClient::setup_app_stream`), `08 03 00 00 00` (firmware),
//! `2f 02 01 00` and `2f 02 01 01` (capabilities), `2f 02 20 <id>` for each of
//! `protocol::CAPTURE_FEATURES` (status), `2f 02 24 02` and `2f 02 24 04` (cached values).
//!
//! Start: `2f 02 20 02` (heart-rate mode and subscription, which the app saves *before*
//! anything changes), `2f 03 22 02 03` (mode CONNECTED_LIVE), `2f 03 26 02 02`
//! (subscription LATEST), `06 07 20 00 00 00 <minutes u16> 00` (accelerometer, time-boxed
//! by the ring itself).
//! While running: the two heart-rate writes every 15 s (the ring reverts after about
//! 20 s), `0c 00` every 60 s, and the accelerometer request again when the limit is extended.
//! Saving history: `28 01 00`, then `2f 0c 41 ..`, or `10 09 ..` on a ring without it.
//! Restore: `2f 03 22 02 <saved mode>`, `2f 03 26 02 <saved subscription>`,
//! `06 04 00 00 00 00`, then `2f 02 20 02` to read the setting back; at the end `0c 00`.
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
use tokio::sync::{broadcast::error::RecvError, watch};
use tokio::time::Instant;

use crate::oxygen::OxygenMode;
use crate::{
    clock_rows, drain_into_store, parse_key, read_live_battery, storage_failure, FfiTransport,
    LiveBattery, RingSession, SyncError, SyncProgressListener,
};

/// Daytime heart-rate setting of a ring.
#[derive(uniffi::Record, Clone, Copy, Debug, PartialEq, Eq)]
pub struct HeartRateSetting {
    pub mode: u8,
    pub subscription: u8,
}

impl HeartRateSetting {
    /// Only values a ring is known to report may ever be written back to one.
    fn is_known(&self) -> bool {
        self.mode <= feature_mode::REQUESTED
            && [
                subscription_mode::OFF,
                subscription_mode::STATE,
                subscription_mode::LATEST,
                subscription_mode::FEATURE_DATA,
            ]
            .contains(&self.subscription)
    }
}

/// What has to be undone on ring `serial`.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct RingRestore {
    pub serial: String,
    /// The setting from before live mode, when live mode may have changed it.
    pub heart_rate: Option<HeartRateSetting>,
    /// The accelerometer stream may be running.
    pub accelerometer: bool,
}

impl RingRestore {
    fn is_empty(&self) -> bool {
        self.heart_rate.is_none() && !self.accelerometer
    }
}

/// Whether the app's stored copy of a setting can be written to a ring.
#[uniffi::export]
pub fn is_restorable(setting: HeartRateSetting) -> bool {
    setting.is_known()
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
    /// Whether the ring measures blood oxygen by itself; `None` when it did not say.
    pub oxygen_mode: Option<OxygenMode>,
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
    /// The ring is about to be changed; its old state is saved.
    Streaming,
    /// One beat. `bpm` is set only when the ring marked the interval valid.
    Beat { ibi_ms: u16, bpm: Option<u16> },
    /// The newest raw sample, with the spread of the vector length over the last
    /// quarter second in percent (0 = still).
    Motion { x: i16, y: i16, z: i16, spread_percent: f64 },
    StreamStarted { stream: LiveStream },
    StreamUnavailable { stream: LiveStream, reason: String },
    /// Streaming is over and the ring is being restored; it cannot be extended any more.
    Stopping,
}

/// Swift implements this to receive live mode.
#[uniffi::export(callback_interface)]
pub trait LiveListener: Send + Sync {
    fn on_event(&self, event: LiveEvent);
    /// Called before the ring is changed. Nothing is changed unless this returns true, so
    /// an app killed mid-stream can still restore the ring on its next connection.
    fn save_restore(&self, restore: RingRestore) -> bool;
    /// What the ring has not confirmed after a restore. When empty, the saved copy can go.
    fn restore_remaining(&self, remaining: RingRestore);
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum LiveMode {
    /// Only undo what an earlier session left behind.
    Restore,
    /// Also read the ring's state.
    Info,
    /// Then stream.
    Stream,
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum LiveEnd {
    /// `Restore` or `Info` finished.
    Done,
    Stopped,
    TimeLimit,
    /// The ring's heart-rate setting is one this code does not know, or it could not be
    /// saved. Nothing was changed.
    Refused,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct LiveReport {
    pub end: LiveEnd,
    /// True when the ring confirmed that nothing is left to restore.
    pub restored: bool,
}

/// Intervals, shortened by tests.
#[derive(Clone, Copy)]
pub(crate) struct Timing {
    burst: Duration,
    battery: Duration,
    motion: Duration,
    pub(crate) reply: Duration,
    retry: Duration,
    /// Everything before streaming, including a leftover restore.
    pub(crate) prepare: Duration,
    /// One deadline for all restore writes, checks and retries. With the closing battery
    /// read (2 s) and the wait for a drain (1 s) it stays below the app's 20 s stop limit.
    restore: Duration,
    /// The same for a sync, which may have only 25 s in the background.
    sync_restore: Duration,
}

pub(crate) const TIMING: Timing = Timing {
    burst: LIVE_HR_BURST_EVERY,
    battery: Duration::from_secs(60),
    motion: Duration::from_millis(250),
    reply: Duration::from_secs(3),
    retry: Duration::from_millis(300),
    prepare: Duration::from_secs(30),
    restore: Duration::from_secs(12),
    sync_restore: Duration::from_secs(6),
};
const DRAIN_TIMEOUT: Duration = Duration::from_secs(45);

/// Stop and extend signals of a session.
pub(crate) struct LiveControl {
    stop: watch::Sender<bool>,
    extend: watch::Sender<u32>,
    /// Set when streaming is over, for whatever reason.
    ending: watch::Sender<bool>,
    /// Held by a running history drain.
    drain: tokio::sync::Mutex<()>,
    pub(crate) timing: Timing,
}

impl LiveControl {
    pub(crate) fn new() -> Self {
        Self {
            stop: watch::channel(false).0,
            extend: watch::channel(0).0,
            ending: watch::channel(false).0,
            drain: tokio::sync::Mutex::new(()),
            timing: TIMING,
        }
    }
    // The senders live in `self`, so these waits cannot fail while it is awaited.
    async fn stopped(&self) {
        let _ = self.stop.subscribe().wait_for(|stop| *stop).await;
    }
    async fn ended(&self) {
        let _ = self.ending.subscribe().wait_for(|end| *end).await;
    }
    /// End a running history drain and wait until it can send nothing more.
    async fn end_drains(&self) {
        self.ending.send_replace(true);
        let _ = tokio::time::timeout(Duration::from_secs(1), self.drain.lock()).await;
    }
}

/// One request with a bounded wait. Safe while the ring is streaming, where the
/// client's quiet window would never elapse.
pub(crate) async fn ask<T: Transport>(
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
pub(crate) async fn feature_status<T: Transport>(
    transport: &T,
    id: u8,
    wait: Duration,
) -> Option<FeatureStatus> {
    let p = ask(transport, &protocol::req_feature_status(id), wait, |p| {
        // `00` is "unsupported", `2f` is "not authenticated".
        parse_status(p, id).is_some() || matches!(p.ext_tag(), Some(0x00) | Some(0x2f))
    })
    .await?;
    parse_status(&p, id)
}

fn parse_status(p: &Packet, id: u8) -> Option<FeatureStatus> {
    let matches = p.ext_tag() == Some(0x21) && p.payload.get(1) == Some(&id) && p.payload.len() >= 6;
    matches.then(|| FeatureStatus {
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

/// The setting to go back to, or `None` for one this code does not know. Live leftovers
/// of a client that did not clean up become the normal background state: CONNECTED_LIVE,
/// or AUTOMATIC with the live subscription still on.
fn setting_before(status: &FeatureStatus) -> Option<HeartRateSetting> {
    let found = HeartRateSetting { mode: status.mode, subscription: status.subscription };
    let leftover = found.mode == feature_mode::CONNECTED_LIVE
        || (found.mode == feature_mode::AUTOMATIC && found.subscription == subscription_mode::LATEST);
    if leftover {
        return Some(HeartRateSetting { mode: feature_mode::AUTOMATIC, subscription: subscription_mode::OFF });
    }
    found.is_known().then_some(found)
}

/// Undo `what` within `budget` and return what the ring has not confirmed.
///
/// All writes go out before any reply is awaited, so a silent or refusing ring still gets
/// every one of them. Heart rate is judged only by reading it back, the accelerometer by
/// its acknowledgement. `acks_due` counts accelerometer requests from streaming that are
/// still unanswered: the ring answers in order, so those replies are not the one for "off".
async fn restore<T: Transport>(
    transport: &T,
    what: &RingRestore,
    mut acks_due: u32,
    budget: Duration,
    timing: Timing,
) -> RingRestore {
    let id = feature::DAYTIME_HR;
    let deadline = Instant::now() + budget;
    let mut left = what.clone();
    left.heart_rate = left.heart_rate.filter(HeartRateSetting::is_known);
    while !left.is_empty() && Instant::now() < deadline {
        let mut frames = transport.subscribe();
        let mut writes = Vec::new();
        if let Some(saved) = left.heart_rate {
            writes.push(protocol::req_set_feature_mode(id, saved.mode));
            writes.push(protocol::req_set_feature_subscription(id, saved.subscription));
        }
        if left.accelerometer {
            writes.push(protocol::req_realtime_off());
        }
        if left.heart_rate.is_some() {
            writes.push(protocol::req_feature_status(id));
        }
        for write in &writes {
            let _ = transport.write(write).await;
        }

        let (mut read_back, mut acknowledged) = (left.heart_rate.is_none(), !left.accelerometer);
        let until = deadline.min(Instant::now() + timing.reply);
        while !(read_back && acknowledged) {
            let frame = match tokio::time::timeout_at(until, frames.recv()).await {
                Ok(Ok(frame)) => frame,
                Ok(Err(RecvError::Lagged(_))) => continue,
                Ok(Err(RecvError::Closed)) | Err(_) => break,
            };
            for p in Packet::parse_many(&frame) {
                if let Some(now) = parse_status(&p, id) {
                    read_back = true;
                    if left.heart_rate.is_some_and(|s| (s.mode, s.subscription) == (now.mode, now.subscription)) {
                        left.heart_rate = None;
                    }
                } else if p.tag == 0x07 && !acknowledged {
                    if acks_due > 0 {
                        acks_due -= 1;
                    } else {
                        acknowledged = true;
                        left.accelerometer = p.payload.first() != Some(&0);
                    }
                }
            }
        }
        acks_due = 0;
        if !left.is_empty() {
            tokio::time::sleep_until(deadline.min(Instant::now() + timing.retry)).await;
        }
    }
    left
}

/// Result codes as named by open_oura's CLI for the feature commands.
pub(crate) fn result_reason(code: Option<u8>) -> String {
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

fn minutes(limit: Duration) -> u16 {
    limit.as_secs().div_ceil(60).clamp(1, 60) as u16
}

/// What live mode has changed on the ring so far. Written before the change is sent.
struct Changed {
    restore: RingRestore,
    /// Accelerometer requests the ring has not answered yet.
    acks_due: u32,
}

/// What to stream from and to.
struct Streaming<'a, T: Transport> {
    transport: &'a T,
    limit: Duration,
    control: &'a LiveControl,
    listener: &'a dyn LiveListener,
    /// The ring reported its heart-rate setting, so it may be changed.
    heart_rate: bool,
    /// The state to go back to.
    restore: RingRestore,
}

/// Stream until the time limit. Returning or being dropped leaves the ring changed; the
/// caller restores it from `changed`.
async fn stream<T: Transport>(s: &Streaming<'_, T>, changed: &Mutex<Changed>) {
    let Streaming { transport, limit, control, listener, .. } = s;
    let (transport, limit, timing) = (*transport, *limit, control.timing);
    let mut frames = transport.subscribe();
    let mut extend = control.extend.subscribe();
    let unavailable = |stream, reason| listener.on_event(LiveEvent::StreamUnavailable { stream, reason });

    let mut heart_rate = false;
    if s.heart_rate {
        let started =
            set_daytime_hr(transport, feature_mode::CONNECTED_LIVE, subscription_mode::LATEST, timing.reply).await;
        // Not worn (3) can change while the screen is open, so keep asking.
        heart_rate = matches!(started, Ok(()) | Err(Some(3)));
        match started {
            Ok(()) => listener.on_event(LiveEvent::StreamStarted { stream: LiveStream::HeartRate }),
            Err(code) => unavailable(LiveStream::HeartRate, result_reason(code)),
        }
    } else {
        unavailable(
            LiveStream::HeartRate,
            "the ring did not report its heart-rate mode, so it was not changed".into(),
        );
    }

    let request = |limit| protocol::req_set_realtime(realtime::ACM, minutes(limit), 0);
    changed.lock().unwrap().acks_due = 1;
    let reply = ask(transport, &request(limit), timing.reply, |p| p.tag == 0x07).await;
    if reply.is_some() {
        changed.lock().unwrap().acks_due = 0;
    }
    match reply {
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
                changed.lock().unwrap().acks_due += 1;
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
                    } else if p.tag == 0x07 {
                        let mut changed = changed.lock().unwrap();
                        changed.acks_due = changed.acks_due.saturating_sub(1);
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

/// Save the ring's state, stream until stopped or out of time, then always restore it.
async fn stream_and_restore<T: Transport>(s: Streaming<'_, T>) -> LiveReport {
    if !s.listener.save_restore(s.restore.clone()) {
        return LiveReport { end: LiveEnd::Refused, restored: true };
    }
    s.listener.on_event(LiveEvent::Streaming);
    let changed = Mutex::new(Changed { restore: s.restore.clone(), acks_due: 0 });
    let end = tokio::select! {
        biased;
        _ = s.control.stopped() => LiveEnd::Stopped,
        _ = stream(&s, &changed) => LiveEnd::TimeLimit,
    };
    s.listener.on_event(LiveEvent::Stopping);
    s.control.end_drains().await;
    let Changed { restore: what, acks_due } = changed.into_inner().unwrap();
    let timing = s.control.timing;
    let left = restore(s.transport, &what, acks_due, timing.restore, timing).await;
    let restored = left.is_empty();
    s.listener.restore_remaining(left);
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
    let mut oxygen_mode = None;
    for (id, name) in protocol::CAPTURE_FEATURES {
        let status = feature_status(client.transport(), id, timing.reply).await;
        if id == feature::SPO2 {
            oxygen_mode = status.map(|s| OxygenMode::from_raw(s.mode));
        }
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
        oxygen_mode,
    }
}

/// Undo what an earlier session left on ring `serial`, if anything. Returns what the ring
/// has not confirmed; records of other rings are ignored.
pub(crate) async fn restore_pending<T: Transport>(
    transport: &T,
    serial: &str,
    pending: &[RingRestore],
    timing: Timing,
) -> Option<RingRestore> {
    let what = pending.iter().find(|p| p.serial == serial)?;
    Some(restore(transport, what, 0, timing.sync_restore, timing).await)
}

struct Quiet;
impl SyncProgressListener for Quiet {
    fn on_progress(&self, _: String, _: u64, _: u32) {}
}

#[uniffi::export(async_runtime = "tokio")]
impl RingSession {
    /// Authenticate, undo what an earlier session left behind (`pending`, matched by
    /// serial), and go on as far as `mode` says; streaming lasts up to `limit_seconds`.
    ///
    /// `stop_live` ends it at any point and the ring is restored before this returns.
    /// `cancel` is only for a dead link: nothing can be restored over it, so the saved
    /// record stays with the app, which passes it as `pending` next time (or to a sync
    /// through `set_pending_restore`).
    pub async fn live(
        &self,
        key_hex: String,
        mode: LiveMode,
        limit_seconds: u32,
        pending: Vec<RingRestore>,
        listener: Box<dyn LiveListener>,
    ) -> Result<LiveReport, SyncError> {
        let mut cancelled = self.stop.subscribe();
        tokio::select! {
            biased;
            reason = cancelled.wait_for(Option::is_some) => Err(SyncError::Interrupted {
                reason: reason.ok().and_then(|r| r.clone()).unwrap_or_else(|| "cancelled".into()) }),
            result = self.live_inner(key_hex, mode, limit_seconds, pending, listener) => result,
        }
    }

    /// End live mode cleanly: the ring is restored before `live` returns.
    pub fn stop_live(&self) {
        self.live_control.stop.send_replace(true);
    }

    /// Restart the time limit. False when streaming is already over.
    pub fn extend_live(&self) -> bool {
        if *self.live_control.ending.borrow() || *self.live_control.stop.borrow() {
            return false;
        }
        self.live_control.extend.send_modify(|n| *n = n.wrapping_add(1));
        true
    }

    /// Save the history recorded since the last sync, over the live connection. A short
    /// incremental drain only: recovering a stale cursor is left to a full sync. Ends as
    /// soon as streaming does. Returns the number of new events.
    pub async fn drain_live(&self, db_path: String) -> Result<u32, SyncError> {
        let mut cancelled = self.stop.subscribe();
        let control = &self.live_control;
        let drain = async {
            let _running = control.drain.lock().await;
            self.drain_live_inner(db_path).await
        };
        tokio::select! {
            biased;
            _ = cancelled.wait_for(Option::is_some) => Err(SyncError::Interrupted { reason: "cancelled".into() }),
            _ = control.stopped() => Err(SyncError::Interrupted { reason: "live mode stopped".into() }),
            _ = control.ended() => Err(SyncError::Interrupted { reason: "live mode ended".into() }),
            _ = tokio::time::sleep(DRAIN_TIMEOUT) => Err(SyncError::Failed("the ring's history took too long".into())),
            result = drain => result,
        }
    }

    /// Have the next `sync` undo the record that matches its ring, after it authenticates.
    pub fn set_pending_restore(&self, pending: Vec<RingRestore>) {
        *self.pending_restore.lock().unwrap() = pending;
    }

    /// What was left after `sync` tried that; `None` when it had nothing to undo.
    pub fn restore_outcome(&self) -> Option<RingRestore> {
        self.restore_outcome.lock().unwrap().clone()
    }
}

impl RingSession {
    fn live_transport(&self) -> FfiTransport {
        FfiTransport { tx: self.tx.clone(), writer: self.writer.clone() }
    }

    async fn live_inner(
        &self,
        key_hex: String,
        mode: LiveMode,
        limit_seconds: u32,
        pending: Vec<RingRestore>,
        listener: Box<dyn LiveListener>,
    ) -> Result<LiveReport, SyncError> {
        let key = parse_key(&key_hex)
            .ok_or_else(|| SyncError::Failed("auth key must be 32 hex chars".into()))?;
        let client = OuraClient::new(self.live_transport());
        let (listener, timing) = (listener.as_ref(), self.live_control.timing);
        let ended = |end, restored| Ok(LiveReport { end, restored });
        let prepared = tokio::select! {
            biased;
            _ = self.live_control.stopped() => return ended(LiveEnd::Stopped, true),
            _ = tokio::time::sleep(timing.prepare) => {
                return Err(SyncError::Failed("the ring took too long to answer".into()));
            }
            prepared = self.prepare(&client, &key, mode, &pending, listener) => prepared?,
        };
        let (left, status) = prepared;
        if mode != LiveMode::Stream {
            return ended(LiveEnd::Done, left.is_empty());
        }
        let before = match &status {
            None => None,
            Some(status) => match setting_before(status) {
                None => return ended(LiveEnd::Refused, left.is_empty()),
                before => before,
            },
        };
        let report = stream_and_restore(Streaming {
            transport: client.transport(),
            limit: Duration::from_secs(limit_seconds.clamp(1, 3600).into()),
            control: &self.live_control,
            listener,
            heart_rate: before.is_some(),
            // A setting that an earlier session could not put back stays the one to go to.
            restore: RingRestore { serial: left.serial, heart_rate: left.heart_rate.or(before), accelerometer: true },
        })
        .await;
        // The closing level, for the battery log. A ring that did not confirm the restore
        // has used up the time for it.
        if report.restored && report.end != LiveEnd::Refused {
            if let Some(battery) = read_live_battery(&client).await {
                listener.on_event(LiveEvent::Battery { battery });
            }
        }
        Ok(report)
    }

    /// Everything up to streaming. Returns what is left to restore, and for `Stream` the
    /// heart-rate status.
    async fn prepare(
        &self,
        client: &OuraClient<FfiTransport>,
        key: &[u8; 16],
        mode: LiveMode,
        pending: &[RingRestore],
        listener: &dyn LiveListener,
    ) -> Result<(RingRestore, Option<FeatureStatus>), SyncError> {
        let timing = self.live_control.timing;
        client.authenticate(key).await.map_err(|e| SyncError::Failed(e.to_string()))?;
        self.authenticated.store(true, Ordering::Relaxed);
        let serial = client.serial().await.map_err(|e| SyncError::Failed(e.to_string()))?;
        *self.ring_serial.lock().unwrap() = Some(serial.clone());
        let mut left = RingRestore { serial: serial.clone(), heart_rate: None, accelerometer: false };
        if let Some(remaining) = restore_pending(client.transport(), &serial, pending, timing).await {
            listener.restore_remaining(remaining.clone());
            left = remaining;
        }
        if let Some(battery) = read_live_battery(client).await {
            listener.on_event(LiveEvent::Battery { battery });
        }
        if mode == LiveMode::Restore {
            return Ok((left, None));
        }
        // The same registration every sync sends; it lasts for this connection.
        let _ = client.setup_app_stream().await;
        let info = read_info(client, serial, timing).await;
        listener.on_event(LiveEvent::Info { info });
        let status = match mode {
            LiveMode::Stream => feature_status(client.transport(), feature::DAYTIME_HR, timing.reply).await,
            _ => None,
        };
        Ok((left, status))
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
