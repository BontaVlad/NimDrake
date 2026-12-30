"""Compare two scenario result directories case by case.

usage: python3 compare.py <base dir> <candidate dir> [threshold %]

Each directory holds <sc_file>.r<round>.json files (`just benchmark`). For
every case in both: median and range over rounds, candidate / base. For
NimDrake cases with a floor (rank.py's pairing) the ratio to the floor is
shown too: it cancels most machine drift between the two runs. Two runs made
at different times drift by a few percent; for small effects use
`just benchmark-ab`, which interleaves both builds in one run.

With a threshold > 0, exits 1 when a NimDrake case is slower than base by
more than threshold % and the per-round ranges do not overlap.
"""
import json, statistics, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from rank import files, special, no_floor  # noqa: E402

def load(d):
    per = {}
    for f in files:
        for p in sorted(Path(d).glob(f"{f}.r*.json")):
            for c in json.loads(p.read_text()):
                per.setdefault(c["label"], []).append(c["slope_ns"])
    return per

def t(ns):
    return (f"{ns/1e6:.2f} ms" if abs(ns) >= 1e6 else
            f"{ns/1e3:.1f} us" if abs(ns) >= 1e3 else f"{ns:.0f} ns")

def main():
    base, cand = load(sys.argv[1]), load(sys.argv[2])
    threshold = float(sys.argv[3]) if len(sys.argv) > 3 else 0.0
    rows = []
    for label, cv in cand.items():
        bv = base.get(label)
        if not bv:
            continue
        mb, mc = statistics.median(bv), statistics.median(cv)
        disjoint = max(cv) < min(bv) or max(bv) < min(cv)
        is_nim = (label.endswith("_nim") or label.endswith("_dsl")) and label not in no_floor
        floor = special.get(label, label[:-4] + ("_sql" if label.endswith("_dsl") else "_raw")) if is_nim else None
        rb = rc = None
        if floor and floor in base and floor in cand:
            rb = mb / statistics.median(base[floor]); rc = mc / statistics.median(cand[floor])
        rows.append((mc / mb, label, mb, mc, bv, cv, disjoint, is_nim, rb, rc))
    rows.sort(key=lambda r: -r[0])
    print("| case | base | candidate | cand/base | ranges | ratio to floor base -> cand |")
    print("|---|---|---|---|---|---|")
    for ch, label, mb, mc, bv, cv, dis, is_nim, rb, rc in rows:
        fl = f"{rb:.2f}x -> {rc:.2f}x" if rb else ""
        print(f"| `{label}` | {t(mb)} [{t(min(bv))}-{t(max(bv))}] | {t(mc)} [{t(min(cv))}-{t(max(cv))}] "
              f"| {ch:.3f} | {'disjoint' if dis else 'overlap'} | {fl} |")
    if threshold > 0:
        bad = [r for r in rows if r[7] and r[6] and r[0] > 1 + threshold / 100]
        for r in bad:
            print(f"REGRESSION {r[1]}: {r[0]:.3f}x (> {1 + threshold / 100:.2f}x, ranges disjoint)", file=sys.stderr)
        sys.exit(1 if bad else 0)

if __name__ == "__main__":
    main()
