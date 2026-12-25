use super::*;
use crate::BleWriter;
use std::sync::Arc;
use tokio::sync::broadcast;

const FAST: Timing = Timing {
    burst: Duration::from_millis(40),
    battery: Duration::from_millis(30),
    motion: Duration::ZERO,
    reply: Duration::from_millis(60),
    retry: Duration::from_millis(1),
};
const KEY: &str = "0123456789abcdef0123456789abcdef";
const SERIAL: &str = "S1";

/// A ring that keeps the state live mode touches and answers like open_oura's captures.
struct Ring {
    tx: broadcast::Sender<Vec<u8>>,
    writes: Mutex<Vec<String>>,
    /// (mode, subscription) of daytime HR.
    hr: Mutex<(u8, u8)>,
    acm: Mutex<bool>,
    mode_result: u8,
    /// Drops this many "leave live mode" writes, as a lossy link would.
    ignore_restores: AtomicU32,
    answers_status: bool,
}

impl Ring {
    fn new(hr: (u8, u8)) -> Self {
        Self {
            tx: broadcast::channel(1024).0,
            writes: Mutex::default(),
            hr: Mutex::new(hr),
            acm: Mutex::new(false),
            mode_result: 0,
            ignore_restores: AtomicU32::new(0),
            answers_status: true,
        }
    }
    fn send(&self, hex: &str) {
        let bytes = (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap());
        let _ = self.tx.send(bytes.collect());
    }
    fn writes(&self) -> Vec<String> {
        self.writes.lock().unwrap().clone()
    }
    /// (mode, subscription, accelerometer running)
    fn state(&self) -> (u8, u8, bool) {
        let hr = *self.hr.lock().unwrap();
        (hr.0, hr.1, *self.acm.lock().unwrap())
    }
}

impl BleWriter for Ring {
    fn write(&self, d: Vec<u8>) {
        let hex: String = d.iter().map(|b| format!("{b:02x}")).collect();
        self.writes.lock().unwrap().push(hex.clone());
        // Nothing but the commands documented in live.rs may ever be sent.
        match d.as_slice() {
            [0x2f, _, 0x2b] => self.send("2f102c490a55be3b8169e3f24aa279f1e55a"),
            [0x2f, _, 0x2d, ..] => self.send("2f022e00"),
            [0x16, 1, 2] => self.send("170100"),
            [0x18, 3, 0x08, ..] => self.send("1903005331"),
            [0x18, 3, 0x18, ..] => self.send("190700424c425f3034"),
            [0x08, ..] => self.send("091202000003040301000105000cffeeddccbbaa"),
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
            [0x2f, 2, 0x20, id @ (3 | 4 | 8 | 0x0b | 0x0d)] => self.send(&format!("2f0621{id:02x}01000000")),
            [0x2f, 3, 0x22, 2, mode] => {
                let leaving = *mode != 3;
                if leaving && self.ignore_restores.load(Ordering::SeqCst) > 0 {
                    self.ignore_restores.fetch_sub(1, Ordering::SeqCst);
                    return;
                }
                let result = if leaving { 0 } else { self.mode_result };
                if result == 0 {
                    self.hr.lock().unwrap().0 = *mode;
                }
                self.send(&format!("2f032302{result:02x}"));
            }
            [0x2f, 3, 0x26, 2, subscription] => {
                self.hr.lock().unwrap().1 = *subscription;
                self.send("2f03270200");
                if *subscription == 2 {
                    self.send("2f0f280201020000dd1200000000420c7f"); // 733 ms, valid
                    self.send("2f0f280201020000b62300000000420c7f"); // validity 2
                }
            }
            [0x06, 7, 0x20, 0, 0, 0, _, 0, 0] => {
                *self.acm.lock().unwrap() = true;
                self.send("070100");
                self.send("330e3201e80300000000e80300000000");
            }
            [0x06, 4, 0, 0, 0, 0] => {
                *self.acm.lock().unwrap() = false;
                self.send("070100");
            }
            // The clock write and history drain of a normal sync.
            [0x12, ..] => self.send("130100"),
            [0x28, 1, 0] => self.send("290100"),
            [0x2f, _, 0x41, ..] => self.send("2f020041"),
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
    baselines: Mutex<Vec<HeartRateBaseline>>,
    restored: AtomicU32,
    refuse_baseline: bool,
}

struct Shared(Arc<Log>);
impl LiveListener for Shared {
    fn on_event(&self, event: LiveEvent) {
        self.0.events.lock().unwrap().push(event);
    }
    fn save_baseline(&self, baseline: HeartRateBaseline) -> bool {
        self.0.baselines.lock().unwrap().push(baseline);
        !self.0.refuse_baseline
    }
    fn baseline_restored(&self) {
        self.0.restored.fetch_add(1, Ordering::SeqCst);
    }
}

fn saved(mode: u8, subscription: u8) -> HeartRateBaseline {
    HeartRateBaseline { serial: SERIAL.into(), mode, subscription }
}

async fn run(ring: &Arc<Ring>, log: &Arc<Log>, limit_ms: u64, control: &LiveControl) -> LiveReport {
    stream_and_restore(Streaming {
        transport: &FfiTransport { tx: ring.tx.clone(), writer: ring.clone() },
        serial: SERIAL,
        limit: Duration::from_millis(limit_ms),
        control,
        listener: &Shared(log.clone()),
        unresolved: None,
        timing: FAST,
    })
    .await
}

#[tokio::test]
async fn streams_then_restores_the_exact_previous_state() {
    for before in [(1, 0), (0, 0), (2, 1)] {
        let (ring, log) = (Arc::new(Ring::new(before)), Arc::new(Log::default()));
        let report = run(&ring, &log, 100, &LiveControl::new()).await;
        assert_eq!(report, LiveReport { end: LiveEnd::TimeLimit, restored: true });
        assert_eq!(ring.state(), (before.0, before.1, false));
        assert_eq!(*log.baselines.lock().unwrap(), vec![saved(before.0, before.1)]);
        assert_eq!(log.restored.load(Ordering::SeqCst), 1);

        let writes = ring.writes();
        assert_eq!(writes[..4], ["2f022002", "2f03220203", "2f03260202", "060720000000010000"]);
        let end = writes.len();
        assert_eq!(writes[end - 4..], [
            "060400000000".to_string(),
            format!("2f032202{:02x}", before.0),
            format!("2f032602{:02x}", before.1),
            "2f022002".to_string(),
        ]);
        assert!(writes.iter().filter(|w| *w == "2f03220203").count() >= 2, "burst repeats");
        assert!(writes.contains(&"0c00".to_string()), "battery refreshes");
        assert!(!writes.iter().any(|w| w.starts_with("1c")), "notification flags are never touched");
    }
}

#[tokio::test]
async fn reports_beats_motion_and_battery() {
    let (ring, log) = (Arc::new(Ring::new((1, 0))), Arc::new(Log::default()));
    run(&ring, &log, 80, &LiveControl::new()).await;
    let events = log.events.lock().unwrap();
    let has = |f: &dyn Fn(&LiveEvent) -> bool| events.iter().any(f);
    assert!(has(&|e| matches!(e, LiveEvent::Beat { ibi_ms: 733, bpm: Some(81) })));
    assert!(has(&|e| matches!(e, LiveEvent::Beat { ibi_ms: 950, bpm: None })));
    assert!(has(&|e| matches!(e, LiveEvent::Motion { x: 1000, y: 0, z: 0, spread_percent } if *spread_percent == 0.0)));
    assert!(has(&|e| matches!(e, LiveEvent::Battery { battery } if battery.percent == 57)));
}

#[tokio::test]
async fn stop_restores_and_extend_moves_the_limit() {
    let (ring, log) = (Arc::new(Ring::new((1, 0))), Arc::new(Log::default()));
    let control = LiveControl::new();
    let started = std::time::Instant::now();
    let (report, _) = tokio::join!(run(&ring, &log, 200, &control), async {
        tokio::time::sleep(Duration::from_millis(150)).await;
        control.extend.send_modify(|n| *n += 1);
        tokio::time::sleep(Duration::from_millis(130)).await;
        assert_eq!(ring.state(), (3, 2, true), "still streaming past the first limit");
        control.stop.send_replace(true);
    });
    assert!(started.elapsed() >= Duration::from_millis(280));
    assert_eq!(report, LiveReport { end: LiveEnd::Stopped, restored: true });
    assert_eq!(ring.state(), (1, 0, false));
}

#[tokio::test]
async fn a_lost_restore_write_is_repeated_and_a_dead_ring_is_reported() {
    let mut ring = Ring::new((1, 0));
    ring.ignore_restores = AtomicU32::new(2);
    let (ring, log) = (Arc::new(ring), Arc::new(Log::default()));
    assert!(run(&ring, &log, 30, &LiveControl::new()).await.restored);
    assert_eq!(ring.state(), (1, 0, false));

    let mut ring = Ring::new((1, 0));
    ring.ignore_restores = AtomicU32::new(99);
    let (ring, log) = (Arc::new(ring), Arc::new(Log::default()));
    assert!(!run(&ring, &log, 30, &LiveControl::new()).await.restored);
    assert_eq!(log.restored.load(Ordering::SeqCst), 0, "the app must keep the baseline");
}

#[tokio::test]
async fn heart_rate_is_left_alone_without_a_known_or_saved_state() {
    let mut silent = Ring::new((1, 0));
    silent.answers_status = false;
    let refused = Arc::new(Log { refuse_baseline: true, ..Default::default() });
    for (ring, log) in [(silent, Arc::new(Log::default())), (Ring::new((1, 0)), refused)] {
        let ring = Arc::new(ring);
        let report = run(&ring, &log, 60, &LiveControl::new()).await;
        assert!(report.restored);
        assert!(!ring.writes().iter().any(|w| w.starts_with("2f0322") || w.starts_with("2f0326")));
        assert!(log.events.lock().unwrap().iter().any(|e| matches!(
            e, LiveEvent::StreamUnavailable { stream: LiveStream::HeartRate, .. })));
    }
}

#[tokio::test]
async fn an_unworn_ring_gives_its_reason() {
    let mut ring = Ring::new((1, 0));
    ring.mode_result = 3;
    let (ring, log) = (Arc::new(ring), Arc::new(Log::default()));
    assert!(run(&ring, &log, 60, &LiveControl::new()).await.restored);
    assert!(log.events.lock().unwrap().iter().any(
        |e| matches!(e, LiveEvent::StreamUnavailable { reason, .. } if reason == "ring not worn")));
    assert_eq!(ring.state(), (1, 0, false));
}

#[test]
fn a_leftover_live_mode_goes_back_to_automatic() {
    let status = |mode, subscription| FeatureStatus { feature: 2, mode, status: 0, state: 0, subscription };
    assert_eq!(baseline_from(SERIAL, &status(3, 2)), saved(1, 0));
    assert_eq!(baseline_from(SERIAL, &status(0, 4)), saved(0, 4));
}

#[test]
fn spread_is_zero_at_rest_and_grows_with_motion() {
    assert_eq!(spread_percent(&[]), 0.0);
    assert_eq!(spread_percent(&[1000.0, 1000.0]), 0.0);
    assert!((spread_percent(&[500.0, 1500.0]) - 50.0).abs() < 1e-9);
}

/// Feeds the ring's replies into the session, as Swift does.
fn session(ring: &Arc<Ring>) -> Arc<RingSession> {
    struct Writer(Arc<Ring>);
    impl BleWriter for Writer {
        fn write(&self, data: Vec<u8>) {
            self.0.write(data);
        }
    }
    let session = RingSession::new(Box::new(Writer(ring.clone())));
    let (mut frames, target) = (ring.tx.subscribe(), session.clone());
    tokio::spawn(async move {
        while let Ok(frame) = frames.recv().await {
            target.push_frame(frame);
        }
    });
    session
}

#[tokio::test]
async fn info_only_changes_nothing_and_reports_the_ring() {
    let (ring, log) = (Arc::new(Ring::new((1, 0))), Arc::new(Log::default()));
    let report = session(&ring).live(KEY.into(), false, 300, None, Box::new(Shared(log.clone()))).await.unwrap();
    assert_eq!(report.end, LiveEnd::InfoOnly);
    let writes = ring.writes();
    assert!(!writes.iter().any(|w| w.starts_with("2f0322") || w.starts_with("2f0326") || w.starts_with("06")));
    let events = log.events.lock().unwrap();
    let info = events.iter().find_map(|e| match e { LiveEvent::Info { info } => Some(info), _ => None }).unwrap();
    assert_eq!((info.serial.as_str(), info.firmware.as_deref()), ("S1", Some("3.4.3")));
    assert_eq!(info.capabilities[0], RingCapability { name: "Daytime heart rate".into(), version: 1 });
    assert_eq!(info.features.len(), 6);
    assert!(info.features.iter().all(|f| f.mode.as_deref() == Some("automatic") && !f.subscribed));
    assert_eq!(info.cached_bpm, Some(63));
}

#[tokio::test]
async fn a_state_left_by_a_lost_link_is_restored_on_the_next_connection() {
    let (ring, log) = (Arc::new(Ring::new((3, 2))), Arc::new(Log::default()));
    session(&ring)
        .live(KEY.into(), false, 300, Some(saved(0, 0)), Box::new(Shared(log.clone())))
        .await
        .unwrap();
    assert_eq!(ring.state(), (0, 0, false));
    assert_eq!(log.restored.load(Ordering::SeqCst), 1);

    // Another ring's saved state is not written to this one.
    let (ring, log) = (Arc::new(Ring::new((1, 0))), Arc::new(Log::default()));
    let other = HeartRateBaseline { serial: "OTHER".into(), mode: 0, subscription: 0 };
    session(&ring).live(KEY.into(), false, 300, Some(other), Box::new(Shared(log.clone()))).await.unwrap();
    assert_eq!(ring.state(), (1, 0, false));
    assert_eq!(log.restored.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn a_sync_restores_a_state_left_by_a_lost_link() {
    let dir = std::env::temp_dir().join(format!("oura-core-live-sync-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let db = dir.join("oura.db").to_string_lossy().to_string();
    let _ = std::fs::remove_file(&db);
    for (owner, restored) in [(SERIAL, true), ("OTHER", false)] {
        let ring = Arc::new(Ring::new((3, 2)));
        let session = session(&ring);
        session.set_pending_restore(HeartRateBaseline { serial: owner.into(), mode: 1, subscription: 0 });
        session.sync(db.clone(), KEY.into(), Box::new(Quiet)).await.unwrap();
        assert_eq!(session.pending_restored(), restored);
        assert_eq!(ring.state(), if restored { (1, 0, false) } else { (3, 2, false) });
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn stop_before_streaming_changes_nothing_and_cancel_interrupts() {
    let (ring, log) = (Arc::new(Ring::new((1, 0))), Arc::new(Log::default()));
    let stopped = session(&ring);
    stopped.stop_live();
    let report = stopped.live(KEY.into(), true, 300, None, Box::new(Shared(log.clone()))).await.unwrap();
    assert_eq!(report, LiveReport { end: LiveEnd::Stopped, restored: true });
    assert!(ring.writes().is_empty());

    let cancelled = session(&ring);
    cancelled.cancel("transport closed".into());
    let result = cancelled.live(KEY.into(), true, 300, None, Box::new(Shared(log))).await;
    assert!(matches!(result, Err(SyncError::Interrupted { reason }) if reason == "transport closed"));
}

#[tokio::test]
async fn history_is_saved_while_streaming_and_stop_ends_the_drain() {
    let dir = std::env::temp_dir().join(format!("oura-core-live-drain-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let db = dir.join("oura.db").to_string_lossy().to_string();
    let _ = std::fs::remove_file(&db);
    let (ring, log) = (Arc::new(Ring::new((1, 0))), Arc::new(Log::default()));
    let session = session(&ring);
    assert!(session.drain_live(db.clone()).await.is_err(), "not connected yet");
    let (report, _) = tokio::join!(session.live(KEY.into(), true, 300, None, Box::new(Shared(log))), async {
        while !ring.state().2 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(session.drain_live(db.clone()).await.unwrap(), 1);
        assert_eq!(ring.state(), (3, 2, true), "the drain leaves the streams running");
        session.stop_live();
        assert!(matches!(session.drain_live(db.clone()).await, Err(SyncError::Interrupted { .. })));
    });
    assert_eq!(report.unwrap(), LiveReport { end: LiveEnd::Stopped, restored: true });
    assert_eq!(ring.state(), (1, 0, false));
    assert_eq!(Store::open_read_only(&db).unwrap().cursor(SERIAL).unwrap(), 2);
    let _ = std::fs::remove_dir_all(&dir);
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
