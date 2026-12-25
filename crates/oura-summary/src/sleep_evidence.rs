//! Decides which periods count as sleep, which one is the main sleep, and what a
//! client may write to a health store. Clients read the verdict. They do not repeat it.
//!
//! Three rules shape it. Sleep that did not happen is never `Export::Sleep`. A real
//! night is. Anything uncertain is `Export::Hold`: write nothing, delete nothing.
//!
//! `Export::Remove` deletes earlier samples, so it needs direct evidence from the
//! sensors: no pulse on a cold or parked ring, or a short period with no sleep in it.
//! It never depends on the local clock. The app only knows the phone's UTC offset of
//! today, so after a flight every past night shows the wrong hours.

use super::{
    offset_seconds, sleep_score::MIN_BASELINE_SLEEP_DS, Night, MAX_SLEEP_SIGNAL_EXTENSION_DS,
    MAX_SLEEP_SUPPORT_GAP_DS, MIN_SLEEP_DS,
};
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
const WEAR_BLOCK_S: i64 = 300;
const MIN_BLOCK_BEATS: u32 = 20;
const MIN_WORN_SHARE: f64 = 0.5;
/// Share needed when the pulse has to stand in for a bedtime the ring closed early, or
/// to contradict an off-finger state that no later event cleared.
const STRONG_WORN_SHARE: f64 = 0.8;
/// Below this share of its declared time a period had practically no pulse.
const MAX_UNWORN_SHARE: f64 = 0.1;
/// Finger skin in bed stays well above this. A ring on a table settles at room temperature.
const MIN_SKIN_C: f64 = 28.0;
/// An off-finger state counts for this long unless another event ends it sooner.
const OFF_STATE_S: f64 = 12.0 * 3600.0;
const MAX_STRETCH_S: f64 = MAX_SLEEP_SIGNAL_EXTENSION_DS as f64 / 10.0;
/// The longest period that a stretch may produce.
const MAX_STRETCHED_S: f64 = 9.0 * 3600.0;
const THREE_HOURS_S: f64 = MIN_BASELINE_SLEEP_DS as f64 / 10.0;

/// Pulse and off-finger states of the whole history, by wall clock.
#[derive(Default)]
pub(super) struct WearLog {
    beats: BTreeMap<i64, u32>,
    states: Vec<(f64, bool)>,
}

/// Wear during one period, and during the part that the ring declared.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub(super) struct WearEvidence {
    /// Share of 5-minute blocks with a pulse.
    pub(super) share: f64,
    pub(super) declared_share: f64,
    /// Any three hours in a row were mostly worn.
    pub(super) worn_three_hours: bool,
    pub(super) off_s: f64,
    /// More than half of the time in an off-finger state.
    pub(super) off: bool,
    pub(super) declared_off: bool,
    pub(super) cold: bool,
    pub(super) declared_cold: bool,
    /// Skin temperature was recorded in the declared part and was not cold.
    pub(super) declared_warm: bool,
}

fn block(unix: f64) -> i64 {
    (unix as i64).div_euclid(WEAR_BLOCK_S)
}

impl WearLog {
    fn add(&mut self, unix: f64, beats: u32) {
        *self.beats.entry(block(unix)).or_default() += beats;
    }

    /// The state codes are undocumented. On a Ring 4, state 1 came with "chg. stopped",
    /// 2 with "orientation" as it left the charger, and 3 with the `wear_event` as it
    /// went on the finger. All codes seen while worn were 3 to 6. So 1 and 2 only ever
    /// count against wear, and no code proves wear.
    pub(super) fn record(&mut self, unix: f64, tag: u8, body: &str) {
        if !matches!(tag, 0x41 | 0x45 | 0x53 | 0x5d | 0x60 | 0x6a | 0x80) {
            return;
        }
        let packet: Value = serde_json::from_str(body).unwrap_or_default();
        match tag {
            0x41 => self.states.push((unix, false)),
            0x45 | 0x53 => {
                let off = matches!(packet["state"].as_i64(), Some(1 | 2));
                self.states.push((unix, off));
            }
            // The packet time is its last beat. No amplitude means no pulse wave.
            0x60 => {
                let mut at = unix;
                let intervals = packet["ibi_ms"].as_array().map_or(&[][..], |v| v);
                for (i, interval) in intervals.iter().enumerate().rev() {
                    let Some(ms) = interval.as_i64() else { continue };
                    let flat = packet["amplitude"][i].as_f64() == Some(0.0);
                    if (300..=2000).contains(&ms) && !flat {
                        self.add(at, 1);
                    }
                    at -= ms.max(0) as f64 / 1000.0;
                }
            }
            // Only beats that passed the ring's own quality check.
            0x80 => self.add(unix, packet["hr_bpm"].as_array().map_or(0, |v| v.len() as u32)),
            // Averages that the ring could compute, the newest at the packet time.
            0x5d => {
                let step = super::hrv_step_ds(&packet) as f64 / 10.0;
                let averages = packet["hr_bpm"].as_array().map_or(&[][..], |v| v);
                for (back, hr) in averages.iter().rev().enumerate() {
                    if hr.as_f64().is_some_and(|hr| hr > 0.0) {
                        self.add(unix - back as f64 * step, MIN_BLOCK_BEATS);
                    }
                }
            }
            _ if packet["average_hr"].as_f64().is_some_and(|hr| hr >= 30.0) => {
                self.add(unix, MIN_BLOCK_BEATS);
            }
            _ => {}
        }
    }

    pub(super) fn sort(&mut self) {
        self.states.sort_by(|a, b| a.0.total_cmp(&b.0));
    }

    fn worn_blocks(&self, from: i64, to: i64) -> impl DoubleEndedIterator<Item = i64> + '_ {
        let blocks = self.beats.range(from..to.max(from));
        blocks.filter(|(_, &n)| n >= MIN_BLOCK_BEATS).map(|(&at, _)| at)
    }

    fn share(&self, from: i64, to: i64) -> f64 {
        if to <= from { 0.0 } else { self.worn_blocks(from, to).count() as f64 / (to - from) as f64 }
    }

    fn off_s(&self, start: f64, end: f64) -> f64 {
        let next = self.states.iter().skip(1).map(|c| c.0).chain([f64::INFINITY]);
        self.states
            .iter()
            .zip(next)
            .filter(|((_, off), _)| *off)
            .map(|((from, _), to)| (to.min(from + OFF_STATE_S).min(end) - from.max(start)).max(0.0))
            .sum()
    }

    /// How long the pulse goes on from `from`, up to `limit`, with no silence longer
    /// than the sleep signals themselves may have.
    pub(super) fn worn_until(&self, from: f64, limit: f64) -> f64 {
        let max_gap = MAX_SLEEP_SUPPORT_GAP_DS / 10 / WEAR_BLOCK_S;
        let mut last = block(from) - 1;
        for at in self.worn_blocks(block(from), block(limit) + 1) {
            if at - last > max_gap {
                break;
            }
            last = at;
        }
        (((last + 1) * WEAR_BLOCK_S) as f64).clamp(from, limit.max(from))
    }

    pub(super) fn evidence(
        &self,
        period: (f64, f64),
        declared: (f64, f64),
        temps: &[(f64, f64)],
    ) -> WearEvidence {
        let blocks = |(start, end): (f64, f64)| (block(start), block(end - 1.0) + 1);
        let off_s = |(start, end): (f64, f64)| self.off_s(start, end);
        let skin = |(start, end): (f64, f64)| {
            let inside: Vec<f64> =
                temps.iter().filter(|(at, _)| (start..=end).contains(at)).map(|t| t.1).collect();
            super::median_of(&inside)
        };
        let (from, to) = blocks(period);
        let window = THREE_HOURS_S as i64 / WEAR_BLOCK_S;
        let (declared_from, declared_to) = blocks(declared);
        WearEvidence {
            share: self.share(from, to),
            declared_share: self.share(declared_from, declared_to),
            worn_three_hours: (from..=to - window)
                .any(|at| self.share(at, at + window) >= MIN_WORN_SHARE),
            off_s: off_s(period),
            off: off_s(period) * 2.0 > period.1 - period.0,
            declared_off: off_s(declared) * 2.0 > declared.1 - declared.0,
            cold: skin(period).is_some_and(|c| c < MIN_SKIN_C),
            declared_cold: skin(declared).is_some_and(|c| c < MIN_SKIN_C),
            declared_warm: skin(declared).is_some_and(|c| c >= MIN_SKIN_C),
        }
    }
}

/// How many seconds past its declared end sleep signals may carry a period of
/// `length_s`, if the next declared bedtime starts `next_s` later. The pulse can end it
/// sooner. No clock is involved, so a period has the same bounds at every UTC offset.
///
/// The ring sometimes closes a bedtime early and never reopens it, so a bedtime under
/// three hours may grow to a whole night, up to the next bedtime. A longer one already
/// holds most of the night and gets three hours. No period grows past nine hours.
pub(super) fn stretch_limit_s(length_s: f64, next_s: f64) -> f64 {
    let room = (MAX_STRETCHED_S - length_s).max(0.0);
    if length_s >= THREE_HOURS_S || next_s <= MAX_STRETCH_S {
        room.min(MAX_STRETCH_S)
    } else {
        room.min(next_s)
    }
}

/// Time the ring itself called sleep (`sleep_state` 1), from its per-window samples.
pub(super) fn state_asleep_ds(samples: &mut [(i64, i64)]) -> i64 {
    samples.sort_unstable();
    samples
        .windows(2)
        .filter(|pair| pair[0].1 == 1)
        .map(|pair| (pair[1].0 - pair[0].0).min(WEAR_BLOCK_S * 10))
        .sum()
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Wear {
    Worn,
    Off,
    Unknown,
}

fn wear(evidence: &WearEvidence) -> Wear {
    let e = evidence;
    let off = e.off && e.share < STRONG_WORN_SHARE;
    if e.share >= MIN_WORN_SHARE && !off && !e.cold {
        Wear::Worn
    } else if e.declared_share <= MAX_UNWORN_SHARE
        && !e.worn_three_hours
        // Warm skin with no pulse is more likely missing data and a stale state.
        && !e.declared_warm
        && (e.declared_off || e.declared_cold)
    {
        Wear::Off
    } else {
        Wear::Unknown
    }
}

/// Sleep the ring must have recorded to vouch for a period by itself: half of it, but
/// no less than 15 minutes and no more than 90. A few minutes of dozing do not turn
/// three hours at a desk into sleep, and signal loss does not void a night.
fn ring_vouches(night: &Night, duration_ds: i64) -> bool {
    night.ring_asleep_ds >= (duration_ds / 2).clamp(MIN_RING_ASLEEP_DS, MIN_ASLEEP_DS as i64)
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
    pub(super) keep: Keep,
}

/// Values the period qualifies for at some UTC offset. Losing them only because the
/// phone moved must not delete them.
#[derive(Clone, Copy, PartialEq, Debug, Default)]
pub(super) struct Keep {
    pub(super) vitals: bool,
    pub(super) hrv: bool,
    pub(super) resting: bool,
}

impl Keep {
    pub(super) fn labels(self) -> Vec<&'static str> {
        [(self.vitals, "vitals"), (self.hrv, "hrv"), (self.resting, "rhr")]
            .into_iter()
            .filter_map(|(keep, label)| keep.then_some(label))
            .collect()
    }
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
pub(super) fn judge(
    nights: &[Night],
    hypnograms: &HashMap<(i64, i64), Value>,
    unix_s: impl Fn(i64, i64) -> f64,
    tz: f64,
    daytime: (f64, f64),
) -> Vec<Verdict> {
    let staged: Vec<(f64, f64)> = nights
        .iter()
        .map(|night| {
            let hypnogram = hypnograms.get(&(night.start_ds, night.captured_unix));
            staged_time_ds(hypnogram, night.end_ds - night.start_ds)
        })
        .collect();
    let at = |offset: f64| judge_at(nights, &staged, &unix_s, offset, daytime);
    let (mut verdicts, episodes) = at(offset_seconds(tz) as f64);
    for hour in 0..24 {
        for (verdict, other) in verdicts.iter_mut().zip(at(hour as f64 * 3600.0).0) {
            verdict.keep.vitals |= other.vitals;
            verdict.keep.hrv |= other.recovery;
            verdict.keep.resting |= other.recovery && other.kind == "main";
        }
    }
    // One night has one HRV and one resting heart rate. Once another part of the same
    // night is the main sleep, this part gives them up.
    for episode in &episodes {
        let Some(&main) = episode.iter().find(|&&index| verdicts[index].kind == "main") else {
            continue;
        };
        for &index in episode.iter().filter(|&&index| index != main) {
            verdicts[index].keep.hrv = false;
            verdicts[index].keep.resting = false;
        }
    }
    verdicts
}

/// The verdicts at one UTC offset, and the periods that form one sleep.
///
/// The ring closes a `bedtime_period` after any still spell, and the phone's model can
/// read a quiet desk as light sleep. So those two together count only for a night:
/// three hours or more, partly between midnight and 07:00, and not mostly between
/// 09:00 and 20:00. (These hours are for the default window of 5 to 22. They move with
/// it, so a night worker can shift them.) By day, and for a part that ends before
/// midnight, the ring's own sleep record or a bedtime set by the user is required.
fn judge_at(
    nights: &[Night],
    staged: &[(f64, f64)],
    unix_s: &impl Fn(i64, i64) -> f64,
    offset: f64,
    daytime: (f64, f64),
) -> (Vec<Verdict>, Vec<Vec<usize>>) {
    let day_length = (daytime.1 - daytime.0).rem_euclid(24.0);
    let mut verdicts = Vec::with_capacity(nights.len());
    let mut candidates: Vec<Facts> = Vec::new();
    for (index, night) in nights.iter().enumerate() {
        let duration = night.end_ds - night.start_ds;
        let (asleep, scored) = staged[index];
        let vouched = night.manual_bedtime || ring_vouches(night, duration);
        let awake = asleep == 0.0 && scored * 2.0 > duration as f64;
        // No sleep at all in a short period. Over three hours the model may be wrong.
        let surely_awake = awake && night.ring_asleep_ds == 0 && !night.wear.worn_three_hours;
        let blank = |kind, export, reason| Verdict {
            kind, export, vitals: false, recovery: false, reason, keep: Keep::default(),
        };
        let rest = |export, reason| blank("rest", export, reason);
        let rejected = if duration < MIN_SLEEP_DS {
            Some(rest(Export::Hold, "too_short"))
        } else {
            match wear(&night.wear) {
                Wear::Off if !night.manual_bedtime => Some(rest(Export::Remove, "not_worn")),
                Wear::Off | Wear::Unknown => Some(rest(Export::Hold, "wear_unknown")),
                Wear::Worn if awake && !vouched => {
                    let export = if surely_awake { Export::Remove } else { Export::Hold };
                    Some(rest(export, "awake"))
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
        let kind = if in_daytime { "nap" } else { "other" };
        // Four hours up to midnight: an evening on the sofa, whatever follows it.
        let midnight_s = (daytime.1 + 2.0) * 3600.0;
        let evening = (end - (midnight_s - 4.0 * 3600.0)).rem_euclid(86_400.0) < 4.0 * 3600.0;
        if evening && !vouched {
            verdicts.push(blank(kind, Export::Hold, "ends_before_midnight"));
            continue;
        }
        verdicts.push(blank(kind, Export::Hold, "uncertain"));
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
            .map(|f| nights[f.index].wear.share * f.duration as f64)
            .sum::<f64>() / total as f64;
        let night_s: f64 = episode.iter()
            .map(|f| daily_overlap_s(f.start, f.end, daytime.1 + 2.0, (24.0 - day_length).max(0.0)))
            .sum();
        let long = total >= MIN_BASELINE_SLEEP_DS;
        let mostly_scored = scored * 2.0 > total as f64;
        let too_awake = mostly_scored && asleep < MIN_ASLEEP_DS;
        let ring_night = long && ring_asleep as f64 >= MIN_ASLEEP_DS;
        // The ring closed the bedtime early, but the pulse and the stages went on.
        // Such a stretch can also start on the sofa, so it must start at night.
        let night_h = (daytime.0 + 2.0 - daytime.1).rem_euclid(24.0);
        let starts_at_night =
            (episode[0].start - daytime.1 * 3600.0).rem_euclid(86_400.0) < night_h * 3600.0;
        let continued = starts_at_night
            && mostly_scored
            && asleep * 2.0 >= total as f64
            && pulse >= STRONG_WORN_SHARE;
        // Stages that are still to come can show that this was no sleep.
        let pending = episode.iter().any(|f| nights[f.index].staging_issue == Some("pending"));
        let estimated_night = long
            && !pending
            && night_s >= 3600.0
            && !episode[0].midday
            && !too_awake
            && (declared >= MIN_BASELINE_SLEEP_DS || continued);
        for facts in episode {
            let night = &nights[facts.index];
            let verdict = &mut verdicts[facts.index];
            let ring_slept = ring_vouches(night, facts.duration);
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
                *verdict = Verdict { kind: "rest", reason: "awake", ..*verdict };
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
    let members = episodes.iter().map(|e| e.iter().map(|f| f.index).collect()).collect();
    (verdicts, members)
}
