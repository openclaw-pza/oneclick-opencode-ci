#!/bin/bash
# M5 facts on a disposable macOS runner: what the REAL OpenCode v2.4.4 dmg does on first run. No installer of ours involved.
set -u
WS="${GITHUB_WORKSPACE:?}"
. "$WS/scripts/mac/lib.sh"
OUT="$WS/out"; mkdir -p "$OUT/request-shape" "$OUT/config-load"
DL="$RUNNER_TEMP/dl"; mkdir -p "$DL"
FAKE_KEY="sk-test-FAKEKEY-0123456789abcdef"
APP="/Applications/OpenCode.app"
CFG="$HOME/.config/opencode/opencode.json"; mkdir -p "$HOME/.config/opencode"

if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = "1" ]; then
  ARCH=arm64; DMG=opencode-desktop-mac-arm64.dmg; DMG_SHA=5c41827c20dbd3307bd0a1ab617d565d4ec4e9d17af5dff44a69da6dcc77ca3e
  RGA=ripgrep-15.2.0-aarch64-apple-darwin.tar.gz; RG_SHA=3750b2e93f37e0c692657da574d7019a101c0084da05a790c83fd335bad973e4
else
  ARCH=x64; DMG=opencode-desktop-mac-x64.dmg; DMG_SHA=fbaafc39a6cdd95942abcf36115596c5006160d075938601943fb0d04457f61e
  RGA=ripgrep-15.2.0-x86_64-apple-darwin.tar.gz; RG_SHA=af7825fcc69a2afc7a7aea55fc9af90e26421d8f20fe59df32e233c0b8a231c1
fi

section "runner"
fact os "$(sw_vers -productName) $(sw_vers -productVersion) build $(sw_vers -buildVersion)"
fact arch "$ARCH (uname -m=$(uname -m))"
fact rg_on_runner_path "$(command -v rg || echo none)"
fact whoami "$(whoami) groups: $(id -Gn)"

section "download official assets (sha256 vs DESIGN section 9)"
curl -fL --retry 3 --retry-delay 5 -sS -o "$DL/$DMG" "https://github.com/anomalyco/opencode/releases/download/v2.4.4/$DMG"
curl -fL --retry 3 --retry-delay 5 -sS -o "$DL/$RGA" "https://github.com/BurntSushi/ripgrep/releases/download/15.2.0/$RGA"
fact dmg_bytes "$(stat -f %z "$DL/$DMG")"
[ "$(sha256_file "$DL/$DMG")" = "$DMG_SHA" ]; assert "dmg sha256 matches DESIGN" $? "$(sha256_file "$DL/$DMG")"
[ "$(sha256_file "$DL/$RGA")" = "$RG_SHA" ]; assert "ripgrep tarball sha256 matches binary.ts pin" $? "$(sha256_file "$DL/$RGA")"

section "M5-6: dmg contents and copy (hdiutil + ditto, as mac.sh does)"
MNT="$RUNNER_TEMP/mnt"; mkdir -p "$MNT"
hdiutil attach -nobrowse -readonly -noverify -noautoopen -mountpoint "$MNT" "$DL/$DMG" >"$OUT/hdiutil-attach.txt" 2>&1; assert "hdiutil attach works" $? "$(cat "$OUT/hdiutil-attach.txt")"
ls -la "$MNT" | cat
test -d "$MNT/OpenCode.app"; assert "dmg contains OpenCode.app at the top level" $? ""
ditto "$MNT/OpenCode.app" "$APP"; assert "ditto into /Applications works for the runner user" $? ""
hdiutil detach "$MNT" >/dev/null 2>&1
fact app_size_MB "$(du -sm "$APP" | cut -f1)"
fact applications_writable_without_sudo "$([ -w /Applications ] && echo yes || echo no)"

section "M5-6: Gatekeeper, signature, notarization"
spctl -a -vv "$APP" 2>&1 | tee "$OUT/spctl.txt"; [ "${PIPESTATUS[0]}" -eq 0 ]; assert "spctl -a -vv accepts the copied app" $? ""
spctl -a -t exec -vv "$APP" 2>&1 | tee "$OUT/spctl-exec.txt"
codesign --verify --deep --strict --verbose=4 "$APP" 2>&1 | tee "$OUT/codesign-verify.txt"; [ "${PIPESTATUS[0]}" -eq 0 ]; assert "codesign --verify --deep --strict passes" $? ""
codesign -dvvv "$APP" 2>&1 | tee "$OUT/codesign-dv.txt" | grep -E 'Identifier|Authority|TeamIdentifier|Timestamp|flags|Runtime|Format'
xcrun stapler validate "$APP" 2>&1 | tee "$OUT/stapler.txt"; fact stapler_validate_exit "${PIPESTATUS[0]}"
fact quarantine_attr_on_copy "$(xattr -r "$APP" 2>/dev/null | grep -c quarantine)"
fact dmg_quarantine_attr "$(xattr -l "$DL/$DMG" 2>/dev/null | grep -c quarantine)"

section "M5-6: minimum macOS and executable architectures"
plutil -p "$APP/Contents/Info.plist" >"$OUT/Info.plist.txt"; cat "$OUT/Info.plist.txt" | head -60
fact LSMinimumSystemVersion "$(defaults read "$APP/Contents/Info" LSMinimumSystemVersion 2>&1)"
fact CFBundleIdentifier "$(defaults read "$APP/Contents/Info" CFBundleIdentifier 2>&1)"
fact CFBundleExecutable "$(defaults read "$APP/Contents/Info" CFBundleExecutable 2>&1)"
fact CFBundleShortVersionString "$(defaults read "$APP/Contents/Info" CFBundleShortVersionString 2>&1)"
fact main_executable_archs "$(lipo -archs "$APP/Contents/MacOS/$(defaults read "$APP/Contents/Info" CFBundleExecutable)" 2>&1)"
fact Electron_Framework_version "$(defaults read "$APP/Contents/Frameworks/Electron Framework.framework/Resources/Info" CFBundleVersion 2>&1)"
fact minos_of_main_executable "$(otool -l "$APP/Contents/MacOS/$(defaults read "$APP/Contents/Info" CFBundleExecutable)" 2>/dev/null | grep -A4 -E 'LC_BUILD_VERSION|LC_VERSION_MIN_MACOSX' | tr -s ' \n' ' ')"
fact NSDocumentsFolderUsageDescription "$(defaults read "$APP/Contents/Info" NSDocumentsFolderUsageDescription 2>&1)"
CLI="$(find "$APP" -name 'opencode-cli*' -type f -perm -u+x | head -1)"
fact bundled_cli "$CLI"
codesign --verify --strict "$CLI" 2>&1; fact bundled_cli_codesign_verify_exit "$?"
fact bundled_cli_archs "$(lipo -archs "$CLI" 2>&1)"

section "M5-6: ripgrep archive layout"
mkdir -p "$DL/rgx" && tar -xzf "$DL/$RGA" -C "$DL/rgx"
find "$DL/rgx" -maxdepth 2 | head; RGBIN="$(find "$DL/rgx" -name rg -type f | head -1)"
fact rg_file_in_archive "$RGBIN"
fact rg_archive_version "$("$RGBIN" --version | head -1)"

export OPENCODE_DISABLE_MODELS_FETCH=1
section "CLI paths (where does this build look for rg?)"
run_cli 60 "$OUT/cli-paths" "$HOME" -- debug paths; cat "$OUT/cli-paths.out.txt"; head -5 "$OUT/cli-paths.err.txt"
fact cli_paths_bin "$(cat "$OUT/cli-paths.out.txt" | tr '\n' ' ' | cut -c1-400)"
run_cli 60 "$OUT/cli-version" "$HOME" -- --version; fact cli_version "$(cat "$OUT/cli-version.out.txt" "$OUT/cli-version.err.txt" | head -2 | tr '\n' ' ')"

section "M5-6: open -a starts the copied app (no quarantine attribute)"
open -a "$APP"; fact open_exit "$?"
sleep 30
pgrep -f "$APP/Contents/MacOS/" >/dev/null; assert "OpenCode process is running 30 s after open -a" $? ""
ps -axo pid,command | grep "$APP" | grep -v grep | cut -c1-220
echo "--- log lines about the updater / startup ---"
for d in "$HOME/Library/Logs/ai.opencode.desktop" "$HOME/Library/Application Support/ai.opencode.desktop" "$HOME/.local/share/opencode" "$HOME/.local/state/opencode"; do
  [ -d "$d" ] && { fact "dir_exists" "$d"; grep -rIE -i 'updater|auto.?update|update-available|app-update' "$d" 2>/dev/null | cut -c1-300 | head -15; }
done
test -f "$APP/Contents/Resources/app-update.yml"; fact app_update_yml_in_app_bundle "$?(0=present)"
cat "$APP/Contents/Resources/app-update.yml" 2>/dev/null | head -8
stop_under "$APP/Contents"

section "M5-2: configuration loading with the bundled CLI (global opencode.json, all five samples)"
for S in A_v1_openai_glm54.json B_native_openai_kimi57.json C_v1_openai_deepseek67_limits.json D_v1_anthropic_example.json E_native_anthropic_example.json; do
  T="${S:0:1}"
  node "$WS/scripts/make_config.js" "$WS/samples/$S" "$CFG" - >/dev/null
  run_cli 120 "$OUT/config-load/$T-debug-config" "$HOME" -- debug config --standalone; RC1=$RC
  run_cli 120 "$OUT/config-load/$T-models" "$HOME" -- models --standalone; RC2=$RC
  echo "---- sample $S: debug config rc=$RC1 models rc=$RC2"
  head -60 "$OUT/config-load/$T-debug-config.out.txt"; head -40 "$OUT/config-load/$T-models.out.txt"; head -10 "$OUT/config-load/$T-debug-config.err.txt"
  [ "$RC1" -eq 0 ]; assert "sample $T: debug config loads (exit 0)" $? "rc=$RC1"
  grep -q '^jichuan/' "$OUT/config-load/$T-models.out.txt"; assert "sample $T: models lists jichuan/ entries" $? ""
  ! grep -q '^opencode/' "$OUT/config-load/$T-models.out.txt"; assert "sample $T: no opencode/ (Zen) entry listed" $? ""
  tr -d ' \n' <"$OUT/config-load/$T-debug-config.out.txt" | grep -q '"action":"provider.use","resource":"opencode","effect":"deny"'; assert "sample $T: effective config denies provider opencode" $? ""
  fact "sample_${T}_default_model" "$(tr -d ' \n' <"$OUT/config-load/$T-debug-config.out.txt" | grep -o '"model":{"providerID":"[^"]*","model":"[^"]*"}' | head -1)"
done
grep -q '^jichuan/glm-5.3' "$OUT/config-load/A-models.out.txt"; assert "sample A: default model glm-5.3 listed" $? ""
grep -q '^jichuan/kimi-k2.7-code' "$OUT/config-load/B-models.out.txt"; assert "sample B: default model kimi-k2.7-code listed" $? ""

section "place rg exactly as mac.sh does (official tarball -> ~/.cache/opencode/bin/rg)"
mkdir -p "$HOME/.cache/opencode/bin"; cp "$RGBIN" "$HOME/.cache/opencode/bin/rg"; chmod 755 "$HOME/.cache/opencode/bin/rg"

section "M5-3: request shape (default model, tool round trip) per sample, global config pointed at the fake server"
for S in A_v1_openai_glm54.json B_native_openai_kimi57.json C_v1_openai_deepseek67_limits.json; do
  T="${S:0:1}"; CAP="$OUT/request-shape/$T"
  start_node "$WS/mock/fake_llm.js" "$OUT/llm-$T.port" --out "$CAP" --tool grep --tool-pattern needle-in-haystack; LP=$NODE_PID
  node "$WS/scripts/make_config.js" "$WS/samples/$S" "$CFG" "http://127.0.0.1:$NODE_PORT/v1" >/dev/null
  mkdir -p "$RUNNER_TEMP/proj-$T"; printf 'one\nneedle-in-haystack\nthree\n' >"$RUNNER_TEMP/proj-$T/notes.txt"
  run_cli 240 "$OUT/run-shape-$T" "$RUNNER_TEMP/proj-$T" -- run --standalone --print-logs --auto "Find the needle in this folder."
  echo "---- sample $T run rc=$RC"; head -25 "$OUT/run-shape-$T.err.txt"
  node "$WS/scripts/summarize_requests.js" "$CAP" --expect-key "$FAKE_KEY" >"$OUT/request-shape/$T-summary.json"; cat "$OUT/request-shape/$T-summary.json" | head -150
  kill "$LP" 2>/dev/null
  node -e '
const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));
console.log((s.chat.some(r=>r.url==="/v1/chat/completions")?"PASS  ":"FAIL  ")+"shape: fake server got /v1/chat/completions");
console.log((s.chat.some(r=>r.authOk)?"PASS  ":"FAIL  ")+"shape: bearer key sent");
console.log((s.toolResults.some(t=>/needle-in-haystack/.test(t))?"PASS  ":"FAIL  ")+"shape: grep result came back in a follow-up request");' "$OUT/request-shape/$T-summary.json" | sed "s/shape:/shape $T:/" | tee "$OUT/request-shape/$T-asserts.txt"
  if grep -q '^FAIL' "$OUT/request-shape/$T-asserts.txt"; then assert "request shape sample $T" 1 "$(grep '^FAIL' "$OUT/request-shape/$T-asserts.txt")"; else assert "request shape sample $T" 0; fi
done

section "M5-3b: desktop app + background service (non-standalone) against the fake server"
start_node "$WS/mock/fake_llm.js" "$OUT/llm-svc.port" --out "$OUT/request-shape/service-path"; LS=$NODE_PID
node "$WS/scripts/make_config.js" "$WS/samples/A_v1_openai_glm54.json" "$CFG" "http://127.0.0.1:$NODE_PORT/v1" >/dev/null
open -a "$APP"; sleep 30
ps -axo pid,command | grep "$APP" | grep -v grep | cut -c1-200
mkdir -p "$RUNNER_TEMP/proj-svc"
run_cli 240 "$OUT/run-service" "$RUNNER_TEMP/proj-svc" -- run --auto --print-logs "Reply OK."
echo "run via background service rc=$RC"; cat "$OUT/run-service.out.txt" | head -20; head -25 "$OUT/run-service.err.txt"
node "$WS/scripts/summarize_requests.js" "$OUT/request-shape/service-path" >"$OUT/request-shape/service-path-summary.json"
node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.exit(s.chat.length>=1?0:1)' "$OUT/request-shape/service-path-summary.json"; assert "app/service path: fake server received the request" $? ""
stop_under "$APP/Contents"; kill "$LS" 2>/dev/null

section "M5-4: ripgrep with github.com blocked via hosts"
block_github
fact github_resolves "$(dscacheutil -q host -a name github.com | head -3 | tr '\n' ' ')"
rg_case() { # rg_case LABEL
  local L="$1" CAP="$OUT/rg-$1"
  start_node "$WS/mock/fake_llm.js" "$OUT/llm-rg-$L.port" --out "$CAP" --tool grep --tool-pattern needle-in-haystack; local LP=$NODE_PID
  node "$WS/scripts/make_config.js" "$WS/samples/A_v1_openai_glm54.json" "$CFG" "http://127.0.0.1:$NODE_PORT/v1" >/dev/null
  mkdir -p "$RUNNER_TEMP/proj-rg-$L"; printf 'one\nneedle-in-haystack\nthree\n' >"$RUNNER_TEMP/proj-rg-$L/notes.txt"
  run_cli 300 "$OUT/run-rg-$L" "$RUNNER_TEMP/proj-rg-$L" -- run --standalone --print-logs --auto "Find the needle."
  echo "---- rg case $L rc=$RC"; head -40 "$OUT/run-rg-$L.err.txt"
  node "$WS/scripts/summarize_requests.js" "$CAP" >"$OUT/rg-$L-summary.json"; kill "$LP" 2>/dev/null
}
rg_case present
node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.exit(s.toolResults.some(t=>/needle-in-haystack/.test(t))?0:1)' "$OUT/rg-present-summary.json"
assert "rg pre-placed + github blocked: grep tool finds the text" $? "$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).toolResults.join(" || "))' "$OUT/rg-present-summary.json")"
rm -f "$HOME/.cache/opencode/bin/rg"
rg_case absent
fact rg_absent_tool_result "$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).toolResults.join(" || "))' "$OUT/rg-absent-summary.json")"
node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.exit(s.toolResults.some(t=>/needle-in-haystack/.test(t))?1:0)' "$OUT/rg-absent-summary.json"
assert "rg absent + github blocked: grep tool does NOT return the match (reverse case)" $? ""
fact rg_cache_after_absent_case "$(ls "$HOME/.cache/opencode/bin" 2>/dev/null | tr '\n' ',')"
finish
