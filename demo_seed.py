#!/usr/bin/env python3
"""Fill a repository with synthetic data so the SQL views and report can be tested without Db2.

    python demo_seed.py --db demo.db && python report.py --db demo.db

Six instances with deliberately different load profiles, 30 days at 15-minute intervals.
Includes one counter reset (restart) on prod-crm to exercise the negative-delta handling.
"""
import argparse
import math
import random
from datetime import datetime, timedelta, timezone

from store import connect

# name, env, plan, vcpu, mem_gb, avg cpu% of provisioned, mem% of provisioned, bp hit%, idle-at-night
PROFILES = [
    ("prod-orders",   "prod", "enterprise", 16, 64, 78, 70, 85, False),  # hot -> UPSIZE
    ("prod-dw",       "prod", "enterprise", 16, 64, 12, 35, 99, False),  # oversized -> DOWNSIZE
    ("prod-crm",      "prod", "standard",    8, 32, 38, 55, 98, False),  # fine -> HOLD
    ("uat-app",       "uat",  "enterprise",  8, 32,  3, 30, 99, True),   # idle -> DOWNSIZE + pause
    ("dev-sandbox",   "dev",  "standard",    4, 16,  2, 30, 99, True),   # idle -> DOWNSIZE + pause
    ("new-reporting", "prod", "standard",    2,  8, 30, 50, 97, False),  # 3 days of data
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--db", default="demo.db")
    args = ap.parse_args()
    random.seed(7)
    db = connect(args.db)
    db.execute("DELETE FROM samples")
    db.execute("DELETE FROM instances")
    end = datetime.now(timezone.utc).replace(second=0, microsecond=0)
    step = 15 * 60

    for name, env, plan, vcpu, mem, cpu_avg, mem_pct, bp_hit, nightly_idle in PROFILES:
        db.execute("INSERT INTO instances VALUES (?,?,?,?,?)", (name, plan, vcpu, mem, env))
        days = 3 if name == "new-reporting" else 30
        n = days * 24 * 4
        cpu_us = rqst = wait = lreads = preads = 0
        for k in range(n, 0, -1):
            t = end - timedelta(seconds=k * step)
            hour = t.hour + t.minute / 60
            diurnal = 0.5 + 0.5 * math.sin((hour - 8) / 24 * 2 * math.pi)  # peak mid-afternoon
            if nightly_idle and (hour < 7 or hour > 19):
                util = random.uniform(0, 0.8)
            else:
                util = max(0.0, cpu_avg * (0.4 + 1.2 * diurnal) * random.uniform(0.7, 1.3))
                if random.random() < 0.01:
                    util *= 1.8  # occasional spike
            util = min(util, 100.0)
            cpu_us += int(util / 100 * vcpu * step * 1e6)
            rqst += int(util / 100 * vcpu * step * 1000 * 1.6)
            wait += int(util / 100 * vcpu * step * 1000 * 0.4)
            lr = int(util * 5e4 + 1000)
            lreads += lr
            preads += int(lr * (1 - bp_hit / 100.0))
            if name == "prod-crm" and k == 1000:  # restart: counters reset
                cpu_us = rqst = wait = lreads = preads = 0
            committed = int(mem * 1048576 * mem_pct / 100 * random.uniform(0.97, 1.03))
            db.execute(
                "INSERT INTO samples VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (name, t.strftime("%Y-%m-%d %H:%M:%S"), vcpu, mem * 1024, util / 100 * vcpu,
                 cpu_us, rqst, wait, lreads, preads, random.randint(5, 80), committed, int(committed * 0.95)))
    db.commit()
    print("seeded %s" % args.db)


if __name__ == "__main__":
    main()
