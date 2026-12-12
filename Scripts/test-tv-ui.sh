#!/bin/bash
# Siri Remote acceptance on a tvOS simulator, in a separate bundle (com.tvbox.yingxia.qa.tv) with
# no JAR runtime and isolated data, against Scripts/qa-server.py. The user's app is never touched.
set -euo pipefail
cd "$(dirname "$0")/.."
SIMULATOR_ID="${1:?Usage: Scripts/test-tv-ui.sh <tvOS simulator UUID> [xcodebuild args]}"
shift
OUT=build/TVUI
mkdir -p "$OUT"
xcrun simctl terminate "$SIMULATOR_ID" com.tvbox.yingxia.qa.tv-tests.xctrunner 2>/dev/null || true
# Downloads live outside -qaIsolatedData; start each run without the last run's.
xcrun simctl uninstall "$SIMULATOR_ID" com.tvbox.yingxia.qa.tv 2>/dev/null || true
if lsof -tiTCP:8776 -sTCP:LISTEN >/dev/null; then
  echo 'Port 8776 is occupied; stop the previous QA server first.' >&2
  exit 1
fi
python3 Scripts/qa-server.py --port 8776 --media "$OUT/clip.mp4" > "$OUT/server.log" 2>&1 &
QA_SERVER_PID=$!
trap 'kill "$QA_SERVER_PID" 2>/dev/null || true' EXIT
cat > "$OUT/RuntimeUnavailable.c" <<'C'
#include <stdlib.h>
#include <string.h>
char *TVAppleRuntimeRequest(const char *resources, const char *request) {
    return strdup("{\"error\":\"JAR runtime excluded from isolated UI acceptance\"}");
}
char *TVPythonRequest(const char *resources, const char *request) {
    return strdup("{\"error\":\"Python runtime excluded from isolated UI acceptance\"}");
}
C
cat > "$OUT/project.yml" <<'YAML'
name: TVUI
options:
  deploymentTarget:
    tvOS: '26.0'
packages:
  TVCore:
    path: ../../Packages/TVCore
targets:
  TVUI:
    type: application
    platform: tvOS
    sources:
      - path: ../../App
      - path: ../../Config/tvOS/Assets.xcassets
      - path: RuntimeUnavailable.c
    dependencies:
      - package: TVCore
    settings:
      SWIFT_VERSION: '6.0'
      PRODUCT_BUNDLE_IDENTIFIER: com.tvbox.yingxia.qa.tv
      ENABLE_DEBUG_DYLIB: NO
      ASSETCATALOG_COMPILER_APPICON_NAME: App Icon & Top Shelf Image
    info:
      path: Info.plist
      properties:
        CFBundleDisplayName: Remote UI QA
        UILaunchScreen: {}
        NSAppTransportSecurity:
          NSAllowsArbitraryLoads: true
  TVUITests:
    type: bundle.ui-testing
    platform: tvOS
    sources:
      - path: ../../UITests/TVNavigationUITests.swift
    dependencies:
      - target: TVUI
    settings:
      SWIFT_VERSION: '6.0'
      PRODUCT_BUNDLE_IDENTIFIER: com.tvbox.yingxia.qa.tv-tests
      GENERATE_INFOPLIST_FILE: YES
schemes:
  TVAcceptance:
    build:
      targets:
        TVUI: all
        TVUITests: [test]
    test:
      targets: [TVUITests]
YAML
xcodegen generate --spec "$OUT/project.yml"
if [[ " $* " == *" -only-testing:compare-startup "* ]]; then
  bundle=com.tvbox.yingxia.qa.tv
  base=1b21a033
  mkdir -p shots
  # Keep all screenshot labels and application arguments synthetic; exercise both builds on the same runner.
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/00-home-before-app.png
  xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
    -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
    -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO build
  probe() {
    local label=$1 sec=$2 pid
    xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
    pid=$(xcrun simctl launch "$SIMULATOR_ID" "$bundle" -qaSection "$sec" -qaIsolatedData 1 -AppleLanguages '(en)' -AppleLocale en_US)
    printf '%s %s\n' "$label" "$pid"
    sleep 8
    xcrun simctl io "$SIMULATOR_ID" screenshot "shots/$label-8s.png"
    sleep 28
    xcrun simctl io "$SIMULATOR_ID" screenshot "shots/$label-36s.png"
    pid=${pid##*: }
    if [[ "$pid" =~ ^[0-9]+$ ]]; then sample "$pid" 3 10 -file "shots/$label-sample.txt" || true; fi
    xcrun simctl spawn "$SIMULATOR_ID" log show --last 45s --style compact --predicate 'process == "TVUI"' | tail -250 > "shots/$label-system.log" || true
  }
  xcrun simctl install "$SIMULATOR_ID" "$OUT/DerivedData/Build/Products/Debug-appletvsimulator/TVUI.app"
  probe current-watch home
  probe current-music music
  # Only replace checked-in app/package sources in this disposable checkout. The QA project and logs stay intact.
  git fetch --no-tags origin 1b21a033bb81b2b89ba25f74f8af7b2d6c818cdf
  git restore --source="$base" --worktree -- App Packages/TVCore Sources/TVCore
  xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
    -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
    -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO build
  xcrun simctl uninstall "$SIMULATOR_ID" "$bundle"
  xcrun simctl install "$SIMULATOR_ID" "$OUT/DerivedData/Build/Products/Debug-appletvsimulator/TVUI.app"
  probe baseline-watch home
  probe baseline-music music
  shasum -a 256 shots/*.png
  exit 0
fi
if [[ " $* " == *" -only-testing:direct-music-share "* ]]; then
  xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
    -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
    -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO build
  bundle=com.tvbox.yingxia.qa.tv
  xcrun simctl install "$SIMULATOR_ID" "$OUT/DerivedData/Build/Products/Debug-appletvsimulator/TVUI.app"
  mkdir -p shots
  launch() {
    xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
    xcrun simctl launch "$SIMULATOR_ID" "$bundle" -qaSection music -qaIsolatedData 1 -AppleLanguages '(en)' -AppleLocale en_US "$@"
  }
  launch
  sleep 10
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/music-plain.png
  share='QA https://music.163.com/playlist?id=123'
  launch -qaQuery "$share" -qaMusicShareFixture 1
  sleep 10
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/music-prefill.png
  for attempt in 1 2; do
    launch -qaQuery "$share" -qaMusicShareFixture 1 -qaMusicShareDirect 1
    sleep 12
    xcrun simctl io "$SIMULATOR_ID" screenshot "shots/music-saved-$attempt.png"
  done
  xcrun simctl terminate "$SIMULATOR_ID" "$bundle"
  appdata=$(xcrun simctl get_app_container "$SIMULATOR_ID" "$bundle" data)
  python3 - "$appdata/Library/Preferences/$bundle.plist" <<'PYQA'
import json, plistlib, sys
with open(sys.argv[1], 'rb') as f:
    prefs = plistlib.load(f)
liked = json.loads(prefs['favoriteMusicCollections'])
playlists = json.loads(prefs['musicPlaylists'])
a = [x for x in liked if x['collectionID'] == 'qa-share']
b = [x for x in playlists if x.get('source', {}).get('collectionID') == 'qa-share']
assert len(a) == len(b) == 1, (len(a), len(b))
assert b[0]['source'] == a[0] and b[0]['name'] == a[0]['title'] and not b[0]['tracks']
print('After two launches: one identical catalog playlist persisted in each store; no copied tracks.')
PYQA
  exit 0
fi
if [[ " $* " == *" -only-testing:big-music-share "* ]]; then
  # Offline full-import check (#T615): the fixture answers with 1693 synthetic songs; a 500-song copy of
  # the fixture playlist is seeded first (the old cap). Proves completion in place, both stores, reopen
  # persistence and re-import dedup. Everything here is synthetic; logs and screenshots carry no user data.
  xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
    -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
    -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO build
  bundle=com.tvbox.yingxia.qa.tv
  xcrun simctl install "$SIMULATOR_ID" "$OUT/DerivedData/Build/Products/Debug-appletvsimulator/TVUI.app"
  mkdir -p shots
  SHARE='Share playlist: QA https://163cn.tv/Example8 (@NetEase)'
  echo 1693 > expected-count.txt
  n=0
  launch() {
    n=$((n+1))
    xcrun simctl terminate "$SIMULATOR_ID" "$bundle" 2>/dev/null || true
    xcrun simctl launch --console-pty "$SIMULATOR_ID" "$bundle" -qaSection music -qaIsolatedData 1 -AppleLanguages '(en)' -AppleLocale en_US "$@" > "$OUT/console-$n.log" 2>&1 &
  }
  check() {
    sleep 2
    python3 - "$(xcrun simctl get_app_container "$SIMULATOR_ID" "$bundle" data)/Library/Preferences/$bundle.plist" "$1" <<'PY'
import json, plistlib, sys
path, label = sys.argv[1], sys.argv[2]
expected = int(open('expected-count.txt').read().strip())
try:
    with open(path, 'rb') as f: prefs = plistlib.load(f)
except Exception as e:
    print('CHECK %s MISMATCH plist unreadable: %s' % (label, e)); sys.exit(1)
def load(key):
    raw = prefs.get(key)
    if raw is None: return []
    if isinstance(raw, bytes): raw = raw.decode('utf-8', 'replace')
    try: return json.loads(raw)
    except Exception: return []
playlists = load('musicPlaylists')
collections = load('favoriteMusicCollections')
liked = 0
doc = prefs.get('favorites')
if doc:
    try:
        d = json.loads(doc.decode('utf-8', 'replace') if isinstance(doc, bytes) else doc)
        liked = sum(1 for it in d.get('items', []) if isinstance(it, dict) and 'music' in it)
    except Exception: liked = -1
tracks = [len(pl.get('tracks', [])) for pl in playlists]
imported = sum(1 for pl in playlists if pl.get('source'))
if label == 'seed':
    ok = len(playlists) == 1 and tracks == [500] and imported == 1 and len(collections) == 0 and liked == 0
else:
    ok = len(playlists) == 1 and tracks == [expected] and imported == 1 and len(collections) == 1 and liked == 0
print('CHECK %s %s playlists=%d tracks=%s imported=%d likedCollections=%d likedSongs=%d want=%d' % (
    label, 'ok' if ok else 'MISMATCH', len(playlists), ','.join(map(str, tracks)) or '-', imported, len(collections), liked, expected))
sys.exit(0 if ok else 1)
PY
  }
  echo '== seed a 500-song copy of the fixture playlist =='
  python3 - "$SIMULATOR_ID" "$bundle" <<'PY'
import json, os, plistlib, subprocess, sys
udid, bundle = sys.argv[1], sys.argv[2]
tracks = [{'id': 'netease:qa-%d' % i, 'title': 'QA Track %d' % i, 'artists': ['QA Artist'], 'tags': [],
           'ids': ['netease', 'qa-%d' % i], 'evidence': []} for i in range(1, 501)]
playlist = {'id': 'qa-seeded-copy', 'name': 'Seeded copy', 'created': 791251200.0, 'tracks': tracks,
            'source': {'kind': 'playlist', 'platform': 'netease', 'collectionID': 'qa-share', 'title': 'Seeded copy', 'trackCount': 500},
            'removedFromSource': []}
data = json.dumps([playlist]).encode('utf-8')
container = subprocess.run(['xcrun', 'simctl', 'get_app_container', udid, bundle, 'data'], capture_output=True, text=True, check=True).stdout.strip()
path = os.path.join(container, 'Library', 'Preferences', bundle + '.plist')
os.makedirs(os.path.dirname(path), exist_ok=True)
prefs = {}
if os.path.exists(path):
    with open(path, 'rb') as f: prefs = plistlib.load(f)
prefs['musicPlaylists'] = data
with open(path, 'wb') as f: plistlib.dump(prefs, f)
subprocess.run(['xcrun', 'simctl', 'spawn', udid, 'killall', 'cfprefsd'], capture_output=True)
print('SEED wrote 500 songs into %s' % path)
PY
  echo '== launch 1: the seeded copy is what the app shows =='
  launch
  sleep 12
  xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
  check seed
  echo '== import the fixture share over the seeded copy =='
  done_import=0
  for attempt in 1 2 3; do
    if [ "$attempt" = 1 ]; then
      launch -qaQuery "$SHARE" -qaMusicShareFixture 1 -qaMusicShareCount 1693 -qaMusicShareDirect 1 -qaMusicNoBrowse 1
    else
      launch -qaMusicShareImportOnly 1 -qaMusicShareCount 1693
    fi
    sleep 60
    xcrun simctl io "$SIMULATOR_ID" screenshot "shots/r49-big-import-$attempt.png" || true
    xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
    if check imported; then done_import=1; break; fi
  done
  echo '== app console from the launches =='
  grep -h "QA-SHARE" "$OUT"/console-*.log 2>/dev/null | tail -40 || true
  echo '== full console tails =='
  for f in "$OUT"/console-*.log; do echo "-- $f"; tail -12 "$f" || true; done
  echo '== crash reports =='
  ls -lt ~/Library/Logs/DiagnosticReports 2>/dev/null | head -6 || true
  latest=$(ls -t ~/Library/Logs/DiagnosticReports/*.ips 2>/dev/null | head -1 || true)
  if [ -n "$latest" ]; then echo "== newest crash: $latest =="; head -c 2500 "$latest" || true; echo; fi
  echo '== publish evidence to tests-evidence =='
  rm -rf /tmp/tvev && mkdir -p /tmp/tvev
  cp shots/*.png /tmp/tvev/ 2>/dev/null || true
  cp "$OUT"/console-*.log /tmp/tvev/ 2>/dev/null || true
  (cd /tmp/tvev && git init -q && git checkout -qb tests-evidence && git config user.name ci && git config user.email ci@users.noreply.github.com && git add -A && git commit -qm "tvos big-music-share evidence" && git push -f "https://x-access-token:${GITHUB_TOKEN}@github.com/${GITHUB_REPOSITORY}.git" tests-evidence) || true
  [[ "$done_import" == 1 ]]
  echo '== reopen: the saved stores survive a fresh start =='
  launch
  sleep 12
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/r49-big-reopen.png || true
  xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
  check reopened
  echo '== import again: no duplicate playlist, nothing doubled =='
  launch -qaMusicShareImportOnly 1 -qaMusicShareCount 1693
  sleep 30
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/r49-big-liked-playlists.png || true
  xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
  check reimported
  echo 'R49-BIG-PASS tvos'
  exit 0
fi
xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
  -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
  -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO -collect-test-diagnostics never test "$@"
