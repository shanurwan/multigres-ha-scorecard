# Alert rule tests

promtool tests for the operator's Prometheus alert rules (`config/monitoring/prometheus-rules.yaml`), run against the rules at any operator commit:

```sh
alerts/run.sh            # multigres-operator main
alerts/run.sh <commit>   # a full commit, such as a PR head
```

It checks every rule, then runs each `test-*.yaml` here. A test file whose first line is `# requires: <text>` tests a rule that not every commit has: it runs only when the rules contain `<text>`, and is reported as SKIPPED otherwise. Each test states when an alert fires and when it does not, from series shaped like the operator's own (for example, a counter whose series is created by its first increment).

- [`test-drain-timeout.yaml`](test-drain-timeout.yaml) (rules with main's `rate(...[5m]) > 0` rule): `MultigresDrainTimeout` fires only on repeated drain timeouts, not on an isolated one. Runtime evidence: [`qualifications/operator-873`](../qualifications/operator-873/).
- [`test-drain-timeout-variant.yaml`](test-drain-timeout-variant.yaml): [`variant-drain-timeout.yaml`](variant-drain-timeout.yaml), a variant that fires on a single timeout once the operator creates the timeout series at 0 (see the next file for one that needs no operator change).
- [`test-drain-timeout-single.yaml`](test-drain-timeout-single.yaml) (rules with multigres-operator#873's rule): the increase-or-new-series `MultigresDrainTimeout` fires at the first evaluation after a shard's first timeout, after a later one, and after a replaced operator pod's first one, for 15 minutes each, with its annotations; it stays quiet with no new timeout, across a failed scrape, and on `result="success"`.
- [`test-deletion-waits.yaml`](test-deletion-waits.yaml) (rules with #873's `MultigresDrainStuck`): `MultigresDrainStuck` (`kind="Pod"`) and `MultigresDeletionBlocked` (other kinds) are not pending at 899 s, pending past 900 s and firing 1 minute later; they resolve when the series is deleted, never fire for a wait that ends earlier, split by kind, and render their annotations (`humanizeDuration`).
- [`test-drain-timeout-new-series.yaml`](test-drain-timeout-new-series.yaml): `increase(...[15m]) > 0` alone misses a shard's first drain timeout and the first one after an operator restart, because both appear as a new series. With a new-series term ([`variant-drain-timeout-new-series.yaml`](variant-drain-timeout-new-series.yaml)) it fires on both and on later timeouts, and stays quiet otherwise, including across a failed scrape or a 10-minute scrape gap.
- [`test-pool-degraded.yaml`](test-pool-degraded.yaml): `MultigresShardPoolDegraded` does not fire, even with 1 of 3 replicas ready for 30 minutes. Its two sides differ by the `state` label, so one-to-one matching pairs nothing. The same rule with `ignoring(state)` ([`variant-pool-degraded.yaml`](variant-pool-degraded.yaml)) fires after 10 minutes below desired and stays quiet at desired.
