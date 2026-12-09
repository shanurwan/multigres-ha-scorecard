# multigres-operator#873 on Kind: drain waits and drain timeouts

[multigres-operator#873](https://github.com/multigres/multigres-operator/pull/873) at `daf2ffc3`, built locally and installed with its own default images, on 7 December 2026. One shard, three cells, one pooler per cell (the scorecard's [cluster](../../scorecard/manifests/cluster.yaml)). The operator's `/metrics` endpoint was scraped every 10 s through its authenticated port, with a service account bound to `multigres-operator-metrics-reader`. Pool-pod drains were made by scaling `replicasPerCell` from 2 to 1.

## Results

| Check | Result |
|---|---|
| Drain series before any drain | None: no `drain_operations_total` or `deletion_wait_start_timestamp_seconds` series, not even their HELP lines, until the first drain |
| Clean scale-down (3 drains) | `drain_operations_total{result="success"}` 1 → 2 → 3, its first sample at 1. `deletion_wait_start_timestamp_seconds{kind="Pod",parent=<shard>}` seen for one drain at its `requested-at` time, gone 10 s later. Drains take about 1 s here, so the 10 s sampler caught one of three |
| Scale-down during a topology outage | No drain was requested while topology was unreachable (7 min). The MultigresCluster controller fails at `failed to register cell 'az1' in topology`, and the scale-down waits. The next drain was requested 12 s after topology came back, and its wait started then (gauge value `1796608214` = 01:50:14 UTC). No `DrainTimeout`, no `result="timeout"` series: the outage did not count against the five-minute drain timer |
| Runbook: `kubectl get events -n <ns> --field-selector reason=DrainTimeout,involvedObject.name=<shard>` | Runs as written: `No resources found` during and after the outage, as expected with no timeout |
| Runbook: `kubectl get pods -n <ns> -l app.kubernetes.io/component=toposerver` | Returns the three etcd members (the label #873 corrects in the runbook) |
| Operator down for 6.5 min during a drain | The operator was frozen while a drain was `requested`, then its Deployment scaled to 0. The drain stayed `requested` with the operator down. 5 s after the operator came back it emitted `DrainTimeout`: `Pod …-az1-…-1 did not finish draining within 5m0s (state requested, requested 2026-12-07T02:06:35Z); forced ready-for-deletion`, and the pod was removed. The new process then reported `drain_operations_total{result="timeout"} 1` and `{result="success"} 2` (the two drains after it) |
| Runbook: `kubectl get events -n <ns> --field-selector reason=DrainTimeout,involvedObject.name=<shard>` after the timeout | Returns that one `Warning DrainTimeout` on the Shard |
| Across the runs | 12 drains: 11 `success`, 1 `timeout` |

A topology outage did not produce a timeout on this cluster: it delays the drain request rather than stalling a drain in progress. An operator outage during a drain does.

The timed-out pod also got two `Normal DrainCompleted` events (`Completed drain for pod …`, 02:13:23 and 02:13:24) from the pool-pod cleanup step, which emits it for every drained pod, timed out or not. That step is on main too, not from this PR.

## The MultigresDrainTimeout alert

The runbook #873 rewrites belongs to `MultigresDrainTimeout`: `rate(multigres_operator_drain_operations_total{result="timeout"}[5m]) > 0`, `for: 10m`. Until #873 nothing increments `result="timeout"`; with it, the counter goes up once per timed-out Pod. [`alerts/test-drain-timeout.yaml`](../../alerts/test-drain-timeout.yaml), run against the rule file at this commit with promtool ([`alerts/run.sh`](../../alerts/run.sh)), shows:

- **The first timeout on a shard does not fire.** The series is created at 1 (seen above: after the operator-outage timeout, the series read 1 and had not existed before), and `rate()` counts no increase from a series' first sample.
- **A later isolated timeout does not fire.** `rate(...[5m]) > 0` holds for at most 5 minutes, less than `for: 10m`.
- **Timeouts at least every 4 minutes for 20 minutes fire.**

A variant that fires on a single timeout, tested the same way: `increase(multigres_operator_drain_operations_total{result="timeout"}[15m]) > 0` without the 10-minute `for`, plus a term for a series that is new in the last 15 minutes ([`variant-drain-timeout-new-series.yaml`](../../alerts/variant-drain-timeout-new-series.yaml)). `increase` alone misses a shard's first timeout, and the first one after the operator pod is replaced, because each appears as a new series at 1. Creating the series at 0 per shard covers the first case but not the second: in this run the restarted operator counted the timeout about 17 s after its process started, before a default 30 s scrape would have seen a 0. Whether one timeout should page is the maintainers' call; the `DrainTimeout` event records it either way.

## Method

- Topology outage: [`scorecard/manifests/topo-outage.yaml`](../../scorecard/manifests/topo-outage.yaml), a NetworkPolicy that blocks pod traffic to the toposerver and keeps the etcd peers and the kubelet probes, so etcd is not restarted. Checked first: a TCP connection from a multipooler to etcd's client port is blocked while it is applied and open after.
- The first outage began right after the scale-down was applied; the second, as soon as the first of the three drains completed.
- Operator outage: a watch on the pool pods sent `SIGSTOP` to the manager process (through the Kind node, by the container's PID) as soon as a drain annotation appeared, then scaled the operator Deployment to 0; 6.5 min later, back to 1.

## Raw evidence

[`raw/`](raw/): `timeline.txt` (every step, UTC), `metrics.log` (the two metric families, every 10 s), `drains.log` (pods with a drain annotation: state, requested-at, deletion time), `events-B.txt` (namespace events), `images.txt`, `pods-initial.txt`. The operator outage is in [`raw/operator-restart/`](raw/operator-restart/): its timeline, drain annotations, events, the operator's drain log lines and its metrics after the restart (the 10 s sampler lost its port-forward in this run, so the counters were read once, from the restarted process).
