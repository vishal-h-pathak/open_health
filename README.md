# Open Health

Your health data, on your own devices.

A native iOS app and local web dashboard for Oura: sleep, activity, heart rate,
HRV and long-term trends. Built with SwiftUI and Rust, with direct Bluetooth sync
and on-device analysis.

## Oura Seam

This fork is built as **Oura Seam**: sleep and recovery data from an Oura Ring 4 into Apple Health, with no Oura app, account or membership. Build, pairing and the 7-day re-sign routine: [apps/ios/SEAM.md](apps/ios/SEAM.md).

## iPhone and Oura Ring 4

```mermaid
flowchart LR
    A[Oura Ring 4] -->|Bluetooth| B[Open Oura on iPhone]
    B -->|With write permission| C[Apple Health]
    B --> D[Readiness in Open Oura]
```

This fork adds local sleep analysis to the standard iPhone build. You can use it without the private Torch files.

- **Sleep**. The app keeps complete ring stages. Otherwise, a community model can estimate stages from heartbeat intervals, movement and temperature.
- **Naps and rest**. Each day shows main sleep, naps, other sleep and rest. Change your daytime hours in **Profile > Sleep schedule**.
- **Recording gaps**. The sleep report shows missing time for each sensor. The device view lists clock gaps and empty battery reports.
- **Apple Health**. The app can share time in bed, Core, Deep, REM and Awake. The sleep report identifies estimates and explains missing signals.
- **Blood oxygen**. The app can share one average per direct oxygen packet with a known time. Some rings supply only indirect measurements.
- **Readiness**. The app shows a daily estimate and its contributing factors. It marks the score as preliminary until it has 14 qualifying nights.
- **Background sync**. The app requests local times of 00:00, 06:00, 12:00 and 18:00. Extra sync during overnight charging is optional.
- **Shortcuts**. Use [Sync Ring with a wake alarm](docs/iphone-fork-review.md#sync-after-an-alarm) to request a sync when you stop your alarm.

iOS decides when background tasks run. The model can miss stages when signals are incomplete.
These estimates have no clinical validation. The screenshots below show the original Ring 5 app.

See the [iPhone fork review](docs/iphone-fork-review.md) for source links, changes and test coverage.

<p align="center">
  <img src="docs/screenshots/overview.png" width="32%" alt="Daily overview with sleep, activity and vital trends" />
  <img src="docs/screenshots/sleep.png" width="32%" alt="Sleep report with sleep stages and overnight signals" />
  <img src="docs/screenshots/activity.png" width="32%" alt="Activity report with movement, steps and workouts" />
</p>

<p align="center"><sub>iOS · Overview, sleep and activity · Real data from a Ring 5, July 2026</sub></p>

The web dashboard also brings together local blood reports and DNA analysis.
Ring communication and portable algorithms are powered by
[open_oura](https://github.com/Th0rgal/open_oura).

## Get started

**iOS** · Build with [Xcode](apps/ios/TESTFLIGHT.md) or [Xcode Cloud](apps/ios/XCODE_CLOUD.md).
For direct iPhone updates, follow the [phone release procedure](apps/ios/PHONE_RELEASE.md).

**Web** — Run locally, then open [localhost:8090](http://127.0.0.1:8090):

```sh
cargo run --release -p oura-cli -- dashboard
```

[Dashboard guide](dashboard/README.md) · [Algorithms](docs/algorithms/README.md) · [Architecture](docs/clients.md) · [macOS setup](docs/macos-setup.md)

MIT licensed. See [LICENSE](LICENSE).
