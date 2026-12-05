# Where the time goes when the primary's node dies

One `primary-node-kill` run on build `f61f1370` (operator), data-plane images built from multigres `d272fa91`. The Kind node holding the primary was killed, left down for 90 s, then started again. The run passed: 0 of 12,971 acknowledged inserts lost, a 15.6 s write gap, and the shard Healthy 124 s after the kill. It was a separate diagnostic run with the cluster kept up afterwards, so its row is not in `scorecard.csv`. Code links point to multigres `b73d9f40`.

The timeline below joins the writer, the Shard status, Kubernetes events, pod and node conditions, and the logs of multiorch and the old primary's multipooler. Times are seconds after the kill.

| Seconds | What happens | Component |
|---|---|---|
| 0 | `docker kill` on the primary's node | drill |
| 1.0 – 13.4 | Both remaining orchestrators detect stopped WAL receivers on the replicas and run *fix replication* towards the old primary. Each attempt waits about 5 s ("replication did not start after configuration"), then backs off | multiorch |
| 14.6 | *Appoint leader*: the old primary's last health observation is now 15 s old | multiorch |
| 15.6 | New primary promoted; inserts are acknowledged again | multiorch |
| 45 | Kubernetes marks the node NotReady (default 40 s grace); the Shard leaves Healthy | Kubernetes |
| 90.5 | Node started again; kubelet Ready at 91 | drill |
| 92 – 98 | Pod sandbox recreated; pgctld sidecar starts at 94, multipooler at 98 | Kubernetes |
| 99.7 – 109.9 | multipooler's first connection to the topology server times out; it retries and is ready at 109.9 | multipooler |
| 114.9 | multipooler finds Postgres stopped and starts it | multipooler, pgctld |
| 116.0 – 118.3 | Stale primary detected, `pg_rewind`, restarted as a standby | multipooler |
| 119.1 | Pod Ready | Kubernetes |
| 124.1 | Shard Healthy | operator |

## The write gap is the leader freshness window

Failover starts when the old primary's last health observation is older than `LeaderChangeFreshness`, 15 s by default ([`DefaultLeaderWriteFreshness`](https://github.com/multigres/multigres/blob/b73d9f40/go/services/multiorch/internal/snapshot/health.go#L64)). The value is set in [`NewAvailabilityPolicy`](https://github.com/multigres/multigres/blob/b73d9f40/go/services/multiorch/recovery/analysis/availability_policy.go#L29-L44) and is not a flag. On a hard loss of the primary the writer sees no acknowledged insert for about that long: 15.6 s here.

When the primary's pod is deleted instead, the gap is 3.5 s, presumably because a graceful shutdown lets the old primary step down instead of going silent.

Until the window runs out, [`ReplicaNotReplicating`](https://github.com/multigres/multigres/blob/b73d9f40/go/services/multiorch/recovery/analysis/replica_not_replicating_analyzer.go#L81-L83) still treats the old primary as serving, so the replicas get two rounds of *fix replication* towards a leader that is already gone. In this run they did not delay the failover, which started as soon as the window ended.

## After the node returns: 34 s

About 7 s is Kubernetes bringing the pod back, 10 s is the multipooler's first topology connection timing out, 5 s passes before multipooler starts Postgres, 3.5 s is the rewind back to a standby, and 5 s is the Shard status catching up. The topology timeout is most likely the restarted node's Service routing not being ready yet; the client retries and recovers without help.

`time_to_healthy_s` in the scorecard therefore includes Kubernetes noticing the dead node (45 s) and the 90 s the drill keeps it down. It is useful for comparing builds, not as a recovery time on its own.

## Open questions

- An earlier run of the same build had a 28.4 s write gap and 177 s to Healthy. The nightly runs repeat each drill, which should show whether that was noise or a second path.
- Is 15 s the intended write gap for hard primary loss, given the window cannot be changed?
