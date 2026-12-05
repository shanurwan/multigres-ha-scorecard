# A postmaster crash and failover that the Shard status does not show

Drill `primary-postgres-crash`: SIGKILL to the primary's postmaster, with the pod, its containers and the node left running. Two runs on build `f61f1370`, the second with the operator's own [observer](https://github.com/multigres/multigres-operator/tree/main/tools/observer) running at its default 10 s cycle, built from the same operator commit.

## What the client saw

| Run | Primary | Write gap | Acknowledged inserts | Lost | WAL archived after a forced switch |
|---|---|---|---|---|---|
| [1](../results/runs/20261205T111540Z_f61f1370/primary-postgres-crash-1/) | z3 → z1 | 6.2 s | 14,193 | 0 | 0.8 s |
| [2](../results/runs/20261205T115259Z_f61f1370/primary-postgres-crash-1/) | z2 → z1 | 4.5 s | 13,898 | 0 | 1.5 s |

In run 2 the WAL archive in the backup repository was contiguous across all 4 timelines, with every `.history` file present, and no two Postgres instances were out of recovery in the same once-a-second sample.

## What the Shard status showed

Nothing. The Shard was `Healthy` with all three pooler pods Ready in every sample taken once a second from the fault to the end of the drill: 126 of 126 in run 1, 104 of 104 in run 2 ([shard.log](../results/runs/20261205T115259Z_f61f1370/primary-postgres-crash-1/shard.log)). The pod keeps running and stays Ready while pgctld restarts Postgres, so nothing changes at the Kubernetes level.

The scorecard therefore records `time_to_healthy_s` = 0 for this drill. That means the status never changed, not that nothing happened.

## What the observer showed

The observer did see it. Its first cycle after the crash, 10 s in, reported 14 data-plane log findings at error level (failed heartbeats, `pg_ctl stop failed`, a primary demotion) and 4 replication findings. The replication findings then repeated in every cycle until the drill ended, 139 s after the crash ([observer.json](../results/runs/20261205T115259Z_f61f1370/primary-postgres-crash-1/observer.json)).

So for this failure the observer's findings are the signal, together with the client's write gap. An alert on the Shard phase or pod readiness alone stays quiet.

## Open questions

- Why the replication findings persist for the rest of the drill while the client writes normally. The nightly repeats record this per run before anything is concluded from it.
