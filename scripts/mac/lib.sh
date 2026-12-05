#!/bin/bash
# Shared helpers for the macOS workflows (bash 3.2 compatible; the runner also has bash 5 but keep it portable).
FAILS=0
FAILED_NAMES=""

assert() { # assert NAME 0|1-condition-result [detail]   (first arg name, second: shell test result code, 0 = pass)
  local name="$1" rc="$2" detail="${3:-}"
  if [ "$rc" -eq 0 ]; then
    echo "PASS  $name"
  else
    echo "FAIL  $name  :: $detail"
    FAILS=$((FAILS + 1))
    FAILED_NAMES="$FAILED_NAMES; $name"
  fi
}
fact() { echo "FACT  $1 = $2"; }
section() { echo; echo "==== $1 ===="; }

# start_node SCRIPT PORTFILE args...   -> sets NODE_PID, NODE_PORT
start_node() {
  local script="$1" portfile="$2"
  shift 2
  rm -f "$portfile"
  node "$script" --port-file "$portfile" "$@" >/dev/null 2>&1 &
  NODE_PID=$!
  local i=0
  while [ ! -s "$portfile" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  NODE_PORT="$(cat "$portfile")"
}

# Only ever signals PIDs we started or found under a known app path.
pids_under() { pgrep -f "$1" 2>/dev/null || true; }
stop_under() {
  local p
  if [ -z "$1" ] || [ "${#1}" -lt 8 ]; then echo "  stop_under: refusing an empty/short pattern"; return; fi
  for p in $(pids_under "$1"); do
    [ "$p" = "$$" ] && continue
    echo "  stopping pid $p: $(ps -o command= -p "$p" 2>/dev/null | cut -c1-160)"
    kill "$p" 2>/dev/null || true
  done
  sleep 3
  for p in $(pids_under "$1"); do [ "$p" = "$$" ] || kill -9 "$p" 2>/dev/null || true; done
}

block_github() {
  sudo sh -c 'for h in github.com www.github.com api.github.com objects.githubusercontent.com release-assets.githubusercontent.com github-releases.githubusercontent.com raw.githubusercontent.com; do echo "127.0.0.1 $h" >> /etc/hosts; done'
  sudo dscacheutil -flushcache 2>/dev/null || true
  sudo killall -HUP mDNSResponder 2>/dev/null || true
}

# run_cli TIMEOUT OUTPREFIX WORKDIR -- CLI args...    (stdout -> OUTPREFIX.out.txt, stderr -> .err.txt; sets RC)
run_cli() {
  local to="$1" pre="$2" wd="$3"
  shift 4
  ( cd "$wd" && env PATH=/usr/bin:/bin:/usr/sbin:/sbin "$CLI" "$@" >"$pre.out.txt" 2>"$pre.err.txt" ) &
  local pid=$! i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt "$to" ]; do sleep 1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    echo "  (timeout after ${to}s, stopping pid $pid)"
    kill "$pid" 2>/dev/null; sleep 2; kill -9 "$pid" 2>/dev/null
    RC=124
  else
    wait "$pid"; RC=$?
  fi
}

sha256_file() { shasum -a 256 "$1" | cut -d' ' -f1; }

finish() {
  echo
  if [ "$FAILS" -gt 0 ]; then
    echo "$FAILS assertion(s) failed:$FAILED_NAMES"
    exit 1
  fi
  echo "ALL ASSERTIONS PASSED"
}
