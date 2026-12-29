#!/usr/bin/env bash
# End-to-end test of one-click updating: real app bundles, a local download server, a real swap.
# Builds three throwaway versions from a copy of the sources with a throwaway key, so nothing here can
# reach users. Uses its own home folder; the installed HeyDive and its settings are not touched.
# Needs node or bun, and python3. Set HEYDIVE_CODESIGN_IDENTITY / _KEYCHAIN to test with a certificate.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
W="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/heydive-update.XXXXXX")" && pwd -P)"
JS="$(command -v node || command -v bun)"
PORT="${PORT:-18473}"
# Spaces and brackets are what a second download gets, and they are special to pkill.
APPS="$W/My Apps (1)"
APP="$APPS/HeyDive.app"
RUNNING="^$(printf %s "$APP" | sed 's/[][\.*^$()+?{}|]/\\&/g')/Contents/MacOS/HeyDive"
FAKE_HOME="$W/home"
CONFIG="$FAKE_HOME/.config/heydive"
SERVER=""
cleanup() {
  pkill -9 -f "$RUNNING" 2>/dev/null || true
  [[ -n "$SERVER" ]] && kill "$SERVER" 2>/dev/null || true
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" 2>/dev/null || true
  if [[ -n "${KEEP:-}" ]]; then echo "kept $W"; else rm -rf "$W"; fi
}
trap cleanup EXIT

mkdir -p "$W/src/apps" "$APPS" "$CONFIG" "$W/www"
rsync -a --exclude .build --exclude dist "$ROOT/apps/macos" "$W/src/apps/"
SRC="$W/src/apps/macos/Sources"
PUBLIC_KEY="$("$JS" "$ROOT/scripts/make-update-manifest.mjs" keygen "$W/key.pem")"
export UPDATE_SIGNING_KEY; UPDATE_SIGNING_KEY="$(cat "$W/key.pem")"

# The helper opens the app through LaunchServices, which does not pass our environment on.
python3 - "$SRC" "$PUBLIC_KEY" "$PORT" "$FAKE_HOME" "$W" <<'PY'
import re, sys
src, key, port, home, work = sys.argv[1:]
def sub(path, pairs):
    s = open(path).read()
    for a, b in pairs:
        s, n = re.subn(a, lambda _: b, s, count=1); assert n == 1, a
    open(path, "w").write(s)
sub(f"{src}/HeyDiveCore/ConfigStore.swift", [(r'updatePublicKey = ""|updatePublicKey = "[^"]*"', f'updatePublicKey = "{key}"')])
sub(f"{src}/HeyDiveCore/AppUpdater.swift", [
    (r'mirrors: \["work"[^\n]*', f'mirrors: ["http://127.0.0.1:{port}/down", "http://127.0.0.1:{port}"],'),
    (r'github: "https[^\n]*', 'github: nil'),
    (r'openArguments: \[String\] = \[\]', f'openArguments: [String] = ["-g", "--env", "CFFIXED_USER_HOME={home}"]'),
])
sub(f"{src}/HeyDiveCapsuleUI/FloatingCapsuleController.swift", [
    (r'return self\.isConnected \|\| self\.isConnecting', f'return FileManager.default.fileExists(atPath: "{work}/busy") || self.isConnecting'),
])
PY

build() { # version, extra Swift statement run at launch
  sed -i '' "s/static let version = \".*\"/static let version = \"$1\"/" "$SRC/HeyDiveCore/ConfigStore.swift"
  cp "$ROOT/apps/macos/Sources/HeyDiveApp/main.swift" "$SRC/HeyDiveApp/main.swift"
  if [[ -n "${2:-}" ]]; then
    sed -i '' "s/^let app = NSApplication.shared/if !CommandLine.arguments.contains(\"--doctor\") { $2 }\\
let app = NSApplication.shared/" "$SRC/HeyDiveApp/main.swift"
  fi
  "$W/src/apps/macos/scripts/build-app.sh" --out "$W/build/$1/HeyDive.app" >"$W/build.log" 2>&1 || { tail -20 "$W/build.log"; exit 1; }
  mkdir -p "$W/www/v$1"
  ditto -c -k --sequesterRsrc --keepParent "$W/build/$1/HeyDive.app" "$W/www/v$1/HeyDive-macos-arm64.zip"
  touch "$W/www/v$1/HeyDive-windows-x86_64.zip"
}
echo "building three versions..."
build 9.0.1; build 9.0.2; build 9.0.3 "exit(3)"
cat > "$W/server.py" <<'PY'
import functools, http.server, sys
class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), functools.partial(Quiet, directory=sys.argv[2])).serve_forever()
PY
python3 "$W/server.py" "$PORT" "$W/www" & SERVER=$!
curl -fsS --retry 30 --retry-connrefused --retry-delay 1 -o /dev/null "http://127.0.0.1:$PORT/"

publish() { "$JS" "$ROOT/scripts/make-update-manifest.mjs" sign "$1" "$W/www/v$1" "$W/www/latest.json" >/dev/null; }
installed() { defaults read "$APP/Contents/Info" CFBundleShortVersionString; }
log() { cat "$CONFIG/logs/heydive.log" 2>/dev/null; }
start() { # installs 9.0.1 and starts it as a user would after pressing the button
  pkill -9 -f "$RUNNING" 2>/dev/null || true
  rm -rf "$APP" "$CONFIG"; mkdir -p "$CONFIG"
  ditto "$W/build/9.0.1/HeyDive.app" "$APP"
  CFFIXED_USER_HOME="$FAKE_HOME" "$APP/Contents/MacOS/HeyDive" --update-now >/dev/null 2>&1 &
  disown
}
wait_log() { for _ in $(seq 1 "$2"); do log | grep -q "$1" && return 0; sleep 0.25; done; echo "FAIL: no $1"; log; exit 1; }
# The helper writes the record last. Wiping the config before that would look like a failed start to it.
wait_installed() { wait_log "update.installed" 120; for _ in $(seq 1 40); do [[ -f "$CONFIG/installed-macos.sha256" ]] && return 0; sleep 0.25; done; echo "FAIL: no record"; exit 1; }
running() { pgrep -f "$RUNNING" >/dev/null; }
check() { if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1"; log; exit 1; fi; }
is() { [[ "$1" == "$2" ]]; }

publish 9.0.2; T=$SECONDS; start
wait_installed; sleep 0.5
check "updates to the new version and restarts it ($((SECONDS - T))s)" is "$(installed)" 9.0.2
check "the new version keeps running" running
check "records the installed package" is "$(cat "$CONFIG/installed-macos.sha256")" "$(shasum -a 256 "$W/www/v9.0.2/HeyDive-macos-arm64.zip" | cut -d' ' -f1)"
check "leaves nothing next to the app" is "$(ls -A "$APPS")" "HeyDive.app"

touch "$W/busy"; start; wait_log "update.ready" 120; sleep 3
check "an update waits while the app is in use" is "$(installed)" 9.0.1
check "the app is not interrupted" running
rm "$W/busy"; wait_installed
check "and is installed right after" is "$(installed)" 9.0.2

publish 9.0.3; T=$SECONDS; start
wait_log "update.rolled_back" 200; sleep 1
check "a version that cannot start is replaced by the old one ($((SECONDS - T))s)" is "$(installed)" 9.0.1
check "the old version runs again" running

publish 9.0.2; printf x >> "$W/www/v9.0.2/HeyDive-macos-arm64.zip"; start
wait_log "update.failed" 60
check "a damaged package is not installed" is "$(installed)" 9.0.1
check "the app keeps running after a failed download" running

"$JS" "$ROOT/scripts/make-update-manifest.mjs" keygen "$W/other.pem" >/dev/null
UPDATE_SIGNING_KEY="$(cat "$W/other.pem")" "$JS" "$ROOT/scripts/make-update-manifest.mjs" sign 9.0.2 "$W/www/v9.0.2" "$W/www/latest.json" >/dev/null; start
wait_log "update.failed.*no_valid_manifest" 60
check "a manifest signed by someone else is ignored" is "$(installed)" 9.0.1
echo "ALL PASSED"
