# Oura Seam: build and the 7-day re-sign

Oura Seam is this fork's iPhone app, signed with a free Apple Personal Team. Free
signing has two limits: a profile lasts 7 days, and a phone holds at most three
sideloaded apps. When the profile lapses the app stops opening, so ring sync and
Apple Health export stop until it is signed again. Nothing is lost: the database,
the ring key in the Keychain and the Health permissions survive a reinstall over
the top.

## What it writes to Apple Health

Sleep analysis with stages, heart rate during sleep, heart rate variability,
resting heart rate (main sleep only) and blood oxygen. It never writes steps,
active energy, distance, workouts or temperature. See `docs/SOURCE_RULE.md`.

The app exports a period only if it is sure enough that you slept. Known limits:

- Lying still but awake past midnight, for three hours or more, can count as sleep.
- Sleep that falls mostly between 09:00 and 20:00, such as 06:20 to 13:20, is held: nothing is written.
  Set the bedtime by hand, or change the daytime hours in the profile.
- If the ring ends a bedtime early and you stay on at a desk after waking, up to nine hours in all can
  count as that night. If it ends early and started before 22:00, the night is held.
- If you get up before midnight and go back to bed, the first part is held. The second part exports
  only if it lasts three hours or more.
- A nap exports only if the ring itself recorded sleep, or if you set its bedtime.
- Without a pulse for at least half of the night nothing is written, even with a bedtime set by hand.
- After a flight, a new export can hold nights from before it until you are back. It removes nothing.

## Live mode

**Live** (home screen, Device section, or the ring sheet) reads the ring's state when it opens.
**Start live** streams heart rate and motion for 5 minutes. It writes nothing to Apple Health.

Before it changes the ring, the app saves the old heart-rate setting and that the motion stream is
on. Stopping puts both back and checks with the ring. If the link is lost first, the app reconnects
once while the screen is open, and otherwise the next sync does it. A saved setting older than
24 hours is discarded. The commands live mode sends are listed at the top of
`crates/oura-core/src/live.rs`.

`battery_log.csv` gets a `live_start` and a `live_stop` row. Leave the time between them out of
discharge analysis. On `live_stop`, `sync_ok` means the ring confirmed that it is back to normal. If
it did not, a `live_restore` row follows when the reconnect managed it. A `live_start` without a
`live_stop` means the app was killed.

## Overnight blood oxygen

The switch is in the profile, under **Ring settings**. Each tap sends one command that sets the ring's
SpO2 mode to automatic or off, then reads it back. A sync only reads the mode. If the ring reports
something else than you chose, the profile says so and changes nothing. The commands are listed at the
top of `crates/oura-core/src/oxygen.rs`.

`battery_log.csv` gets a `spo2_on` or `spo2_off` row, where `sync_ok` means the ring confirmed the
change. Compare nights before and after that row to see what it costs.

## One-time setup on the Mac

- Xcode, signed in under Settings > Apple Accounts with the Apple ID that owns the Personal Team.
- `brew install xcodegen rustup`, then `rustup default stable`.
- Set your own values in `apps/ios/OuraApp/project-ci.yml`: `PRODUCT_BUNDLE_IDENTIFIER`,
  `bundleIdPrefix` and `DEVELOPMENT_TEAM`.

Build only from `project-ci.yml`. `project.yml` expects Oura's proprietary models,
which this fork does not obtain or ship.

## Every 7 days

1. Phone on the same network or on USB, unlocked.
2. `SEAM_DEVICE=<udid> apps/ios/seam_resign.sh`
3. The script prints the new expiry date. Put a reminder a day before it.

If it stops with "no live Apple account", open Xcode > Settings > Apple Accounts
and click Sign In. Xcode can show the account while its session is dead.

If the install is refused for the three-app limit, remove another sideloaded app first.

## Tests

```sh
cd apps/ios/OuraApp && xcodegen generate --spec project-ci.yml
xcodebuild test -project OuraApp.xcodeproj -scheme OuraApp \
  -destination "platform=iOS Simulator,id=<simulator udid>" \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual
cargo test -p oura-core -p oura-summary
```

Ad-hoc signing is needed; with signing off one Keychain test fails.

## Pairing a factory-reset ring with a key made in advance

1. Make the key on the Mac and back it up: `umask 077; openssl rand -hex 16 > ring.key`.
2. Copy it into the app: `xcrun devicectl device copy to --device <udid> --domain-type appDataContainer --domain-identifier <bundle id> --source ring.key --destination Documents/ring.key`
3. Ring on its charger next to the phone. In the app: sync button (top right) > **Pair with key file**.
4. The app deletes `ring.key` from the phone once the ring has authenticated with it.

The app cannot factory-reset a ring and sends no firmware, DFU or flight-mode commands.
