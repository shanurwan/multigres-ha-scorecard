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

# Run SQL as postgres on a pooler pod's local socket. Prints the result; empty on error.
psql_on() { # pod sql
  timeout 15 kubectl -n $ns exec "$1" -c postgres -- sh -c \
    "PGPASSWORD=\"\$(cat /etc/postgres-password/* | head -1)\" psql -h /var/lib/pooler/pg_sockets -U postgres -d postgres -Atc \"$2\"" 2>/dev/null || true
}

# WAL archiving on the current primary: switch to a new segment and time how long
# until the finished one is archived. Prints "archive_ok=yes|no archive_s=N archive_failed=N".
archive_check() {
  local z p n seg before t0 last failed
  read -r z p n <<< "$(primary)" || { echo "archive_ok=no archive_s= archive_failed="; return; }
  seg="$(psql_on "$p" "select pg_walfile_name(pg_current_wal_lsn())")"
  before="$(psql_on "$p" "select failed_count from pg_stat_archiver")"
  psql_on "$p" "select pg_switch_wal()" >/dev/null
  t0=$(date +%s.%N)
  for _ in $(seq 1 120); do
    IFS='|' read -r last failed <<< "$(psql_on "$p" "select coalesce(last_archived_wal,''), failed_count from pg_stat_archiver")"
    # Same timeline prefix, so names compare in order. ".partial" files do not count.
    if [ -n "$seg" ] && [ -n "$last" ] && [[ "$last" != *.partial ]] && [[ ! "$last" < "$seg" ]]; then
      printf 'archive_ok=yes archive_s=%.1f archive_failed=%s\n' "$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{print b-a}')" "$(( ${failed:-0} - ${before:-0} ))"
      return
    fi
    sleep 0.5
  done
  echo "archive_ok=no archive_s= archive_failed=$(( ${failed:-0} - ${before:-0} ))"
}

# The operator's own observer (tools/observer), built from the operator commit being
# scored, at its default 10 s cycle. Its image is not published, so build it here.
observer_up() { # commit build
  local img="scorecard-observer:$2" cache="$root/.observer/$2" src
  if ! docker image inspect "$img" >/dev/null 2>&1 || [ ! -d "$cache" ]; then
    src="$(mktemp -d)"
    # Without BuildKit $BUILDPLATFORM is empty, so build for this machine's platform.
    ( cd "$src" && git init -q && git fetch -q --depth 1 https://github.com/multigres/multigres-operator "$1" \
        && git checkout -q FETCH_HEAD \
        && sed -i 's/--platform=$BUILDPLATFORM //' tools/observer/Dockerfile \
        && docker build -q --build-arg TARGETOS=linux --build-arg TARGETARCH=amd64 -t "$img" -f tools/observer/Dockerfile . >/dev/null ) \
      || { rm -rf "$src"; return 1; }
    mkdir -p "$cache" && cp -r "$src/tools/observer/deploy/base/." "$cache/"
    rm -rf "$src"
  fi
  kind load docker-image "$img" --name "$CLUSTER" >/dev/null || return 1
  kubectl kustomize "$cache" \
    | sed -e "s|image: observer:latest|image: $img|" -e 's|^\( *\)- --metrics-addr=:9090$|&\n\1- --history-capacity=60|' \
    | kubectl apply -f - >/dev/null || return 1
  kubectl -n multigres-operator rollout status deploy/multigres-observer --timeout=5m >/dev/null
}

observer_history() {
  kubectl get --raw "/api/v1/namespaces/multigres-operator/services/multigres-observer:9090/proxy/api/history" 2>/dev/null
}

# Zone(s) the Shard's status.podRoles names PRIMARY, e.g. "az1,"; "-" for none.
roles_primary() {
  kubectl -n $ns get shard -o json 2>/dev/null | python3 -c '
import json, sys
try:
    r = json.load(sys.stdin)["items"][0]["status"].get("podRoles") or {}
except Exception:
    r = {}
z = "".join(k.split("-pool-default-")[1][:3] + "," for k, v in sorted(r.items()) if v == "PRIMARY" and "-pool-default-" in k)
print(z or "-")'
}

# One sample a second:
#   "<unix> <pods not in recovery>/<pods answering> <zones not in recovery, or -> roles=<podRoles PRIMARY zones>".
# Postgres-level only: a pod that is out of recovery may still be fenced from writes.
primaries_sampler() {
  local p
  while :; do
    local t r; t="$(now)"
    r="$(roles_primary)"
    for p in $(pooler_pods); do
      ( q="$(timeout 3 kubectl -n $ns exec "$p" -c postgres -- sh -c \
          'PGPASSWORD="$(cat /etc/postgres-password/* | head -1)" psql -h /var/lib/pooler/pg_sockets -U postgres -d postgres -Atc "select pg_is_in_recovery()"' 2>/dev/null)"
        echo "$p $q" ) &
    done | awk -v t="$t" -v r="$r" '{n++} $2=="f" {split($1,a,"-pool-default-"); z=z substr(a[2],1,3) ","; f++} END {printf "%s %d/%d %s roles=%s\n", t, f+0, n+0, (z == "" ? "-" : z), r}'
    sleep 1
  done
}

# The WAL archive in the backup repository, read from the current primary:
# per timeline, are segments contiguous, is each timeline's .history present, and does
# each timeline start where its parent left off.
archive_scan() {
  local z p n repo
  read -r z p n <<< "$(primary)" || { echo "archive_contiguous=unknown"; return; }
  repo="$(kubectl -n $ns exec "$p" -c postgres -- sh -c "grep -h '^repo1-path' /var/lib/pooler/pgbackrest/pgbackrest.conf | head -1 | cut -d= -f2" 2>/dev/null | tr -d ' ')"
  kubectl -n $ns exec "$p" -c postgres -- sh -c "find '${repo:-/backups}/archive' -type f 2>/dev/null | sed 's#.*/##'" 2>/dev/null \
    | python3 -c '
import re, sys
segs, hist = {}, set()
for name in sys.stdin:
    name = name.strip()
    m = re.match(r"^([0-9A-F]{8})\.history", name)
    if m: hist.add(int(m.group(1), 16)); continue
    m = re.match(r"^([0-9A-F]{8})([0-9A-F]{8})([0-9A-F]{8})(\.partial)?-", name)
    if m: segs.setdefault(int(m.group(1), 16), set()).add(int(m.group(2), 16) * 256 + int(m.group(3), 16))
gaps, missing, joins = 0, 0, 0
timelines = sorted(segs)
for i, tl in enumerate(timelines):
    s = sorted(segs[tl]); gaps += sum(1 for a, b in zip(s, s[1:]) if b != a + 1)
    if tl > 1 and tl not in hist: missing += 1
    if i and min(segs[tl]) > max(segs[timelines[i-1]]) + 1: joins += 1
ok = "yes" if timelines and not (gaps or missing or joins) else "no"
print(f"archive_contiguous={ok} archive_timelines={len(timelines)} archive_segments={sum(map(len, segs.values()))} archive_gaps={gaps} history_missing={missing} timeline_jumps={joins}")'
}

# Distinct images across the pooler pods, comma-separated (digests trimmed).
pooler_images() {
  kubectl -n $ns get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .spec.containers[*]}{.image}{" "}{end}{range .spec.initContainers[*]}{.image}{" "}{end}{"\n"}{end}' 2>/dev/null \
    | grep -- '-inf-pool-' | tr ' ' '\n' | grep multigres | sed 's/@sha256:.*//' | sort -u | paste -sd, -
}
