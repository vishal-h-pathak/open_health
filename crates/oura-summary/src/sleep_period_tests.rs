use super::*;
use sleep_evidence::{judge, Export, OffFinger, Pulse, Verdict};
use std::collections::HashMap;

fn period(start_min: i64, end_min: i64) -> Night {
    Night {
        start_ds: start_min * 600,
        end_ds: end_min * 600,
        declared_ds: (end_min - start_min) * 600,
        worn_share: 1.0,
        ..Default::default()
    }
}

fn sleep_kinds(
    nights: &[Night],
    hyps: &HashMap<(i64, i64), Value>,
    unix_s: impl Fn(i64, i64) -> f64,
    tz: f64,
    daytime: (f64, f64),
) -> Vec<&'static str> {
    judge(nights, hyps, unix_s, tz, daytime).iter().map(|v| v.kind).collect()
}

/// Judge periods that carry their own (code, minutes) stages, on the default clock.
fn verdicts(periods: Vec<(Night, &[(i64, usize)])>) -> Vec<Verdict> {
    let mut hyps = HashMap::new();
    let mut nights = Vec::new();
    for (night, runs) in periods {
        if !runs.is_empty() {
            let runs: Vec<_> = runs.iter().map(|&(code, minutes)| (code, minutes * 2)).collect();
            hyps.insert((night.start_ds, 0), stages(&runs));
        }
        nights.push(night);
    }
    judge(&nights, &hyps, unix, 0.0, (5.0, 22.0))
}

fn unix(ds: i64, captured: i64) -> f64 {
    ds as f64 / 10.0 + captured as f64
}

#[test]
fn rest_never_becomes_main_and_missing_stages_do_not_mean_wake() {
    let mut nights = [period(60, 74), period(180, 480), period(660, 675)];
    let mut stages = HashMap::new();
    stages.insert((nights[1].start_ds, 0), json!({"stages": [4, 4]}));
    stages.insert((nights[2].start_ds, 0), json!({"stages": [4, 0]}));
    let kinds = |n: &[Night]| sleep_kinds(n, &stages, unix, 0.0, (5.0, 22.0));
    assert_eq!(kinds(&nights[..2]), ["rest", "rest"]);
    assert_eq!(kinds(&nights), ["rest", "rest", "nap"]);
    nights[1].captured_unix = 86_400;
    assert_eq!(kinds(&nights), ["rest", "main", "nap"]);
}

/// 30-second stages: `counts` holds (code, epochs) runs.
fn stages(counts: &[(i64, usize)]) -> Value {
    let codes: Vec<i64> = counts
        .iter()
        .flat_map(|&(code, n)| std::iter::repeat_n(code, n))
        .collect();
    json!({ "stages": codes })
}

#[test]
fn signal_gaps_do_not_turn_an_awake_period_into_sleep() {
    // Sitting still in the afternoon: 38 minutes, 54 epochs scored awake, 22 unscored.
    let nights = [period(840, 878)];
    let kind = |h: Value| sleep_kinds(&nights, &HashMap::from([((840 * 600, 0), h)]), unix, 0.0, (5.0, 22.0))[0];
    assert_eq!(kind(stages(&[(4, 40), (0, 22), (4, 14)])), "rest");
    // A nap with real sleep in it stays a nap, and so does one that is mostly unscored.
    assert_eq!(kind(stages(&[(4, 20), (0, 22), (2, 34)])), "nap");
    assert_eq!(kind(stages(&[(4, 30), (0, 46)])), "nap");
}

#[test]
fn main_sleep_needs_three_hours_and_enough_sleep() {
    let kind = |night: Night, h: Option<Value>| {
        let key = (night.start_ds, 0);
        let hyps: HashMap<_, _> = h.map(|h| (key, h)).into_iter().collect();
        sleep_kinds(&[night], &hyps, unix, 0.0, (5.0, 22.0))[0]
    };
    assert_eq!(kind(period(60, 239), Some(stages(&[(2, 358)]))), "other");
    assert_eq!(kind(period(840, 1019), None), "nap");
    assert_eq!(kind(period(60, 240), Some(stages(&[(2, 360)]))), "main");
    // Seven hours: staged, poorly slept, full of gaps, or without any stages.
    assert_eq!(kind(period(0, 420), Some(stages(&[(4, 60), (2, 780)]))), "main");
    assert_eq!(kind(period(0, 420), Some(stages(&[(4, 640), (2, 200)]))), "main");
    assert_eq!(kind(period(0, 420), Some(stages(&[(0, 600), (2, 240)]))), "main");
    assert_eq!(kind(period(0, 420), None), "main");
    // A long still afternoon that the model scored as mostly awake.
    assert_eq!(kind(period(780, 990), Some(stages(&[(4, 380), (2, 40)]))), "rest");
}

#[test]
fn a_period_without_a_pulse_is_never_sleep() {
    let night = |worn_share: f64, temp: f64, off_finger_s: f64| Night {
        worn_share, off_finger_s, temp: vec![temp], ..period(0, 240)
    };
    let judge_one = |n: Night| verdicts(vec![(n, &[])])[0];
    assert_eq!(judge_one(night(0.9, 34.0, 0.0)).kind, "main");
    // On a table at room temperature, or the ring said it was off the finger.
    for off in [night(0.0, 24.0, 0.0), night(0.1, 34.0, 4.0 * 3600.0)] {
        let verdict = judge_one(off);
        assert_eq!((verdict.kind, verdict.export), ("rest", Export::Remove));
    }
    // No pulse arrived, or the signs disagree: nothing new, and nothing deleted.
    for unclear in [night(0.0, 34.0, 0.0), night(0.4, 34.0, 0.0), night(0.9, 24.0, 0.0),
                    Night { ring_asleep_ds: 120 * 600, ..night(0.0, 34.0, 0.0) },
                    Night { manual_bedtime: true, ..night(0.0, 34.0, 0.0) }] {
        let verdict = judge_one(unclear);
        assert_eq!((verdict.kind, verdict.export, verdict.vitals), ("rest", Export::Hold, false));
    }
}

#[test]
fn pulse_counts_plausible_beats_in_five_minute_blocks() {
    let packet = |ibi: i64, amplitude: i64| json!({"ibi_ms": vec![ibi; 20], "amplitude": vec![amplitude; 20]});
    let share = |packets: &[(i64, u8, Value)]| {
        let mut pulse = Pulse::default();
        for (ds, tag, body) in packets {
            pulse.record(*ds, *tag, body);
        }
        pulse.share(0, 6000)
    };
    assert_eq!(share(&[(1000, 0x60, packet(1000, 100))]), 0.5);
    assert_eq!(share(&[(1000, 0x60, packet(1000, 100)), (4000, 0x60, packet(1000, 100))]), 1.0);
    assert_eq!(share(&[(1000, 0x60, packet(5000, 100)), (4000, 0x60, packet(1000, 0))]), 0.0);
    assert_eq!(share(&[(1000, 0x80, json!({"ibi_ms": vec![900; 25], "hr_bpm": []}))]), 0.0);
    assert_eq!(share(&[(1000, 0x6a, json!({"average_hr": 58.0, "sleep_state": 1}))]), 0.5);
    assert_eq!(Pulse::default().share(5, 5), 0.0);
}

#[test]
fn off_finger_time_runs_until_the_next_state() {
    let log = OffFinger::new(vec![(300.0, false), (100.0, true), (200.0, true), (900.0, true)]);
    assert_eq!(log.seconds(0.0, 1000.0), 300.0);
    assert_eq!(log.seconds(150.0, 250.0), 100.0);
    assert_eq!(OffFinger::default().seconds(0.0, 1000.0), 0.0);
}

#[test]
fn a_split_night_is_judged_as_one_sleep() {
    let asleep: &[(i64, usize)] = &[(4, 20), (2, 150)];
    // 2 h 50, up for 70 minutes, 2 h 50.
    let halves = verdicts(vec![(period(60, 230), asleep), (period(300, 470), asleep)]);
    assert!(halves.iter().all(|v| v.recovery == (v.kind == "main")));
    assert!(halves.iter().all(|v| v.export == Export::Sleep && v.vitals));
    assert_eq!(halves.iter().filter(|v| v.kind == "main").count(), 1);
    // 2 h and 5 h, across midnight.
    let uneven = verdicts(vec![(period(-150, -30), &[(2, 120)]), (period(60, 360), &[(2, 300)])]);
    assert_eq!(uneven.iter().map(|v| (v.kind, v.export)).collect::<Vec<_>>(), [("other", Export::Sleep), ("main", Export::Sleep)]);
    // Three hours apart: two sleeps. The short one is only uncertain.
    let apart = verdicts(vec![(period(0, 120), &[(2, 120)]), (period(300, 540), &[(2, 240)])]);
    assert_eq!(apart.iter().map(|v| v.export).collect::<Vec<_>>(), [Export::Hold, Export::Sleep]);
    // A restless evening on the sofa is not carried by the night behind it.
    let sofa = verdicts(vec![(period(-90, -30), &[(4, 40), (2, 20)]), (period(0, 420), &[(2, 420)])]);
    assert_eq!(sofa.iter().map(|v| v.export).collect::<Vec<_>>(), [Export::Hold, Export::Sleep]);
    // The unworn half brings nothing.
    let mut table = period(300, 470);
    table.worn_share = 0.0;
    let half = verdicts(vec![(period(60, 230), asleep), (table, asleep)]);
    assert!(half.iter().all(|v| v.export == Export::Hold && v.kind != "main"));
}

#[test]
fn a_bedtime_closed_early_needs_a_strong_pulse_and_sleep() {
    let early = |worn_share, start| Night { declared_ds: 60 * 600, worn_share, ..period(start, start + 420) };
    let asleep: &[(i64, usize)] = &[(4, 60), (2, 360)];
    let export = |n: Night, s| verdicts(vec![(n, s)])[0].export;
    assert_eq!(export(early(0.95, 0), asleep), Export::Sleep);
    assert_eq!(export(early(0.6, 0), asleep), Export::Hold);
    assert_eq!(export(early(0.95, 0), &[]), Export::Hold);
    assert_eq!(export(early(0.95, 0), &[(4, 240), (2, 180)]), Export::Hold);
    assert_eq!(export(early(0.95, 720), asleep), Export::Hold);
}

#[test]
fn daytime_sleep_needs_the_rings_own_record() {
    let asleep: &[(i64, usize)] = &[(4, 30), (2, 180)];
    let one = |n: Night, s| verdicts(vec![(n, s)])[0];
    // Still and awake from 13:00 to 16:30, partly read as light sleep by the model.
    let desk = one(period(780, 990), asleep);
    assert_eq!((desk.kind, desk.export, desk.vitals, desk.recovery), ("nap", Export::Hold, false, false));
    // An evening that ends before midnight is no night either.
    assert_eq!(one(period(1210, 1420), asleep).export, Export::Hold);
    let ring = |minutes: i64, n: Night| Night { ring_asleep_ds: minutes * 600, ..n };
    let slept = one(ring(170, period(780, 990)), asleep);
    assert_eq!((slept.kind, slept.export, slept.recovery), ("main", Export::Sleep, true));
    // A short nap: the ring's record, whatever model staged it last, or nothing.
    let nap = one(ring(25, period(780, 810)), &[(4, 30)]);
    assert_eq!((nap.kind, nap.export, nap.vitals), ("nap", Export::Sleep, false));
    assert_eq!(one(period(780, 810), &[(2, 30)]).export, Export::Remove);
}

#[test]
fn a_bedtime_set_by_the_user_counts() {
    let manual = |n: Night| Night { manual_bedtime: true, ..n };
    let short = verdicts(vec![(manual(period(60, 210)), &[(4, 150)])])[0];
    assert_eq!((short.kind, short.export, short.vitals), ("other", Export::Sleep, false));
    let day = verdicts(vec![(manual(period(720, 960)), &[(2, 240)])])[0];
    assert_eq!((day.kind, day.export, day.vitals, day.recovery), ("main", Export::Sleep, true, false));
}

#[test]
fn ring_state_time_counts_only_asleep_windows() {
    let mut samples = vec![(1200, 1), (0, 1), (600, 0), (1800, 1), (90_000, 0)];
    assert_eq!(sleep_evidence::state_asleep_ds(&mut samples), 600 + 600 + 3000);
}

#[test]
fn declared_time_leaves_out_breaks_overlaps_and_other_boots() {
    let bed = |start: i64, end: i64, captured_unix: i64| BedPeriod {
        start_ds: start * 600, end_ds: end * 600,
        raw_start_ds: start * 600, raw_end_ds: end * 600,
        captured_unix, staged: false,
    };
    let parts = [bed(0, 20, 0), bed(70, 90, 0), bed(80, 95, 0), bed(20, 70, 86_400)];
    assert_eq!(declared_time_ds(&bed(0, 95, 0), &parts, unix), 45 * 600);
}

/// Invented sensor packets for one declared bedtime, at ring time 0 = `unix_time`.
/// The sleep streams run through `streaming`, which can go on past the declaration.
fn recording(
    name: &str,
    unix_time: i64,
    bedtime: std::ops::Range<i64>,
    streaming: &[std::ops::RangeInclusive<i64>],
    beats: bool,
    temp: f64,
) -> (PathBuf, Value) {
    let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("open-health-{name}-{nonce}"));
    std::fs::create_dir(&dir).unwrap();
    let db = dir.join("oura.db");
    drop(Store::open(&db).unwrap());
    let conn = rusqlite::Connection::open(&db).unwrap();
    conn.execute_batch("BEGIN").unwrap();
    let insert = |tag: u8, ds: i64, body: Value| {
        conn.execute(
            "INSERT INTO events (serial, tag, name, ring_timestamp, body, decoded_json, captured_unix)
             VALUES ('S1', ?1, 'sample', ?2, X'01', ?3, ?4)",
            rusqlite::params![tag, ds, body.to_string(), unix_time + 40_000],
        ).unwrap();
    };
    insert(0x42, 0, json!({"unix_time": unix_time}));
    insert(0x76, bedtime.end, json!({"bedtime_start_ds": bedtime.start, "bedtime_end_ds": bedtime.end}));
    for range in streaming {
        for ds in range.clone().step_by(300) {
            let wobble = (ds / 300 % 7) as f64 / 100.0;
            insert(0x72, ds, json!({"acm_mad": [0.04 + wobble, 0.06 + wobble, 0.03, 0.006, 0.008, 0.002]}));
            insert(0x75, ds, json!({"temps_c": [temp + wobble]}));
        }
        for ds in range.clone().step_by(50).filter(|_| beats) {
            let shift = ds / 50 % 5 * 12;
            insert(0x60, ds, json!({
                "ibi_ms": [780 + shift, 800, 820 - shift, 790, 810 + shift, 800],
                "amplitude": [120, 118, 121, 119, 120, 122]
            }));
        }
    }
    conn.execute_batch("COMMIT").unwrap();
    (dir, build_summary_with_sleep(&db, 0).unwrap())
}

/// The shape of an awake afternoon at a desk: the ring declares a 20-minute bedtime,
/// its sleep streams run on past it with a silence, and it never writes sleep stages.
#[test]
fn an_awake_afternoon_at_a_desk_is_never_main_sleep() {
    // 2024-03-01 13:00 UTC
    let (dir, summary) = recording(
        "desk", 1_709_298_000, 12_000..24_000, &[13_800..=24_300, 28_800..=34_800], true, 34.0,
    );
    let night = &summary["nights"][0];
    // The bug's setup: over 15 minutes, stretched past the declaration, with gaps.
    assert_eq!(night["raw_end_ds"], 24_000);
    assert_eq!(night["end_ds"], 34_800);
    assert_eq!(night["staging_source"], "xgb");
    let codes = night["stages_full"].as_array().unwrap();
    assert!(codes.iter().any(|c| c == 0));
    // The model reads this quiet hour partly as light sleep. It is still not main sleep.
    assert_eq!(night["sleep_kind"], "nap");
    assert_eq!(night["sleep_export"], "remove");
    let evidence = &night["sleep_evidence"];
    assert_eq!(evidence["declared_ds"], 12_000);
    assert_eq!(evidence["reason"], "short_daytime_estimate");
    assert!(evidence["worn_pct"].as_f64().unwrap() > 50.0);
    assert!(night["sleep_score"].is_null());
    assert_eq!(summary["readiness"], json!([]));
    assert_eq!(summary["sleep_debt"]["valid_days"], 0);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_ring_on_the_table_overnight_is_not_sleep() {
    // Four hours from 00:00 UTC without a heartbeat, warm or at room temperature.
    for (temp, export) in [(24.0, "remove"), (34.0, "hold")] {
        let (dir, summary) = recording("table", 1_709_251_200, 0..144_000, &[0..=144_000], false, temp);
        let night = &summary["nights"][0];
        assert_eq!((&night["sleep_kind"], &night["sleep_export"]), (&json!("rest"), &json!(export)));
        assert_eq!(night["sleep_evidence"]["worn_pct"], 0.0);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}

#[test]
fn a_bedtime_closed_after_an_hour_keeps_the_whole_night() {
    let (dir, summary) = recording("early", 1_709_251_200, 0..36_000, &[0..=252_000], true, 34.0);
    let night = &summary["nights"][0];
    assert_eq!(night["end_ds"], 252_000);
    assert_eq!(night["sleep_evidence"]["declared_ds"], 36_000);
    assert_eq!((&night["sleep_kind"], &night["sleep_export"]), (&json!("main"), &json!("sleep")));
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn daytime_can_cross_midnight_and_uses_local_time() {
    let empty = HashMap::new();
    let nights = [period(-90, 30), period(360, 660), period(900, 960)];
    assert_eq!(
        sleep_kinds(&nights, &empty, unix, 1.0, (20.0, 7.0)),
        ["nap", "main", "other"]
    );
    let mut nights = [period(60, 180), period(480, 960), period(1080, 1170)];
    nights[1].ring_asleep_ds = 420 * 600; // by day only the ring's record counts
    assert_eq!(
        sleep_kinds(&nights, &empty, unix, 0.0, (5.0, 22.0)),
        ["other", "main", "nap"]
    );
    assert_eq!(daytime_window(&json!({"daytime_start_hour": 22})), (5.0, 22.0));
    assert_eq!(daytime_window(&json!({"daytime_end_hour": 25})), (5.0, 22.0));
}

#[test]
fn readiness_ignores_longer_secondary_periods() {
    let main = json!({
        "wake_ymd": "2026-03-01", "sleep_kind": "main",
        "start_ds": 0, "end_ds": 144000, "sleep_score": {"score": 75}
    });
    for kind in ["nap", "other", "rest"] {
        let secondary = json!({
            "wake_ymd": "2026-03-01", "sleep_kind": kind,
            "start_ds": 180000, "end_ds": 480000, "sleep_score": {"score": 10}
        });
        let scores = readiness::score_days(&[secondary, main.clone()], &json!({}));
        assert_eq!(scores[0]["score"], 75);
    }
}

#[test]
fn summary_reclassifies_manual_changes_and_preserves_shift_hours() {
    let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("open-health-periods-{nonce}"));
    std::fs::create_dir(&dir).unwrap();
    let db = dir.join("oura.db");
    drop(Store::open(&db).unwrap());
    let conn = rusqlite::Connection::open(&db).unwrap();
    let insert = |tag: u8, ds: i64, body: Value| {
        conn.execute(
            "INSERT INTO events (serial, tag, name, ring_timestamp, body, decoded_json, captured_unix)
             VALUES ('S1', ?1, 'sample', ?2, X'01', ?3, 1709337600)",
            rusqlite::params![tag, ds, body.to_string()],
        ).unwrap();
    };
    insert(0x42, 0, json!({"unix_time": 1709251200}));
    for (start, end) in [(60, 300), (600, 960), (1080, 1090), (1350, 1390)] {
        insert(0x76, end * 600, json!({"bedtime_start_ds": start * 600, "bedtime_end_ds": end * 600}));
    }
    // Worn throughout. By day only sleep that the ring itself recorded counts.
    for minute in (60..1390).step_by(5) {
        insert(0x80, minute * 600, json!({"hr_bpm": vec![60; 25]}));
        if (600..960).contains(&minute) {
            insert(0x6a, minute * 600, json!({"average_hr": 55.0, "sleep_state": 1}));
        }
    }
    drop(conn);
    let summary = || build_summary(&db, 0, &NoModelRunner).unwrap();
    let initial = summary();
    let nights = initial["nights"].as_array().unwrap();
    assert_eq!(nights.len(), 4);
    assert_eq!(nights[0]["sleep_kind"], "other");
    assert_eq!(nights[1]["sleep_kind"], "rest");
    assert_eq!(nights[2]["sleep_kind"], "nap");
    assert_eq!(nights[2]["is_nap"], true);
    assert_eq!(nights[3]["sleep_kind"], "main");
    std::fs::write(
        bedtime_overrides_path(&db),
        br#"{"36000":{"start_ds":36000,"end_ds":72000}}"#,
    ).unwrap();
    let changed = summary();
    assert_eq!(changed["nights"][3]["bedtime_manual"], true);
    assert_eq!(changed["nights"][3]["sleep_kind"], "other");
    assert_eq!(changed["nights"][2]["sleep_kind"], "main");
    write_profile(&db, &json!({"daytime_start_hour": 21.5, "daytime_end_hour": 7.0})).unwrap();
    write_profile(&db, &json!({"age": 31})).unwrap();
    let shifted = summary();
    assert_eq!(shifted["profile"]["daytime_start_hour"], 21.5);
    assert_eq!(shifted["nights"][3]["sleep_kind"], "nap");
    assert_eq!(shifted["nights"][2]["sleep_kind"], "main");
    std::fs::remove_dir_all(&dir).unwrap();
}
