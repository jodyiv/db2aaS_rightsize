#!/usr/bin/env python3
"""Print (and optionally export) the per-instance sizing report from the repository.

    python report.py --db rightsizing.db
    python report.py --db rightsizing.db --csv sizing_report.csv
    python report.py --db rightsizing.db --detail prod-orders   # P05/P50/P95/max per metric
"""
import argparse
import csv

from store import connect

COLUMNS = [
    ("instance", "Instance"), ("environment", "Env"), ("plan", "Plan"),
    ("vcpu", "vCPU"), ("memory_gb", "GB"),
    ("cpu_p50", "CPU P50"), ("cpu_p95", "CPU P95"), ("cpu_peak", "CPU peak"),
    ("mem_p50", "Mem P50"), ("mem_p95", "Mem P95"), ("mem_peak", "Mem peak"),
    ("bp_hit_p50", "BP hit"), ("idle_pct", "Idle%"), ("days_covered", "Days"),
    ("recommendation", "Recommendation"), ("target_tier", "Target"),
    ("pause_candidate", "Pause?"),
]


def fmt(v):
    return "" if v is None else str(v)


def print_table(rows, cols):
    widths = [max(len(h), *(len(fmt(r[k])) for r in rows)) if rows else len(h) for k, h in cols]
    line = "  ".join(h.ljust(w) for (k, h), w in zip(cols, widths))
    print(line)
    print("  ".join("-" * w for w in widths))
    for r in rows:
        print("  ".join(fmt(r[k]).ljust(w) for (k, h), w in zip(cols, widths)))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--db", default="rightsizing.db")
    ap.add_argument("--csv", help="also write the full report (incl. rationale) to this CSV file")
    ap.add_argument("--detail", help="show percentile detail for one instance")
    args = ap.parse_args()

    db = connect(args.db)
    rows = db.execute("SELECT * FROM v_sizing_report ORDER BY environment, instance").fetchall()
    print("CPU / Mem values are % of provisioned vCPU / memory. Mem = Db2 memory sets committed.\n")
    print_table(rows, COLUMNS)
    print()
    for r in rows:
        print("%-16s %s" % (r["instance"], r["rationale"]))

    if args.detail:
        print("\nDetail for %s" % args.detail)
        d = db.execute(
            "SELECT metric, n_samples, ROUND(avg_v,1) avg, ROUND(min_v,1) min, ROUND(p05,1) p05, "
            "ROUND(p50,1) p50, ROUND(p95,1) p95, ROUND(max_v,1) max FROM v_metric_stats "
            "WHERE instance = ? ORDER BY metric", (args.detail,)).fetchall()
        print_table(d, [(k, k) for k in d[0].keys()] if d else [])

    err = db.execute("SELECT COUNT(*) FROM collect_errors WHERE error_ts >= datetime('now','-1 day')").fetchone()[0]
    if err:
        print("\nWARNING: %d collection errors in the last 24h (table collect_errors)." % err)

    if args.csv:
        with open(args.csv, "w", newline="") as fh:
            w = csv.writer(fh)
            w.writerow(rows[0].keys() if rows else [])
            w.writerows([tuple(r) for r in rows])
        print("\nWrote %s" % args.csv)


if __name__ == "__main__":
    main()
