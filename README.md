# multigres-ha-scorecard

Every night, the newest Multigres operator `current` build goes through failover drills on a fresh three-zone cluster, under continuous writes, and is checked against three of the criteria in the dev-cluster qualification of [multigres-operator#876](https://github.com/multigres/multigres-operator/pull/876): no acknowledged write lost, the WAL archive contiguous with every timeline history file present, and never two primaries. The operator's own [observer](https://github.com/multigres/multigres-operator/tree/main/tools/observer) runs during every drill, and an upgrade from the previous scored build and a rollback to it run under the same writer. That qualification covers more than this (backup restores, standby backups, Lite clusters, arm64 on EKS); these are the checks that can run unattended on Kind.

Each run adds one row per drill to [`results/scorecard.csv`](results/scorecard.csv), and [the scorecard page](https://shanurwan.github.io/multigres-ha-scorecard/) shows each build next to the one before it.

## What each row checks

| Column | Meaning |
|---|---|
| `lost_acked` | Inserts the client saw committed that are missing afterwards |
| `write_gap_s` | Longest stretch with no acknowledged insert |
| `ambiguous` | Inserts that errored after being sent (may or may not exist) |
| `failover` | Whether a different zone held the primary afterwards |
| `two_primaries_s` | Seconds in which more than one Postgres reported it was not in recovery (each pod sampled about every 2 s, so a shorter overlap can be missed; Postgres-level, so a pod counted here may still be fenced from writes) |
| `roles_stale_s` | Seconds after the fault in which one Postgres was primary but the Shard's `status.podRoles` named a different pod, or none, as PRIMARY (sampled about every 2 s) |
| `archive_ok`, `archive_s` | After recovery, the primary switches WAL segment; was the finished segment archived, and how long did it take |
| `archive_contiguous`, `archive_timelines` | In the backup repository, by file name: segments without gaps on every timeline, each timeline's `.history` file present, each timeline starting where its parent ended |
| `time_to_healthy_s` | From the fault until the Shard is `Healthy` with every pooler Ready, for good |
| `observer_errors`, `observer_first_s`, `observer_pre` | What the operator's own [observer](https://github.com/multigres/multigres-operator/tree/main/tools/observer) reported at its default 10 s cycle: new error or fatal findings during the drill, seconds until the first, and findings already present before the fault |

A run fails if an acknowledged insert is lost, the shard never becomes Healthy again, no primary answers afterwards, or WAL is not archived within 60 s or not contiguous. "Never Healthy again" means the harness's own check (Shard `Healthy`, every pooler Ready, a primary answering) still failed 15 minutes after the writes ended; `time_to_healthy_s` counts the samples up to that check, not a sample taken after it. `two_primaries_s`, `roles_stale_s` and the observer columns are recorded, not judged: they show what was seen, and the raw samples are kept with each run.

A run is `void` when the test environment itself failed, not Multigres: its rows stay in the CSV, with the reason and the original result in `note`, and it is not used as the previous build when comparing. A row is void when the writer acknowledged under 30% of the 100 inserts/s it sends, leaving out its longest outage (the test machine was starved); a row with lost or unexpected writes stays a failure. A night is not scored at all, and nothing is committed, when the test machine has under 10 GiB free or a high load before the run, or when any step reports "no space left on device" or the free disk falls under 2 GiB during it; the next night tries again if the build is still the newest.

## Drills

| Drill | Fault |
|---|---|
| `primary-pod-delete` | Delete the primary's pooler pod (graceful shutdown) |
| `primary-postgres-crash` | SIGKILL the primary's postmaster; pod, containers and node stay up |
| `primary-sidecar-kill` | Stop the primary's pgctld/postgres sidecar container through the container runtime |
| `primary-node-kill` | Kill the Kind node holding the primary, bring it back after 90 s |
| `upgrade`, `rollback` | On a cluster started on the previous scored build: apply this build's operator, let it roll the cluster, then apply the previous one again, all under the same writer |

The writer runs 4 workers at 25 inserts/s each through the multigateway, for 150 s (480 s for upgrade and rollback); the fault lands 20 s in. `REPEAT` sets how many times each fault drill runs per build (default 2). Upgrade and rollback start from the second scored build onwards.

The pod-delete and postgres-crash drills overlap the end-to-end tests in [multigres](https://github.com/multigres/multigres/tree/main/go/test/endtoend) (dead primary recovery, postmaster kill, crash with unarchived WAL), which go deeper on correctness. Here they are baselines: the same faults on the full Kubernetes stack, with the client's numbers recorded per build.

## Findings

- [Where the time goes when the primary's node dies](findings/node-kill-breakdown.md): one node-kill run, second by second.
- [A postmaster crash and failover that the Shard status does not show](findings/postgres-crash-status.md), and what the observer saw.
- [Timed-out heartbeat writes and connection slots](findings/sync-standby-slot-exhaustion.md): both synchronous standbys partitioned off, before and after multigres#1691, with the raw samples.

## Setup

- Kind: one control plane (runs the writer, never faulted) and three workers labelled `z1`, `z2`, `z3`.
- Cluster: one shard, one pooler per zone, `MULTI_CELL_AT_LEAST_2`, filesystem backups on a directory shared by all three workers (Kind has no network storage).
- Operator: the `install.yaml` attached to the `current` release, checked against the commit in the release notes. The observer is built from the same operator commit.

Limits: Kind is not a cloud. There is no real network or disk, and backups go to a shared directory, so the S3 path is not exercised. Once a month the newest scored build also runs a shorter campaign (a zone cut off, a node isolated, a full disk) on a three-zone EKS cluster: [monthly results](https://github.com/shanurwan/multigres-eks-drills/tree/main/monthly/results).

## Run it

Needs `kind`, `kubectl`, `docker`, `git`, `openssl`, `python3` and Go (to build the writer). The node-kill drill needs `fs.inotify.max_user_instances` of at least 512; with the usual default of 128, the restarted node's kube-proxy fails with "too many open files" and its Services stop working.

```sh
(cd tools/ackcheck && CGO_ENABLED=0 go build -o ackcheck .)
scorecard/run.sh                         # newest build, skipped if already scored
FORCE=1 scorecard/run.sh                 # score it again
DRILLS=primary-pod-delete REPEAT=1 SKIP_UPGRADE=1 scorecard/run.sh
```

## Qualify unreleased changes

`scorecard/qualify.sh` runs the same checks on a multigres change and an operator change that are not released yet, given as PR numbers or full commits. It builds the multigres, pgctld and operator images from them, makes those the operator's default images, and runs, from the newest scored release N to the candidate and back:

- upgrade and rollback under writes: each pool pod replaced once, the pods ending on the target's images, a backup taken before the change, then a standby rebuilt on a new, empty volume after it, counted only when its own log records the restore from the repository;
- on the candidate: the four failover drills, full backups on a standby and on the primary, a standby rebuilt on a new volume, its log recording the restore from the repository, a kill of the pgBackRest sidecar ([multigres-operator#876](https://github.com/multigres/multigres-operator/pull/876)) when the build has one, and a Lite cluster deleted with its volumes and restored from the repository.

```sh
scorecard/qualify.sh 1755 876                              # multigres PR, operator PR
scorecard/qualify.sh --wal-wrappers --upgrade-only 1755 876
```

`--wal-wrappers` runs release N with its WAL executables enabled (`--wal-command-wrappers` from [multigres#1740](https://github.com/multigres/multigres/pull/1740)). Neither operator has a setting for it, so a `MutatingAdmissionPolicy` adds `MT_WAL_COMMAND_WRAPPERS=true` to every multipooler created in the test namespace, release N's and the candidate's alike, as a deployment-wide setting would be; and the upgrade only counts if release N was archiving through the WAL executable before it. The results go to `results/candidates/`, apart from the scorecard, with a markdown report (`qualification.md`) written from the recorded evidence. Published qualifications, with their raw evidence, are in [`qualifications/`](qualifications/). The operator's alert rules have promtool tests in [`alerts/`](alerts/).

`scorecard/nightly.sh` is the scheduled entry point: it runs `run.sh` inside a VM, copies the results back, and commits them.

Raw evidence for each build is kept in `results/runs/<started>_<build>/`: the install manifest, timeline, shard and primary samples, the observer's history and the writer's verify output.

The write checker is the one from [multigres-eks-drills](https://github.com/shanurwan/multigres-eks-drills). Independent project.
