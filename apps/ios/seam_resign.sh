#!/bin/bash
# Build, sign and install Oura Seam on an iPhone with a free Apple Personal Team.
# Free profiles last 7 days: run this again before the date it prints.
#   SEAM_DEVICE=<device UDID or name> apps/ios/seam_resign.sh
# Reinstalling over the top keeps the app's data, Keychain key and Health grants.
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO="$PWD"
APPDIR="$REPO/apps/ios/OuraApp"
DEVICE="${SEAM_DEVICE:?set SEAM_DEVICE to the iPhone UDID (xcrun devicectl list devices)}"
export PATH="/opt/homebrew/opt/rustup/bin:$PATH"

if ! defaults read com.apple.dt.Xcode DVTDeveloperAccountManagerAppleIDLists 2>/dev/null | grep -q identifier; then
  echo "Xcode has no live Apple account. Open Xcode > Settings > Apple Accounts, click Sign In, then rerun." >&2
  exit 1
fi

if [ ! -d "$REPO/apps/ios/OuraCore.xcframework/ios-arm64" ] || [ "${SEAM_REBUILD_CORE:-0}" = 1 ]; then
  bash "$REPO/apps/ios/build-xcframework.sh"
fi

cd "$APPDIR"
# project-ci.yml is the model-free project. Never use project.yml here.
xcodegen generate --spec project-ci.yml -q
DD="$APPDIR/build/dd-signed"
xcodebuild -project OuraApp.xcodeproj -scheme OuraApp -configuration Debug \
  -destination "id=$DEVICE" -derivedDataPath "$DD" -allowProvisioningUpdates build \
  | grep -E " error:|BUILD (SUCCEEDED|FAILED)" || true
APP="$DD/Build/Products/Debug-iphoneos/OuraApp.app"
[ -d "$APP" ] || { echo "build failed" >&2; exit 1; }

codesign -d --entitlements - "$APP" 2>/dev/null | grep -q com.apple.developer.healthkit \
  || { echo "signed app lacks the HealthKit entitlement" >&2; exit 1; }
xcrun devicectl device install app --device "$DEVICE" "$APP" | grep -E "App installed|bundleID" || true
EXP=$(security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null | plutil -extract ExpirationDate raw - )
echo "Installed. Signing expires: $EXP (UTC). Re-run before then."
