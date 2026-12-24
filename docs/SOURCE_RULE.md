# Source rule for HealthKit readers

This rule is for Plates and any other app that reads Apple Health on a phone that runs Oura Seam.

1. **Inside an Apple Watch workout** (from `HKWorkout.startDate` to `endDate`, workout recorded on an Apple Watch), ignore ring samples.
2. **Inside a sleep period** (from its start to its end), prefer ring samples over Watch and iPhone samples for sleep stages, heart rate, HRV, blood oxygen and temperature. Use other sources where the ring has nothing.
3. **Steps, active energy and workouts never come from the ring.**

Rule 1 wins if a workout overlaps a sleep period.

## What the ring writes

| Type | Samples |
| --- | --- |
| Sleep analysis | In bed, Core, Deep, REM, Awake. Naps included. |
| Heart rate | Sleep periods only. Times are approximate, about one value per 5 minutes. |
| HRV (RMSSD, iOS 27 or later) | One per sleep period, at its end. |
| Resting heart rate | One per sleep period, at its end. |
| Oxygen saturation | Direct ring readings. |

Treat both ends of a period as inside it, so the values stamped at its end count.
A ring sleep period is one Oura Seam `inBed` sample.
Oura Seam writes no temperature, because HealthKit does not let apps write `appleSleepingWristTemperature`.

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

func isWatchWorkout(_ workout: HKWorkout) -> Bool {
    workout.sourceRevision.productType?.hasPrefix("Watch") == true
}

/// Rule 1. Apply this to the results of a query.
func droppingRingSamplesInWorkouts(_ samples: [HKSample], workouts: [HKWorkout]) -> [HKSample] {
    let windows = workouts.filter(isWatchWorkout).map { DateInterval(start: $0.startDate, end: $0.endDate) }
    return samples.filter { sample in
        let span = DateInterval(start: sample.startDate, end: sample.endDate)
        return !(isRing(sample) && windows.contains { $0.intersects(span) })
    }
}
```
