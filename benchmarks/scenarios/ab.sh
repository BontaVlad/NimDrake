#!/usr/bin/env bash
# A/B one scenario file: `src/` from a git ref (base) vs the working tree
# (candidate), with the working tree's benchmark code for both, so only
# NimDrake differs. Rounds interleave base and candidate, so machine drift
# hits both alike. Prints per-case medians, ranges and candidate/base.
#
#   ab.sh <file> <base ref> <rounds> <out dir> <case> [<case> ...]
set -euo pipefail
file=$1 base=$2 rounds=$3 out=$4; shift 4
[[ $# -gt 0 ]] || { echo "usage: ab.sh <file> <base ref> <rounds> <out dir> <case>..." >&2; exit 2; }
root=$(git rev-parse --show-toplevel)
src_file="$root/benchmarks/scenarios/$(basename "$file" .nim).nim"
[[ -f "$src_file" ]] || { echo "scenario file not found: $file" >&2; exit 2; }
rm -rf "$out"; mkdir -p "$out/runs"
for side in base cand; do
  mkdir -p "$out/$side/benchmarks"
  if [[ $side == base ]]; then
    git -C "$root" archive "$base" src | tar -x -C "$out/$side"
  else
    cp -r "$root/src" "$out/$side/"
  fi
  cp "$root/config.nims" "$out/$side/"
  cp -r "$root/benchmarks/scenarios" "$root/benchmarks/tpch_data.nim" "$out/$side/benchmarks/"
  nim c --verbosity:0 --hints:off -d:release --opt:speed --mm:orc \
    --nimcache:"$out/$side/nimcache" -o:"$out/$side/bin" \
    "$out/$side/benchmarks/scenarios/$(basename "$src_file")"
done
for r in $(seq 1 "$rounds"); do
  for side in base cand; do
    for c in "$@"; do
      "$out/$side/bin" --only "$c" --out "$out/runs/$side.$c.r$r.json" > "$out/runs/$side.$c.r$r.log" 2>&1
    done
  done
done
python3 - "$out/runs" "$@" <<'PY'
import json, statistics, sys
from pathlib import Path
d = Path(sys.argv[1])
def t(ns): return f"{ns/1e6:.3f} ms" if ns >= 1e6 else f"{ns/1e3:.1f} us"
print("| case | base | candidate | cand/base | ranges |")
print("|---|---|---|---|---|")
for case in sys.argv[2:]:
    v = {"base": [], "cand": []}
    for side in v:
        for p in sorted(d.glob(f"{side}.{case}.r*.json")):
            v[side] += [c["slope_ns"] for c in json.loads(p.read_text()) if c["label"] == case]
    b, c = v["base"], v["cand"]
    if not b or not c:
        print(f"| `{case}` | missing | missing | | |"); continue
    mb, mc = statistics.median(b), statistics.median(c)
    overlap = not (max(c) < min(b) or max(b) < min(c))
    print(f"| `{case}` | {t(mb)} [{t(min(b))}-{t(max(b))}] | {t(mc)} [{t(min(c))}-{t(max(c))}] "
          f"| {mc/mb:.3f} | {'overlap' if overlap else 'disjoint'} |")
PY
