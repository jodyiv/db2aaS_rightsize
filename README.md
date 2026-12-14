# Db2 SaaS right-sizing collector

Samples CPU and memory from several Db2 SaaS instances (Standard and Enterprise) into one SQLite file. SQL views then produce P50, P95 and peak per instance, plus a sizing recommendation.

## Files
| File | Purpose |
|---|---|
| `config.example.json` | The 6 instances: provisioned size, host, and the names of the env vars holding credentials. Copy it to `config.json`. |
| `collector.py` | Connects to each instance in parallel and stores one sample row each. Run it every 5 to 15 minutes. |
| `schema.sql` | Tables, tier list, policy thresholds and the reporting views. Applied automatically. |
| `report.py` | Prints the sizing report. `--csv` exports it and `--detail <instance>` shows the percentiles per metric. |
| `demo_seed.py` | Synthetic data to try the report without Db2. |

## Setup
```bash
pip install -r requirements.txt            # ibm_db
cp config.example.json config.json         # edit hostnames, plan, vcpu, memory_gb
export DB2_USER_PROD_ORDERS=...  DB2_PASSWORD_PROD_ORDERS=...   # one pair per instance
python collector.py --config config.json
```
Cron example (every 10 min): `*/10 * * * * cd /opt/db2_rightsizing && ./run.sh`, where `run.sh` exports the credentials and calls `collector.py`. Hostname and port come from the instance's service credentials. The port is normally 50001 with SSL.

Exit code 1 means at least one instance or query failed. Details are in the `collect_errors` table.

## Report
```bash
python report.py --db rightsizing.db --csv sizing_report.csv
python report.py --db rightsizing.db --detail prod-orders
python demo_seed.py --db demo.db && python report.py --db demo.db     # try it with fake data
```

## How the numbers are calculated
- **CPU %**: The change in `MON_GET_DATABASE.TOTAL_CPU_TIME` between consecutive samples, divided by elapsed seconds and by provisioned vCPU. This is the average share of provisioned cores in use. It comes from `config.json`, not from what the host reports.
- **Memory %**: The sum of `MON_GET_MEMORY_SET.MEMORY_SET_COMMITTED` over all memory sets, divided by provisioned GB. Db2 fills the memory it gets, so memory alone rarely justifies a downsize.
- **Buffer pool hit %**: 1 minus physical reads over logical reads (data, index, XDA, column-organized), taken from deltas.
- **Counter resets**: A negative delta (restart or scaling event) is dropped for that interval. Gaps longer than `max_gap_s` are dropped too.
- **Percentiles**: Nearest rank over all valid intervals in the window.

## Recommendation rules (editable in `sizing_policy`)
| Result | Rule (defaults) |
|---|---|
| INSUFFICIENT DATA | Less than 14 days of samples. |
| UPSIZE | CPU P95 ≥ 80%, or memory P95 ≥ 90% with a P50 buffer pool hit below 90%. Target is the next tier up. |
| DOWNSIZE | The projected load at the next tier down is within limits: CPU P95 ≤ 65%, peak ≤ 90%, memory P95 ≤ 80%. Projection is linear (`util × current_vCPU / lower_vCPU`). One tier at a time. |
| HOLD | Anything else. |
| Pause candidate | At least 50% of intervals below 2% CPU. This is a separate flag. |

The analysis window is 28 days. Change a threshold with, for example, `UPDATE sizing_policy SET down_cpu_p95 = 60;`. Changes persist, because the view definitions are rebuilt but the policy row isn't overwritten.

## Caveats
- The collector has been tested against a stub driver only, not a live Db2 SaaS instance. Run it once with `-v` against one instance first. If a query fails (for example, a function isn't granted to the user), the stage name and message appear in `collect_errors`. Each query runs separately, so the others still store their columns.
- The user needs the monitoring privileges for `MON_GET_*` (for example `EXECUTE` on the routines and `DATAACCESS` or `WLMADM`, depending on the setup) and for `ENV_GET_SYSTEM_RESOURCES`.
- The tier list in the `tiers` table is taken from the Db2 SaaS scaling docs. Update it if IBM changes the steps.
- The thresholds are starting points. Resizing causes an outage of up to about 20 minutes. Review the results against month-end and other peak periods before acting.
- The percentages are based on the sampling interval. A 15-minute average hides short bursts, so use a 5-minute interval on latency-sensitive production instances.
- Reserved Instance terms keep billing while paused, and Pause and Resume isn't supported with DR configured.
# db2aaS_rightsize
