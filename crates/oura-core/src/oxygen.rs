//! Overnight blood oxygen: turns the ring's own SpO2 measurement on or off.
//!
//! # What is sent to the ring
//!
//! `2f 01 2b` and `2f .. 2d <encrypted nonce>` (auth), `18 03 08 00 10` (serial),
//! `2f 02 20 04` (SpO2 status), `0c 00` (battery, for the log), then one
//! `2f 03 22 04 01` (automatic) or `2f 03 22 04 00` (off), and `2f 02 20 04` to read it back.
//!
//! The write is the one `oura features --enable-spo2` sends. No subscription and no
//! notification flag goes with it. The feature id is `feature::SPO2`; nothing here takes one
//! from a caller. A sync only reads the status, it never writes the mode.

use std::sync::atomic::Ordering;
use std::time::Duration;

use oura_link::transport::Transport;
use oura_link::OuraClient;
use oura_protocol::protocol::{self, feature, feature_mode};

use crate::live::{ask, feature_status, result_reason};
use crate::{parse_key, read_live_battery, FfiTransport, LiveBattery, RingSession, SyncError};

/// Everything before the write. Together with the write and two status reads this stays
/// below the 30 s iOS gives an app that leaves the screen.
const PREPARE: Duration = Duration::from_secs(15);

/// The ring's SpO2 mode. `Other` is one this app never sets.
#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum OxygenMode {
    Off,
    Automatic,
    Other,
}

impl OxygenMode {
    pub(crate) fn from_raw(mode: u8) -> Self {
        match mode {
            feature_mode::OFF => Self::Off,
            feature_mode::AUTOMATIC => Self::Automatic,
            _ => Self::Other,
        }
    }
}

/// What happened after the write was sent.
#[derive(uniffi::Record, Clone, Debug)]
pub struct OxygenReport {
    pub serial: String,
    pub before: OxygenMode,
    /// What the ring reported afterwards; `None` when it could not be read back.
    pub after: Option<OxygenMode>,
    /// Why the ring refused the write, when it said so.
    pub refusal: Option<String>,
    pub battery: Option<LiveBattery>,
}

/// Read-only.
pub(crate) async fn read_mode<T: Transport>(transport: &T, wait: Duration) -> Option<OxygenMode> {
    let status = feature_status(transport, feature::SPO2, wait).await?;
    Some(OxygenMode::from_raw(status.mode))
}

/// Sends the mode once. The reason is set only when the ring refused.
async fn write_mode<T: Transport>(transport: &T, on: bool, wait: Duration) -> Option<String> {
    let id = feature::SPO2;
    let mode = if on { feature_mode::AUTOMATIC } else { feature_mode::OFF };
    let reply = ask(transport, &protocol::req_set_feature_mode(id, mode), wait, |p| {
        p.ext_tag() == Some(0x23) && p.payload.get(1) == Some(&id)
    })
    .await?;
    let code = reply.payload.get(2).copied()?;
    (code != 0).then(|| result_reason(Some(code)))
}

#[uniffi::export(async_runtime = "tokio")]
impl RingSession {
    /// Set overnight blood oxygen on ring `expected_serial` and read it back.
    ///
    /// An error means that nothing was changed. Once the write is sent this always returns
    /// a report, also when the link is lost.
    pub async fn set_overnight_oxygen(
        &self,
        key_hex: String,
        on: bool,
        expected_serial: Option<String>,
    ) -> Result<OxygenReport, SyncError> {
        let timing = self.live_control.timing;
        let mut cancelled = self.stop.subscribe();
        let client = OuraClient::new(FfiTransport { tx: self.tx.clone(), writer: self.writer.clone() });
        let mut report = tokio::select! {
            biased;
            reason = cancelled.wait_for(Option::is_some) => return Err(SyncError::Interrupted {
                reason: reason.ok().and_then(|r| r.clone()).unwrap_or_else(|| "cancelled".into()) }),
            _ = tokio::time::sleep(PREPARE.min(timing.prepare)) => {
                return Err(SyncError::Failed("the ring took too long to answer".into()));
            }
            prepared = self.prepare_oxygen(&client, &key_hex, expected_serial, timing.reply) => prepared?,
        };
        let transport = client.transport();
        let change = async {
            report.refusal = write_mode(transport, on, timing.reply).await;
            // The ring's own status decides, whatever the write's reply was.
            for _ in 0..2 {
                report.after = read_mode(transport, timing.reply).await;
                if report.after.is_some() {
                    break;
                }
            }
        };
        tokio::select! {
            biased;
            _ = cancelled.wait_for(Option::is_some) => {}
            _ = change => {}
        }
        Ok(report)
    }

    /// The SpO2 mode `sync` read, kept even when the sync later fails. `None` when the ring
    /// did not report it.
    pub fn oxygen_mode(&self) -> Option<OxygenMode> {
        *self.oxygen_mode.lock().unwrap()
    }
}

impl RingSession {
    async fn prepare_oxygen(
        &self,
        client: &OuraClient<FfiTransport>,
        key_hex: &str,
        expected_serial: Option<String>,
        wait: Duration,
    ) -> Result<OxygenReport, SyncError> {
        let fail = |reason: &str| SyncError::Failed(reason.into());
        let key = parse_key(key_hex).ok_or_else(|| fail("auth key must be 32 hex chars"))?;
        client.authenticate(&key).await.map_err(|e| fail(&e.to_string()))?;
        self.authenticated.store(true, Ordering::Relaxed);
        let serial = client.serial().await.map_err(|e| fail(&e.to_string()))?;
        if expected_serial.is_some_and(|expected| expected != serial) {
            return Err(fail("this is a different ring"));
        }
        // A mode that cannot be read cannot be confirmed either.
        let before = read_mode(client.transport(), wait)
            .await
            .ok_or_else(|| fail("the ring did not report its blood oxygen setting"))?;
        let battery = read_live_battery(client).await;
        Ok(OxygenReport { serial, before, after: None, refusal: None, battery })
    }
}
