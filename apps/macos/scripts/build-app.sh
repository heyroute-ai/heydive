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
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "[HeyDive] Error: --out requires a non-empty path argument" >&2
        exit 1
      fi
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

CONFIG_SWIFT="${MACOS_ROOT}/Sources/HeyDiveCore/ConfigStore.swift"
APP_VERSION="$(sed -n 's/.*public static let version = "\([^"]*\)".*/\1/p' "${CONFIG_SWIFT}" | head -n 1)"
if [[ -z "${APP_VERSION}" ]]; then
  echo "[HeyDive] Error: failed to read version from ${CONFIG_SWIFT}" >&2
  exit 1
fi
CORE_VERSION="${APP_VERSION%%-*}"
if [[ ! "${CORE_VERSION}" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
  echo "[HeyDive] Error: invalid semver '${APP_VERSION}' in ${CONFIG_SWIFT}" >&2
  exit 1
fi
BUILD_NUMBER="$(( 10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[2]} * 100 + 10#${BASH_REMATCH[3]} ))"
HOST_ARCH="$(uname -m)"
ARCHIVE_NAME="HeyDive-macos-${HOST_ARCH}.zip"

echo "[HeyDive] Building modular SwiftPM workspace (${MACOS_ROOT}, v${APP_VERSION}, build ${BUILD_NUMBER}, arch ${HOST_ARCH})..."
cd "${MACOS_ROOT}"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/HeyDive"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "[HeyDive] Error: compiled binary not found at ${BIN_PATH}" >&2
  exit 1
fi

verify_doctor_json() {
  local bin="$1"
  local doctor_out
  doctor_out="$("${bin}" --doctor)"
  echo "${doctor_out}"
  DOCTOR_OUT="${doctor_out}" EXPECTED_VERSION="${APP_VERSION}" python3 - <<'PY'
import json, os, sys
raw = os.environ["DOCTOR_OUT"]
expected = os.environ["EXPECTED_VERSION"]
data = json.loads(raw)
if not data.get("ok"):
    raise SystemExit(f"Doctor reported ok={data.get('ok')}")
actual = data.get("version")
if actual != expected:
    raise SystemExit(f"Doctor version mismatch: actual={actual} expected={expected}")
PY
}

if [[ "${VERIFY_ONLY}" -eq 1 ]]; then
  verify_doctor_json "${BIN_PATH}"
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

cat > "${OUT_APP}/Contents/Info.plist" <<PLIST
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
  <string>${APP_VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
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
# Permissions survive an update only when every release is signed with the same certificate.
codesign --force --deep --identifier "ai.heyroute.heydive" \
  ${HEYDIVE_CODESIGN_KEYCHAIN:+--keychain "${HEYDIVE_CODESIGN_KEYCHAIN}"} --sign "${SIGN_ID}" "${OUT_APP}"

if [[ -z "${EXPLICIT_OUT}" ]]; then
  mkdir -p "${DIST_DIR}"
  # Remove any stale unzipped HeyDive.app inside dist/ to prevent duplicate LaunchServices entries
  if [[ -d "${DIST_DIR}/HeyDive.app" ]]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "${DIST_DIR}/HeyDive.app" 2>/dev/null || true
    rm -rf "${DIST_DIR}/HeyDive.app"
  fi
  rm -f "${DIST_DIR}/${ARCHIVE_NAME}" "${DIST_DIR}/SHA256SUMS.txt"
  ditto -c -k --sequesterRsrc --keepParent "${OUT_APP}" "${DIST_DIR}/${ARCHIVE_NAME}"
  (cd "${DIST_DIR}" && shasum -a 256 "${ARCHIVE_NAME}" > SHA256SUMS.txt)
  echo "[HeyDive] Packaged release archive at ${DIST_DIR}/${ARCHIVE_NAME}"
  cat "${DIST_DIR}/SHA256SUMS.txt"
else
  echo "[HeyDive] Built and signed ${OUT_APP}"
fi
