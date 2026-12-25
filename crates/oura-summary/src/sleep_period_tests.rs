use super::*;
use sleep_evidence::{judge, stretch_limit_s, Export, Verdict, WearEvidence, WearLog};
use std::collections::HashMap;

fn period(start_min: i64, end_min: i64) -> Night {
    Night {
        start_ds: start_min * 600,
        end_ds: end_min * 600,
        declared_ds: (end_min - start_min) * 600,
        wear: worn(1.0, end_min - start_min),
        ..Default::default()
    }
}

fn worn(share: f64, minutes: i64) -> WearEvidence {
    WearEvidence {
        share,
        declared_share: share,
        worn_three_hours: minutes >= 180 && share >= 0.5,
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
    let verdict = |wear: WearEvidence| verdicts(vec![(Night { wear, ..period(0, 240) }, &[])])[0];
    let table = || WearEvidence { worn_three_hours: false, ..worn(0.0, 0) };
    assert_eq!(verdict(worn(0.5, 240)).kind, "main");
    // On a table at room temperature, or the ring said it was off the finger.
    for off in [
        WearEvidence { cold: true, declared_cold: true, ..table() },
        WearEvidence { off: true, declared_off: true, ..worn(0.1, 0) },
    ] {
        assert_eq!((verdict(off).kind, verdict(off).export), ("rest", Export::Remove));
        let manual = Night { wear: off, manual_bedtime: true, ..period(0, 240) };
        assert_eq!(verdicts(vec![(manual, &[])])[0].export, Export::Hold);
        // Warm skin without a pulse, three worn hours, or a worn bedtime with the ring put away after it.
        let part = [WearEvidence { worn_three_hours: true, ..off },
                    WearEvidence { declared_warm: true, ..off }, WearEvidence { declared_share: 1.0, ..off },
                    WearEvidence { declared_cold: false, declared_off: false, ..off }];
        assert!(part.iter().all(|&w| verdict(w).export == Export::Hold));
    }
    // No pulse arrived, too little of it, or the signs disagree.
    for unclear in [table(), worn(0.49, 240), WearEvidence { cold: true, ..worn(1.0, 240) },
                    WearEvidence { off: true, declared_off: true, ..worn(0.79, 240) }] {
        assert_eq!((verdict(unclear).kind, verdict(unclear).export), ("rest", Export::Hold));
    }
    // A strong pulse outweighs an off-finger state that nothing cleared.
    assert_eq!(verdict(WearEvidence { off: true, declared_off: true, ..worn(0.8, 240) }).export, Export::Sleep);
}

#[test]
fn pulse_counts_plausible_beats_in_five_minute_blocks() {
    let packet = |ibi: i64, amplitude: i64| json!({"ibi_ms": vec![ibi; 20], "amplitude": vec![amplitude; 20]});
    let evidence = |packets: &[(f64, u8, Value)]| {
        let mut log = WearLog::default();
        for (unix, tag, body) in packets {
            log.record(*unix, *tag, &body.to_string());
        }
        log.evidence((0.0, 600.0), (0.0, 300.0), &[])
    };
    let share = |packets: &[(f64, u8, Value)]| evidence(packets).share;
    assert_eq!(share(&[(100.0, 0x60, packet(1000, 100))]), 0.5);
    assert_eq!(share(&[(100.0, 0x60, packet(1000, 100)), (400.0, 0x60, packet(1000, 100))]), 1.0);
    assert_eq!(share(&[(100.0, 0x60, packet(5000, 100)), (400.0, 0x60, packet(1000, 0))]), 0.0);
    assert_eq!(share(&[(100.0, 0x80, json!({"ibi_ms": vec![900; 25], "hr_bpm": []}))]), 0.0);
    assert_eq!(share(&[(100.0, 0x80, json!({"hr_bpm": vec![60; 19]}))]), 0.0);
    assert_eq!(share(&[(100.0, 0x80, json!({"hr_bpm": vec![60; 20]}))]), 0.5);
    assert_eq!(share(&[(100.0, 0x6a, json!({"average_hr": 58.0}))]), 0.5);
    // Averages end at the packet time. Zero means the ring had none.
    assert_eq!(share(&[(500.0, 0x5d, json!({"interval_min": 5, "hr_bpm": [60, 61]}))]), 1.0);
    assert_eq!(share(&[(500.0, 0x5d, json!({"interval_min": 5, "hr_bpm": [60, 0]}))]), 0.5);
    let late = evidence(&[(400.0, 0x80, json!({"hr_bpm": vec![60; 20]}))]);
    assert_eq!((late.share, late.declared_share), (0.5, 0.0));
}

#[test]
fn wear_separates_the_declared_time_and_finds_three_worn_hours() {
    let mut log = WearLog::default();
    let hour = 3600.0;
    for block in 0..36 {
        log.record(2.0 * hour + block as f64 * 300.0, 0x80, &json!({"hr_bpm": vec![60; 20]}).to_string());
    }
    let temps = [(hour, 27.9), (6.0 * hour, 28.0), (7.0 * hour, 28.0), (8.0 * hour, 28.0)];
    let whole = log.evidence((0.0, 17.0 * hour), (0.0, 2.0 * hour), &temps);
    assert!(whole.worn_three_hours && whole.share < 0.2);
    assert_eq!((whole.declared_share, whole.cold, whole.declared_cold), (0.0, false, true));
    assert!(!log.evidence((0.0, 2.9 * hour), (0.0, hour), &[]).worn_three_hours);
    // The pulse ends at 05:00. A later single block after a long silence does not count.
    log.record(5.6 * hour, 0x80, &json!({"hr_bpm": vec![60; 20]}).to_string());
    assert_eq!(log.worn_until(2.0 * hour, 9.0 * hour), 5.0 * hour);
    assert_eq!(log.worn_until(2.0 * hour, 4.0 * hour), 4.0 * hour);
    assert_eq!(log.worn_until(8.0 * hour, 9.0 * hour), 8.0 * hour);
}

#[test]
fn off_finger_states_run_until_the_next_event_or_expire() {
    let hour = 3600.0;
    let off = |events: &[(f64, u8, i64)], start: f64, end: f64| {
        let mut log = WearLog::default();
        for &(at, tag, state) in events {
            log.record(at, tag, &json!({ "state": state }).to_string());
        }
        log.sort();
        log.evidence((start, end), (start, end), &[]).off_s
    };
    assert_eq!(off(&[(300.0, 0x45, 3), (100.0, 0x45, 1)], 0.0, 1000.0), 200.0);
    assert_eq!(off(&[(300.0, 0x53, 3), (100.0, 0x45, 2)], 150.0, 1000.0), 150.0);
    for worn_state in 3..=6 {
        assert_eq!(off(&[(0.0, 0x45, worn_state)], 0.0, 1000.0), 0.0);
    }
    assert_eq!(off(&[(0.0, 0x45, 2), (400.0, 0x41, 0)], 0.0, 1000.0), 400.0);
    assert_eq!(off(&[(0.0, 0x45, 1)], 10.0 * hour, 20.0 * hour), 2.0 * hour);
}

#[test]
fn a_stretch_is_limited_by_elapsed_time() {
    let hours = |length: f64, next: f64| stretch_limit_s(length * 3600.0, next * 3600.0) / 3600.0;
    let never = f64::INFINITY;
    assert_eq!(hours(1.0, never), 8.0);
    assert_eq!(hours(1.0, 5.0), 5.0);
    assert_eq!(hours(1.0, 3.0), 3.0);
    assert_eq!(hours(1.0, 0.5), 3.0);
    assert_eq!(hours(2.5, never), 6.5);
    assert_eq!(hours(3.0, never), 3.0);
    assert_eq!(hours(7.0, never), 2.0);
    assert_eq!(hours(9.5, never), 0.0);
}

#[test]
fn a_split_night_is_judged_as_one_sleep() {
    let asleep: &[(i64, usize)] = &[(4, 20), (2, 150)];
    // 2 h 50, up for 70 minutes, 2 h 50.
    let halves = verdicts(vec![(period(10, 180), asleep), (period(250, 420), asleep)]);
    assert!(halves.iter().all(|v| v.recovery == (v.kind == "main")));
    assert!(halves.iter().all(|v| v.export == Export::Sleep && v.vitals));
    assert_eq!(halves.iter().filter(|v| v.kind == "main").count(), 1);
    // Two hours apart is one sleep. A little more is two, and each is too short.
    for (gap, export) in [(120, Export::Sleep), (121, Export::Hold)] {
        let parts = verdicts(vec![(period(10, 130), &[(2, 120)]), (period(130 + gap, 250 + gap), &[(2, 120)])]);
        assert!(parts.iter().all(|v| v.export == export), "{gap}");
    }
    // The unworn half brings nothing.
    let table = Night { wear: worn(0.0, 170), ..period(250, 420) };
    let half = verdicts(vec![(period(10, 180), asleep), (table, asleep)]);
    assert!(half.iter().all(|v| v.export == Export::Hold && v.kind != "main"));
}

#[test]
fn an_evening_does_not_ride_on_the_night_behind_it() {
    let exports = |evening: Night| -> Vec<Export> {
        let asleep = [(2, ((evening.end_ds - evening.start_ds) / 600) as usize)];
        let periods: Vec<(Night, &[(i64, usize)])> = vec![(evening, &asleep), (period(45, 420), &[(2, 375)])];
        verdicts(periods).iter().map(|v| v.export).collect()
    };
    // 20:00 to 23:45 and 21:00 to 23:00, all read as light sleep, then a real night.
    assert_eq!(exports(period(-240, -15)), [Export::Hold, Export::Sleep]);
    assert_eq!(exports(period(-180, -60)), [Export::Hold, Export::Sleep]);
    // A first part that the ring recorded, or that lasts until midnight, belongs to it.
    let ring = Night { ring_asleep_ds: 60 * 600, ..period(-180, -60) };
    assert_eq!(exports(ring), [Export::Sleep, Export::Sleep]);
    assert_eq!(exports(period(-120, 0)), [Export::Sleep, Export::Sleep]);
    // It lends no length to a short part after midnight.
    let short = verdicts(vec![(period(-180, -10), &[(2, 170)]), (period(20, 80), &[(2, 60)])]);
    assert!(short.iter().all(|v| v.export == Export::Hold));
}

#[test]
fn a_bedtime_closed_early_needs_a_strong_pulse_and_sleep() {
    let early = |share, start| Night { declared_ds: 60 * 600, wear: worn(share, 420), ..period(start, start + 420) };
    let asleep: &[(i64, usize)] = &[(4, 60), (2, 360)];
    let export = |n: Night, s| verdicts(vec![(n, s)])[0].export;
    assert_eq!(export(early(0.8, 0), asleep), Export::Sleep);
    assert_eq!(export(early(0.79, 0), asleep), Export::Hold);
    assert_eq!(export(early(0.95, 0), &[]), Export::Hold);
    assert_eq!(export(early(0.95, 0), &[(4, 211), (2, 209)]), Export::Hold);
    assert_eq!(export(early(0.95, 720), asleep), Export::Hold);
    // It must also start between 22:00 and 07:00.
    assert_eq!(export(early(0.95, -120), asleep), Export::Sleep);
    assert_eq!(export(early(0.95, -121), asleep), Export::Hold);
}

#[test]
fn daytime_sleep_needs_the_rings_own_record() {
    let asleep: &[(i64, usize)] = &[(4, 30), (2, 180)];
    let one = |n: Night, s| verdicts(vec![(n, s)])[0];
    // Still and awake from 13:00 to 16:30, partly read as light sleep by the model.
    let desk = one(period(780, 990), asleep);
    assert_eq!((desk.kind, desk.export, desk.vitals, desk.recovery), ("nap", Export::Hold, false, false));
    // An evening that runs past midnight needs an hour of the night.
    assert_eq!(one(period(-300, 59), &[(2, 359)]).export, Export::Hold);
    assert_eq!(one(period(-300, 60), &[(2, 360)]).export, Export::Sleep);
    // Late sleepers are held too, once most of it lies after 09:00.
    assert_eq!(one(period(330, 800), &[(2, 470)]).export, Export::Hold);
    assert_eq!(one(period(330, 740), &[(2, 410)]).export, Export::Sleep);
    let ring = |minutes: i64, n: Night| Night { ring_asleep_ds: minutes * 600, ..n };
    let slept = one(ring(90, period(780, 990)), asleep);
    assert_eq!((slept.kind, slept.export, slept.recovery), ("main", Export::Sleep, true));
    // A few minutes that the ring called sleep do not cover the rest.
    let dozed = one(ring(89, period(780, 990)), asleep);
    assert_eq!((dozed.kind, dozed.export, dozed.vitals), ("nap", Export::Hold, false));
    // A nap: half of it and at least 15 minutes, whatever model staged it last.
    let nap = one(ring(15, period(780, 800)), &[(4, 20)]);
    assert_eq!((nap.kind, nap.export, nap.vitals), ("nap", Export::Sleep, false));
    assert_eq!(one(ring(14, period(780, 800)), &[(2, 20)]).export, Export::Hold);
    assert_eq!(one(ring(29, period(780, 840)), &[(2, 60)]).export, Export::Hold);
    assert_eq!(one(period(780, 810), &[(2, 30)]).export, Export::Hold);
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
fn only_a_short_period_without_any_sleep_is_removed_as_awake() {
    let one = |n: Night, s| verdicts(vec![(n, s)])[0].export;
    assert_eq!(one(period(840, 878), &[(4, 27), (0, 11)]), Export::Remove);
    assert_eq!(one(period(840, 878), &[(4, 27), (2, 11)]), Export::Hold);
    assert_eq!(one(period(840, 878), &[(4, 19), (0, 19)]), Export::Hold);
    assert_eq!(one(Night { ring_asleep_ds: 600, ..period(840, 878) }, &[(4, 38)]), Export::Hold);
    assert_eq!(one(period(0, 180), &[(4, 180)]), Export::Hold);
    assert_eq!(one(period(0, 14), &[(4, 14)]), Export::Hold);
}

#[test]
fn the_utc_offset_never_causes_a_removal() {
    let asleep: &[(i64, usize)] = &[(4, 20), (2, 150)];
    let at = |tz: f64| {
        let nights = [period(10, 180), period(250, 420), period(1440, 1860),
                      Night { ring_asleep_ds: 100 * 600, ..period(2880, 3240) }];
        let hyps = HashMap::from([
            ((nights[0].start_ds, 0), stages(&[(4, 40), (2, 300)])),
            ((nights[1].start_ds, 0), stages(&[(4, 40), (2, 300)])),
            ((nights[2].start_ds, 0), stages(&[(4, 40), (2, 800)])),
        ]);
        judge(&nights, &hyps, unix, tz, (5.0, 22.0))
    };
    let home = at(0.0);
    assert!(home.iter().all(|v| v.export == Export::Sleep));
    for half_hour in -24..=28 {
        for (away, home) in at(half_hour as f64 / 2.0).iter().zip(&home) {
            assert_ne!(away.export, Export::Remove);
            assert!(!home.vitals || away.keep.vitals);
            assert!(!home.recovery || away.keep.hrv);
            assert!(home.kind != "main" || away.keep.resting);
        }
    }
    assert!(at(9.0).iter().any(|v| v.export == Export::Hold));
    // A nap never had these values anywhere.
    let nap = verdicts(vec![(Night { ring_asleep_ds: 25 * 600, ..period(780, 810) }, asleep)])[0];
    assert!(nap.keep.labels().is_empty());
}

#[test]
fn a_night_waits_for_stages_that_are_still_to_come() {
    let pending = || Night { staging_issue: Some("pending"), ..period(0, 420) };
    assert_eq!(verdicts(vec![(pending(), &[])])[0].export, Export::Hold);
    assert_eq!(verdicts(vec![(Night { staging_issue: None, ..pending() }, &[])])[0].export, Export::Sleep);
    let ring = Night { ring_asleep_ds: 300 * 600, ..pending() };
    assert_eq!(verdicts(vec![(ring, &[])])[0].export, Export::Sleep);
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

/// Sleep sensor packets for a stretch of ring time, with a pulse or without.
struct Stream {
    ds: std::ops::RangeInclusive<i64>,
    pulse: bool,
    temp: f64,
}

fn stream(ds: std::ops::RangeInclusive<i64>, pulse: bool, temp: f64) -> Stream {
    Stream { ds, pulse, temp }
}

const HOUR: i64 = 36_000;
/// 2024-03-01 00:00 UTC
const MIDNIGHT: i64 = 1_709_251_200;

/// A summary from invented packets. Ring time 0 is `hour` on 1 March 2024 UTC.
fn recording(
    hour: i64,
    bedtimes: &[std::ops::Range<i64>],
    streams: &[Stream],
    states: &[(i64, i64)],
) -> Value {
    recording_at(&[0], true, hour, bedtimes, streams, states).remove(0)
}

/// The same, read by a phone at each of these UTC offsets, with or without the sleep model.
fn recording_at(
    offsets: &[i64],
    staged: bool,
    hour: i64,
    bedtimes: &[std::ops::Range<i64>],
    streams: &[Stream],
    states: &[(i64, i64)],
) -> Vec<Value> {
    static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!("open-health-recording-{}-{id}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    let db = dir.join("oura.db");
    drop(Store::open(&db).unwrap());
    let conn = rusqlite::Connection::open(&db).unwrap();
    conn.execute_batch("BEGIN").unwrap();
    let start = MIDNIGHT + hour * 3600;
    let insert = |tag: u8, ds: i64, body: Value| {
        conn.execute(
            "INSERT INTO events (serial, tag, name, ring_timestamp, body, decoded_json, captured_unix)
             VALUES ('S1', ?1, 'sample', ?2, X'01', ?3, ?4)",
            rusqlite::params![tag, ds, body.to_string(), start + 90_000],
        ).unwrap();
    };
    insert(0x42, 0, json!({"unix_time": start}));
    for bed in bedtimes {
        insert(0x76, bed.end, json!({"bedtime_start_ds": bed.start, "bedtime_end_ds": bed.end}));
    }
    for &(ds, state) in states {
        insert(0x45, ds, json!({ "state": state }));
    }
    for part in streams {
        for ds in part.ds.clone().step_by(300) {
            let wobble = (ds / 300 % 7) as f64 / 100.0;
            insert(0x72, ds, json!({"acm_mad": [0.04 + wobble, 0.06 + wobble, 0.03, 0.006, 0.008, 0.002]}));
            if !part.temp.is_nan() {
                insert(0x75, ds, json!({"temps_c": [part.temp + wobble]}));
            }
        }
        for ds in part.ds.clone().step_by(50).filter(|_| part.pulse) {
            let shift = ds / 50 % 5 * 12;
            insert(0x60, ds, json!({
                "ibi_ms": [780 + shift, 800, 820 - shift, 790, 810 + shift, 800],
                "amplitude": [120, 118, 121, 119, 120, 122]
            }));
        }
    }
    conn.execute_batch("COMMIT").unwrap();
    drop(conn);
    let summaries = offsets
        .iter()
        .map(|&tz| match staged {
            true => build_summary_with_sleep(&db, tz).unwrap(),
            false => build_summary(&db, tz, &NoModelRunner).unwrap(),
        })
        .collect();
    std::fs::remove_dir_all(&dir).unwrap();
    summaries
}

/// (start, end, kind, export) of each period, oldest first.
fn outcome(summary: &Value) -> Vec<(String, String, String, String)> {
    let text = |v: &Value| v.as_str().unwrap().to_string();
    let nights = summary["nights"].as_array().unwrap().iter().rev();
    nights.map(|n| (text(&n["start"]), text(&n["end"]), text(&n["sleep_kind"]), text(&n["sleep_export"]))).collect()
}

fn row(start: &str, end: &str, kind: &str, export: &str) -> (String, String, String, String) {
    (start.into(), end.into(), kind.into(), export.into())
}

/// The shape of an awake afternoon at a desk: the ring declares a 20-minute bedtime,
/// its sleep streams run on past it with a silence, and it never writes sleep stages.
#[test]
fn an_awake_afternoon_at_a_desk_is_never_main_sleep() {
    let streams = [stream(13_800..=24_300, true, 34.0), stream(28_800..=34_800, true, 34.0)];
    let summary = recording(13, &[12_000..24_000], &streams, &[]);
    let night = &summary["nights"][0];
    // The bug's setup: over 15 minutes, stretched past the declaration, with gaps.
    assert_eq!(night["raw_end_ds"], 24_000);
    assert!(night["end_ds"].as_i64().unwrap() >= 34_500);
    assert_eq!(night["staging_source"], "xgb");
    let codes = night["stages_full"].as_array().unwrap();
    assert!(codes.iter().any(|c| c == 0));
    // The model reads this quiet hour partly as light sleep. It is still not main sleep.
    assert_eq!(night["sleep_kind"], "nap");
    assert_eq!(night["sleep_export"], "hold");
    let evidence = &night["sleep_evidence"];
    assert_eq!(evidence["declared_ds"], 12_000);
    assert!(evidence["worn_pct"].as_f64().unwrap() > 50.0);
    assert!(night["sleep_score"].is_null());
    assert_eq!(summary["readiness"], json!([]));
    assert_eq!(summary["sleep_debt"]["valid_days"], 0);
}

#[test]
fn a_ring_on_the_table_overnight_is_not_sleep() {
    // Four hours from midnight without a heartbeat. Only cold skin or the ring's own
    // off-finger state proves that nobody wore it.
    let table = |temp: f64, states: &[(i64, i64)]| {
        let summary = recording(0, &[0..4 * HOUR], &[stream(0..=4 * HOUR, false, temp)], states);
        assert_eq!(summary["nights"][0]["sleep_evidence"]["worn_pct"], 0.0);
        outcome(&summary).remove(0)
    };
    assert_eq!(table(24.0, &[]).3, "remove");
    assert_eq!(table(34.0, &[]).3, "hold");
    assert_eq!(table(f64::NAN, &[(0, 1)]).3, "remove");
    assert_eq!(table(f64::NAN, &[(0, 2)]).3, "remove");
    assert_eq!(table(f64::NAN, &[(0, 2), (600, 3)]).3, "hold");
    // Warm skin: the pulse data is missing and the state is stale.
    assert_eq!(table(28.0, &[(0, 1)]).3, "hold");
    assert_eq!(table(28.0, &[(0, 2)]).3, "hold");
}

#[test]
fn skin_temperature_and_a_stale_state_do_not_block_a_good_night() {
    let night = |temp: f64, states: &[(i64, i64)]| {
        outcome(&recording(0, &[0..7 * HOUR], &[stream(0..=7 * HOUR, true, temp)], states)).remove(0)
    };
    // Cool hands are fine. A pulse on something at room temperature is not believed.
    assert_eq!(night(28.0, &[]), row("00:00", "07:00", "main", "sleep"));
    assert_eq!(night(27.9 - 0.06, &[]).3, "hold");
    // The ring left the charger and never said that it went on the finger.
    assert_eq!(night(34.0, &[(0, 2)]).3, "sleep");
    assert_eq!(night(34.0, &[(0, 1)]).3, "sleep");
}

#[test]
fn a_bedtime_closed_after_an_hour_keeps_the_whole_night() {
    let night = [stream(0..=7 * HOUR, true, 34.0)];
    let summary = recording(-1, &[0..HOUR], &night, &[]);
    assert_eq!(outcome(&summary), [row("23:00", "06:00", "main", "sleep")]);
    assert_eq!(summary["nights"][0]["sleep_evidence"]["declared_ds"], HOUR);
}

#[test]
fn the_bounds_of_a_period_do_not_depend_on_the_utc_offset() {
    let bed = 9 * HOUR + HOUR / 2;
    let day = [stream(0..=9 * HOUR + 3000, true, 34.0), stream(bed..=20 * HOUR, true, 34.0)];
    let early = [stream(0..=7 * HOUR, true, 34.0)];
    let cases: [(i64, &[std::ops::Range<i64>], &[Stream]); 3] = [
        (-1, &[0..HOUR], &early),
        (-1, &[0..5 * HOUR], &early),
        (-10, &[0..12_000, bed..17 * HOUR], &day),
    ];
    for (hour, beds, streams) in cases {
        let offsets: Vec<i64> = (-12..=14).collect();
        let summaries = recording_at(&offsets, false, hour, beds, streams, &[]);
        let bounds = |summary: &Value| -> Vec<(Value, Value)> {
            let nights = summary["nights"].as_array().unwrap();
            assert!(nights.iter().all(|n| n["sleep_export"] != "remove"));
            nights.iter().map(|n| (n["start_unix"].clone(), n["end_unix"].clone())).collect()
        };
        for (tz, summary) in offsets.iter().zip(&summaries) {
            assert_eq!(bounds(summary), bounds(&summaries[12]), "{tz}");
        }
    }
}

#[test]
fn a_finished_night_does_not_run_on_into_the_day() {
    let night = 0..8 * HOUR;
    // From 23:00. The ring then lies on a table at 21 degrees until 16:00.
    let table = [stream(0..=8 * HOUR, true, 34.0), stream(8 * HOUR + 300..=17 * HOUR, false, 21.0)];
    assert_eq!(outcome(&recording(-1, &[night.clone()], &table, &[])), [row("23:00", "07:00", "main", "sleep")]);
    // Or stays on, at a desk: nine hours in all.
    let desk = [stream(0..=17 * HOUR, true, 34.0)];
    assert_eq!(outcome(&recording(-1, &[night], &desk, &[])), [row("23:00", "08:00", "main", "sleep")]);
    assert_eq!(outcome(&recording(-1, &[0..HOUR], &desk, &[])), [row("23:00", "08:00", "main", "sleep")]);
    // The pulse also ends the night sooner than the packets do.
    let early = [stream(0..=5 * HOUR, true, 34.0), stream(5 * HOUR + 300..=8 * HOUR, false, 30.0)];
    assert_eq!(outcome(&recording(0, &[0..HOUR], &early, &[]))[0].1, "05:00");
}

#[test]
fn a_still_moment_by_day_does_not_become_the_night() {
    // Still for 20 minutes at 14:00, packets until 23:05, and a real night from 23:30.
    let bed = 9 * HOUR + HOUR / 2;
    let streams = [stream(0..=9 * HOUR + 3000, true, 34.0), stream(bed..=17 * HOUR, true, 34.0)];
    let periods = outcome(&recording(-10, &[0..12_000, bed..17 * HOUR], &streams, &[]));
    assert_eq!(periods.len(), 2);
    assert_eq!((&periods[0].1[..], &periods[0].3[..]), ("23:00", "hold"));
    assert_eq!(periods[1], row("23:30", "07:00", "main", "sleep"));
    // The packets do not stop before bed. The night still starts at its own bedtime.
    let streams = [stream(0..=14 * HOUR, true, 34.0)];
    let periods = outcome(&recording(-7, &[0..12_000, 13 * HOUR / 2..14 * HOUR], &streams, &[]));
    assert_eq!((periods.len(), &periods[0].1[..], &periods[0].3[..]), (2, "23:30", "hold"));
    assert_eq!(periods[1], row("23:30", "07:00", "main", "sleep"));
    // Still at 18:00 with packets all night, and no other bedtime.
    let periods = outcome(&recording(-6, &[0..12_000], &[stream(0..=13 * HOUR, true, 34.0)], &[]));
    assert_eq!((periods.len(), &periods[0].1[..], &periods[0].3[..]), (1, "03:00", "hold"));
    assert_ne!(periods[0].2, "main");
}

#[test]
fn only_the_main_part_of_a_night_keeps_recovery_values() {
    // 23:00 to 03:00 was exported at 03:00. After 80 minutes up, 04:20 to 09:00.
    let first = || period(-60, 180);
    let alone = verdicts(vec![(first(), &[(2, 240)])])[0];
    assert!(alone.kind == "main" && alone.recovery);
    let both = verdicts(vec![(first(), &[(2, 240)]), (period(260, 540), &[(2, 280)])]);
    assert_eq!((both[0].kind, both[0].export, both[1].kind), ("other", Export::Sleep, "main"));
    assert_eq!(both[0].keep.labels(), ["vitals"]);
    assert!(!both[0].recovery && both[1].recovery);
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
