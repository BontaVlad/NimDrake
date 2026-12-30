"""Rank NimDrake cases by the gap to their floor.

usage: python3 rank.py <results dir>   (files <sc_file>.r<round>.json)

For each case: median of the per-round Criterion slopes, and the spread
(max - min) / median across rounds. Gap = median(nim) - median(floor).
"""
import json, statistics, sys
from pathlib import Path

files = ["sc_connect", "sc_execute", "sc_fetch", "sc_append", "sc_stream",
         "sc_files", "sc_register", "sc_dsl", "sc_export", "sc_nested",
         "sc_udf", "sc_misc"]
# Floors whose name is not <case> with _nim replaced by _raw.
special = {
    "bind_numbered_nim": "one_raw", "bind_named_nim": "one_raw",
    "bind_object_nim": "one_raw", "bind_option_nim": "one_raw",
    "append_seq_nim": "append_chunk_raw", "append_iter_nim": "append_chunk_raw",
    "append_callback_nim": "append_chunk_raw",
    "appender_manual_nim": "appender_rows_raw",
    "register_seq_nim": "append_raw", "scan_seq_nim": "scan_table",
    "scan_qresult_nim": "scan_customer", "scan_source_nim": "scan_range",
    "tocsv_page_nim": "copy_csv_page", "tojson_page_nim": "copy_json_page",
    "tocsv_customer_nim": "copy_csv_customer",
    "tojson_customer_nim": "copy_json_customer",
    "tojsonstr_page_nim": "copy_json_page",
    "tojsonstr_customer_nim": "copy_json_customer",
    "scalar_row_nim": "scalar_raw", "scalar_columns_nim": "scalar_raw",
    "table_fn_nim": "table_fn_range", "agg_nim": "agg_builtin",
    "agg_group_nim": "agg_group_builtin", "profiling_nim": "plain_nim",
    "replacement_scan_nim": "replacement_direct", "cast_nim": "cast_builtin",
}
no_floor = {"show_page_nim", "dollar_page_nim", "show_customer_nim",
            "dollar_customer_nim", "plain_nim"}

def main():
    d = Path(sys.argv[1])
    rows = []
    for f in files:
        per = {}
        for p in sorted(d.glob(f"{f}.r*.json")):
            for c in json.loads(p.read_text()):
                per.setdefault(c["label"], []).append(c["slope_ns"])
        med = {k: statistics.median(v) for k, v in per.items()}
        spread = {k: (max(v) - min(v)) / statistics.median(v) for k, v in per.items()}
        for label in per:
            is_nim = label.endswith("_nim") or label.endswith("_dsl")
            if not is_nim or label in no_floor:
                continue
            floor = special.get(label,
                label[:-4] + ("_sql" if label.endswith("_dsl") else "_raw"))
            if floor not in med:
                print("no floor for", f, label, file=sys.stderr)
                continue
            gap = med[label] - med[floor]
            rows.append((f, label, floor, med[label], med[floor], gap,
                         med[label] / med[floor], spread[label], spread[floor],
                         len(per[label])))

    def t(ns):
        return (f"{ns/1e6:.2f} ms" if abs(ns) >= 1e6 else
                f"{ns/1e3:.1f} us" if abs(ns) >= 1e3 else f"{ns:.0f} ns")

    print("| # | file | case | NimDrake | floor | gap | ratio | spread nim/floor | rounds |")
    print("|---|---|---|---|---|---|---|---|---|")
    for i, r in enumerate(sorted(rows, key=lambda r: -r[6]), 1):
        f, label, floor, a, b, gap, ratio, sa, sb, n = r
        print(f"| {i} | {f} | `{label}` vs `{floor}` | {t(a)} | {t(b)} | {t(gap)} "
              f"| {ratio:.2f}x | {sa*100:.0f}% / {sb*100:.0f}% | {n} |")


if __name__ == "__main__":
    main()
