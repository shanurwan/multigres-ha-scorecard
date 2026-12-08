# Timed-out heartbeat writes and connection slots

What a three-cell cluster does when both synchronous standbys become unreachable, on multigres [`8aea4ee`](https://github.com/multigres/multigres/commit/8aea4eec923e4fe471fe120499f4983f50af2fed) and on the head of [multigres#1691](https://github.com/multigres/multigres/pull/1691) ([`246f987`](https://github.com/multigres/multigres/commit/246f98746406938883bf440c5aa1a4245832ea2a)), which cancels a timed-out admin query on the server. `8aea4ee` is that PR's merge-base. These runs are separate diagnostics, not scorecard rows.

## Setup

- Operator `current` build `a1830a6` (main at the time). Only its default data-plane images (`MULTIGRES_IMAGE_*`) are swapped for images built from each commit, so both arms run the same operator and the same Postgres settings.
- The scorecard's [`cluster.yaml`](../scorecard/manifests/cluster.yaml) without the `durabilityPolicy` line, so the operator's default applies: `synchronous_standby_names = ANY 1 (...)`, `synchronous_commit = on`.
- PG 17.7, `max_connections = 60`, `superuser_reserved_connections = 3`, `wal_sender_timeout = 60s`, read from each run's primary ([`settings.txt`](sync-standby-slot-exhaustion/runs/base-1/settings.txt)).
- Fresh Kind cluster per run: one worker per cell, one pooler per cell.

## Fault and load

- After 60 s healthy, iptables DROP rules in the FORWARD chain of the standbys' Kind nodes cut all traffic to and from both standby pods. The pods stay Running and Ready. The rules are then removed.
- Merge-base runs held the partition about 130 s after the slots ran out (220 s in all). PR runs held it for 900 s.
- Writer: one insert at a time through the multigateway, 1 s apart, a new connection each time, 15 s limit.
- Probes every 10 s: log in, insert and read through the multigateway, plus a superuser login direct to the primary.
- A superuser session opened before the fault samples `pg_stat_activity` on the primary every 2 s. It holds one slot.

## Results

| | merge-base (2 runs) | PR head (3 runs) |
|---|---|---|
| Active heartbeat backends at 1 min / 3 min | 30 / 52–53 | 0–1 / 0–1 |
| Client backends reach 57 (non-superuser slots gone) | 88 s, 91 s | never (peak 13) |
| All 60 slots in use | 94 s, 97 s | never |
| Superuser login direct to the primary | `too many clients already` from 102 s | 89/89 ok in each run |
| Login and read through the multigateway | failing from 112 s (11/22 ok) | 89/89 ok in each run |
| Writer inserts completing while partitioned | none | none (in pr-2 and pr-3, one write started 4–5 s before heal and finished after it) |
| Shard status, primary, restarts | `Healthy`, same primary, none | same |
| After heal: SyncRep waits cleared / first good insert | 5.6 s, 4.2 s / 4.9 s, 4.0 s | 4.3 s, 6.2 s / 4.7 s, 5.8 s (pr-1 stopped before the heal: no heal, writer or log data) |

## One merge-base run (`base-1`), seconds after the partition

| s | What happens | Source |
|---|---|---|
| 1.5 | First heartbeat write times out (`context deadline exceeded`), then about one every 2 s | multipooler |
| 4.4 | Two or more heartbeat backends active: one waiting in `SyncRep`, the rest on a `transactionid` lock behind it | `primary-activity.psv` |
| 19.7 | multiorch reports `ShardStuck` (LeaderQuorumWritesStalled, no recruitment quorum); in the PR runs too, at about 20 s | multiorch |
| 88.4 | 57 client backends: only superuser slots left | `primary-activity.psv` |
| 94.4 | 60 client backends | `primary-activity.psv` |
| 101.6 | Superuser login to the primary: `FATAL: sorry, too many clients already` | `probes.psv` |
| 104.4 | The multipooler's own admin connections fail with `too many clients`: tablegroup checks, heartbeat, `pg_is_in_recovery`, replication stats | multipooler |
| 111.8 | Logins through the multigateway time out, then fail with `database is temporarily unavailable` | `probes.psv` |
| 220.8 | Rules removed | `timeline.txt` |
| +4.9 | First good insert | `writer.psv` |
| +5.6 | Both replication connections back, leaked backends gone | `primary-activity.psv` |

The leak rate is about one backend every 2 s, not one a second: the heartbeat write's timeout equals the 1 s interval ([`writer.go`](https://github.com/multigres/multigres/blob/246f98746406938883bf440c5aa1a4245832ea2a/go/services/multipooler/internal/heartbeat/writer.go#L113)), and the periodic runner schedules the next write only after the previous one returns ([`periodic_runner.go`](https://github.com/multigres/multigres/blob/246f98746406938883bf440c5aa1a4245832ea2a/go/tools/timer/periodic_runner.go#L350)). `base-1` logged 52 heartbeat timeouts in the first 104 s.

## Limits

- A partition, not stopped standbys. The PR's e2e test stops them, and runs without multiorch or a multigateway.
- Merge-base runs were held about 220 s, PR runs 900 s.
- Probes run every 10 s, so client-side times are ±10 s; the primary is sampled every 2 s.
- One Kind host. The primary was on cell az1 in `base-1`, `pr-1` and `pr-3`, and on az2 in `base-2` and `pr-2`. Results did not change with placement.

## Files

[`sync-standby-slot-exhaustion/`](sync-standby-slot-exhaustion/) holds the drill and the raw data. IPs are replaced with `<ip>`.

- `drill.sh <base|pr> <run>`: one run, from a fresh Kind cluster to teardown. It uses the scorecard's `lib.sh`, `kind.yaml` and `backup-volume.yaml`, and expects images `local/multigres:m13-<commit>` and `local/pgctld:m13-<commit>` built from the multigres repo's `Dockerfile` and `Dockerfile.pgctld`, plus the operator `current` release's `install.yaml` as `install-current.yaml`.
- `analyze.py <run dir>`: prints the numbers above from the raw files. `summary.txt` is its output for every run.
- `runs/<run>/`:
  - `primary-activity.psv`: the 2 s samples. `S` rows: time, client backends, active heartbeat backends, `SyncRep` waits, replication connections, `pg_stat_replication`, `synchronous_standby_names`. `B` rows: one per backend.
  - `probes.psv`, `writer.psv`: every client attempt with its result.
  - `status.psv`: Shard phase, pod roles and pod status through the run.
  - `timeline.txt`, `settings.txt`, `build.txt`.
  - `logs/`: multipooler, multiorch, multigateway and Postgres logs (not for pr-1).

Names starting `m13` (cluster, table, probe pod, image tags) are just this drill's label.
