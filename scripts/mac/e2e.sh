#!/bin/bash
# macOS cloud end-to-end: the real mac.sh against the mock server, installing the REAL OpenCode v2.4.4 dmg.
# Runs on a disposable GitHub-hosted runner only. Usage: e2e.sh v1|native
set -u
SHAPE="${1:-v1}"
WS="${GITHUB_WORKSPACE:?}"
. "$WS/scripts/mac/lib.sh"
OUT="$WS/out"; mkdir -p "$OUT"
FAKE_KEY="sk-test-FAKEKEY-0123456789abcdef"
if [ "$SHAPE" = "native" ]; then MODEL="kimi-k2.7-code"; SAMPLE="B_native_openai_kimi57.json"; else MODEL="glm-5.3"; SAMPLE="A_v1_openai_glm54.json"; fi
APP="/Applications/OpenCode.app"

section "environment"
fact os "$(sw_vers -productName) $(sw_vers -productVersion) build $(sw_vers -buildVersion)"
fact arch "$(uname -m) hw.optional.arm64=$(sysctl -n hw.optional.arm64 2>/dev/null)"
fact bash "$BASH_VERSION"
fact system_bash "$(/bin/bash --version | head -1)"
fact rg_on_runner_path "$(command -v rg || echo none)"
test ! -e "$APP"; assert "no OpenCode.app before the run" $? ""

section "bash 3.2: a multibyte character right after a variable name under set -u"
for L in C en_US.UTF-8 zh_CN.UTF-8; do
  R="$(LC_ALL=$L /bin/bash -c 'set -u; X=1; echo "$X，ok"' 2>&1)"; fact "locale_$L" "rc=$? $R"
done
! LC_ALL=C grep -nE '\$[A-Za-z_][A-Za-z0-9_]*[^A-Za-z0-9_ -~]' "$WS/frontend/public/i/mac.sh"; assert "mac.sh has no unbraced \$VAR directly followed by a non-ASCII character" $? "see lines above"

start_node "$WS/mock/oneclick_mock.js" "$OUT/mock.port" --log "$OUT/mock-requests.jsonl" --shape "$SHAPE"
MOCK_PID=$NODE_PID
BASE="http://127.0.0.1:$NODE_PORT"
fact mock "$BASE"
export JC_TEST_HOME="$HOME" JC_TEST_API="$BASE" JC_TEST_MIRRORS="$BASE"

run_macsh() { # run_macsh TAG [LC_ALL]
  section "mac.sh run $1 (LC_ALL=${2:-unset})"
  if [ -n "${2:-}" ]; then export LC_ALL="$2"; fi
  /bin/bash "$WS/frontend/public/i/mac.sh" 7K3MPQ2Z9XWV4RTY8BNC >"$OUT/macsh-$1.txt" 2>&1
  MRC=$?
  unset LC_ALL
  cat "$OUT/macsh-$1.txt"
  fact "macsh_$1_exit" "$MRC"
}

# ---------------------------------------------------------------- run 1
run_macsh run1
assert "run1: mac.sh exit 0 (system bash 3.2)" "$MRC" "exit=$MRC"
grep -q '装好了' "$OUT/macsh-run1.txt"; assert "run1: success message printed" $? ""

section "installed app"
test -f "$APP/Contents/Info.plist"; assert "OpenCode.app installed in /Applications" $? ""
VER="$(defaults read "$APP/Contents/Info" CFBundleShortVersionString 2>/dev/null)"
fact CFBundleShortVersionString "$VER"
[ "$VER" = "2.4.4" ]; assert "app version is 2.4.4" $? "$VER"
fact LSMinimumSystemVersion "$(defaults read "$APP/Contents/Info" LSMinimumSystemVersion 2>/dev/null)"
spctl -a -vv "$APP" >"$OUT/spctl.txt" 2>&1; SRC=$?; cat "$OUT/spctl.txt"
assert "spctl -a -vv accepts the app" "$SRC" "$(cat "$OUT/spctl.txt")"
codesign --verify --deep --strict --verbose=2 "$APP" >"$OUT/codesign-verify.txt" 2>&1; CRC=$?; cat "$OUT/codesign-verify.txt"
assert "codesign --verify --deep --strict passes" "$CRC" ""
xcrun stapler validate "$APP" >"$OUT/stapler.txt" 2>&1; fact stapler_validate_exit "$?"; cat "$OUT/stapler.txt"
xattr -r "$APP" 2>/dev/null | grep -c 'com.apple.quarantine' | { read n; fact quarantine_attr_count "$n"; }
CLI="$(find "$APP" -name 'opencode-cli*' -type f -perm -u+x | head -1)"
fact bundled_cli "$CLI"
test -x "$CLI"; assert "bundled CLI exists" $? ""

section "ripgrep"
RG="$HOME/.cache/opencode/bin/rg"
test -x "$RG"; assert "rg placed in ~/.cache/opencode/bin/rg" $? ""
RGV="$("$RG" --version 2>&1 | head -1)"; fact rg_version "$RGV"
case "$RGV" in *"ripgrep 15.2.0"*) assert "rg is 15.2.0" 0 ;; *) assert "rg is 15.2.0" 1 "$RGV" ;; esac

section "opencode.json and account file"
node "$WS/scripts/check_config.js" "$HOME/.config/opencode/opencode.json" "$SHAPE" "$MODEL"; assert "opencode.json is exactly what the installer must leave" $? ""
ACCT="$HOME/Desktop/济川AI-账号信息.txt"
test -f "$ACCT"; assert "account file on the Desktop" $? "$(ls "$HOME/Desktop" 2>&1 | head)"
grep -q "$FAKE_KEY" "$ACCT" && grep -q '@oneclick-connect.invalid' "$ACCT"; assert "account file holds the key and login" $? ""
fact account_file_mode "$(stat -f %Lp "$ACCT" 2>/dev/null)"

section "reports seen by the mock server"
node -e '
const fs=require("fs");const rows=fs.readFileSync(process.argv[1],"utf8").trim().split("\n").map(JSON.parse);
const st=rows.filter(r=>r.path.endsWith("/report")).map(r=>r.body.stage+":"+r.body.ok+":"+(r.body.source||""));
console.log("report_stages = "+st.join(" | "));
console.log("claims = "+rows.filter(r=>r.path.endsWith("/claim")).length);
process.exit(st.length&&/^done:true/.test(st[st.length-1])?0:1)' "$OUT/mock-requests.jsonl"
assert "claim happened and the final report is done/ok" $? ""
grep -q '"source":"127.0.0.1' "$OUT/mock-requests.jsonl"; assert "download source reported" $? ""

# ---------------------------------------------------------------- app launch (mac.sh did "open -a")
section "desktop app launch"
sleep 20
pgrep -f "$APP/Contents/MacOS/" >/dev/null; assert "OpenCode is running after mac.sh's open -a" $? ""
ps -axo pid,command | grep "$APP" | grep -v grep | cut -c1-200

# ---------------------------------------------------------------- run 2 with the app still running (idempotence)
H1="$(sha256_file "$HOME/.config/opencode/opencode.json")"
run_macsh run2 zh_CN.UTF-8
assert "run2: mac.sh exit 0" "$MRC" "exit=$MRC"
grep -q '已经装好了' "$OUT/macsh-run2.txt"; assert "run2: says OpenCode is already installed (no re-download)" $? ""
[ "$(sha256_file "$HOME/.config/opencode/opencode.json")" = "$H1" ]; assert "run2: opencode.json unchanged" $? ""
[ "$(ls "$HOME/Desktop" | grep -c '账号信息')" = "1" ]; assert "run2: still one account file" $? "$(ls "$HOME/Desktop")"
ls -la "$HOME/.config/opencode/" | cat
stop_under "$APP/Contents"

# ---------------------------------------------------------------- CLI: effective config + request shape
section "bundled CLI: effective configuration"
export OPENCODE_DISABLE_MODELS_FETCH=1
run_cli 60 "$OUT/cli-version" "$HOME" -- --version; fact cli_version "$(cat "$OUT/cli-version.out.txt" "$OUT/cli-version.err.txt" | head -2 | tr '\n' ' ')"
run_cli 120 "$OUT/cli-debug-config" "$HOME" -- debug config --standalone
head -80 "$OUT/cli-debug-config.out.txt"; head -20 "$OUT/cli-debug-config.err.txt"
[ "$RC" -eq 0 ]; assert "debug config ran" $? "rc=$RC"
grep -q 'jichuan' "$OUT/cli-debug-config.out.txt"; assert "debug config shows the jichuan provider" $? ""
tr -d ' \n' <"$OUT/cli-debug-config.out.txt" | grep -q '"action":"provider.use","resource":"opencode","effect":"deny"'; assert "effective config: provider opencode (Zen) is denied (disabled_providers took effect)" $? ""
tr -d ' \n' <"$OUT/cli-debug-config.out.txt" | grep -q "\"model\":{\"providerID\":\"jichuan\",\"model\":\"$MODEL\"}"; assert "effective config: default model is jichuan/$MODEL" $? ""
run_cli 120 "$OUT/cli-models" "$HOME" -- models --standalone
cat "$OUT/cli-models.out.txt" | head -40; head -10 "$OUT/cli-models.err.txt"
grep -q "^jichuan/$MODEL" "$OUT/cli-models.out.txt"; assert "models lists the configured default" $? ""
! grep -q '^opencode/' "$OUT/cli-models.out.txt"; assert "models lists no opencode/ (Zen) model" $? ""

section "request shape against the fake server (installed config, endpoint overridden)"
start_node "$WS/mock/fake_llm.js" "$OUT/llm1.port" --out "$OUT/capture-chat"
LLM1=$NODE_PID
node "$WS/scripts/make_config.js" "$WS/samples/$SAMPLE" "$OUT/overlay.json" "http://127.0.0.1:$NODE_PORT/v1" --overlay >/dev/null
mkdir -p "$RUNNER_TEMP/proj1"
export OPENCODE_CONFIG="$OUT/overlay.json"
run_cli 240 "$OUT/cli-run-chat" "$RUNNER_TEMP/proj1" -- run --standalone --print-logs --auto "Reply with the single word OK."
fact cli_run_exit "$RC"; head -40 "$OUT/cli-run-chat.err.txt"
node "$WS/scripts/summarize_requests.js" "$OUT/capture-chat" --expect-key "$FAKE_KEY" --expect-model "$MODEL" >"$OUT/capture-chat-summary.json"
cat "$OUT/capture-chat-summary.json" | head -120
node -e '
const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));const m=process.argv[2];
const chk=(n,c)=>console.log((c?"PASS  ":"FAIL  ")+n);
chk("fake server received a chat completion",s.chat.length>=1);
chk("request path is /v1/chat/completions",s.chat.some(r=>r.url==="/v1/chat/completions"));
chk("every chat request carries the right key",s.chat.length>0&&s.chat.every(r=>r.authOk));
chk("only the configured model is used",s.models.length>0&&s.models.every(x=>x===m));
console.log("FACT  tools_offered = "+s.toolNames.join(","));
process.exit(0)' "$OUT/capture-chat-summary.json" "$MODEL" | tee "$OUT/shape-asserts.txt"
if grep -q '^FAIL' "$OUT/shape-asserts.txt"; then assert "request shape assertions" 1 "$(grep '^FAIL' "$OUT/shape-asserts.txt")"; else assert "request shape assertions" 0; fi
kill "$LLM1" 2>/dev/null
unset OPENCODE_CONFIG

# ---------------------------------------------------------------- ripgrep pre-placed, github blocked
section "search tool with github.com blocked (rg pre-placed by mac.sh)"
block_github
fact github_resolves "$(dscacheutil -q host -a name github.com | head -3 | tr '\n' ' ')"
start_node "$WS/mock/fake_llm.js" "$OUT/llm2.port" --out "$OUT/capture-grep" --tool grep --tool-pattern needle-in-haystack
LLM2=$NODE_PID
node "$WS/scripts/make_config.js" "$WS/samples/$SAMPLE" "$OUT/overlay2.json" "http://127.0.0.1:$NODE_PORT/v1" --overlay >/dev/null
mkdir -p "$RUNNER_TEMP/proj2"; printf 'one\nneedle-in-haystack here\nthree\n' >"$RUNNER_TEMP/proj2/notes.txt"
export OPENCODE_CONFIG="$OUT/overlay2.json"
run_cli 240 "$OUT/cli-run-grep" "$RUNNER_TEMP/proj2" -- run --standalone --print-logs --auto "Search for the needle."
fact cli_run_grep_exit "$RC"; head -60 "$OUT/cli-run-grep.err.txt"
node "$WS/scripts/summarize_requests.js" "$OUT/capture-grep" >"$OUT/capture-grep-summary.json"
node -e '
const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));
console.log("FACT  grep_tool_results = "+s.toolResults.join(" || "));
console.log((s.toolNames.includes("grep")?"PASS  ":"FAIL  ")+"grep tool was offered");
console.log((s.toolResults.some(t=>/needle-in-haystack/.test(t))?"PASS  ":"FAIL  ")+"grep result contains the match (rg worked offline)");' "$OUT/capture-grep-summary.json" | tee "$OUT/grep-asserts.txt"
if grep -q '^FAIL' "$OUT/grep-asserts.txt"; then assert "search tool works with github blocked" 1 "$(grep '^FAIL' "$OUT/grep-asserts.txt")"; else assert "search tool works with github blocked" 0; fi
kill "$LLM2" "$MOCK_PID" 2>/dev/null
finish
