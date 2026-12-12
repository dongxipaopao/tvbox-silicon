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
if [[ " $* " == *" -only-testing:live-music-share "* ]]; then
  # R49 candidate check on this SHA's app code: the owner's real NetEase share is fetched live (no
  # fixture) and saved to both stores, over a seeded 500-track copy of the same playlist (the old cap
  # his build hit). Proves completion without a duplicate playlist, persistence across a relaunch and
  # dedup on a repeated import. The share text stays in the QA_SHARE secret; only counts reach the log.
  xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
    -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
    -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO build
  bundle=com.tvbox.yingxia.qa.tv
  xcrun simctl install "$SIMULATOR_ID" "$OUT/DerivedData/Build/Products/Debug-appletvsimulator/TVUI.app"
  mkdir -p shots
  SHARE="${QA_SHARE:-}"
  if [[ -z "$SHARE" ]]; then echo 'QA_NETEASE_SHARE secret is not set; cannot run the live check.'; exit 1; fi
  launch() {
    xcrun simctl terminate "$SIMULATOR_ID" "$bundle" 2>/dev/null || true
    xcrun simctl launch "$SIMULATOR_ID" "$bundle" -qaSection music -qaIsolatedData 1 -AppleLanguages '(en)' -AppleLocale en_US "$@" >/dev/null 2>&1 || true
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
  echo '== seed a 500-track copy of the shared playlist =='
  python3 - "$SIMULATOR_ID" "$bundle" <<'PY'
import json, os, re, subprocess, sys, urllib.request
udid, bundle = sys.argv[1], sys.argv[2]
share = os.environ['QA_SHARE']
m = re.search(r'https?://\S+', share)
if not m: print('SEED no link in the share text'); sys.exit(1)
req = urllib.request.Request(m.group(0), headers={'Referer': 'https://music.163.com/'})
final = urllib.request.urlopen(req, timeout=30).geturl()
pid = re.search(r'[?&]id=(\d+)', final)
if not pid: print('SEED link is not a playlist'); sys.exit(1)
pid = pid.group(1)
req = urllib.request.Request('https://music.163.com/api/v6/playlist/detail?id=%s&n=1' % pid, headers={'Referer': 'https://music.163.com/'})
detail = json.loads(urllib.request.urlopen(req, timeout=60).read().decode('utf-8'))
ids = [str(t['id']) for t in detail['playlist']['trackIds']]
if len(ids) < 500: print('SEED playlist lists only %d tracks' % len(ids)); sys.exit(1)
open('expected-count.txt', 'w').write(str(len(ids)))
tracks = [{'id': 'netease:' + t, 'title': 'Seeded %s' % t, 'artists': ['QA'], 'tags': [], 'ids': ['netease', t], 'evidence': []} for t in ids[:500]]
playlist = {'id': 'qa-seeded-copy', 'name': 'Seeded copy', 'created': 791251200.0, 'tracks': tracks,
            'source': {'kind': 'playlist', 'platform': 'netease', 'collectionID': pid, 'title': 'Seeded copy', 'trackCount': 500},
            'removedFromSource': []}
hexed = json.dumps([playlist]).encode('utf-8').hex()
out = subprocess.run(['xcrun', 'simctl', 'spawn', udid, 'defaults', 'write', bundle, 'musicPlaylists', '-data', hexed], capture_output=True, text=True)
print('SEED wrote 500 of %d tracks; playlist id ends %s rc=%d %s' % (len(ids), pid[-4:], out.returncode, out.stderr.strip()))
sys.exit(out.returncode)
PY
  echo '== launch 1: the seeded copy is what the app shows =='
  launch
  sleep 12
  xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
  check seed
  echo '== import the live share over the seeded copy =='
  done_import=0
  for attempt in 1 2 3; do
    launch -qaQuery "$SHARE"
    sleep 150
    xcrun simctl io "$SIMULATOR_ID" screenshot "shots/r49-live-import-$attempt.png" || true
    xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
    if check imported; then done_import=1; break; fi
  done
  [[ "$done_import" == 1 ]]
  echo '== reopen: the saved stores survive a fresh start =='
  launch
  sleep 12
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/r49-live-reopen.png || true
  xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
  check reopened
  echo '== import again: no duplicate playlist, nothing doubled =='
  launch -qaQuery "$SHARE"
  sleep 150
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/r49-live-liked-playlists.png || true
  xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
  check reimported
  echo 'R49-LIVE-PASS tvos'
  exit 0
fi
xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
  -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
  -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO -collect-test-diagnostics never test "$@"
