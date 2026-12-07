# Alert rule tests

promtool tests for the operator's Prometheus alert rules (`config/monitoring/prometheus-rules.yaml`), run against the rules at any operator commit:

```sh
alerts/run.sh            # multigres-operator main
alerts/run.sh <commit>   # a full commit, such as a PR head
```

It checks every rule, then runs each `test-*.yaml` here. Each test states when an alert fires and when it does not, from series shaped like the operator's own (for example, a counter whose series is created by its first increment).

- [`test-drain-timeout.yaml`](test-drain-timeout.yaml): `MultigresDrainTimeout` fires only on repeated drain timeouts, not on an isolated one. Runtime evidence: [`qualifications/operator-873`](../qualifications/operator-873/).
