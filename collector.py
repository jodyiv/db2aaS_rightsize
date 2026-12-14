#!/usr/bin/env python3
"""Collect CPU / memory samples from several Db2 SaaS instances into one SQLite repository.

Run it on a schedule (cron, Code Engine job, ...) every 5-15 minutes:

    python collector.py --config config.json

Credentials are read from the environment variables named in the config
(user_env / password_env), never from the config file.
"""
import argparse
import json
import logging
import os
import sys
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone

from store import connect

log = logging.getLogger("collector")

# Each query is run separately so one failing query does not lose the others.
Q_SYSTEM = """
SELECT CPU_TOTAL, MEMORY_TOTAL, CPU_LOAD_SHORT
FROM TABLE(SYSPROC.ENV_GET_SYSTEM_RESOURCES()) AS T
FETCH FIRST 1 ROW ONLY
"""

# Summed over all active members. Counters are cumulative since database activation.
Q_DATABASE = """
SELECT SUM(TOTAL_CPU_TIME), SUM(TOTAL_RQST_TIME), SUM(TOTAL_WAIT_TIME),
       SUM(POOL_DATA_L_READS + POOL_INDEX_L_READS + POOL_XDA_L_READS + POOL_COL_L_READS),
       SUM(POOL_DATA_P_READS + POOL_INDEX_P_READS + POOL_XDA_P_READS + POOL_COL_P_READS),
       MAX(APPLS_CUR_CONS)
FROM TABLE(MON_GET_DATABASE(-2)) AS T
"""

# All instance- and database-level memory sets, all members.
Q_MEMORY = """
SELECT SUM(MEMORY_SET_COMMITTED), SUM(MEMORY_SET_USED)
FROM TABLE(MON_GET_MEMORY_SET(NULL, CURRENT SERVER, -2)) AS T
"""


def load_config(path):
    with open(path) as fh:
        cfg = json.load(fh)
    names = [i["name"] for i in cfg["instances"]]
    if len(names) != len(set(names)):
        raise SystemExit("config: instance names must be unique")
    return cfg


def conn_string(inst):
    user = os.environ.get(inst["user_env"])
    pwd = os.environ.get(inst["password_env"])
    if not user or not pwd:
        raise RuntimeError("env vars %s / %s are not set" % (inst["user_env"], inst["password_env"]))
    return (
        "DATABASE=%s;HOSTNAME=%s;PORT=%s;PROTOCOL=TCPIP;UID=%s;PWD=%s;"
        "SECURITY=SSL;CONNECTTIMEOUT=30;" % (
            inst.get("database", "BLUDB"), inst["hostname"], inst.get("port", 50001), user, pwd)
    )


def num(v):
    """DECIMAL results arrive as Decimal: keep whole numbers as int, fractions as float."""
    if v is None:
        return None
    if isinstance(v, int):
        return v
    f = float(v)
    return int(f) if f.is_integer() else f


def fetch_one(cur, sql):
    cur.execute(sql)
    row = cur.fetchone()
    return tuple(num(v) for v in row) if row else (None,) * len(cur.description)


def sample_instance(inst):
    """Return (sample_dict, [(stage, message), ...]). Never raises."""
    errors = []
    try:
        import ibm_db_dbi
    except ImportError:
        return None, [("import", "ibm_db is not installed (pip install ibm_db)")]
    try:
        conn = ibm_db_dbi.connect(conn_string(inst), "", "")
    except Exception as exc:  # driver raises its own exception types
        return None, [("connect", str(exc).strip()[:500])]

    row = {}
    try:
        cur = conn.cursor()
        for stage, sql, cols in (
            ("system", Q_SYSTEM, ("host_cpu_total", "host_mem_total_mb", "cpu_load_short")),
            ("database", Q_DATABASE, ("cpu_time_us", "rqst_time_ms", "wait_time_ms",
                                      "logical_reads", "physical_reads", "connections")),
            ("memory", Q_MEMORY, ("mem_committed_kb", "mem_used_kb")),
        ):
            try:
                row.update(zip(cols, fetch_one(cur, sql)))
            except Exception as exc:
                errors.append((stage, str(exc).strip()[:500]))
    finally:
        try:
            conn.close()
        except Exception:
            pass
    return (row or None), errors


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", default="config.json")
    ap.add_argument("--only", help="comma-separated instance names to collect")
    ap.add_argument("--workers", type=int, default=6)
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")

    cfg = load_config(args.config)
    instances = cfg["instances"]
    if args.only:
        wanted = set(args.only.split(","))
        instances = [i for i in instances if i["name"] in wanted]
        if not instances:
            raise SystemExit("no instances match --only")

    db = connect(cfg.get("repository", "rightsizing.db"))
    for inst in instances:
        db.execute(
            "INSERT INTO instances (name, plan, vcpu, memory_gb, environment) VALUES (?,?,?,?,?) "
            "ON CONFLICT(name) DO UPDATE SET plan=excluded.plan, vcpu=excluded.vcpu, "
            "memory_gb=excluded.memory_gb, environment=excluded.environment",
            (inst["name"], inst["plan"], inst["vcpu"], inst["memory_gb"], inst.get("environment")))
    db.commit()

    ts = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        results = list(pool.map(sample_instance, instances))

    failed = 0
    for inst, (row, errors) in zip(instances, results):
        name = inst["name"]
        for stage, msg in errors:
            log.error("%s: %s failed: %s", name, stage, msg)
            db.execute("INSERT INTO collect_errors VALUES (?,?,?,?)", (name, ts, stage, msg))
        if row:
            cols = ["instance", "sample_ts"] + list(row)
            db.execute("INSERT OR REPLACE INTO samples (%s) VALUES (%s)" %
                       (",".join(cols), ",".join("?" * len(cols))), [name, ts] + list(row.values()))
            log.info("%s: sampled %d fields", name, len(row))
        if errors or not row:
            failed += 1
    db.commit()
    db.close()
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
