"""Analyze CI benchmark gate runs (output of ci.sh).

usage: python3 ci_compare.py <runs dir> [--suite file] [--summary out.md]
                              [--confirm-out confirm_suite.txt]
                              [--mode report|gate]
                              [--confirmed <confirmation runs dir>]

Reads <runs dir>/<side>.<sc_file>.r<round>.json for the suite's cases and
their floors (default suite: benchmarks/scenarios/ci_suite.txt).

Per case, for every round r:
    ratio_r = (head_case_r / head_floor_r) / (base_case_r / base_floor_r)
The median over rounds is the change; its 95% CI is a bootstrap of the median
(fixed seed). Also shown: the raw head/base ratio without floor normalization,
and the floor drift (median head_floor/base_floor) as a noise indicator.

Verdicts:
    FAIL candidate  median >= 1.15, the per-round normalized ranges of head
                    and base do not overlap, and the CI lower bound > 1.10
    WARN            median >= 1.05
    IMPROVED        median <= 0.95
    OK              otherwise
    INCONCLUSIVE    the median of the harness's own CI% is > 5% for the case
                    or its floor on either side, and the change is below the
                    noisy-case FAIL bar
A noisy case (harness CI% > 5%) is still a FAIL candidate when the change is
large: median >= 1.30, disjoint ranges and CI lower bound > 1.20. Otherwise
noisy cases would never be gated, however slow they got.

--confirm-out writes the FAIL candidates in the suite file format, for a
confirmation re-run. --confirmed <dir> applies the final rule: a case fails
only if it is a FAIL candidate in the first run and in the confirmation run.

Exit code: 1 only in --mode gate when a confirmed failure exists; otherwise 0.
Usage and missing-data errors exit 2.
"""
import argparse
import json
import math
import random
import statistics
import sys
from pathlib import Path

# --- Thresholds and bootstrap settings ---
CONFIDENCE = 0.95
BOOTSTRAP_RESAMPLES = 2000
BOOTSTRAP_SEED = 20261230
FAIL_MEDIAN = 1.15
FAIL_CI_LOWER = 1.10
WARN_MEDIAN = 1.05
IMPROVE_MEDIAN = 0.95
MAX_HARNESS_CI_PCT = 5.0
# FAIL bar for cases whose harness CI% exceeds MAX_HARNESS_CI_PCT.
NOISY_FAIL_MEDIAN = 1.30
NOISY_FAIL_CI_LOWER = 1.20


class GateError(Exception):
    """Usage or missing-data error (exit 2)."""


def parse_suite(path):
    entries = []
    seen = set()
    p = Path(path)
    if not p.is_file():
        raise GateError(f"suite file not found: {path}")
    for no, raw in enumerate(p.read_text().splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        fields = line.split()
        if len(fields) != 3:
            raise GateError(
                f"{path}:{no}: want '<sc_file> <case> <floor>', got: {line}")
        sc, case, floor = fields
        if sc.endswith(".nim"):
            sc = sc[:-4]
        key = (sc, case, floor)
        if key not in seen:
            seen.add(key)
            entries.append(key)
    return entries


def read_skipped(runs_dir):
    d = Path(runs_dir)
    for p in (d / "skipped.txt", d.parent / "skipped.txt"):
        if p.is_file():
            out = []
            for line in p.read_text().splitlines():
                name = line.strip()
                if name:
                    if name.endswith(".nim"):
                        name = name[:-4]
                    out.append(name)
            return out
    return []


def round_files(runs_dir, side, sc):
    prefix = f"{side}.{sc}.r"
    found = {}
    for p in Path(runs_dir).glob(f"{prefix}*.json"):
        stem = p.name
        if not (stem.startswith(prefix) and stem.endswith(".json")):
            continue
        num = stem[len(prefix):-len(".json")]
        if num.isdigit():
            found[int(num)] = p
    return found


def load_record(path, label):
    try:
        data = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as e:
        raise GateError(f"cannot read {path}: {e}") from e
    for rec in data:
        if rec.get("label") == label:
            return rec
    raise GateError(f"{path}: no result for case {label!r}")


def harness_ci_pct(rec):
    slope = rec["slope_ns"]
    if slope <= 0:
        return math.inf
    return 100.0 * (rec["slope_upper_ns"] - rec["slope_lower_ns"]) / slope


def percentile(sorted_values, q):
    n = len(sorted_values)
    if n == 1:
        return sorted_values[0]
    pos = q * (n - 1)
    lo = int(math.floor(pos))
    hi = int(math.ceil(pos))
    if lo == hi:
        return sorted_values[lo]
    return sorted_values[lo] + (sorted_values[hi] - sorted_values[lo]) * (pos - lo)


def bootstrap_median_ci(values):
    rng = random.Random(BOOTSTRAP_SEED)
    n = len(values)
    medians = []
    for _ in range(BOOTSTRAP_RESAMPLES):
        sample = [values[rng.randrange(n)] for _ in range(n)]
        medians.append(statistics.median(sample))
    medians.sort()
    tail = (1.0 - CONFIDENCE) / 2.0
    return percentile(medians, tail), percentile(medians, 1.0 - tail)


def analyze_entry(entry, runs_dir):
    sc, case, floor = entry
    sides = {}
    for side in ("base", "head"):
        rp = round_files(runs_dir, side, sc)
        if not rp:
            raise GateError(
                f"no {side} results for {sc} in {runs_dir} (case {case})")
        per_round = {}
        for r, path in sorted(rp.items()):
            case_rec = load_record(path, case)
            floor_rec = load_record(path, floor)
            per_round[r] = (case_rec, floor_rec)
        sides[side] = per_round
    if set(sides["base"]) != set(sides["head"]):
        raise GateError(
            f"{sc}: base and head round numbers differ "
            f"(base {sorted(sides['base'])}, head {sorted(sides['head'])})")
    rounds = sorted(sides["base"])
    if len(rounds) < 1:
        raise GateError(f"{sc}: no rounds in {runs_dir}")

    ratios = []
    raw_ratios = []
    floor_drifts = []
    head_norms = []
    base_norms = []
    base_cases = []
    head_cases = []
    ci_medians = {"base_case": [], "base_floor": [],
                  "head_case": [], "head_floor": []}
    for r in rounds:
        bc, bf = sides["base"][r]
        hc, hf = sides["head"][r]
        bcv, bfv = bc["slope_ns"], bf["slope_ns"]
        hcv, hfv = hc["slope_ns"], hf["slope_ns"]
        if min(bcv, bfv, hcv, hfv) <= 0:
            raise GateError(f"{sc} round {r}: non-positive slope")
        base_norm = bcv / bfv
        head_norm = hcv / hfv
        ratios.append(head_norm / base_norm)
        raw_ratios.append(hcv / bcv)
        floor_drifts.append(hfv / bfv)
        base_norms.append(base_norm)
        head_norms.append(head_norm)
        base_cases.append(bcv)
        head_cases.append(hcv)
        ci_medians["base_case"].append(harness_ci_pct(bc))
        ci_medians["base_floor"].append(harness_ci_pct(bf))
        ci_medians["head_case"].append(harness_ci_pct(hc))
        ci_medians["head_floor"].append(harness_ci_pct(hf))

    median_ratio = statistics.median(ratios)
    ci_low, ci_high = bootstrap_median_ci(ratios)
    overlap = not (max(head_norms) < min(base_norms) or
                   max(base_norms) < min(head_norms))
    max_noise = max(statistics.median(v) for v in ci_medians.values())

    noisy = max_noise > MAX_HARNESS_CI_PCT
    fail_median = NOISY_FAIL_MEDIAN if noisy else FAIL_MEDIAN
    fail_ci_lower = NOISY_FAIL_CI_LOWER if noisy else FAIL_CI_LOWER
    if median_ratio >= fail_median and not overlap and ci_low > fail_ci_lower:
        verdict = "FAIL"
    elif noisy:
        verdict = "INCONCLUSIVE"
    elif median_ratio >= WARN_MEDIAN:
        verdict = "WARN"
    elif median_ratio <= IMPROVE_MEDIAN:
        verdict = "IMPROVED"
    else:
        verdict = "OK"

    return {
        "sc": sc, "case": case, "floor": floor,
        "rounds": rounds,
        "ratios": ratios,
        "median_ratio": median_ratio,
        "ci_low": ci_low, "ci_high": ci_high,
        "raw_ratio": statistics.median(raw_ratios),
        "floor_drift": statistics.median(floor_drifts),
        "base_ms": statistics.median(base_cases) / 1e6,
        "head_ms": statistics.median(head_cases) / 1e6,
        "disjoint": not overlap,
        "max_noise_pct": max_noise,
        "verdict": verdict,
    }


def fmt_change(r):
    return f"{(r['median_ratio'] - 1) * 100:+.1f}% " \
           f"[{(r['ci_low'] - 1) * 100:+.1f}%, " \
           f"{(r['ci_high'] - 1) * 100:+.1f}%]"


def render_summary(results, skipped, skipped_confirm, args, confirm_results,
                   confirmed_failures):
    lines = []
    lines.append(f"## CI benchmark gate ({args.mode} mode)")
    lines.append("")
    lines.append(
        "Change is the median over rounds of `(head/floor)/(base/floor)` "
        f"with a {CONFIDENCE * 100:.0f}% bootstrap CI "
        f"({BOOTSTRAP_RESAMPLES} resamples). "
        f"FAIL candidate: median >= {FAIL_MEDIAN:.2f}, disjoint per-round "
        f"normalized ranges, CI lower > {FAIL_CI_LOWER:.2f}. "
        f"WARN: median >= {WARN_MEDIAN:.2f}. "
        f"IMPROVED: median <= {IMPROVE_MEDIAN:.2f}. "
        f"INCONCLUSIVE: harness CI% median > {MAX_HARNESS_CI_PCT:g}%; such "
        f"a case is a FAIL candidate only at median >= {NOISY_FAIL_MEDIAN:.2f} "
        f"and CI lower > {NOISY_FAIL_CI_LOWER:.2f}.")
    lines.append("")
    lines.append("| case | floor | base ms | head ms | head/base | "
                 "normalized change [95% CI] | floor drift | verdict |")
    lines.append("|---|---|---|---|---|---|---|---|")
    for r in results:
        if args.confirmed:
            if r["verdict"] == "FAIL":
                conf = confirm_results.get((r["sc"], r["case"], r["floor"]))
                if conf is None:
                    shown = "not confirmed (skipped)"
                elif conf["verdict"] == "FAIL":
                    shown = "FAIL confirmed"
                else:
                    shown = f"not confirmed ({conf['verdict']})"
            else:
                shown = r["verdict"]
        elif r["verdict"] == "FAIL":
            shown = "FAIL candidate"
        else:
            shown = r["verdict"]
        lines.append(
            f"| `{r['case']}` | `{r['floor']}` | {r['base_ms']:.3f} ms "
            f"| {r['head_ms']:.3f} ms | {r['raw_ratio']:.3f}x "
            f"| {fmt_change(r)} | {r['floor_drift']:.3f}x | {shown} |")
    if not results:
        lines.append("| (no cases) | | | | | | | |")
    lines.append("")
    if skipped:
        lines.append("Skipped files (base build failed): " +
                     ", ".join(f"`{s}`" for s in skipped) + ".")
    else:
        lines.append("Skipped files: none.")
    lines.append("")

    if args.confirmed:
        if confirm_results:
            lines.append("### Confirmation run")
            lines.append("")
            lines.append("| case | normalized change [95% CI] | verdict |")
            lines.append("|---|---|---|")
            for key, conf in confirm_results.items():
                v = "FAIL candidate" if conf["verdict"] == "FAIL" \
                    else conf["verdict"]
                lines.append(
                    f"| `{key[1]}` | {fmt_change(conf)} | {v} |")
            lines.append("")
        if skipped_confirm:
            lines.append("Confirmation skipped files (base build failed): " +
                         ", ".join(f"`{s}`" for s in skipped_confirm) + ".")
            lines.append("")

    candidates = sum(1 for r in results if r["verdict"] == "FAIL")
    if args.mode == "gate" and args.confirmed:
        if confirmed_failures:
            lines.append(
                f"Result: FAIL ({confirmed_failures} confirmed regression(s)).")
        else:
            lines.append("Result: PASS (no confirmed regressions).")
    elif args.mode == "gate":
        if candidates:
            lines.append(
                f"Result: PASS (no confirmed failures; {candidates} FAIL "
                "candidate(s) need a confirmation run).")
        else:
            lines.append("Result: PASS (no FAIL candidates).")
    else:
        if args.confirmed:
            lines.append(
                f"Result: report only ({confirmed_failures} confirmed "
                f"failure(s); {candidates} FAIL candidate(s)).")
        else:
            lines.append(
                f"Result: report only ({candidates} FAIL candidate(s)).")
    lines.append("")
    return "\n".join(lines)


def write_confirm_suite(path, candidates):
    lines = [
        "# FAIL candidates from the first run, for the confirmation re-run.",
        "# Format: <sc_file> <case> <floor>",
    ]
    for sc, case, floor in candidates:
        lines.append(f"{sc} {case} {floor}")
    p = Path(path)
    if p.parent and not p.parent.exists():
        p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text("\n".join(lines) + "\n")


def main():
    default_suite = Path(__file__).resolve().parent / "ci_suite.txt"
    ap = argparse.ArgumentParser(
        description="Compare CI benchmark gate runs (ci.sh output).")
    ap.add_argument("runs_dir", help="directory with <side>.<sc>.r<round>.json")
    ap.add_argument("--suite", default=str(default_suite),
                    help="suite file (default: ci_suite.txt next to this script)")
    ap.add_argument("--summary", help="write the markdown report to this file")
    ap.add_argument("--confirm-out",
                    help="write FAIL candidates as a suite file for confirmation")
    ap.add_argument("--mode", choices=["report", "gate"], default="report")
    ap.add_argument("--confirmed", metavar="CONFIRM_RUNS_DIR",
                    help="confirmation runs directory; fail only if confirmed")
    args = ap.parse_args()

    try:
        runs_dir = Path(args.runs_dir)
        if not runs_dir.is_dir():
            raise GateError(f"runs directory not found: {runs_dir}")
        entries = parse_suite(args.suite)
        if not entries:
            raise GateError(f"suite is empty: {args.suite}")

        skipped = read_skipped(runs_dir)
        skipped_set = set(skipped)
        results = []
        for entry in entries:
            if entry[0] in skipped_set:
                continue
            results.append(analyze_entry(entry, runs_dir))

        candidates = [(r["sc"], r["case"], r["floor"])
                      for r in results if r["verdict"] == "FAIL"]
        if args.confirm_out:
            write_confirm_suite(args.confirm_out, candidates)

        confirm_results = {}
        skipped_confirm = []
        if args.confirmed:
            if candidates:
                confirm_dir = Path(args.confirmed)
                if not confirm_dir.is_dir():
                    raise GateError(
                        f"confirmation runs directory not found: {confirm_dir}")
                skipped_confirm = read_skipped(confirm_dir)
                skipped_confirm_set = set(skipped_confirm)
                for key in candidates:
                    if key[0] in skipped_confirm_set:
                        continue
                    try:
                        confirm_results[key] = analyze_entry(key, confirm_dir)
                    except GateError as e:
                        raise GateError(f"confirmation run: {e}") from e
            # else no candidates: nothing to confirm
        confirmed_failures = 0
        if args.confirmed:
            confirmed_failures = sum(
                1 for r in results
                if r["verdict"] == "FAIL"
                and confirm_results.get((r["sc"], r["case"], r["floor"]),
                                        {}).get("verdict") == "FAIL")

        md = render_summary(results, skipped, skipped_confirm, args,
                            confirm_results, confirmed_failures)
        sys.stdout.write(md)
        if args.summary:
            p = Path(args.summary)
            if p.parent and not p.parent.exists():
                p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(md)
        return 1 if args.mode == "gate" and confirmed_failures else 0
    except GateError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
