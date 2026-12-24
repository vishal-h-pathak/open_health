# iPhone fork review

On 20 December 2026, we checked 65 other public forks for Oura Ring 4 and Apple Health.
We compared branch histories and inspected selected changes. The test results below cover this fork only.

## Ring 4 firmware updates

**High priority (P1) · Planned**

Open Oura shows the installed firmware version under **Device**. It cannot install updates yet.
The goal is to install official Ring 4 firmware from the iPhone without the Oura app or a subscription.

- Check for compatible releases without sending health data or the ring serial number.
- Verify the source and integrity of each update. Require the owner's confirmation before installation.
- Test interrupted updates and recovery without a factory reset.
- Verify that the ring stays paired and retains unsynced data. Check Apple Health for missing or duplicate entries.

## What this fork uses

```mermaid
flowchart TD
    A[Recorded sleep period] --> B{Complete ring stages?}
    B -->|Yes| C[Keep ring stages]
    B -->|No| D{Enough timed signals?}
    D -->|Yes| E[Estimate 30-second stages on iPhone]
    D -->|No| F[Keep available data and show the reason]
    C --> G[Sleep report]
    E --> G
    F --> G
    G -->|With permission| H[Apple Health]
```

| Area | Source | Decision in this fork |
| --- | --- | --- |
| Sleep stages | [manueldeprada](https://github.com/manueldeprada/open_health/blob/7b13ff54c1d0df7bd94661b9fdaedb8dbce288f1/crates/oura-summary/src/sleep_stager.rs) and [upstream proposal 27](https://github.com/Th0rgal/open_health/pull/27) | Use the community model in the existing Rust dependency. Keep the vendor classifier out of the build. |
| Missing stages | [HJzaz](https://github.com/HJzaz/open_health/commit/3721483678ac1d6b20c2886fd85149368c3d2768) | Show why the app cannot estimate a night. Check heartbeat intervals, sleep movement, temperature and timestamps. |
| Background sync | [cakirmehmete](https://github.com/cakirmehmete/open_health/blob/df1e118e7bdfc23009f3f2ab5e6af53d694bd0e5/apps/ios/OuraApp/BackgroundSync.swift) and [KenWuqianghao](https://github.com/KenWuqianghao/open_health/blob/1b6759305e73b679666f7a297fa0f3bd51a7944b/docs/ios-background-sync.md) | Keep the four local requests. Retry discovery only for the paired ring if direct connection fails. |
| Overnight sync | [Archetypically](https://github.com/Archetypically/open_health/blob/3e221ed05f3cc4f1ca2b3cda0ca8d8a6e2438887/apps/ios/OuraApp/OvernightSync.swift) | Offer an optional task during charging from 22:00 to 06:00. Leave it off by default. |
| Blood oxygen | [danmazzella](https://github.com/danmazzella/open_health/blob/ecffab356d398adf94548f4ff9d5d5291d63f04d/crates/oura-summary/src/lib.rs#L2401) and the [packet decoder](https://github.com/Th0rgal/open_oura/blob/ef5d6c3ac1b22e320a096dcfe4480fc10907ef6f/crates/oura-protocol/src/events.rs#L395-L410) | Prefer direct percentages within each night. Export one mean per dated packet of type `0x6f`. Keep estimates from `0x8b` in the app. |
| Readiness | [danmazzella](https://github.com/danmazzella/open_health/blob/ecffab356d398adf94548f4ff9d5d5291d63f04d/crates/oura-summary/src/readiness.rs) | Adapt the scoring curves. Use up to eight factors and earlier nights for personal comparisons. Show the factors in the sleep report. |
| Motion decoder | [soispoke](https://github.com/soispoke/open_health/tree/d5bf8338b5e462e8ebcbb4935e24ec96a6711cf6/notes/models/mobile) | Test the decoder separately. The app still needs compatible packets and a separate activity classifier for workout recognition. |

## Sleep and Apple Health

The [community model](https://github.com/Th0rgal/open_oura/blob/ef5d6c3ac1b22e320a096dcfe4480fc10907ef6f/crates/oura-analysis/src/ported/sleepstaging/bundled.rs) uses simulated training nights.
Its author compared results with the Oura app for one person. This comparison does not establish accuracy for other people.

- The model needs timed heartbeat intervals and amplitudes (`0x60`), motion (`0x72`) and temperature (`0x75`).
- The model requires all three signals. A gap over 30 minutes in any required signal can prevent a prediction.
- The report counts 30-second intervals without readings. Its totals include only the time inside the sleep period.
- The app leaves estimated stages blank during missing intervals. Complete ring stages still take priority.
- The app scores recent nights first. It can process older nights during later syncs.
- The app keeps the results in a local cache. A database reset clears that cache.
- The app maps light sleep to Core. It exports Deep, REM and Awake separately. Unknown intervals stay empty.
- Apple Health can receive time in bed before stages arrive. The app checks prior intervals again when it opens.
- Readiness uses the main sleep if it lasts at least three hours. The score stays in Open Oura.

[Apple documents the sleep categories](https://developer.apple.com/documentation/healthkit/hkcategoryvaluesleepanalysis).
[iOS chooses the actual start time](https://developer.apple.com/documentation/backgroundtasks/bgtaskrequest/earliestbegindate) for each background request.

The [alternate sideload build](https://github.com/ProtsakArtem/open_health/blob/7c52dc0fdb272d907b67949497e303e240b950ab/apps/ios/OuraApp/HealthExport.swift) disables Apple Health for that configuration.
Keep the [signed iPhone release procedure](../apps/ios/PHONE_RELEASE.md) for this fork.

## Six changes from other forks

| Area | Idea and source | How this fork uses it |
| --- | --- | --- |
| 1 | [Show signal coverage and gaps](https://github.com/richardmeyer2003/open_health/commit/3c77f785f1f570ccd136a685edcdf6fbd22e5abe) | **Time without sensor readings** shows the missing duration for heartbeat intervals, motion and temperature. Charts and Apple Health use the same stage times. |
| 2 | [Recover dates after battery loss](https://github.com/sammcgeown/open_health/commit/d76ba30ba3431f08c0fca3dbe7466fa183b724e2) | A restart within one minute after a new clock reference can explain an earlier gap. The app preserves sleep dates before that gap. |
| 3 | [Separate naps and main sleep](https://github.com/dre-calderon/open_health/commit/1e2a5f7822e5bb35ec4f7fc2d1ac13f9e9df0110) | The sleep report lists each period. The default daytime window runs from 05:00 to 22:00. Shift workers can select hours across midnight. |
| 4 | [Sync Ring in Shortcuts](https://github.com/richardmeyer2003/open_health/commit/9091bdfa93a7ff5ed239db8963a0250583080692) | The action checks for a paired ring and an active sync. It uses existing Apple Health permissions. |
| 5 | [Battery and recording alerts](https://github.com/hsu3046/open_health/commit/346513b67dd916f4d4bb1c8302ea361eb9246a61) | The home screen shows recent alerts. Device shows 14 days. The app reports 0% readings and possible gaps without inferring the cause. |
| 6 | [Shorter Bluetooth sync](https://github.com/Archetypically/open_health/commit/3353b5704c41865191f2b7d8388759ad466c9438) | The app removes one duplicate request. The [ring client](https://github.com/Th0rgal/open_oura/blob/ef5d6c3ac1b22e320a096dcfe4480fc10907ef6f/crates/oura-link/src/client.rs#L503-L655) still checks for late events. |

### Sleep periods

The app groups sleep by wake date. It prefers the longest sleep outside the daytime window that lasts at least three hours.
Otherwise, it selects the longest sleep on that day. Remaining periods inside the daytime window count as naps.
The report labels other sleep separately. Periods under 15 minutes or with only awake stages count as rest.

The app includes naps and other sleep in Apple Health. It skips new sleep entries for rest.
If a later edit changes a sleep period to rest, the app removes its Health entries.
When a bedtime edit or clock correction moves a recording, the app replaces its earlier entries.
It leaves entries from a different recording unchanged.

### Sync after an alarm

```mermaid
flowchart LR
    A[Stop alarm] --> B[Personal automation]
    B --> C[Sync Ring]
    C --> D[Paired ring]
    D --> E[Local analysis]
    E -->|With permission| F[Apple Health]
```

1. Open Open Oura and sync the paired ring once.
2. To allow sync while locked, enable **Background sync**. Unlock the phone once after each restart.
3. In Shortcuts, create a personal automation. Choose **Alarm** and **Is Stopped**.
4. Select the wake alarm. Choose **Run Immediately** if available.
5. Add **Open Oura > Sync Ring**. Save the automation.
6. Stop the selected alarm and check the last sync time in Open Oura.

The shortcut has a 25-second time limit. If the first sync needs longer, open the app and sync again.
See [Apple alarm triggers](https://support.apple.com/guide/shortcuts/apd932ff833f/ios) and [automatic execution](https://support.apple.com/guide/shortcuts/apd602971e63/ios).

## Verification

- The Rust tests cover complete and partial ring stages, missing inputs, cache reuse, oxygen packets and readiness history.
- The iOS simulator test uses eight synthetic hours. It checks 960 intervals, HealthKit sample duration, oxygen and readiness.
- A second test removes five minutes of motion readings. The corresponding 300 seconds stay empty in the exported stages.
- The test ring returns a late sleep event after it reports zero remaining bytes. The local store retains the event.
- Actual Bluetooth timing, alarm triggers and Ring 4 behavior after battery loss still require a physical device.
- The motion test uses three synthetic packet pairs. It checks nine output rows with eleven finite values each.
- The standard iPhone build excludes the external motion decoder. The test does not establish compatibility with a specific Ring 4.
- The simulator constructs HealthKit samples. A physical phone must verify actual writes, background timing and overnight sensor coverage.

## First check on a phone

1. In Profile, enable **Write ring data to Apple Health**. Allow sleep and blood oxygen if you want both.
2. Leave **Extra sync while charging overnight** off for the first night to test the regular schedule.
3. After waking, open the sleep report. Check the stage source or the message about missing signals.
4. Compare the intervals with Open Oura entries in Apple Health. Sync again and check for duplicate intervals.
5. If the night has no stages, note the missing signal. Keep raw health records on the phone.
