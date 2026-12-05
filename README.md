# multigres-ha-scorecard

Nightly failure drills against every Multigres operator `current` build. Each build gets a fresh three-zone cluster, a writer that records every acknowledged insert, and the same set of faults. Each run adds one row per drill to [`results/scorecard.csv`](results/scorecard.csv), and [the scorecard page](https://shanurwan.github.io/multigres-ha-scorecard/) shows each build next to the one before it.

What each row measures:

| Column | Meaning |
|---|---|
| `write_gap_s` | Longest stretch with no acknowledged insert |
| `lost_acked` | Inserts the client saw committed that are missing afterwards |
| `ambiguous` | Inserts that errored after being sent (may or may not exist) |
| `time_to_healthy_s` | From the fault until the Shard is `Healthy` with every pooler Ready, for good |
| `failover` | Whether a different zone held the primary afterwards |
| `archive_ok`, `archive_s` | After recovery, the primary switches WAL segment; was the finished segment archived, and how long did it take |

A run fails if any acknowledged insert is lost, the shard never becomes Healthy again, no primary answers afterwards, or the primary does not archive WAL within 60 s.

## Drills

| Drill | Fault |
|---|---|
| `primary-pod-delete` | Delete the primary's pooler pod (graceful shutdown) |
| `primary-postgres-crash` | SIGKILL the primary's postmaster; pod, containers and node stay up |
| `primary-sidecar-kill` | Stop the primary's pgctld/postgres sidecar container through the container runtime |
| `primary-node-kill` | Kill the Kind node holding the primary, bring it back after 90 s |

The writer runs 4 workers at 25 inserts/s each for 150 s through the multigateway; the fault lands 20 s in. `REPEAT` sets how many times each drill runs per build (default 2).

[Where the time goes when the primary's node dies](findings/node-kill-breakdown.md) breaks one node-kill run down second by second. [A postmaster crash and failover that the Shard status does not show](findings/postgres-crash-status.md) covers the postgres-crash drill.

## Setup

- Kind: one control plane (runs the writer, never faulted) and three workers labelled `z1`, `z2`, `z3`.
- Cluster: one shard, one pooler per zone, `MULTI_CELL_AT_LEAST_2`, filesystem backups on a directory shared by all three workers (Kind has no network storage).
- Operator: the `install.yaml` attached to the `current` release, checked against the commit in the release notes.

## Run it

Needs `kind`, `kubectl`, `docker`, `openssl`, `python3` and Go (to build the writer). The node-kill drill needs `fs.inotify.max_user_instances` of at least 512; with the usual default of 128, the restarted node's kube-proxy fails with "too many open files" and its Services stop working.

```sh
(cd tools/ackcheck && CGO_ENABLED=0 go build -o ackcheck .)
scorecard/run.sh                         # newest build, skipped if already scored
FORCE=1 scorecard/run.sh                 # score it again
DRILLS=primary-pod-delete REPEAT=1 scorecard/run.sh
```

`scorecard/nightly.sh` is the scheduled entry point: it runs `run.sh` inside a VM, copies the results back, and commits them.

Raw evidence for each build is kept in `results/runs/<started>_<build>/`: the install manifest, timeline, per-second shard samples and the writer's verify output.

The write checker is the one from [multigres-eks-drills](https://github.com/shanurwan/multigres-eks-drills). Independent project.
