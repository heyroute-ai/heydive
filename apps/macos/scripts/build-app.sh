#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_APP="${MACOS_ROOT}/dist/HeyDive.app"
VERIFY_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)
      OUT_APP="$2"
      shift 2
      ;;
    --verify-only)
      VERIFY_ONLY=1
      shift
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

echo "[HeyDive] Building modular SwiftPM workspace (${MACOS_ROOT})..."
cd "${MACOS_ROOT}"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/HeyDive"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "[HeyDive] Error: compiled binary not found at ${BIN_PATH}" >&2
  exit 1
fi

if [[ "${VERIFY_ONLY}" -eq 1 ]]; then
  "${BIN_PATH}" --doctor
  exit 0
fi

echo "[HeyDive] Packaging application bundle at ${OUT_APP}..."
rm -rf "${OUT_APP}"
mkdir -p "${OUT_APP}/Contents/MacOS" "${OUT_APP}/Contents/Resources"
cp "${BIN_PATH}" "${OUT_APP}/Contents/MacOS/HeyDive"
chmod +x "${OUT_APP}/Contents/MacOS/HeyDive"

cat > "${OUT_APP}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key>
  <string>HeyDive</string>
  <key>CFBundleExecutable</key>
  <string>HeyDive</string>
  <key>CFBundleIdentifier</key>
  <string>ai.heyroute.heydive</string>
  <key>CFBundleName</key>
  <string>HeyDive</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.2.0</string>
  <key>CFBundleVersion</key>
  <string>200</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>HeyDive uses your microphone for real-time voice collaboration.</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>HeyDive views your screen to draw visual guidance and collaborate on desktop tasks.</string>
</dict>
</plist>
PLIST

xattr -cr "${OUT_APP}" 2>/dev/null || true
codesign --force --deep --identifier "ai.heyroute.heydive" --sign - "${OUT_APP}"
echo "[HeyDive] Built and signed ${OUT_APP}"
