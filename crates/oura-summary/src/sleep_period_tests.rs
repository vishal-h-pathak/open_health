use super::*;
use std::collections::HashMap;

fn period(start_min: i64, end_min: i64) -> Night {
    Night {
        start_ds: start_min * 600,
        end_ds: end_min * 600,
        declared_ds: (end_min - start_min) * 600,
        ..Default::default()
    }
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
    // Short periods are never main, whatever the stages or the time of day.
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
    // Later signals stretched a 20-minute declaration. Only the ring's own stages count.
    let stretched = || Night { declared_ds: 20 * 600, ..period(780, 990) };
    let asleep = |source: &str| {
        let mut h = stages(&[(2, 420)]);
        h["source"] = json!(source);
        Some(h)
    };
    assert_eq!(kind(stretched(), None), "nap");
    assert_eq!(kind(stretched(), asleep("xgb")), "nap");
    assert_eq!(kind(stretched(), asleep("ring")), "main");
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

/// Invented values in the shape of an awake afternoon at a desk: the ring declares a
/// 20-minute bedtime, its sleep streams run on past it with a silence, and it never
/// writes sleep stages.
#[test]
fn an_awake_afternoon_at_a_desk_is_never_main_sleep() {
    let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("open-health-desk-{nonce}"));
    std::fs::create_dir(&dir).unwrap();
    let db = dir.join("oura.db");
    drop(Store::open(&db).unwrap());
    let conn = rusqlite::Connection::open(&db).unwrap();
    conn.execute_batch("BEGIN").unwrap();
    let insert = |tag: u8, ds: i64, body: Value| {
        conn.execute(
            "INSERT INTO events (serial, tag, name, ring_timestamp, body, decoded_json, captured_unix)
             VALUES ('S1', ?1, 'sample', ?2, X'01', ?3, 1709304000)",
            rusqlite::params![tag, ds, body.to_string()],
        ).unwrap();
    };
    // 2024-03-01 13:00 UTC
    insert(0x42, 0, json!({"unix_time": 1709298000}));
    insert(0x76, 24_000, json!({"bedtime_start_ds": 12_000, "bedtime_end_ds": 24_000}));
    let streaming = |ds: i64| (13_800..=24_300).contains(&ds) || (28_800..=34_800).contains(&ds);
    for ds in (12_000..=34_800).step_by(300).filter(|&ds| streaming(ds)) {
        let wobble = (ds / 300 % 7) as f64 / 100.0;
        insert(0x72, ds, json!({"acm_mad": [0.04 + wobble, 0.06 + wobble, 0.03, 0.006, 0.008, 0.002]}));
        insert(0x75, ds, json!({"temps_c": [34.0 + wobble]}));
    }
    for ds in (12_000..=34_800).step_by(50).filter(|&ds| streaming(ds)) {
        let shift = ds / 50 % 5 * 12;
        insert(0x60, ds, json!({
            "ibi_ms": [780 + shift, 800, 820 - shift, 790, 810 + shift, 800],
            "amplitude": [120, 118, 121, 119, 120, 122]
        }));
    }
    insert(0x5d, 24_001, json!({"interval_min": 5, "hr_bpm": [75, 74, 76, 75], "rmssd_ms": [40, 45, 42, 38]}));
    conn.execute_batch("COMMIT").unwrap();
    drop(conn);
    let summary = build_summary_with_sleep(&db, 0).unwrap();
    let night = &summary["nights"][0];
    // The bug's setup: over 15 minutes, stretched past the declaration, with gaps.
    assert_eq!(night["raw_end_ds"], 24_000);
    assert_eq!(night["end_ds"], 34_800);
    assert_eq!(night["staging_source"], "xgb");
    let codes = night["stages_full"].as_array().unwrap();
    assert!(codes.iter().any(|c| c == 0));
    // The model reads this quiet hour partly as light sleep. It is still not main sleep.
    assert_eq!(night["sleep_kind"], "nap");
    assert_eq!(night["declared_ds"], 12_000);
    assert!(night["sleep_score"].is_null());
    assert_eq!(summary["readiness"], json!([]));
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
    let nights = [period(60, 180), period(480, 960), period(1080, 1170)];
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
