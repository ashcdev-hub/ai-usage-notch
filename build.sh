#!/bin/zsh
# Build, sign, install to /Applications and launch AI Usage Notch.
# Signing: uses the first valid Apple Development identity (stable across
# rebuilds so login-item registration and notification grants survive),
# falls back to ad-hoc signing.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="AIUsageNotch"
DIST="dist/${APP_NAME}.app"
INSTALL_DIR="/Applications/${APP_NAME}.app"

echo "==> swift build -c release"
swift build -c release

echo "==> assembling ${DIST}"
rm -rf "${DIST}"
mkdir -p "${DIST}/Contents/MacOS"
cp ".build/release/${APP_NAME}" "${DIST}/Contents/MacOS/${APP_NAME}"
cp Info.plist "${DIST}/Contents/Info.plist"

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk 'NR==1 {print $2}')}"
if [[ -z "${IDENTITY:-}" ]]; then IDENTITY="-"; fi
echo "==> codesign with: ${IDENTITY}"
codesign --force --options runtime --timestamp=none --sign "${IDENTITY}" "${DIST}"
codesign --verify --verbose=1 "${DIST}"

echo "==> installing to ${INSTALL_DIR}"
pkill -x "${APP_NAME}" 2>/dev/null || true
sleep 0.5
rm -rf "${INSTALL_DIR}"
cp -R "${DIST}" "${INSTALL_DIR}"

echo "==> launching"
open "${INSTALL_DIR}"
echo "Done. The panel lives in the notch; hover or click it. Quit via the gauge icon in the menu bar."
