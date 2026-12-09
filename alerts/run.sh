#!/usr/bin/env bash
# Test the operator's Prometheus alert rules with promtool, at any operator commit.
#
#   alerts/run.sh                 # multigres-operator main
#   alerts/run.sh <full commit>   # any commit, such as a PR head
#
# Fetches config/monitoring/prometheus-rules.yaml (a PrometheusRule), unwraps its groups,
# checks them, and runs every alerts/test-*.yaml against them (a test file can require a rule
# by its first line; see below). Needs curl and docker.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
ref="${1:-main}"
prom="${PROMETHEUS_IMAGE:-prom/prometheus:v3.5.0}"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
curl -fsSL "https://raw.githubusercontent.com/multigres/multigres-operator/$ref/config/monitoring/prometheus-rules.yaml" -o "$work/prometheus-rule.yaml"
# The rule groups are under spec: drop the wrapper and one level of indentation.
awk '/^spec:/ {p = 1; next} p {sub(/^  /, ""); print}' "$work/prometheus-rule.yaml" > "$work/rules.yaml"
cp "$here"/test-*.yaml "$here"/variant-*.yaml "$work/"; chmod -R a+rX "$work"
promtool() { docker run --rm -v "$work:/w" -w /w --entrypoint promtool "$prom" "$@"; }
echo "multigres-operator $ref, $prom"
promtool check rules rules.yaml
rc=0
for t in "$work"/test-*.yaml; do
  # A test file whose first line is "# requires: <text>" tests a rule that not every commit
  # has (such as a rule a PR rewrites): it runs only if the rules contain <text>.
  req="$(sed -n "1s/^# requires: //p" "$t")"
  if [ -n "$req" ] && ! grep -qF -- "$req" "$work/rules.yaml"; then
    echo "SKIPPED: $(basename "$t") (the rules at $ref have no: $req)"
    continue
  fi
  promtool test rules "$(basename "$t")" || rc=1
done
exit "$rc"
