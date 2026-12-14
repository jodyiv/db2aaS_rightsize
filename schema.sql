-- Central repository for Db2 SaaS right-sizing data (SQLite >= 3.25, needs window functions).
-- Applied on every connect by store.py. Tables are created once; views are rebuilt each time.

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

-- Provisioned size of each instance. Loaded from config.json by the collector.
-- CPU % and memory % are computed against THESE values, not against what the
-- instance reports as host CPU/memory (a multitenant host may report more).
CREATE TABLE IF NOT EXISTS instances (
  name        TEXT PRIMARY KEY,
  plan        TEXT NOT NULL,          -- 'standard' | 'enterprise'
  vcpu        INTEGER NOT NULL,
  memory_gb   INTEGER NOT NULL,
  environment TEXT
);

-- One row per collection run per instance. Counters (*_us, *_ms, *_reads) are
-- cumulative since database activation, so the views work on deltas.
CREATE TABLE IF NOT EXISTS samples (
  instance          TEXT NOT NULL REFERENCES instances(name),
  sample_ts         TEXT NOT NULL,    -- UTC 'YYYY-MM-DD HH:MM:SS'
  host_cpu_total    INTEGER,          -- ENV_GET_SYSTEM_RESOURCES.CPU_TOTAL
  host_mem_total_mb INTEGER,          -- ENV_GET_SYSTEM_RESOURCES.MEMORY_TOTAL
  cpu_load_short    REAL,             -- ENV_GET_SYSTEM_RESOURCES.CPU_LOAD_SHORT (load average)
  cpu_time_us       INTEGER,          -- MON_GET_DATABASE.TOTAL_CPU_TIME (microseconds)
  rqst_time_ms      INTEGER,          -- MON_GET_DATABASE.TOTAL_RQST_TIME
  wait_time_ms      INTEGER,          -- MON_GET_DATABASE.TOTAL_WAIT_TIME
  logical_reads     INTEGER,          -- data+index+xda+col logical reads
  physical_reads    INTEGER,          -- data+index+xda+col physical reads
  connections       INTEGER,          -- MON_GET_DATABASE.APPLS_CUR_CONS
  mem_committed_kb  INTEGER,          -- SUM(MON_GET_MEMORY_SET.MEMORY_SET_COMMITTED), all sets
  mem_used_kb       INTEGER,          -- SUM(MON_GET_MEMORY_SET.MEMORY_SET_USED), all sets
  PRIMARY KEY (instance, sample_ts)
);

CREATE TABLE IF NOT EXISTS collect_errors (
  instance TEXT NOT NULL,
  error_ts TEXT NOT NULL,
  stage    TEXT NOT NULL,
  message  TEXT
);

-- Scaling steps documented for Db2 SaaS. Edit if IBM changes them.
CREATE TABLE IF NOT EXISTS tiers (
  plan      TEXT NOT NULL,
  vcpu      INTEGER NOT NULL,
  memory_gb INTEGER NOT NULL,
  PRIMARY KEY (plan, vcpu)
);
INSERT OR REPLACE INTO tiers (plan, vcpu, memory_gb) VALUES
  ('standard', 2, 8), ('standard', 4, 16), ('standard', 8, 32), ('standard', 16, 64),
  ('enterprise', 4, 16), ('enterprise', 8, 32), ('enterprise', 16, 64),
  ('enterprise', 32, 128), ('enterprise', 56, 242);

-- Single-row policy. Edit values with UPDATE sizing_policy SET ...; they are kept across runs.
CREATE TABLE IF NOT EXISTS sizing_policy (
  id             INTEGER PRIMARY KEY CHECK (id = 1),
  window_days    INTEGER NOT NULL,  -- analysis window
  min_days       INTEGER NOT NULL,  -- below this coverage -> INSUFFICIENT DATA
  max_gap_s      INTEGER NOT NULL,  -- ignore intervals longer than this (missed collections)
  down_cpu_p95   REAL NOT NULL,     -- downsize only if PROJECTED P95 CPU% at next tier is <= this
  down_cpu_peak  REAL NOT NULL,     -- ... and projected peak CPU% is <= this
  down_mem_p95   REAL NOT NULL,     -- ... and projected P95 memory% is <= this
  up_cpu_p95     REAL NOT NULL,     -- upsize if P95 CPU% >= this
  up_mem_p95     REAL NOT NULL,     -- upsize if P95 memory% >= this AND buffer pool hit P50 < up_bp_hit_p50
  up_bp_hit_p50  REAL NOT NULL,
  idle_cpu_pct   REAL NOT NULL,     -- an interval below this CPU% counts as idle
  idle_share_pct REAL NOT NULL      -- >= this % idle intervals -> pause/resume candidate
);
INSERT OR IGNORE INTO sizing_policy VALUES (1, 28, 14, 3600, 65, 90, 80, 80, 90, 90, 2, 50);

-- ---------------------------------------------------------------------------
-- Views (dropped in reverse dependency order, then recreated)
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS v_sizing_report;
DROP VIEW IF EXISTS v_metric_stats;
DROP VIEW IF EXISTS v_metric_values;
DROP VIEW IF EXISTS v_intervals;

-- Turns cumulative counters into per-interval utilization.
-- A negative delta means the counters were reset (restart / scaling event); those
-- metrics are NULL for that interval. Gaps longer than max_gap_s are dropped.
CREATE VIEW v_intervals AS
WITH pol AS (SELECT * FROM sizing_policy WHERE id = 1),
lagged AS (
  SELECT s.instance, s.sample_ts, s.mem_committed_kb,
         s.cpu_time_us, s.rqst_time_ms, s.wait_time_ms, s.logical_reads, s.physical_reads,
         LAG(s.sample_ts)       OVER (PARTITION BY s.instance ORDER BY s.sample_ts) AS prev_ts,
         LAG(s.cpu_time_us)     OVER (PARTITION BY s.instance ORDER BY s.sample_ts) AS prev_cpu_us,
         LAG(s.rqst_time_ms)    OVER (PARTITION BY s.instance ORDER BY s.sample_ts) AS prev_rqst_ms,
         LAG(s.wait_time_ms)    OVER (PARTITION BY s.instance ORDER BY s.sample_ts) AS prev_wait_ms,
         LAG(s.logical_reads)   OVER (PARTITION BY s.instance ORDER BY s.sample_ts) AS prev_lreads,
         LAG(s.physical_reads)  OVER (PARTITION BY s.instance ORDER BY s.sample_ts) AS prev_preads
  FROM samples s
),
delta AS (
  SELECT l.instance, l.sample_ts, l.mem_committed_kb,
         (julianday(l.sample_ts) - julianday(l.prev_ts)) * 86400.0 AS elapsed_s,
         l.cpu_time_us    - l.prev_cpu_us   AS d_cpu_us,
         l.rqst_time_ms   - l.prev_rqst_ms  AS d_rqst_ms,
         l.wait_time_ms   - l.prev_wait_ms  AS d_wait_ms,
         l.logical_reads  - l.prev_lreads   AS d_lreads,
         l.physical_reads - l.prev_preads   AS d_preads
  FROM lagged l
)
SELECT d.instance, d.sample_ts, d.elapsed_s,
       -- average cores busy during the interval, as % of provisioned vCPU
       CASE WHEN d.d_cpu_us >= 0
            THEN d.d_cpu_us / 1000000.0 / d.elapsed_s / i.vcpu * 100.0 END AS cpu_util_pct,
       -- Db2 memory sets committed, as % of provisioned memory (KB per GB = 1048576)
       100.0 * d.mem_committed_kb / (i.memory_gb * 1048576.0) AS mem_util_pct,
       CASE WHEN d.d_lreads > 0 AND d.d_preads >= 0
            THEN MAX(0.0, 100.0 * (1.0 - d.d_preads * 1.0 / d.d_lreads)) END AS bp_hit_pct,
       CASE WHEN d.d_rqst_ms > 0 AND d.d_wait_ms >= 0
            THEN 100.0 * d.d_wait_ms / d.d_rqst_ms END AS wait_pct
FROM delta d
JOIN instances i ON i.name = d.instance
CROSS JOIN pol
WHERE d.elapsed_s > 0
  AND d.elapsed_s <= pol.max_gap_s
  AND d.sample_ts >= datetime('now', '-' || pol.window_days || ' days');

CREATE VIEW v_metric_values AS
SELECT instance, 'cpu_util_pct' AS metric, cpu_util_pct AS value FROM v_intervals WHERE cpu_util_pct IS NOT NULL
UNION ALL
SELECT instance, 'mem_util_pct', mem_util_pct FROM v_intervals WHERE mem_util_pct IS NOT NULL
UNION ALL
SELECT instance, 'bp_hit_pct', bp_hit_pct FROM v_intervals WHERE bp_hit_pct IS NOT NULL
UNION ALL
SELECT instance, 'wait_pct', wait_pct FROM v_intervals WHERE wait_pct IS NOT NULL;

-- Nearest-rank percentiles per instance and metric: the smallest value whose rank
-- is >= ceil(p * n). (n*p+99)/100 is integer ceil(n*p/100).
CREATE VIEW v_metric_stats AS
WITH ranked AS (
  SELECT instance, metric, value,
         ROW_NUMBER() OVER (PARTITION BY instance, metric ORDER BY value) AS rn,
         COUNT(*)     OVER (PARTITION BY instance, metric)                AS cnt
  FROM v_metric_values
)
SELECT instance, metric,
       MAX(cnt) AS n_samples,
       AVG(value) AS avg_v,
       MIN(value) AS min_v,
       MIN(CASE WHEN rn >= (cnt *  5 + 99) / 100 THEN value END) AS p05,
       MIN(CASE WHEN rn >= (cnt * 50 + 99) / 100 THEN value END) AS p50,
       MIN(CASE WHEN rn >= (cnt * 95 + 99) / 100 THEN value END) AS p95,
       MAX(value) AS max_v
FROM ranked
GROUP BY instance, metric;

-- One row per instance with P50 / P95 / peak and a sizing recommendation.
-- Downsizing is evaluated one tier at a time: utilization is scaled by
-- (current / lower tier) and tested against the policy limits. Memory is
-- committed Db2 memory, which tends to fill what it is given, so the memory
-- test is conservative.
CREATE VIEW v_sizing_report AS
WITH pol AS (SELECT * FROM sizing_policy WHERE id = 1),
cpu AS (SELECT instance, n_samples, p50, p95, max_v FROM v_metric_stats WHERE metric = 'cpu_util_pct'),
mem AS (SELECT instance, p50, p95, max_v FROM v_metric_stats WHERE metric = 'mem_util_pct'),
bp  AS (SELECT instance, p50 FROM v_metric_stats WHERE metric = 'bp_hit_pct'),
wt  AS (SELECT instance, p95 FROM v_metric_stats WHERE metric = 'wait_pct'),
cov AS (
  SELECT instance,
         julianday(MAX(sample_ts)) - julianday(MIN(sample_ts)) AS days_covered,
         100.0 * SUM(CASE WHEN cpu_util_pct < (SELECT idle_cpu_pct FROM pol) THEN 1 ELSE 0 END)
               / NULLIF(COUNT(cpu_util_pct), 0) AS idle_pct
  FROM v_intervals
  GROUP BY instance
),
cur AS (
  SELECT i.name AS instance, i.plan, i.environment, i.vcpu, i.memory_gb,
         lo.vcpu AS lo_vcpu, lo.memory_gb AS lo_mem_gb,
         hi.vcpu AS hi_vcpu, hi.memory_gb AS hi_mem_gb
  FROM instances i
  LEFT JOIN tiers lo ON lo.plan = i.plan
       AND lo.vcpu = (SELECT MAX(t.vcpu) FROM tiers t WHERE t.plan = i.plan AND t.vcpu < i.vcpu)
  LEFT JOIN tiers hi ON hi.plan = i.plan
       AND hi.vcpu = (SELECT MIN(t.vcpu) FROM tiers t WHERE t.plan = i.plan AND t.vcpu > i.vcpu)
),
m AS (
  SELECT cur.*,
         cpu.p50 AS cpu_p50, cpu.p95 AS cpu_p95, cpu.max_v AS cpu_peak,
         mem.p50 AS mem_p50, mem.p95 AS mem_p95, mem.max_v AS mem_peak,
         bp.p50  AS bp_hit_p50, wt.p95 AS wait_p95,
         cov.days_covered, cov.idle_pct,
         cpu.p95   * cur.vcpu      / cur.lo_vcpu   AS proj_cpu_p95,
         cpu.max_v * cur.vcpu      / cur.lo_vcpu   AS proj_cpu_peak,
         mem.p95   * cur.memory_gb / cur.lo_mem_gb AS proj_mem_p95
  FROM cur
  LEFT JOIN cpu ON cpu.instance = cur.instance
  LEFT JOIN mem ON mem.instance = cur.instance
  LEFT JOIN bp  ON bp.instance  = cur.instance
  LEFT JOIN wt  ON wt.instance  = cur.instance
  LEFT JOIN cov ON cov.instance = cur.instance
),
r AS (
  SELECT m.*,
         CASE
           WHEN m.cpu_p95 IS NULL OR m.days_covered IS NULL OR m.days_covered < pol.min_days
                THEN 'INSUFFICIENT DATA'
           WHEN m.cpu_p95 >= pol.up_cpu_p95
                OR (m.mem_p95 >= pol.up_mem_p95 AND COALESCE(m.bp_hit_p50, 100) < pol.up_bp_hit_p50)
                THEN 'UPSIZE'
           WHEN m.lo_vcpu IS NOT NULL
                AND m.proj_cpu_p95  <= pol.down_cpu_p95
                AND m.proj_cpu_peak <= pol.down_cpu_peak
                AND m.proj_mem_p95  <= pol.down_mem_p95
                THEN 'DOWNSIZE'
           ELSE 'HOLD'
         END AS recommendation
  FROM m CROSS JOIN pol
)
SELECT r.instance, r.environment, r.plan, r.vcpu, r.memory_gb,
       ROUND(r.cpu_p50, 1) AS cpu_p50, ROUND(r.cpu_p95, 1) AS cpu_p95, ROUND(r.cpu_peak, 1) AS cpu_peak,
       ROUND(r.mem_p50, 1) AS mem_p50, ROUND(r.mem_p95, 1) AS mem_p95, ROUND(r.mem_peak, 1) AS mem_peak,
       ROUND(r.bp_hit_p50, 1) AS bp_hit_p50, ROUND(r.wait_p95, 1) AS wait_p95,
       ROUND(r.idle_pct, 0) AS idle_pct,
       ROUND(r.days_covered, 1) AS days_covered,
       r.recommendation,
       CASE r.recommendation
         WHEN 'DOWNSIZE' THEN r.lo_vcpu || ' vCPU / ' || r.lo_mem_gb || ' GB'
         WHEN 'UPSIZE'   THEN COALESCE(r.hi_vcpu || ' vCPU / ' || r.hi_mem_gb || ' GB', 'max tier - review workload')
         ELSE r.vcpu || ' vCPU / ' || r.memory_gb || ' GB'
       END AS target_tier,
       CASE WHEN r.idle_pct >= pol.idle_share_pct THEN 'YES' ELSE 'NO' END AS pause_candidate,
       CASE r.recommendation
         WHEN 'INSUFFICIENT DATA' THEN
           printf('%.1f days of data, need %d', COALESCE(r.days_covered, 0), pol.min_days)
         WHEN 'UPSIZE' THEN
           printf('CPU P95 %.0f%% (limit %.0f%%), memory P95 %.0f%%, buffer pool hit P50 %.0f%%',
                  r.cpu_p95, pol.up_cpu_p95, COALESCE(r.mem_p95, 0), COALESCE(r.bp_hit_p50, 0))
         WHEN 'DOWNSIZE' THEN
           printf('At %d vCPU: projected CPU P95 %.0f%%, peak %.0f%%, memory P95 %.0f%%',
                  r.lo_vcpu, r.proj_cpu_p95, r.proj_cpu_peak, r.proj_mem_p95)
         ELSE
           CASE WHEN r.lo_vcpu IS NULL
                THEN printf('Already at smallest tier; CPU P95 %.0f%%', r.cpu_p95)
                ELSE printf('Next tier down would give CPU P95 %.0f%%, peak %.0f%%, memory P95 %s',
                            r.proj_cpu_p95, r.proj_cpu_peak,
                            COALESCE(printf('%.0f%%', r.proj_mem_p95), 'n/a'))
           END
       END AS rationale
FROM r CROSS JOIN pol;
