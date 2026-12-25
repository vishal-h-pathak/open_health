# Source rule for HealthKit readers

This rule is for Plates and any other app that reads Apple Health on a phone that runs Oura Seam.

1. **Inside an Apple Watch workout** (a workout recorded on an Apple Watch), ignore ring point samples and cut the workout time out of ring sleep intervals.
2. **Inside a ring sleep period**, prefer ring samples over Watch and iPhone samples for sleep stages, heart rate, HRV and blood oxygen. Use other sources where the ring has nothing. Resting heart rate follows the same preference for the main sleep.
3. **Steps, active energy and workouts never come from the ring.**

Rule 1 wins if a workout overlaps a sleep period. Find the sleep periods first, from the unclipped samples, then apply rule 1.

All windows are half-open: the start is inside and the end is not. One exception: the ring stamps HRV and resting heart rate exactly at the end of a sleep period, so a ring sample at that instant belongs to the period.

## What the ring writes

| Type | Samples |
| --- | --- |
| Sleep analysis | In bed, Core, Deep, REM, Awake. Only periods that meet the rule below. |
| Heart rate | Sleep of 3 hours or more only, at the ring's recorded times, about one per 5 minutes. A night without timed readings has none. |
| HRV (RMSSD, iOS 27 or later) | The main sleep, and any sleep of 3 hours or more that the ring itself recorded, at its end. |
| Resting heart rate | Main sleep only, at its end. |
| Oxygen saturation | Direct ring readings, in sleep of 3 hours or more. |

A ring sleep period is one Oura Seam `inBed` sample. Rest periods produce nothing.

The ring reports a bedtime after any still spell, and stages estimated on the iPhone can read a quiet desk as light sleep. So the core gives each period one verdict (`crates/oura-summary/src/sleep_evidence.rs`). Every period needs a pulse in at least half of its 5-minute blocks, and skin temperature if that was recorded.

| Situation | Written |
| --- | --- |
| Night of 3 hours or more, with 3 hours of bedtime from the ring and no stages still pending | Everything |
| The same, but the ring closed the bedtime early: it started between 22:00 and 07:00, with a pulse in 80% of the time and sleep in half of it | Everything |
| Night in parts, up to 2 hours apart, 3 hours or more in total | Each part. Resting heart rate and HRV once, for the main part. |
| Any period where the ring recorded sleep for half of the time (at least 15 minutes, at most 90) | Sleep. From 3 hours also heart rate, oxygen, resting heart rate and HRV. |
| Bedtime set by the user | Sleep. Heart rate and oxygen from 3 hours. |
| Only estimated sleep by day, in a period under 3 hours, or in a part that ends before midnight | Nothing new. Earlier samples stay. |
| Unclear wear, stages still pending, or 3 hours or more that look awake | Nothing new. Earlier samples stay. |
| Under 3 hours, most of it scored, and no sleep in it | Nothing. Earlier samples from that time are removed when the app is open. |
| Almost no pulse in the bedtime, and cold skin, or an off-finger state without a skin temperature | Nothing. Earlier samples from that time are removed when the app is open. |

A night lies at least one hour between midnight and 07:00 and not mostly between 09:00 and 20:00. These hours move with the daytime hours in the profile. If most of a night has stages, they must show at least 90 minutes of sleep.

The app knows only the phone's current UTC offset, so after a flight past nights show other hours. Rules that use the clock can hold a period, but they never remove samples.
The ring writes no temperature, because HealthKit does not let apps write `appleSleepingWristTemperature`.

## How to detect a ring sample

- Metadata `OuraSeamOrigin`: `ring`, or `ring-estimated` for sleep stages that were estimated on the iPhone. This is the most reliable test.
- Source bundle identifier: `dev.jarvis.ouraseam`. A sideload tool that re-signs the app can change it.
- `HKDevice`: name `Oura Ring 4`, manufacturer `Oura`, model `Ring 4`. The software version is the Oura Seam version. The firmware version is the ring's, if known.

## Example

```swift
import HealthKit

/// Use in a query to fetch only ring samples.
let ringOnly = HKQuery.predicateForObjects(withMetadataKey: "OuraSeamOrigin")

func isRing(_ sample: HKSample) -> Bool {
    sample.metadata?["OuraSeamOrigin"] != nil
        || sample.sourceRevision.source.bundleIdentifier == "dev.jarvis.ouraseam"
}

/// Step 1. Take the sleep periods from the samples as queried, before rule 1.
func ringSleepPeriods(_ sleep: [HKCategorySample]) -> [DateInterval] {
    sleep.filter { isRing($0) && $0.value == HKCategoryValueSleepAnalysis.inBed.rawValue }
        .map { DateInterval(start: $0.startDate, end: $0.endDate) }
}

func watchWorkoutWindows(_ workouts: [HKWorkout]) -> [DateInterval] {
    workouts.filter { $0.sourceRevision.productType?.hasPrefix("Watch") == true }
        .map { DateInterval(start: $0.startDate, end: $0.endDate) }
}

/// Rule 1 for heart rate, HRV, resting heart rate and blood oxygen: drop.
func applyingWorkouts(_ points: [HKQuantitySample], windows: [DateInterval]) -> [HKQuantitySample] {
    points.filter { sample in
        !isRing(sample) || !windows.contains { $0.start <= sample.startDate && sample.startDate < $0.end }
    }
}

/// Rule 1 for a ring sleep interval: keep the parts outside every workout.
func applyingWorkouts(_ interval: DateInterval, windows: [DateInterval]) -> [DateInterval] {
    var parts = [interval]
    for window in windows {
        parts = parts.flatMap { part -> [DateInterval] in
            guard window.start < part.end, part.start < window.end else { return [part] }
            var left: [DateInterval] = []
            if part.start < window.start { left.append(DateInterval(start: part.start, end: window.start)) }
            if window.end < part.end { left.append(DateInterval(start: window.end, end: part.end)) }
            return left
        }
    }
    return parts
}

/// Rule 2. Call once per quantity type, after rule 1. Where the ring has a value
/// in a sleep period, other sources are dropped for that period.
func preferringRing(_ points: [HKQuantitySample], periods: [DateInterval]) -> [HKQuantitySample] {
    func belongs(_ sample: HKSample, to period: DateInterval) -> Bool {
        period.start <= sample.startDate
            && (sample.startDate < period.end || (isRing(sample) && sample.startDate == period.end))
    }
    let covered = periods.filter { period in points.contains { isRing($0) && belongs($0, to: period) } }
    return points.filter { sample in isRing(sample) || !covered.contains { belongs(sample, to: $0) } }
}

/// Rule 2 for sleep stages: drop other sources that overlap a ring sleep period.
func preferringRing(_ sleep: [HKCategorySample], periods: [DateInterval]) -> [HKCategorySample] {
    sleep.filter { sample in
        isRing(sample) || !periods.contains { sample.startDate < $0.end && $0.start < sample.endDate }
    }
}
```
