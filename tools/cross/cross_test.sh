#!/usr/bin/env bash
# Cross-compile the test suite for a target from tools/cross/targets.txt, copy
# it with the target's libduckdb to a board over ssh, run each test there one
# at a time, and print a pass/fail summary. Exits 1 if any test fails to
# compile or run.
#
# Usage: tools/cross/cross_test.sh <target> <ssh-host> [tests/test_x.nim ...]
#   target    A name from tools/cross/targets.txt, e.g. linux-armv7.
#   ssh-host  Anything ssh accepts, e.g. user@192.168.0.100 or a ~/.ssh/config
#             alias. Authentication is up to ssh (keys / agent).
#   tests     Test files to run (default: all tests/**/test_*.nim except
#             tests/narrow, which needs Arrow GLib).
#
# Environment:
#   MODE          release (default) | debug
#   MM            Nim memory manager (default: orc)
#   JOBS          Parallel compiles on this machine (default: nproc)
#   REMOTE_DIR    Directory on the board, relative to its home
#                 (default: nimdrake-cross/<target>); replaced on each run.
#   TEST_TIMEOUT  Seconds per test on the board (default: 900)
#   HEAVY         1 runs heavy tests too; by default the board gets
#                 NIMDRAKE_SKIP_HEAVY=1, which skips tests too big for 1 GB RAM
#
# Tests run sequentially on the board: small boards (1 GB RAM) cannot run
# several DuckDB instances at once. Builds are plain (no ASan), unlike
# `just test`'s debug mode.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
cd "$root"

if [[ $# -lt 2 ]]; then
  echo "usage: $0 <target> <ssh-host> [tests/test_x.nim ...]" >&2
  exit 2
fi
target="$1"; host="$2"; shift 2

mode="${MODE:-release}"
mm="${MM:-orc}"
jobs="${JOBS:-$(nproc)}"
remote_dir="${REMOTE_DIR:-nimdrake-cross/$target}"
test_timeout="${TEST_TIMEOUT:-900}"
remote_env="NIMDRAKE_SKIP_HEAVY=1"
[[ "${HEAVY:-0}" == "1" ]] && remote_env=""

lib="src/include/$target/libduckdb.so"
if [[ ! -f "$lib" ]]; then
  echo "error: $lib not found; run \`just build-duckdb <version> $target\`" >&2
  exit 1
fi

if [[ $# -gt 0 ]]; then
  files=("$@")
else
  files=()
  while IFS= read -r f; do files+=("$f"); done < <(
    find tests -name 'test_*.nim' -not -path 'tests/narrow/*' | sort)
fi

case "$mode" in
  release) build="-d:release --opt:speed" ;;
  debug)   build="-d:debug --opt:none --debuginfo:on --excessiveStackTrace:on" ;;
  *) echo "error: MODE must be release or debug, got '$mode'" >&2; exit 2 ;;
esac

out="nimcache/cross/$target/$mm-$mode"
stage="$out/stage"
rm -rf "$stage" "$out"/*.status
mkdir -p "$stage"

# --- Compile (parallel, on this machine) -----------------------------------
compile() {
  local f="$1" n; n="$(basename "$f" .nim)"
  # shellcheck disable=SC2086  # $build is a list of flags
  if nim c --verbosity:0 --hints:off --mm:"$mm" $build \
      -d:nimdrakeTarget="$target" \
      --nimcache:"$out/$n/cache" -o:"$stage/$n" "$f" \
      >"$out/$n.compile.log" 2>&1; then
    echo ok >"$out/$n.status"
  else
    echo compile-error >"$out/$n.status"
  fi
}
export -f compile
export out stage mm build target

echo "==> Compiling ${#files[@]} tests for $target ($mode, mm=$mm, $jobs jobs)"
printf '%s\n' "${files[@]}" | xargs -P "$jobs" -I {} bash -c 'compile "$1"' _ {}

# --- Upload -----------------------------------------------------------------
cp "$lib" "$stage/libduckdb.so"
echo "==> Uploading to $host:$remote_dir ($(du -sh "$stage" | cut -f1))"
ssh "$host" "rm -rf '$remote_dir' && mkdir -p '$remote_dir'"
tar -C "$stage" -czf - . | ssh "$host" "tar -xzf - -C '$remote_dir'"

# --- Run (sequential, on the board) -----------------------------------------
echo "==> Running on $host"
failed=0
for f in "${files[@]}"; do
  n="$(basename "$f" .nim)"
  if [[ "$(cat "$out/$n.status")" != ok ]]; then
    printf '  %-34s COMPILE ERROR  (%s)\n' "$n" "$out/$n.compile.log"
    failed=1
    continue
  fi
  start=$(date +%s)
  rc=0
  ssh "$host" "cd '$remote_dir' && $remote_env timeout $test_timeout ./$n" \
    >"$out/$n.run.log" 2>&1 </dev/null || rc=$?
  secs=$(( $(date +%s) - start ))
  case "$rc" in
    0)   result="PASS" ;;
    124) result="TIMEOUT"; failed=1 ;;
    *)   result="FAIL (exit $rc)"; failed=1 ;;
  esac
  echo "$result" >"$out/$n.status"
  printf '  %-34s %-15s %4ss\n' "$n" "$result" "$secs"
done

echo
echo "Logs: $out/<test>.compile.log, $out/<test>.run.log"
exit "$failed"
