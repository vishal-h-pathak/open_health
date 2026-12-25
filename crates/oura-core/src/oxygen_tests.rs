use super::*;
use crate::oxygen::OxygenReport;

const ON: &str = "2f03220401";
const OFF: &str = "2f03220400";
const STATUS: &str = "2f022004";

fn ring(mode: u8, write: OxygenWrite) -> Arc<Ring> {
    let mut ring = Ring::new((1, 0));
    ring.oxygen = Mutex::new(mode);
    ring.oxygen_write = write;
    Arc::new(ring)
}

async fn set(ring: &Arc<Ring>, on: bool, serial: Option<&str>) -> Result<OxygenReport, SyncError> {
    session_with(ring, FAST).set_overnight_oxygen(KEY.into(), on, serial.map(Into::into)).await
}

#[tokio::test]
async fn on_and_off_write_only_the_spo2_mode_and_read_it_back() {
    for (on, write, after) in [(true, ON, OxygenMode::Automatic), (false, OFF, OxygenMode::Off)] {
        let ring = ring(u8::from(!on), OxygenWrite::Applied);
        let report = set(&ring, on, Some(SERIAL)).await.unwrap();
        assert_ne!(report.before, after);
        assert_eq!((report.after, report.refusal), (Some(after), None));
        assert_eq!((report.serial.as_str(), report.battery.unwrap().percent), (SERIAL, 57));
        let writes = ring.writes();
        assert_eq!(writes[..1], ["2f012b"]);
        assert!(writes[1].starts_with("2f112d"));
        assert_eq!(writes[2..], ["1803080010", STATUS, "0c00", write, STATUS], "nothing else is sent");
        assert_eq!(ring.state(), (1, 0, false), "heart rate and motion are untouched");
    }
}

#[tokio::test]
async fn a_refused_write_reports_why_and_what_the_ring_has() {
    let ring = ring(0, OxygenWrite::Refused(5));
    let report = set(&ring, true, None).await.unwrap();
    assert_eq!(report.after, Some(OxygenMode::Off));
    assert_eq!(report.refusal.as_deref(), Some("ring battery too low"));
    assert_eq!(ring.wrote(ON), 1, "one write per tap");
}

#[tokio::test]
async fn a_lost_reply_is_settled_by_the_read_back() {
    let lost = ring(0, OxygenWrite::NoReply);
    let report = set(&lost, true, None).await.unwrap();
    assert_eq!((report.after, report.refusal), (Some(OxygenMode::Automatic), None));
    assert_eq!(lost.wrote(ON), 1);

    let silent = ring(0, OxygenWrite::ThenSilent);
    let report = set(&silent, true, None).await.unwrap();
    assert_eq!((report.after, report.refusal), (None, None), "not confirmed");
    assert_eq!((silent.wrote(ON), silent.wrote(STATUS)), (1, 3));
}

#[tokio::test]
async fn another_ring_or_an_unreadable_status_is_never_written() {
    let other = ring(0, OxygenWrite::Applied);
    let result = set(&other, true, Some("OTHER")).await;
    assert!(matches!(result, Err(SyncError::Failed(reason)) if reason == "this is a different ring"));
    assert_eq!(other.wrote("2f0322"), 0);

    let mut mute = Ring::new((1, 0));
    mute.answers_status = false;
    let mute = Arc::new(mute);
    assert!(set(&mute, true, None).await.is_err());
    assert_eq!(mute.wrote("2f0322"), 0);
}

#[tokio::test]
async fn a_lost_link_is_an_error_before_the_write_and_unconfirmed_after_it() {
    let before = ring(0, OxygenWrite::Applied);
    let session = session_with(&before, FAST);
    session.cancel("transport closed".into());
    let result = session.set_overnight_oxygen(KEY.into(), true, None).await;
    assert!(matches!(result, Err(SyncError::Interrupted { .. })));
    assert_eq!(before.wrote("2f0322"), 0);

    let after = ring(0, OxygenWrite::ThenSilent);
    let session = session_with(&after, Timing { reply: Duration::from_secs(3), ..FAST });
    let (report, _) = tokio::join!(session.set_overnight_oxygen(KEY.into(), true, None), async {
        while after.wrote(ON) == 0 {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
        session.cancel("transport closed".into());
    });
    assert_eq!(report.unwrap().after, None);
}

#[tokio::test]
async fn a_silent_ring_cannot_hold_the_link() {
    let mut chatty = Ring::new((1, 0));
    chatty.chatty = true;
    let session = session_with(&Arc::new(chatty), Timing { prepare: Duration::from_millis(100), ..FAST });
    let set = session.set_overnight_oxygen(KEY.into(), true, None);
    let result = tokio::time::timeout(Duration::from_secs(2), set).await.expect("must not hang");
    assert!(result.is_err());
}

#[tokio::test]
async fn a_sync_reads_the_mode_and_never_writes_it() {
    let db = temp_db("oxygen-sync");
    let ring = ring(0, OxygenWrite::Applied);
    let session = session(&ring);
    assert_eq!(session.oxygen_mode(), None);
    session.sync(db.clone(), KEY.into(), Box::new(Quiet)).await.unwrap();
    assert_eq!(session.oxygen_mode(), Some(OxygenMode::Off));
    assert_eq!((ring.wrote(STATUS), ring.wrote("2f0322")), (1, 0));
    let _ = std::fs::remove_file(&db);
}
