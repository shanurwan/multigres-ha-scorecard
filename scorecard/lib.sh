# Helpers for run.sh. Observation commands never abort a run: a failed kubectl
# exec during a fault is an observation, not an error.

ns=multigres-demo

now() { date -u +%s.%N | cut -c1-14; }
stamp() { date -u +%FT%T.%3NZ; }
log() { echo "$(stamp) $*" | tee -a "$out/timeline.txt" >&2; }

shard_phase() {
  kubectl -n $ns get shard -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "?"
}

pooler_pods() {
  kubectl -n $ns get pods --no-headers -o custom-columns=N:.metadata.name 2>/dev/null | grep -e '-inf-pool-' || true
}

# "<zone> <pod> <node>" of the pooler whose Postgres is not in recovery.
primary() {
  local p node r
  for p in $(pooler_pods); do
    r="$(timeout 8 kubectl -n $ns exec "$p" -c postgres -- sh -c \
      'PGPASSWORD="$(cat /etc/postgres-password/* | head -1)" psql -h /var/lib/pooler/pg_sockets -U postgres -d postgres -Atc "select pg_is_in_recovery()"' 2>/dev/null || true)"
    if [ "$r" = f ]; then
      node="$(kubectl -n $ns get pod "$p" -o jsonpath='{.spec.nodeName}' 2>/dev/null || true)"
      echo "$(kubectl get node "$node" -o jsonpath='{.metadata.labels.topology\.k8s\.aws/zone-id}' 2>/dev/null) $p $node"
      return 0
    fi
  done
  return 1
}

# Healthy shard, every pooler pod Ready, and a primary that answers.
ready() {
  [ "$(shard_phase)" = Healthy ] || return 1
  local n ok
  n="$(pooler_pods | wc -l)"
  ok="$(kubectl -n $ns get pods --no-headers 2>/dev/null | grep -e '-inf-pool-' | awk '{split($2,a,"/"); if (a[1]==a[2] && $3=="Running") c++} END {print c+0}')"
  [ "$n" -ge 3 ] && [ "$ok" = "$n" ] && primary >/dev/null
}

wait_ready() { # seconds
  local deadline=$(( $(date +%s) + $1 ))
  until ready; do
    [ "$(date +%s)" -gt "$deadline" ] && return 1
    sleep 5
  done
}

# One sample per second: "<unix> <shard phase> <ready pooler pods>/<pooler pods>".
observe() {
  while :; do
    local pods ok
    pods="$(kubectl -n $ns get pods --no-headers 2>/dev/null | grep -e '-inf-pool-' || true)"
    ok="$(echo "$pods" | awk 'NF {split($2,a,"/"); if (a[1]==a[2] && $3=="Running") c++} END {print c+0}')"
    echo "$(now) $(shard_phase) $ok/$(echo "$pods" | grep -c . || true)"
    sleep 1
  done
}

writer_running() {
  kubectl -n $ns exec ackcheck -- sh -c "pgrep -f '[a]ckcheck run -run $1 ' >/dev/null && echo yes || echo no" 2>/dev/null || echo unknown
}
