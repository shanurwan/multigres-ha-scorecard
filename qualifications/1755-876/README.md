# multigres#1755 + multigres-operator#876 on Kind

[multigres#1755](https://github.com/multigres/multigres/pull/1755) at `85370de6` with [multigres-operator#876](https://github.com/multigres/multigres-operator/pull/876) at `4541f23d`, against release N = operator `current` build `b8a92c4f`, run with [`scorecard/qualify.sh`](../../scorecard/qualify.sh) on 6 and 7 December 2026.

| Run | Command | Result |
|---|---|---|
| [Full](kind-full.md) | `qualify.sh 1755 876` | 15 of 15 steps pass: upgrade, four failover drills twice each, standby and primary backups through the sidecar with a replica rebuilt from the repository (twice), `kill 1` on the sidecar (twice), a Lite delete-and-restore, rollback. 0 of 358,182 acknowledged writes lost. |
| [WAL executables enabled, run 1](wal-executables-run1.md) | `qualify.sh --wal-wrappers --upgrade-only 1755 876` | Upgrade passes. Rollback: no write lost, one pool pod replaced twice (below). |
| [WAL executables enabled, run 2](wal-executables-run2.md) | same | Same as run 1. |

With the WAL executables enabled, release N archived through `pgbackrest-archive-wal` on 3 of 3 pods before each upgrade (`archive_program_before`, `archive_programs` in each run's `upgrade-1/meta.txt`).

## Rollback with the WAL executables enabled: one pod replaced twice

In both runs, the first pool pod that release N's operator rolled back (az1, a standby) crash-looped, and was replaced a second time 20 to 30 s later. The rollback with the executables off was clean (each pod replaced once). No acknowledged write was lost in any rollback (0 of 38,790 and 0 of 45,850), the WAL archive stayed contiguous, and a standby rebuilt afterwards from the repository held every row.

The crashed container's log (run 2; run 1's cluster was deleted before logs were kept):

```
{"time":"2026-12-07T00:16:14.730284249Z","level":"INFO","msg":"logging initialized","level":"info","format":"json","output":"stdout"}
Error: --pgbackrest-port removed: pgBackRest runs in the pgbackrestd sidecar
{"time":"2026-12-07T00:16:14.740369196Z","level":"ERROR","msg":"command execution failed","error":"--pgbackrest-port removed: pgBackRest runs in the pgbackrestd sidecar"}
```

Kubernetes events from run 2 (UTC):

| Time | Event |
|---|---|
| 00:15:58 | Release N's operator starts and resolves its default images (revision `c24ffc7b58b1`, strategy `immediate`) |
| 00:16:09 | `FailedApply` on the MultigresCluster: `Failed to resolve component images: failed to record applied images: Internal error occurred: failed calling webhook "mmultigrescluster.kb.io"` |
| 00:16:10 | `ImagesUpdated`: `Switching to default image set c24ffc7b58b1 (was 6a7a59e1c43e)`, postgres `local/pgctld:q-85370de6-4541f23d` to release N's pgctld |
| 00:16:11 | `PodCreated` for the az1 pool pod |
| 00:16:14 | That pod's postgres container exits with the error above |
| 00:16:25 | `Pulled` `local/pgctld:q-85370de6-4541f23d` on the same pod (restart) |
| 00:16:30 | The az1 pod created again, `Pulled` release N's pgctld |

So the az1 pod was created with release N's pgctld arguments, which still pass `--pgbackrest-port`, and with the candidate's pgctld image, which rejects that flag at startup:

- [`removedflags.Check`](https://github.com/multigres/multigres/blob/85370de6ea72789b73290408528933bbae0402c5/go/common/removedflags/removedflags.go#L35-L38) in #1755
- release N's image switch and its record step: [`images.go` L155-L161](https://github.com/multigres/multigres-operator/blob/b8a92c4fc17736fdf1fcbfb380bf1d37feefd96a/pkg/cluster-handler/controller/multigrescluster/images.go#L155-L161), [`recordAppliedImages`](https://github.com/multigres/multigres-operator/blob/b8a92c4fc17736fdf1fcbfb380bf1d37feefd96a/pkg/cluster-handler/controller/multigrescluster/images.go#L323)

How the WAL executables were enabled: neither operator has a setting for `--wal-command-wrappers` ([multigres#1740](https://github.com/multigres/multigres/pull/1740)), so a [`MutatingAdmissionPolicy`](../../scorecard/manifests/wal-wrappers-policy.yaml) adds `MT_WAL_COMMAND_WRAPPERS=true` to every multipooler container created in the test namespace, release N's and the candidate's alike. It changes nothing else in the pod.

## Not covered

S3 and IRSA, arm64, Postgres images other than `Dockerfile.pgctld`'s, the catalog fence, slot-based replication. Kind has no real network or disk, so timings are not comparable with EKS.
