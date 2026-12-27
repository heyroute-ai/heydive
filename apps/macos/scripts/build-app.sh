#!/usr/bin/env bash
set -euo pipefail

CALLER_PWD="$(pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${MACOS_ROOT}/dist"
EXPLICIT_OUT=""
VERIFY_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)
      EXPLICIT_OUT="$2"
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

# Stage inside a non-Spotlight temporary directory by default so macOS LaunchServices
# and System Settings -> Privacy & Security NEVER index a duplicate HeyDive.app in dist/.
STAGE_TMP=""
if [[ -n "${EXPLICIT_OUT}" ]]; then
  if [[ "${EXPLICIT_OUT}" == /* ]]; then
    OUT_APP="${EXPLICIT_OUT}"
  else
    OUT_APP="${CALLER_PWD}/${EXPLICIT_OUT}"
  fi
else
  STAGE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/heydive-stage.XXXXXX")"
  OUT_APP="${STAGE_TMP}/HeyDive.app"
fi

cleanup_stage() {
  if [[ -n "${STAGE_TMP}" && -d "${STAGE_TMP}" ]]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "${OUT_APP}" 2>/dev/null || true
    rm -rf "${STAGE_TMP}"
  fi
}
trap cleanup_stage EXIT

echo "[HeyDive] Packaging application bundle..."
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
  <string>0.3.1</string>
  <key>CFBundleVersion</key>
  <string>301</string>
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
SIGN_ID="${HEYDIVE_CODESIGN_IDENTITY:--}"
codesign --force --deep --identifier "ai.heyroute.heydive" --sign "${SIGN_ID}" "${OUT_APP}"

if [[ -z "${EXPLICIT_OUT}" ]]; then
  mkdir -p "${DIST_DIR}"
  # Remove any stale unzipped HeyDive.app inside dist/ to prevent duplicate LaunchServices entries
  if [[ -d "${DIST_DIR}/HeyDive.app" ]]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "${DIST_DIR}/HeyDive.app" 2>/dev/null || true
    rm -rf "${DIST_DIR}/HeyDive.app"
  fi
  rm -f "${DIST_DIR}/HeyDive-macos-arm64.zip" "${DIST_DIR}/SHA256SUMS.txt"
  ditto -c -k --sequesterRsrc --keepParent "${OUT_APP}" "${DIST_DIR}/HeyDive-macos-arm64.zip"
  (cd "${DIST_DIR}" && shasum -a 256 HeyDive-macos-arm64.zip > SHA256SUMS.txt)
  echo "[HeyDive] Packaged release archive at ${DIST_DIR}/HeyDive-macos-arm64.zip"
  cat "${DIST_DIR}/SHA256SUMS.txt"
else
  echo "[HeyDive] Built and signed ${OUT_APP}"
fi
