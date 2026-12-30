#!/usr/bin/env bash
# CI benchmark gate: compare `src/` from a git ref (base) against the working
# tree (head) over a suite of scenario cases. For every scenario file named in
# the suite, both trees are built with the working tree's benchmark code and
# each binary runs the file's cases (and their floors) in one process. Rounds
# interleave base and head (odd rounds base first, even rounds head first), so
# machine drift hits both alike.
#
#   ci.sh <base ref> <rounds> <out dir> [suite file]
#
# The suite defaults to benchmarks/scenarios/ci_suite.txt. Outputs:
#   <out>/runs/<side>.<sc_file>.r<round>.json   one per side, file and round
#   <out>/runs/<side>.<sc_file>.r<round>.log    binary output alongside
#   <out>/logs/build.<side>.<sc_file>.log       build logs
#   <out>/skipped.txt                           scenario files whose base
#                                               build failed (one per line)
#
# Head build failures are errors (exit 1). A base build that fails (e.g. the
# PR changed an API the benchmark code calls) records the file in skipped.txt
# and continues. Both trees share one TPC-H database through
# $NIMDRAKE_TPCH_DB (default <out>/../tpch-sf0.1.duckdb).
set -euo pipefail

if [[ $# -lt 3 || $# -gt 4 ]]; then
  echo "usage: ci.sh <base ref> <rounds> <out dir> [suite file]" >&2
  exit 2
fi
base=$1 rounds=$2 out=$3
root=$(git rev-parse --show-toplevel)
suite=${4:-"$root/benchmarks/scenarios/ci_suite.txt"}

ts() { date '+%Y-%m-%dT%H:%M:%S'; }

[[ "$rounds" =~ ^[1-9][0-9]*$ ]] ||
  { echo "rounds must be a positive integer: $rounds" >&2; exit 2; }
[[ -f "$suite" ]] || { echo "suite file not found: $suite" >&2; exit 2; }
base_commit=$(git -C "$root" rev-parse --verify --quiet "$base^{commit}") ||
  { echo "unknown base ref: $base" >&2; exit 2; }

# Parse the suite: one `<sc_file> <case> <floor>` per line, # comments.
declare -a files=()
declare -A file_cases=()
declare -A seen_case=()
while IFS= read -r line || [[ -n "$line" ]]; do
  line=${line%%#*}
  read -ra fields <<< "$line" || true
  [[ ${#fields[@]} -eq 0 ]] && continue
  if [[ ${#fields[@]} -ne 3 ]]; then
    echo "bad suite line (want: <sc_file> <case> <floor>): $line" >&2
    exit 2
  fi
  sc=${fields[0]%.nim} case=${fields[1]} floor=${fields[2]}
  [[ -f "$root/benchmarks/scenarios/$sc.nim" ]] ||
    { echo "scenario file not found: $sc.nim" >&2; exit 2; }
  if [[ -z "${file_cases[$sc]:-}" ]]; then
    files+=("$sc")
    file_cases[$sc]=""
  fi
  for name in "$case" "$floor"; do
    [[ -n "${seen_case[$sc:$name]:-}" ]] && continue
    seen_case[$sc:$name]=1
    if [[ -z "${file_cases[$sc]}" ]]; then
      file_cases[$sc]="$name"
    else
      file_cases[$sc]="${file_cases[$sc]},$name"
    fi
  done
done < "$suite"
[[ ${#files[@]} -gt 0 ]] || { echo "suite is empty: $suite" >&2; exit 2; }

mkdir -p "$out"
out=$(cd "$out" && pwd)
case "$out" in
  /|"$HOME"|"$root")
    echo "refusing to clear output directory: $out" >&2; exit 2;;
esac
rm -rf "$out"
mkdir -p "$out/runs" "$out/logs"

if [[ -z "${NIMDRAKE_TPCH_DB:-}" ]]; then
  NIMDRAKE_TPCH_DB="$(cd "$out/.." && pwd)/tpch-sf0.1.duckdb"
elif [[ "$NIMDRAKE_TPCH_DB" != /* ]]; then
  NIMDRAKE_TPCH_DB="$PWD/$NIMDRAKE_TPCH_DB"
fi
export NIMDRAKE_TPCH_DB
echo "[$(ts)] base $base ($base_commit), $rounds rounds, ${#files[@]} files, suite $suite"
echo "[$(ts)] TPC-H database $NIMDRAKE_TPCH_DB"

build_tree() {
  local side=$1 d="$out/$1"
  mkdir -p "$d/benchmarks"
  if [[ $side == base ]]; then
    git -C "$root" archive "$base_commit" src | tar -x -C "$d"
    # src/include/ is untracked (vendored by CI / `nimble fetchLib`), so
    # config.nims and ffi.nim look for it in the tree; copy its top-level
    # library and header so the base build links the same DuckDB.
    if [[ -d "$root/src/include" ]]; then
      mkdir -p "$d/src/include"
      find "$root/src/include" -maxdepth 1 -type f \
        -exec cp -a {} "$d/src/include/" \;
    fi
  else
    cp -a "$root/src" "$d/"
  fi
  cp -a "$root/config.nims" "$d/config.nims"
  cp -a "$root/benchmarks/scenarios" "$d/benchmarks/scenarios"
  cp -a "$root/benchmarks/tpch_data.nim" "$d/benchmarks/tpch_data.nim"
}

echo "[$(ts)] copy base and head trees"
build_tree base
build_tree head

declare -A skipped=()
: > "$out/skipped.txt"
for sc in "${files[@]}"; do
  for side in base head; do
    log="$out/logs/build.$side.$sc.log"
    echo "[$(ts)] build $side $sc"
    if ! nim c --verbosity:0 --hints:off -d:release --opt:speed --mm:orc \
        --nimcache:"$out/$side/nimcache" -o:"$out/$side/$sc" \
        "$out/$side/benchmarks/scenarios/$sc.nim" > "$log" 2>&1; then
      if [[ $side == base ]]; then
        echo "[$(ts)] skip $sc: base build failed (see $log)"
        skipped[$sc]=1
        printf '%s\n' "$sc" >> "$out/skipped.txt"
      else
        echo "[$(ts)] error: head build failed for $sc (see $log)" >&2
        tail -n 20 "$log" >&2 || true
        exit 1
      fi
    fi
  done
done

for ((r = 1; r <= rounds; r++)); do
  if (( r % 2 == 1 )); then
    sides=(base head)
  else
    sides=(head base)
  fi
  for sc in "${files[@]}"; do
    [[ -n "${skipped[$sc]:-}" ]] && continue
    for side in "${sides[@]}"; do
      json="$out/runs/$side.$sc.r$r.json"
      log="$out/runs/$side.$sc.r$r.log"
      echo "[$(ts)] run round $r $side $sc"
      "$out/$side/$sc" --cases "${file_cases[$sc]}" --out "$json" > "$log" 2>&1
    done
  done
done

echo "[$(ts)] done: results in $out/runs"
