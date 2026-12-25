//! Decides which periods count as sleep, which one is the main sleep, and what a
//! client may write to a health store. Clients read the verdict. They do not repeat it.
//!
//! Three rules shape it. Sleep that did not happen is never `Export::Sleep`. A real
//! night is. Anything uncertain is `Export::Hold`: write nothing, delete nothing.

use super::{offset_seconds, sleep_score::MIN_BASELINE_SLEEP_DS, Night, MIN_SLEEP_DS};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap};

const MINUTE_DS: i64 = 600;
/// Scored sleep that three hours or more need before they count as sleep. An absolute
/// time, so neither signal gaps nor a poor night's low efficiency fail it.
const MIN_ASLEEP_DS: f64 = 90.0 * MINUTE_DS as f64;
/// Sleep recorded by the ring itself that makes a nap credible.
const MIN_RING_ASLEEP_DS: i64 = 15 * MINUTE_DS;
/// Overnight periods this close together are one sleep, broken by time out of bed.
const MAX_EPISODE_GAP_S: f64 = 2.0 * 3600.0;
/// Pulse is judged per 5-minute block. A worn ring in sleep mode records a beat every
/// second. Twenty plausible beats leave room for movement and duty cycling.
const WEAR_BLOCK_DS: i64 = 5 * MINUTE_DS;
const MIN_BLOCK_BEATS: u32 = 20;
const MIN_WORN_SHARE: f64 = 0.5;
/// Share needed when the pulse has to stand in for a bedtime the ring closed early.
const STRONG_WORN_SHARE: f64 = 0.8;
/// Finger skin in bed stays well above this. A ring on a table settles at room temperature.
const MIN_SKIN_C: f64 = 28.0;

/// Pulse seen during one period.
#[derive(Default)]
pub(super) struct Pulse {
    beats: BTreeMap<i64, u32>,
}

impl Pulse {
    fn add(&mut self, ds: i64, beats: u32) {
        *self.beats.entry(ds.div_euclid(WEAR_BLOCK_DS)).or_default() += beats;
    }

    pub(super) fn record(&mut self, ds: i64, tag: u8, packet: &Value) {
        match tag {
            // The packet time is its last beat. No amplitude means no pulse wave.
            0x60 => {
                let mut at_ms = ds * 100;
                let intervals = packet["ibi_ms"].as_array().into_iter().flatten();
                for (i, interval) in intervals.enumerate().collect::<Vec<_>>().into_iter().rev() {
                    let Some(ms) = interval.as_i64() else { continue };
                    let flat = packet["amplitude"][i].as_f64() == Some(0.0);
                    if (300..=2000).contains(&ms) && !flat {
                        self.add(at_ms.div_euclid(100), 1);
                    }
                    at_ms -= ms.max(0);
                }
            }
            // Only beats that passed the ring's own quality check.
            0x80 => self.add(ds, packet["hr_bpm"].as_array().map_or(0, |v| v.len() as u32)),
            // A 5-minute average, or a sleep window's, that the ring could compute.
            0x6a if packet["average_hr"].as_f64().is_some_and(|hr| hr >= 30.0) => {
                self.add(ds, MIN_BLOCK_BEATS);
            }
            _ => {}
        }
    }

    pub(super) fn record_average(&mut self, ds: i64) {
        self.add(ds, MIN_BLOCK_BEATS);
    }

    /// Share of the period's 5-minute blocks that contain a pulse.
    pub(super) fn share(&self, start_ds: i64, end_ds: i64) -> f64 {
        if end_ds <= start_ds {
            return 0.0;
        }
        let blocks = start_ds.div_euclid(WEAR_BLOCK_DS)..=(end_ds - 1).div_euclid(WEAR_BLOCK_DS);
        let total = blocks.end() - blocks.start() + 1;
        let worn = self.beats.range(blocks).filter(|(_, &n)| n >= MIN_BLOCK_BEATS).count();
        worn as f64 / total as f64
    }
}

/// When the ring said it was off the finger, from `state_change` and `wear_event`.
///
/// The codes are undocumented. On a Ring 4, state 1 came with "chg. stopped", 2 with
/// "orientation" as it left the charger, and 3 with the `wear_event` as it went on the
/// finger. All codes seen while worn were 3 to 6. So 1 and 2 only ever count against
/// wear, and no code proves wear.
#[derive(Default)]
pub(super) struct OffFinger {
    changes: Vec<(f64, bool)>,
}

impl OffFinger {
    pub(super) fn new(mut changes: Vec<(f64, bool)>) -> Self {
        changes.sort_by(|a, b| a.0.total_cmp(&b.0));
        Self { changes }
    }

    pub(super) fn seconds(&self, start: f64, end: f64) -> f64 {
        let next = self.changes.iter().skip(1).map(|c| c.0).chain([f64::INFINITY]);
        self.changes
            .iter()
            .zip(next)
            .filter(|((_, off), _)| *off)
            .map(|((from, _), to)| (to.min(end) - from.max(start)).max(0.0))
            .sum()
    }
}

/// Time the ring itself called sleep (`sleep_state` 1), from its per-window samples.
pub(super) fn state_asleep_ds(samples: &mut [(i64, i64)]) -> i64 {
    samples.sort_unstable();
    samples
        .windows(2)
        .filter(|pair| pair[0].1 == 1)
        .map(|pair| (pair[1].0 - pair[0].0).min(WEAR_BLOCK_DS))
        .sum()
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Wear {
    Worn,
    Off,
    Unknown,
}

fn wear(night: &Night, duration_ds: i64) -> Wear {
    let pulse = night.worn_share >= MIN_WORN_SHARE;
    let off = night.off_finger_s * 20.0 >= duration_ds as f64;
    let cold = super::median_of(&night.temp).is_some_and(|c| c < MIN_SKIN_C);
    match (pulse, off || cold) {
        (true, false) => Wear::Worn,
        (false, true) => Wear::Off,
        _ => Wear::Unknown,
    }
}

/// What a client may do with a period in a health store.
#[derive(Clone, Copy, PartialEq, Debug)]
pub(super) enum Export {
    Sleep,
    /// Uncertain. Write nothing and leave earlier samples alone.
    Hold,
    /// Not sleep. Remove earlier samples.
    Remove,
}

impl Export {
    pub(super) fn label(self) -> &'static str {
        match self {
            Export::Sleep => "sleep",
            Export::Hold => "hold",
            Export::Remove => "remove",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub(super) struct Verdict {
    /// main, nap, other or rest
    pub(super) kind: &'static str,
    pub(super) export: Export,
    /// Heart rate and blood oxygen may be written.
    pub(super) vitals: bool,
    /// HRV may be written, and resting heart rate if this is the main sleep.
    pub(super) recovery: bool,
    pub(super) reason: &'static str,
}

/// (asleep, scored) time in deciseconds, whoever staged it.
fn staged_time_ds(hypnogram: Option<&Value>, duration_ds: i64) -> (f64, f64) {
    let Some(stages) = hypnogram.and_then(|h| h["stages"].as_array()).filter(|s| !s.is_empty())
    else {
        return (0.0, 0.0);
    };
    let step = duration_ds as f64 / stages.len() as f64;
    let count = |last: i64| {
        let codes = stages.iter().filter_map(Value::as_i64);
        codes.filter(|c| (1..=last).contains(c)).count() as f64 * step
    };
    (count(3), count(4))
}

/// Seconds of `start..end` (local) that fall in a daily window. Hours may wrap.
fn daily_overlap_s(start: f64, end: f64, from_h: f64, length_h: f64) -> f64 {
    let first = (start / 86_400.0).floor() as i64 - 1;
    let last = (end / 86_400.0).floor() as i64 + 1;
    (first..=last)
        .map(|day| {
            let from = day as f64 * 86_400.0 + from_h * 3600.0;
            (end.min(from + length_h * 3600.0) - start.max(from)).max(0.0)
        })
        .sum()
}

struct Facts {
    index: usize,
    start: f64,
    end: f64,
    duration: i64,
    asleep: f64,
    scored: f64,
    /// Mostly in the middle of the day.
    midday: bool,
    in_daytime: bool,
}

/// Judge every period. `daytime` is the profile's waking window in local hours.
///
/// The ring closes a `bedtime_period` after any still spell, and the phone's model can
/// read a quiet desk as light sleep. So those two together count only for a night:
/// three hours or more, partly between midnight and 07:00, and not mostly between
/// 09:00 and 20:00. (These hours are for the default window of 5 to 22. They move with
/// it, so a night worker can shift them.) By day the ring's own sleep record, or a
/// bedtime set by the user, is required.
pub(super) fn judge(
    nights: &[Night],
    hypnograms: &HashMap<(i64, i64), Value>,
    unix_s: impl Fn(i64, i64) -> f64,
    tz: f64,
    daytime: (f64, f64),
) -> Vec<Verdict> {
    let offset = offset_seconds(tz) as f64;
    let day_length = (daytime.1 - daytime.0).rem_euclid(24.0);
    let mut verdicts = Vec::with_capacity(nights.len());
    let mut candidates: Vec<Facts> = Vec::new();
    for (index, night) in nights.iter().enumerate() {
        let duration = night.end_ds - night.start_ds;
        let (asleep, scored) =
            staged_time_ds(hypnograms.get(&(night.start_ds, night.captured_unix)), duration);
        let ring_slept = night.ring_asleep_ds >= MIN_RING_ASLEEP_DS;
        let awake = asleep == 0.0 && scored * 2.0 > duration as f64;
        let rest = |export, reason| Verdict {
            kind: "rest", export, vitals: false, recovery: false, reason,
        };
        let rejected = if duration < MIN_SLEEP_DS {
            Some(rest(Export::Remove, "too_short"))
        } else {
            match wear(night, duration) {
                Wear::Off => Some(rest(Export::Remove, "not_worn")),
                Wear::Unknown => Some(rest(Export::Hold, "wear_unknown")),
                Wear::Worn if awake && !ring_slept && !night.manual_bedtime => {
                    Some(rest(Export::Remove, "awake"))
                }
                Wear::Worn => None,
            }
        };
        if let Some(verdict) = rejected {
            verdicts.push(verdict);
            continue;
        }
        let start = unix_s(night.start_ds, night.captured_unix) + offset;
        let end = unix_s(night.end_ds, night.captured_unix) + offset;
        let since_open = (start - daytime.0 * 3600.0).rem_euclid(86_400.0);
        let in_daytime = since_open + (end - start) < day_length * 3600.0;
        let midday = daily_overlap_s(start, end, daytime.0 + 4.0, (day_length - 6.0).max(0.0));
        verdicts.push(Verdict {
            kind: if in_daytime { "nap" } else { "other" },
            export: Export::Hold, vitals: false, recovery: false, reason: "uncertain",
        });
        candidates.push(Facts {
            index, start, end, duration, asleep, scored, in_daytime,
            midday: midday * 2.0 > end - start,
        });
    }
    candidates.sort_by(|a, b| a.start.total_cmp(&b.start));

    let mut episodes: Vec<Vec<Facts>> = Vec::new();
    for facts in candidates {
        match episodes.last_mut() {
            Some(episode)
                if !facts.midday
                    && episode.iter().all(|f| !f.midday)
                    && facts.start - episode.iter().map(|f| f.end).fold(f64::MIN, f64::max)
                        <= MAX_EPISODE_GAP_S =>
            {
                episode.push(facts)
            }
            _ => episodes.push(vec![facts]),
        }
    }

    // Wake day to (rank, index). Only one member of an episode can be the main sleep.
    let mut main: BTreeMap<i64, ((bool, i64, i64), usize)> = BTreeMap::new();
    for episode in &episodes {
        let total: i64 = episode.iter().map(|f| f.duration).sum();
        let asleep: f64 = episode.iter().map(|f| f.asleep).sum();
        let scored: f64 = episode.iter().map(|f| f.scored).sum();
        let sum = |field: fn(&Night) -> i64| -> i64 {
            episode.iter().map(|f| field(&nights[f.index])).sum()
        };
        let declared = sum(|n| n.declared_ds);
        let ring_asleep = sum(|n| n.ring_asleep_ds);
        let pulse = episode.iter()
            .map(|f| nights[f.index].worn_share * f.duration as f64)
            .sum::<f64>() / total as f64;
        let night_s: f64 = episode.iter()
            .map(|f| daily_overlap_s(f.start, f.end, daytime.1 + 2.0, (24.0 - day_length).max(0.0)))
            .sum();
        let long = total >= MIN_BASELINE_SLEEP_DS;
        let mostly_scored = scored * 2.0 > total as f64;
        let too_awake = mostly_scored && asleep < MIN_ASLEEP_DS;
        let ring_night = long && ring_asleep as f64 >= MIN_ASLEEP_DS;
        // The ring closed the bedtime early, but the pulse and the stages went on.
        let continued = mostly_scored && asleep * 2.0 >= total as f64 && pulse >= STRONG_WORN_SHARE;
        let estimated_night = long
            && night_s >= 3600.0
            && !episode[0].midday
            && !too_awake
            && (declared >= MIN_BASELINE_SLEEP_DS || continued);
        for facts in episode {
            let night = &nights[facts.index];
            let verdict = &mut verdicts[facts.index];
            let ring_slept = night.ring_asleep_ds >= MIN_RING_ASLEEP_DS;
            // A short part that is mostly awake is not carried by the rest of the night.
            let restless = facts.duration < MIN_BASELINE_SLEEP_DS
                && facts.scored * 2.0 > facts.duration as f64
                && facts.asleep * 2.0 < facts.scored;
            let estimated = estimated_night && !restless;
            if ring_slept || night.manual_bedtime || estimated {
                verdict.export = Export::Sleep;
                verdict.vitals = long;
                verdict.recovery = ring_night;
                verdict.reason = match (ring_slept, night.manual_bedtime) {
                    (true, _) => "ring_sleep",
                    (_, true) => "set_by_user",
                    _ => "night",
                };
            } else if long && too_awake {
                *verdict = Verdict { kind: "rest", export: Export::Remove, reason: "awake", ..*verdict };
            } else if facts.midday && !long {
                verdict.export = Export::Remove;
                verdict.reason = "short_daytime_estimate";
            }
        }
        let wake_day = |f: &Facts| (f.end as i64).div_euclid(86_400);
        let Some(day) = episode.iter().map(wake_day).max() else { continue };
        for facts in episode.iter().filter(|f| wake_day(f) == day && verdicts[f.index].vitals) {
            let rank = (!facts.in_daytime, total, facts.duration);
            let best = main.entry(day).or_insert((rank, facts.index));
            if rank > best.0 {
                *best = (rank, facts.index);
            }
        }
        for facts in episode {
            // Without the ring's record, recovery values are for the main night only.
            verdicts[facts.index].recovery |= estimated_night && verdicts[facts.index].vitals;
        }
    }
    let mains: Vec<usize> = main.into_values().map(|(_, index)| index).collect();
    for (index, verdict) in verdicts.iter_mut().enumerate() {
        if mains.contains(&index) {
            verdict.kind = "main";
        } else if (nights[index].ring_asleep_ds as f64) < MIN_ASLEEP_DS {
            verdict.recovery = false;
        }
    }
    verdicts
}
