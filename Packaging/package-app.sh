#!/bin/bash
# Builds dist/Friday.app from the release binary and signs it.
# A stable signing identity ("Friday Dev", or CODESIGN_IDENTITY) keeps the mic and Accessibility grants
# across rebuilds.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Friday.app"
IDENTITY="${CODESIGN_IDENTITY:-Friday Dev}"
if [[ -z "${CODESIGN_IDENTITY:-}" ]] && ! security find-identity -p codesigning | grep -qF "\"$IDENTITY\""; then
    IDENTITY="-"
fi

# FluidAudio's C++ needs the SDK's libc++ headers on Command Line Tools installs.
export CPLUS_INCLUDE_PATH="$(xcrun --show-sdk-path)/usr/include/c++/v1"

# Only the app: the test target uses @testable, which release builds reject.
swift build -c release --product friday --package-path "$ROOT"
BIN="$(swift build -c release --package-path "$ROOT" --show-bin-path)/friday"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$ROOT/Packaging/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/friday"

codesign --force --sign "$IDENTITY" "$APP"
echo "built $APP"
if [[ "$IDENTITY" == "-" ]]; then
    echo "Signed without a certificate: macOS will ask for the microphone and Accessibility again after every rebuild."
    echo "To avoid that, see \"Building it often\" in README.md."
fi
