//! Report clock gaps and observed battery levels. Neither identifies the cause of a restart.

use super::{ring_time::RingClock, BATTERY_HISTORY_DAYS};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};

pub(super) fn battery_report(name: &str, data: &str) -> Option<(i64, Option<i64>)> {
    let (percent, voltage) = match name {
        "debug_data" if data.contains("battery_pct") => {
            let record: Value = serde_json::from_str(data).ok()?;
            if record["kind"] != "battery_level_changed" {
                return None;
            }
            let voltage = record["voltage_mv"].as_i64().filter(|mv| *mv > 0);
            (record["battery_pct"].as_i64()?, voltage)
        }
        "debug_event" if data.contains("batt:") => {
            let record: Value = serde_json::from_str(data).ok()?;
            let level = record["ascii"].as_str()?.strip_prefix("batt:")?.trim();
            (level.parse().ok()?, None)
        }
        _ => return None,
    };
    (0..=100).contains(&percent).then_some((percent, voltage))
}

/// One battery level the ring recorded and whose wall-clock time is known.
#[derive(Debug, PartialEq)]
pub struct BatteryReading {
    pub unix_s: f64,
    pub percent: i64,
    pub voltage_mv: Option<i64>,
}

/// The newest `limit` dated battery readings, newest first. `rows` are
/// `(event name, ring timestamp, decoded JSON, captured unix)`; undated readings are dropped.
pub fn recent_battery_readings(
    clock: &RingClock,
    rows: &[(String, i64, String, i64)],
    limit: usize,
) -> Vec<BatteryReading> {
    let mut out: Vec<BatteryReading> = rows
        .iter()
        .filter_map(|(name, ds, data, captured)| {
            let (percent, voltage_mv) = battery_report(name, data)?;
            let time = clock.resolve(*ds, *captured);
            time.source.is_dated().then_some(BatteryReading { unix_s: time.unix, percent, voltage_mv })
        })
        .collect();
    out.sort_by(|a, b| b.unix_s.total_cmp(&a.unix_s));
    out.truncate(limit);
    out
}

pub(super) fn alerts(clock: &RingClock, readings: &BTreeMap<i64, i64>, now: i64) -> Vec<Value> {
    let cutoff = now - BATTERY_HISTORY_DAYS * 86_400;
    let mut alerts = BTreeMap::new();
    let mut reported = BTreeSet::new();
    for gap in clock.recording_gaps() {
        if !(cutoff..=now).contains(&gap.end_unix) {
            continue;
        }
        let hours = (gap.missing_seconds / 360.0).round() / 10.0;
        let mut message = format!(
            "The ring clock shows a gap of about {hours:.1} h. Some readings may be missing."
        );
        if gap.restart {
            message.push_str(" The ring restarted.");
            // The time windows select nearby readings without assuming a battery cutoff.
            let before = readings.range(gap.start_unix - 3600..=gap.start_unix);
            if let Some((&at, pct)) = before.last() {
                message.push_str(&format!(" It reported {pct}% before the gap."));
                reported.insert(at);
            }
            if let Some((&at, pct)) = readings.range(gap.end_unix..=(gap.end_unix + 60).min(now)).next() {
                message.push_str(&format!(" It reported {pct}% after the restart."));
                reported.insert(at);
            }
        }
        message.push_str(" Check the battery and sync again.");
        alerts.insert((gap.end_unix, "recording_gap"), json!({
            "kind": "recording_gap",
            "start_unix": gap.start_unix,
            "end_unix": gap.end_unix,
            "gap_hours": hours,
            "restart": gap.restart,
            "message": message,
        }));
    }

    let mut empty = false;
    for (&at, &pct) in readings.range(cutoff..=now) {
        if pct == 0 && !empty && !reported.contains(&at) {
            alerts.insert((at, "battery_empty"), json!({
                "kind": "battery_empty",
                "end_unix": at,
                "message": "The ring reported 0% battery. Check the charge before the next recording.",
            }));
        }
        empty = pct == 0;
    }
    alerts.into_values().rev().collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use oura_protocol::events::{decode_event_body, event_name};

    const START: i64 = 1_800_000_000;
    const END: i64 = START + 8200;

    fn sync(ds: i64, time: i64, source: &str) -> (i64, u8, String, i64) {
        let body = json!({"unix_time": time, "source": source});
        (ds, 0x42, body.to_string(), time)
    }

    #[test]
    fn ring_packets_report_percent_without_a_voltage_threshold() {
        let report = |tag, bytes: &[u8]| {
            let value = decode_event_body(tag, bytes).unwrap();
            battery_report(event_name(tag), &value.to_string())
        };
        assert_eq!(report(0x61, &[0x24, 0, 0x24, 0x0d]), Some((0, Some(3364))));
        assert_eq!(report(0x61, &[0x24, 70, 0x24, 0x0d]), Some((70, Some(3364))));
        assert_eq!(report(0x61, &[0x24, 255, 0, 0]), None);
        assert_eq!(report(0x43, b"batt: 0"), Some((0, None)));
        assert_eq!(report(0x43, b"batt: 110"), None);
        assert_eq!(battery_report("ring_start", r#"{"reason":5}"#), None);
    }

    #[test]
    fn stalled_counter_with_one_restart_and_zero_charge_has_one_alert() {
        let clock = RingClock::from_events(&[
            sync(1000, START, "ring"),
            (4000, 0x41, "{}".into(), END),
            sync(11000, END, "ring"),
        ]);
        let battery = BTreeMap::from([(START + 240, 80), (START + 7510, 0), (START + 7520, 0)]);
        let result = alerts(&clock, &battery, END);
        assert_eq!(result.len(), 1);
        assert_eq!(result[0]["kind"], "recording_gap");
        assert_eq!(result[0]["gap_hours"], 2.0);
        assert_eq!(result[0]["start_unix"], START + 300);
        assert_eq!(result[0]["end_unix"], START + 7500);
        let message = result[0]["message"].as_str().unwrap();
        assert!(message.contains("80% before"));
        assert!(message.contains("0% after"));
        assert!(alerts(&clock, &battery, END + 14 * 86_400).is_empty());
    }

    #[test]
    fn a_restart_just_after_the_sync_can_explain_a_gap() {
        let clock = RingClock::from_events(&[
            sync(1000, START, "phone"),
            sync(11000, END, "phone"),
            (11020, 0x41, "{}".into(), END + 2),
        ]);
        let result = alerts(&clock, &BTreeMap::new(), END + 2);
        assert_eq!(result.len(), 1);
        assert_eq!(result[0]["end_unix"], END);
        assert_eq!(result[0]["restart"], true);
    }

    #[test]
    fn several_restarts_do_not_pin_the_gap_to_one_battery_reading() {
        let clock = RingClock::from_events(&[
            sync(1000, START, "ring"),
            (4000, 0x41, "{}".into(), END),
            (5000, 0x41, "{}".into(), END),
            sync(11000, END, "ring"),
        ]);
        let result = alerts(&clock, &BTreeMap::from([(END, 2)]), END);
        assert_eq!(result.len(), 1);
        assert_eq!(result[0]["restart"], false);
        assert_eq!(result[0]["start_unix"], START);
        assert_eq!(result[0]["end_unix"], END);
        assert!(!result[0]["message"].as_str().unwrap().contains('%'));
    }

    #[test]
    fn stale_phone_time_and_normal_sync_intervals_do_not_raise_alerts() {
        for events in [
            [sync(1000, START, "phone"), sync(11000, END, "phone")],
            [sync(1000, START, "ring"), sync(83000, END, "ring")],
            [sync(1000, START, "ring"), sync(200000, END, "ring")],
        ] {
            let clock = RingClock::from_events(&events);
            assert!(alerts(&clock, &BTreeMap::from([(END, 1)]), END).is_empty());
        }
    }

    #[test]
    fn only_a_new_zero_charge_episode_adds_an_alert() {
        let clock = RingClock::from_events(&[sync(1000, START, "ring")]);
        let battery = BTreeMap::from([
            (START, 0), (START + 1, 0), (START + 5, 24), (END, 0), (END + 1, 0),
        ]);
        let result = alerts(&clock, &battery, END);
        assert_eq!(result.len(), 2);
        assert_eq!(result[0]["kind"], "battery_empty");
        assert_eq!(result[0]["end_unix"], END);
        assert_eq!(result[1]["end_unix"], START);
    }
}
