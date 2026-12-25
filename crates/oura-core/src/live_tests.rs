use super::*;
use crate::BleWriter;
use std::sync::atomic::AtomicBool;
use std::sync::Arc;
use tokio::sync::broadcast;

const FAST: Timing = Timing {
    burst: Duration::from_millis(40),
    battery: Duration::from_millis(30),
    motion: Duration::ZERO,
    reply: Duration::from_millis(60),
    retry: Duration::from_millis(1),
    prepare: Duration::from_secs(5),
    restore: Duration::from_millis(400),
    sync_restore: Duration::from_millis(400),
};
const KEY: &str = "0123456789abcdef0123456789abcdef";
const SERIAL: &str = "S1";
const HR: &str = "2f0322";
const SUB: &str = "2f0326";
const OFF: &str = "060400000000";
const READ: &str = "2f022002";

/// How the ring treats writes that end live mode.
#[derive(Clone, Copy, PartialEq)]
enum Ending {
    Normal,
    /// Applied, but the mode reply is lost.
    NoModeReply,
    /// The mode write is refused as "not worn".
    RefusesMode,
    /// Nothing is applied or answered this many times.
    Ignores(u32),
}

#[derive(Clone, Copy, PartialEq)]
enum OxygenWrite {
    Applied,
    /// Applied, but the reply is lost.
    NoReply,
    /// Applied, and then the ring answers nothing about SpO2.
    ThenSilent,
    Refused(u8),
}

/// A ring that keeps the state live mode touches and answers like open_oura's captures.
struct Ring {
    tx: broadcast::Sender<Vec<u8>>,
    writes: Mutex<Vec<String>>,
    /// (mode, subscription) of daytime HR.
    hr: Mutex<(u8, u8)>,
    acm: AtomicBool,
    /// SpO2 mode, and how the ring treats a write to it.
    oxygen: Mutex<u8>,
    oxygen_write: OxygenWrite,
    mode_result: u8,
    ending: Mutex<Ending>,
    answers_status: bool,
    /// Never answers the nonce request but keeps sending unrelated frames.
    chatty: bool,
    /// The history request is accepted and then never finishes.
    endless_history: bool,
}

impl Ring {
    fn new(hr: (u8, u8)) -> Self {
        Self {
            tx: broadcast::channel(1024).0,
            writes: Mutex::default(),
            hr: Mutex::new(hr),
            acm: AtomicBool::new(false),
            oxygen: Mutex::new(1),
            oxygen_write: OxygenWrite::Applied,
            mode_result: 0,
            ending: Mutex::new(Ending::Normal),
            answers_status: true,
            chatty: false,
            endless_history: false,
        }
    }
    fn with_accelerometer(self) -> Self {
        self.acm.store(true, Ordering::SeqCst);
        self
    }
    fn ending(self, ending: Ending) -> Self {
        *self.ending.lock().unwrap() = ending;
        self
    }
    fn send(&self, hex: &str) {
        let bytes = (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap());
        let _ = self.tx.send(bytes.collect());
    }
    fn writes(&self) -> Vec<String> {
        self.writes.lock().unwrap().clone()
    }
    fn wrote(&self, prefix: &str) -> usize {
        self.writes().iter().filter(|w| w.starts_with(prefix)).count()
    }
    /// (mode, subscription, accelerometer running)
    fn state(&self) -> (u8, u8, bool) {
        let hr = *self.hr.lock().unwrap();
        (hr.0, hr.1, self.acm.load(Ordering::SeqCst))
    }
}

impl BleWriter for Ring {
    fn write(&self, d: Vec<u8>) {
        let hex: String = d.iter().map(|b| format!("{b:02x}")).collect();
        self.writes.lock().unwrap().push(hex.clone());
        let ending = *self.ending.lock().unwrap();
        // Nothing but the commands documented in live.rs may ever be sent.
        match d.as_slice() {
            [0x2f, _, 0x2b] if self.chatty => {
                let tx = self.tx.clone();
                tokio::spawn(async move {
                    while tx.send(vec![0x1f, 1, 8]).is_ok() {
                        tokio::time::sleep(Duration::from_millis(5)).await;
                    }
                });
            }
            [0x2f, _, 0x2b] => self.send("2f102c490a55be3b8169e3f24aa279f1e55a"),
            [0x2f, _, 0x2d, ..] => self.send("2f022e00"),
            [0x16, 1, 2] => self.send("170100"),
            [0x18, 3, 0x08, ..] => self.send("1903005331"),
            [0x18, 3, 0x18, ..] => self.send("190700424c425f3034"),
            [0x08, 3, 0, 0, 0] => self.send("091202000003040301000105000cffeeddccbbaa"),
            [0x0c, 0] => self.send("0d03390000"),
            [0x2f, 2, 0x01, 0] => self.send("2f06020202010b01"),
            [0x2f, 2, 0x01, 1] => self.send("2f020202"),
            [0x2f, 2, 0x24, 4] => self.send("2f0c25040000020000000000603e"),
            [0x2f, 2, 0x24, 2] => self.send("2f0925020000020000b603"),
            [0x2f, 2, 0x20, 2] => {
                if self.answers_status {
                    let hr = *self.hr.lock().unwrap();
                    self.send(&format!("2f062102{:02x}0002{:02x}", hr.0, hr.1));
                }
            }
            [0x2f, 2, 0x20, 4] => {
                let mode = *self.oxygen.lock().unwrap();
                let silent = self.oxygen_write == OxygenWrite::ThenSilent && self.wrote("2f032204") > 0;
                if self.answers_status && !silent {
                    self.send(&format!("2f062104{mode:02x}000000"));
                }
            }
            [0x2f, 3, 0x22, 4, mode @ (0 | 1)] => {
                if let OxygenWrite::Refused(code) = self.oxygen_write {
                    self.send(&format!("2f032304{code:02x}"));
                    return;
                }
                *self.oxygen.lock().unwrap() = *mode;
                if self.oxygen_write == OxygenWrite::Applied {
                    self.send("2f03230400");
                }
            }
            [0x2f, 2, 0x20, id @ (3 | 8 | 0x0b | 0x0d)] => self.send(&format!("2f0621{id:02x}01000000")),
            [0x2f, 3, 0x22, 2, 3] => {
                if self.mode_result == 0 {
                    self.hr.lock().unwrap().0 = 3;
                }
                self.send(&format!("2f032302{:02x}", self.mode_result));
            }
            [0x2f, 3, 0x22, 2, mode] => match ending {
                Ending::Ignores(0) | Ending::Normal => {
                    self.hr.lock().unwrap().0 = *mode;
                    self.send("2f03230200");
                }
                Ending::NoModeReply => self.hr.lock().unwrap().0 = *mode,
                Ending::RefusesMode => self.send("2f03230203"),
                Ending::Ignores(n) => *self.ending.lock().unwrap() = Ending::Ignores(n - 1),
            },
            [0x2f, 3, 0x26, 2, subscription] => {
                self.hr.lock().unwrap().1 = *subscription;
                self.send("2f03270200");
                if *subscription == 2 {
                    self.send("2f0f280201020000dd1200000000420c7f"); // 733 ms, valid
                    self.send("2f0f280201020000b62300000000420c7f"); // validity 2
                }
            }
            [0x06, 7, 0x20, 0, 0, 0, _, 0, 0] => {
                self.acm.store(true, Ordering::SeqCst);
                self.send("070100");
                self.send("330e3201e80300000000e80300000000");
            }
            [0x06, 4, 0, 0, 0, 0] => {
                if matches!(ending, Ending::Ignores(n) if n > 0) {
                    return;
                }
                self.acm.store(false, Ordering::SeqCst);
                self.send("070100");
            }
            // The clock write and history drain of a normal sync.
            [0x12, ..] => self.send("130100"),
            [0x28, 1, 0] => self.send("290100"),
            [0x2f, _, 0x41, ..] => {
                if !self.endless_history {
                    self.send("2f020041")
                }
            }
            [0x10, 9, cursor, ..] => {
                self.send("330e3201e80300000000e80300000000");
                if *cursor == 0 {
                    self.send("430801000000746573741106010004000000");
                } else {
                    self.send("1106000000000000");
                }
            }
            _ => panic!("live mode sent an undocumented command: {hex}"),
        }
    }
}

#[derive(Default)]
struct Log {
    events: Mutex<Vec<LiveEvent>>,
    saved: Mutex<Vec<RingRestore>>,
    remaining: Mutex<Vec<RingRestore>>,
    refuse_save: bool,
}

impl Log {
    fn has(&self, f: impl Fn(&LiveEvent) -> bool) -> bool {
        self.events.lock().unwrap().iter().any(f)
    }
    fn remaining(&self) -> Vec<RingRestore> {
        self.remaining.lock().unwrap().clone()
    }
}

struct Shared(Arc<Log>);
impl LiveListener for Shared {
    fn on_event(&self, event: LiveEvent) {
        self.0.events.lock().unwrap().push(event);
    }
    fn save_restore(&self, restore: RingRestore) -> bool {
        self.0.saved.lock().unwrap().push(restore);
        !self.0.refuse_save
    }
    fn restore_remaining(&self, remaining: RingRestore) {
        self.0.remaining.lock().unwrap().push(remaining);
    }
}

fn record(hr: Option<(u8, u8)>, accelerometer: bool) -> RingRestore {
    let heart_rate = hr.map(|(mode, subscription)| HeartRateSetting { mode, subscription });
    RingRestore { serial: SERIAL.into(), heart_rate, accelerometer }
}

async fn restore_ring(ring: &Arc<Ring>, what: &RingRestore, acks_due: u32) -> RingRestore {
    let transport = FfiTransport { tx: ring.tx.clone(), writer: ring.clone() };
    restore(&transport, what, acks_due, FAST.restore, FAST).await
}

/// Runs `live` on `ring` and ends it after `limit` unless the time limit does.
async fn live(ring: &Arc<Ring>, log: &Arc<Log>, mode: LiveMode, pending: Vec<RingRestore>, stop_after: u64) -> LiveReport {
    let session = session_with(ring, FAST);
    let stopper = session.clone();
    let (report, _) = tokio::join!(session.live(KEY.into(), mode, 1, pending, Box::new(Shared(log.clone()))), async {
        if mode == LiveMode::Stream {
            while !log.has(|e| matches!(e, LiveEvent::Streaming)) && !log.has(|e| matches!(e, LiveEvent::Info { .. })) {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
            tokio::time::sleep(Duration::from_millis(stop_after)).await;
            stopper.stop_live();
        }
    });
    report.unwrap()
}

fn setup(ring: Ring) -> (Arc<Ring>, Arc<Log>) {
    (Arc::new(ring), Arc::new(Log::default()))
}

/// Feeds the ring's replies into the session, as Swift does.
fn session(ring: &Arc<Ring>) -> Arc<RingSession> {
    session_with(ring, TIMING)
}

fn session_with(ring: &Arc<Ring>, timing: Timing) -> Arc<RingSession> {
    struct Writer(Arc<Ring>);
    impl BleWriter for Writer {
        fn write(&self, data: Vec<u8>) {
            self.0.write(data);
        }
    }
    let mut session = RingSession::new(Box::new(Writer(ring.clone())));
    Arc::get_mut(&mut session).unwrap().live_control.timing = timing;
    let (mut frames, target) = (ring.tx.subscribe(), session.clone());
    tokio::spawn(async move {
        while let Ok(frame) = frames.recv().await {
            target.push_frame(frame);
        }
    });
    session
}

#[tokio::test]
async fn streams_then_restores_the_exact_previous_state() {
    for before in [(1, 0), (0, 0), (2, 1)] {
        let (ring, log) = setup(Ring::new(before));
        let report = live(&ring, &log, LiveMode::Stream, vec![], 100).await;
        assert_eq!(report, LiveReport { end: LiveEnd::Stopped, restored: true });
        assert_eq!(ring.state(), (before.0, before.1, false));
        assert_eq!(*log.saved.lock().unwrap(), vec![record(Some(before), true)]);
        assert_eq!(log.remaining(), vec![record(None, false)]);

        let writes = ring.writes();
        let start = writes.iter().position(|w| w == "2f03220203").unwrap();
        assert_eq!(writes[start - 1], READ);
        assert_eq!(writes[start..start + 3], ["2f03220203", "2f03260202", "060720000000010000"]);
        let end = writes.len();
        assert_eq!(
            writes[end - 5..],
            [format!("{HR}02{:02x}", before.0), format!("{SUB}02{:02x}", before.1), OFF.into(), READ.into(), "0c00".into()],
        );
        assert!(ring.wrote("2f03220203") >= 2, "burst repeats");
        assert!(ring.wrote("0c00") >= 3, "battery refreshes");
        assert_eq!(ring.wrote("1c"), 0, "notification flags are never touched");
    }
}

#[tokio::test]
async fn reports_beats_motion_and_battery() {
    let (ring, log) = setup(Ring::new((1, 0)));
    live(&ring, &log, LiveMode::Stream, vec![], 60).await;
    assert!(log.has(|e| matches!(e, LiveEvent::Beat { ibi_ms: 733, bpm: Some(81) })));
    assert!(log.has(|e| matches!(e, LiveEvent::Beat { ibi_ms: 950, bpm: None })));
    assert!(log.has(|e| matches!(e, LiveEvent::Motion { x: 1000, y: 0, z: 0, spread_percent } if *spread_percent == 0.0)));
    assert!(log.has(|e| matches!(e, LiveEvent::Battery { battery } if battery.percent == 57)));
}

// ── restoring ──

#[tokio::test]
async fn the_subscription_is_restored_whatever_happens_to_the_mode_write() {
    // Lost reply: both writes were applied, and the read-back proves it.
    let ring = Arc::new(Ring::new((3, 2)).ending(Ending::NoModeReply));
    assert!(restore_ring(&ring, &record(Some((1, 0)), false), 0).await.is_empty());
    assert_eq!(ring.state(), (1, 0, false));

    // Refused because the ring is off the finger. It went back to automatic by itself,
    // so the subscription is what still has to be undone.
    let ring = Arc::new(Ring::new((1, 2)).ending(Ending::RefusesMode));
    assert!(restore_ring(&ring, &record(Some((1, 0)), false), 0).await.is_empty());
    assert_eq!(ring.state(), (1, 0, false));
}

#[tokio::test]
async fn every_restore_write_goes_out_before_any_reply_is_needed() {
    let ring = Arc::new(Ring::new((3, 2)).with_accelerometer().ending(Ending::Ignores(99)));
    let started = std::time::Instant::now();
    let left = restore_ring(&ring, &record(Some((1, 0)), true), 0).await;
    assert_eq!(left, record(Some((1, 0)), true), "nothing was confirmed");
    assert_eq!(ring.writes()[..4], [format!("{HR}0201"), format!("{SUB}0200"), OFF.into(), READ.into()]);
    assert!(ring.wrote(OFF) >= 2, "retried");
    let took = started.elapsed();
    assert!(took >= FAST.restore && took < FAST.restore + Duration::from_millis(200), "one shared deadline: {took:?}");
}

#[test]
fn the_real_restore_budget_fits_the_apps_stop_limit() {
    let worst = Duration::from_secs(1) + TIMING.restore + crate::LIVE_BATTERY_TIMEOUT;
    assert!(worst <= Duration::from_secs(16), "{worst:?} of the app's 20 s");
}

#[tokio::test]
async fn a_lost_restore_is_repeated_and_a_dead_ring_keeps_its_record() {
    let (ring, log) = setup(Ring::new((1, 0)).ending(Ending::Ignores(2)));
    assert!(live(&ring, &log, LiveMode::Stream, vec![], 20).await.restored);
    assert_eq!(ring.state(), (1, 0, false));

    let (ring, log) = setup(Ring::new((1, 0)).ending(Ending::Ignores(99)));
    assert!(!live(&ring, &log, LiveMode::Stream, vec![], 20).await.restored);
    assert_eq!(log.remaining(), vec![record(Some((1, 0)), true)]);
    assert_ne!(ring.writes().last().unwrap(), "0c00", "no closing battery read when the time is used up");
}

#[tokio::test]
async fn a_late_start_reply_is_not_taken_for_the_off_reply() {
    let ring = Arc::new(Ring::new((1, 0)).with_accelerometer().ending(Ending::Ignores(99)));
    let late = ring.clone();
    let what = record(None, true);
    let (left, _) = tokio::join!(restore_ring(&ring, &what, 1), async move {
        tokio::time::sleep(Duration::from_millis(5)).await;
        late.send("070100"); // answers the start request
    });
    assert!(left.accelerometer, "the ring never confirmed that it stopped");
}

#[tokio::test]
async fn an_accelerometer_left_running_is_stopped_on_the_next_connection() {
    for hr in [None, Some((0, 0))] {
        let (ring, log) = setup(Ring::new(hr.map_or((1, 0), |_| (3, 2))).with_accelerometer());
        live(&ring, &log, LiveMode::Restore, vec![record(hr, true)], 0).await;
        let hr_after = hr.unwrap_or((1, 0));
        assert_eq!(ring.state(), (hr_after.0, hr_after.1, false));
        assert_eq!(log.remaining(), vec![record(None, false)]);
        assert_eq!(ring.wrote(HR), usize::from(hr.is_some()), "heart rate is written only if it was changed");
    }
    // Without the ring's reply the record stays.
    let (ring, log) = setup(Ring::new((1, 0)).with_accelerometer().ending(Ending::Ignores(99)));
    live(&ring, &log, LiveMode::Restore, vec![record(None, true)], 0).await;
    assert_eq!(log.remaining(), vec![record(None, true)]);
}

#[tokio::test]
async fn restore_only_reads_no_ring_state() {
    let (ring, log) = setup(Ring::new((3, 2)).with_accelerometer());
    let report = live(&ring, &log, LiveMode::Restore, vec![record(Some((1, 0)), true)], 0).await;
    assert_eq!(report, LiveReport { end: LiveEnd::Done, restored: true });
    assert!(!log.has(|e| matches!(e, LiveEvent::Info { .. })));
    for prefix in ["16", "08", "2f0201", "2f0224", "28", "2f0c41", "10"] {
        assert_eq!(ring.wrote(prefix), 0, "{prefix}");
    }
}

#[tokio::test]
async fn records_are_matched_by_ring() {
    let (ring, log) = setup(Ring::new((0, 0)));
    let other = RingRestore { serial: "OTHER".into(), ..record(Some((1, 0)), true) };
    live(&ring, &log, LiveMode::Info, vec![other.clone()], 0).await;
    assert_eq!((ring.state(), ring.wrote(HR), ring.wrote("06")), ((0, 0, false), 0, 0));
    assert!(log.remaining().is_empty());

    let (ring, log) = setup(Ring::new((3, 2)).with_accelerometer());
    live(&ring, &log, LiveMode::Info, vec![other, record(Some((0, 0)), true)], 0).await;
    assert_eq!(ring.state(), (0, 0, false));
}

#[tokio::test]
async fn a_setting_that_is_not_back_yet_stays_the_one_to_restore() {
    let (ring, log) = setup(Ring::new((3, 2)).ending(Ending::Ignores(99)));
    let release = ring.clone();
    let session = session_with(&ring, FAST);
    let (report, _) = tokio::join!(
        session.live(KEY.into(), LiveMode::Stream, 300, vec![record(Some((0, 0)), true)], Box::new(Shared(log.clone()))),
        async {
            while !log.has(|e| matches!(e, LiveEvent::Streaming)) {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
            *release.ending.lock().unwrap() = Ending::Normal;
            session.stop_live();
        }
    );
    assert!(report.unwrap().restored);
    assert_eq!(*log.saved.lock().unwrap(), vec![record(Some((0, 0)), true)]);
    assert_eq!(ring.state(), (0, 0, false));
}

#[test]
fn unknown_settings_are_refused_and_leftovers_become_automatic() {
    let before = |mode, subscription| {
        setting_before(&FeatureStatus { feature: 2, mode, status: 0, state: 0, subscription })
            .map(|s| (s.mode, s.subscription))
    };
    assert_eq!(before(3, 2), Some((1, 0)));
    assert_eq!(before(1, 2), Some((1, 0)), "a subscription nobody cleaned up");
    assert_eq!(before(0, 4), Some((0, 4)));
    assert_eq!(before(2, 2), Some((2, 2)));
    assert_eq!(before(4, 0), None);
    assert_eq!(before(1, 9), None);
}

#[tokio::test]
async fn an_unknown_setting_refuses_live_mode_and_changes_nothing() {
    let (ring, log) = setup(Ring::new((7, 0)));
    let report = live(&ring, &log, LiveMode::Stream, vec![], 0).await;
    assert_eq!(report, LiveReport { end: LiveEnd::Refused, restored: true });
    assert_eq!((ring.state(), ring.wrote(HR), ring.wrote(SUB), ring.wrote("06")), ((7, 0, false), 0, 0, 0));
    assert!(!log.has(|e| matches!(e, LiveEvent::Streaming)));
}

#[tokio::test]
async fn a_corrupt_saved_setting_is_never_written() {
    for bad in [(3, 0), (9, 0), (1, 77)] {
        let (ring, log) = setup(Ring::new((1, 0)));
        live(&ring, &log, LiveMode::Info, vec![record(Some(bad), false)], 0).await;
        assert_eq!(ring.wrote(HR) + ring.wrote(SUB), 0, "{bad:?}");
    }
}

#[tokio::test]
async fn nothing_changes_when_the_old_state_cannot_be_saved() {
    let ring = Arc::new(Ring::new((1, 0)));
    let log = Arc::new(Log { refuse_save: true, ..Default::default() });
    assert_eq!(live(&ring, &log, LiveMode::Stream, vec![], 0).await.end, LiveEnd::Refused);
    assert_eq!(ring.wrote(HR) + ring.wrote(SUB) + ring.wrote("06"), 0);
}

#[tokio::test]
async fn heart_rate_is_left_alone_when_the_ring_does_not_report_it() {
    let mut ring = Ring::new((1, 0));
    ring.answers_status = false;
    let (ring, log) = setup(ring);
    assert!(live(&ring, &log, LiveMode::Stream, vec![], 150).await.restored);
    assert_eq!(ring.wrote(HR) + ring.wrote(SUB), 0);
    assert_eq!(*log.saved.lock().unwrap(), vec![record(None, true)], "the accelerometer still needs its record");
    assert_eq!(ring.wrote(OFF), 1);
}

#[tokio::test]
async fn an_unworn_ring_gives_its_reason() {
    let mut ring = Ring::new((1, 0));
    ring.mode_result = 3;
    let (ring, log) = setup(ring);
    assert!(live(&ring, &log, LiveMode::Stream, vec![], 40).await.restored);
    assert!(log.has(|e| matches!(e, LiveEvent::StreamUnavailable { reason, .. } if reason == "ring not worn")));
    assert_eq!(ring.state(), (1, 0, false));
}

// ── ending ──

#[tokio::test]
async fn the_limit_can_be_extended_until_the_restore_begins() {
    let (ring, log) = setup(Ring::new((1, 0)));
    let session = session_with(&ring, FAST);
    let started = std::time::Instant::now();
    let (report, _) = tokio::join!(
        session.live(KEY.into(), LiveMode::Stream, 1, vec![], Box::new(Shared(log.clone()))),
        async {
            tokio::time::sleep(Duration::from_millis(700)).await;
            assert!(session.extend_live());
            tokio::time::sleep(Duration::from_millis(600)).await;
            assert_eq!(ring.state(), (3, 2, true), "still streaming past the first limit");
        }
    );
    assert!(started.elapsed() >= Duration::from_millis(1700));
    assert_eq!(report.unwrap(), LiveReport { end: LiveEnd::TimeLimit, restored: true });
    assert!(log.has(|e| matches!(e, LiveEvent::Stopping)));
    assert!(!session.extend_live(), "too late");
    assert_eq!(ring.state(), (1, 0, false));
}

#[tokio::test]
async fn preparation_has_an_overall_limit() {
    let mut ring = Ring::new((1, 0));
    ring.chatty = true;
    let (ring, log) = setup(ring);
    let session = session_with(&ring, Timing { prepare: Duration::from_millis(100), ..FAST });
    let live = session.live(KEY.into(), LiveMode::Stream, 300, vec![], Box::new(Shared(log)));
    let result = tokio::time::timeout(Duration::from_secs(2), live).await.expect("must not hang");
    assert!(matches!(result, Err(SyncError::Failed(reason)) if reason == "the ring took too long to answer"));
}

#[test]
fn spread_is_zero_at_rest_and_grows_with_motion() {
    assert_eq!(spread_percent(&[]), 0.0);
    assert_eq!(spread_percent(&[1000.0, 1000.0]), 0.0);
    assert!((spread_percent(&[500.0, 1500.0]) - 50.0).abs() < 1e-9);
}

#[tokio::test]
async fn info_only_changes_nothing_and_reports_the_ring() {
    let (ring, log) = setup(Ring::new((1, 0)));
    let report = live(&ring, &log, LiveMode::Info, vec![], 0).await;
    assert_eq!(report, LiveReport { end: LiveEnd::Done, restored: true });
    assert_eq!(ring.wrote(HR) + ring.wrote(SUB) + ring.wrote("06"), 0);
    let events = log.events.lock().unwrap();
    let info = events.iter().find_map(|e| match e { LiveEvent::Info { info } => Some(info), _ => None }).unwrap();
    assert_eq!((info.serial.as_str(), info.firmware.as_deref()), ("S1", Some("3.4.3")));
    assert_eq!(info.capabilities[0], RingCapability { name: "Daytime heart rate".into(), version: 1 });
    assert_eq!(info.features.len(), 6);
    assert!(info.features.iter().all(|f| f.mode.as_deref() == Some("automatic") && !f.subscribed));
    assert_eq!(info.cached_bpm, Some(63));
    assert_eq!(info.oxygen_mode, Some(OxygenMode::Automatic));
}

#[tokio::test]
async fn a_sync_undoes_what_a_lost_link_left_behind() {
    let dir = std::env::temp_dir().join(format!("oura-core-live-sync-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let db = dir.join("oura.db").to_string_lossy().to_string();
    let _ = std::fs::remove_file(&db);
    for (owner, outcome) in [(SERIAL, Some(record(None, false))), ("OTHER", None)] {
        let ring = Arc::new(Ring::new((3, 2)).with_accelerometer());
        let session = session(&ring);
        session.set_pending_restore(vec![RingRestore { serial: owner.into(), ..record(Some((1, 0)), true) }]);
        session.sync(db.clone(), KEY.into(), Box::new(Quiet)).await.unwrap();
        assert_eq!(ring.state(), if outcome.is_some() { (1, 0, false) } else { (3, 2, true) });
        assert_eq!(session.restore_outcome(), outcome);
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn stop_before_streaming_changes_nothing_and_cancel_interrupts() {
    let (ring, log) = setup(Ring::new((1, 0)));
    let stopped = session(&ring);
    stopped.stop_live();
    let listener = || Box::new(Shared(log.clone()));
    let report = stopped.live(KEY.into(), LiveMode::Stream, 300, vec![], listener()).await.unwrap();
    assert_eq!(report, LiveReport { end: LiveEnd::Stopped, restored: true });
    assert!(ring.writes().is_empty());

    let cancelled = session(&ring);
    cancelled.cancel("transport closed".into());
    let result = cancelled.live(KEY.into(), LiveMode::Stream, 300, vec![], listener()).await;
    assert!(matches!(result, Err(SyncError::Interrupted { reason }) if reason == "transport closed"));
}

#[path = "oxygen_tests.rs"]
mod oxygen;

// ── history while streaming ──

fn temp_db(name: &str) -> String {
    let path = std::env::temp_dir().join(format!("oura-core-{name}-{}.db", std::process::id()));
    let _ = std::fs::remove_file(&path);
    path.to_string_lossy().into()
}

#[tokio::test]
async fn history_is_saved_while_streaming() {
    let db = temp_db("live-drain");
    let (ring, log) = setup(Ring::new((1, 0)));
    let session = session_with(&ring, FAST);
    assert!(session.drain_live(db.clone()).await.is_err(), "not connected yet");
    let (report, _) = tokio::join!(
        session.live(KEY.into(), LiveMode::Stream, 300, vec![], Box::new(Shared(log))),
        async {
            while !ring.state().2 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            assert_eq!(session.drain_live(db.clone()).await.unwrap(), 1);
            assert_eq!(ring.state(), (3, 2, true), "the drain leaves the streams running");
            session.stop_live();
        }
    );
    assert_eq!(report.unwrap(), LiveReport { end: LiveEnd::Stopped, restored: true });
    assert_eq!(Store::open_read_only(&db).unwrap().cursor(SERIAL).unwrap(), 2);
    let _ = std::fs::remove_file(&db);
}

#[tokio::test]
async fn a_running_drain_ends_before_the_restore_on_both_ways_out() {
    for stop in [true, false] {
        let db = temp_db(&format!("live-drain-end-{stop}"));
        let mut ring = Ring::new((1, 0));
        ring.endless_history = true;
        let (ring, log) = setup(ring);
        // The drain would wait 6 s for the ring's next history packet.
        let session = session_with(&ring, FAST);
        let started = std::time::Instant::now();
        let (report, drained) = tokio::join!(
            session.live(KEY.into(), LiveMode::Stream, 1, vec![], Box::new(Shared(log.clone()))),
            async {
                while !ring.state().2 {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
                let stopper = async {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    if stop {
                        session.stop_live();
                    }
                };
                let drain = async {
                    let result = session.drain_live(db.clone()).await;
                    // At this point the ring must not have been restored yet.
                    (result, ring.wrote(&format!("{HR}0201")))
                };
                tokio::join!(drain, stopper).0
            }
        );
        assert!(report.unwrap().restored);
        assert!(matches!(drained.0, Err(SyncError::Interrupted { .. })), "{:?}", drained.0);
        assert_eq!(drained.1, 0, "the restore waited for the drain to end");
        assert!(started.elapsed() < Duration::from_secs(2));
        let writes = ring.writes();
        let restore = writes.iter().position(|w| *w == format!("{HR}0201")).unwrap();
        assert!(!writes[restore..].iter().any(|w| w.starts_with("28") || w.starts_with("2f0c41")));
        let _ = std::fs::remove_file(&db);
    }
}

#[test]
fn latest_recorded_values_are_dated_and_counted() {
    let dir = std::env::temp_dir().join(format!("oura-core-latest-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let db = dir.join("oura.db");
    let _ = std::fs::remove_file(&db);
    let path = db.to_string_lossy().to_string();
    assert_eq!(latest_recorded(path.clone(), SERIAL.into(), 0.0), LatestRecorded::default());
    drop(Store::open(&db).unwrap());
    let conn = rusqlite::Connection::open(&db).unwrap();
    // The anchor: ds 100_000 is unix 1_783_000_000; the sync ran 10 minutes later.
    let t0 = 1_783_000_000_i64;
    let rows = [
        ("S1", 0x42, "time_sync", 100_000, format!(r#"{{"unix_time":{t0}}}"#)),
        ("S1", 0x75, "sleep_temp_event", 50_000, r#"{"temps_c":[34.1,34.6]}"#.into()),
        ("S1", 0x46, "temp_event", 104_000, r#"{"temps_c":[29.0]}"#.into()),
        ("S1", 0x80, "green_ibi_quality_event", 103_000, r#"{"ibi_ms":[800,1000,400],"quality":[1,1,0]}"#.into()),
        ("S1", 0x53, "wear_event", 101_000, r#"{"state":2,"text":""}"#.into()),
        ("S1", 0x47, "motion_event", 105_000, r#"{"motion_seconds":7}"#.into()),
        ("S1", 0x6f, "spo2_event", 51_000, r#"{"spo2_percent":[96,97]}"#.into()),
        ("S1", 0x8b, "spo2_r_pi_event", 52_000, r#"{"r":[0.5]}"#.into()),
        ("S2", 0x47, "motion_event", 105_500, r#"{"motion_seconds":30}"#.into()),
    ];
    for (serial, tag, name, ds, json) in rows {
        conn.execute(
            "INSERT INTO events (serial, tag, name, ring_timestamp, body, decoded_json, captured_unix) \
             VALUES (?1, ?2, ?3, ?4, X'00', ?5, ?6)",
            rusqlite::params![serial, tag, name, ds, json, t0 + 600],
        )
        .unwrap();
    }
    let t0 = t0 as f64;
    let got = latest_recorded(path, SERIAL.into(), t0 + 600.0);
    assert_eq!(got.skin_temp_c, Some(RecordedValue { value: 34.6, unix_s: t0 - 5000.0 }));
    let beats = got.beats.unwrap();
    assert_eq!((beats.ibi_ms, beats.bpm, beats.good, beats.total, beats.unix_s), (1000, 60, 2, 3, t0 + 300.0));
    assert_eq!(got.wear.unwrap().code, 2);
    assert_eq!(got.state, None);
    assert_eq!(got.motion_seconds, Some(RecordedValue { value: 7.0, unix_s: t0 + 500.0 }));
    assert!(got.spo2_estimated);
    assert_eq!(got.spo2_percent.unwrap().unix_s, t0 - 4800.0);
    let names: Vec<_> = got.last_hour.iter().map(|c| c.name.as_str()).collect();
    assert_eq!(names.len(), 5, "{names:?}");
    assert!(!names.contains(&"sleep_temp_event"));
    let _ = std::fs::remove_dir_all(&dir);
}
