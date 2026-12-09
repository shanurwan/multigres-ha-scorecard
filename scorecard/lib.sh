# Helpers for run.sh. Observation commands never abort a run: a failed kubectl
# exec during a fault is an observation, not an error.

ns=multigres-demo

now() { date -u +%s.%N | cut -c1-14; }
stamp() { date -u +%FT%T.%3NZ; }
log() { echo "$(stamp) $*" | tee -a "$out/timeline.txt" >&2; }

# Whole GiB free on / and on Docker's data directory (Kind's nodes and images), the lower.
free_gb() {
  df -Pk / "$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /)" | awk 'NR > 1 && (m == "" || $4 < m) {m = $4} END {print int(m / 1048576)}'
}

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
    # --force-rm: a failed build must not leave its intermediate container (and its disk) behind.
    ( cd "$src" && git init -q && git fetch -q --depth 1 https://github.com/multigres/multigres-operator "$1" \
        && git checkout -q FETCH_HEAD \
        && sed -i 's/--platform=$BUILDPLATFORM //' tools/observer/Dockerfile \
        && docker build -q --force-rm --build-arg TARGETOS=linux --build-arg TARGETARCH=amd64 -t "$img" -f tools/observer/Dockerfile . >/dev/null ) \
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

# One sample about every 2 s (each round execs into every pod):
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
  local z p n repo c=postgres conf=/var/lib/pooler/pgbackrest/pgbackrest.conf
  read -r z p n <<< "$(primary)" || { echo "archive_contiguous=unknown"; return; }
  # With the pgBackRest sidecar (multigres-operator#876) only that container mounts the repository.
  if has_backup_sidecar "$p"; then c=pgbackrest; conf=/var/lib/pgbackrestd/conf/pgbackrest.conf; fi
  repo="$(kubectl -n $ns exec "$p" -c $c -- sh -c "grep -h '^repo1-path' $conf | head -1 | cut -d= -f2" 2>/dev/null | tr -d ' ')"
  kubectl -n $ns exec "$p" -c $c -- sh -c "find '${repo:-/backups}/archive' -type f 2>/dev/null | sed 's#.*/##'" 2>/dev/null \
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
ok = "unknown" if not timelines else ("no" if (gaps or missing or joins) else "yes")
print(f"archive_contiguous={ok} archive_timelines={len(timelines)} archive_segments={sum(map(len, segs.values()))} archive_gaps={gaps} history_missing={missing} timeline_jumps={joins}")'
}

# Distinct images across the pooler pods, comma-separated (digests trimmed).
pooler_images() {
  kubectl -n $ns get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .spec.containers[*]}{.image}{" "}{end}{range .spec.initContainers[*]}{.image}{" "}{end}{"\n"}{end}' 2>/dev/null \
    | grep -- '-inf-pool-' | tr ' ' '\n' | grep -e multigres -e pgctld | sed 's/@sha256:.*//' | sort -u | paste -sd, -
}

# --- backups and restores, through multiadmin's HTTP API ---------------------------------------

zone_of() { echo "$1" | awk -F'-pool-default-' '{print substr($2,1,3)}'; }

# Multigres' own CLI inside the multiadmin pod. (The API server's service proxy cannot reach
# multiadmin on EKS, so nothing goes through it.)
mg() { kubectl -n $ns exec "deploy/${MULTIADMIN:-demo-multiadmin}" -- /multigres/bin/multigres cluster "$@" --admin-server localhost:18070; }

# A full backup on a standby (multiadmin's default) or forced onto the primary, and the role the
# backup inventory records for it: "backup_<kind>_ok=yes|no backup_<kind>_s=N backup_<kind>_role=R".
backup_now() { # standby|primary
  local kind="$1" res id role t0 s
  t0=$(date +%s.%N)
  res="$(timeout 1200 kubectl -n $ns exec "deploy/${MULTIADMIN:-demo-multiadmin}" -- /multigres/bin/multigres cluster backup \
    --admin-server localhost:18070 --database postgres --type full --timeout 60s $([ "$kind" = primary ] && echo --primary) 2>&1 | tail -3 || true)"
  s="$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.0f", b-a}')"
  id="$(echo "$res" | grep -o 'Backup ID: [^ ]*' | awk '{print $3}')"
  [ -n "$id" ] || { echo "backup_${kind}_ok=no backup_${kind}_s= backup_${kind}_role=failed:$(echo "$res" | tail -1 | tr -c 'A-Za-z0-9.:-' '_' | cut -c1-60)"; return 0; }
  role="$(mg list-backups --database postgres 2>/dev/null | awk -v id="$id" '$1==id{print toupper($6)}')"
  echo "backup_${kind}_ok=$([ -n "$role" ] && echo yes || echo no) backup_${kind}_s=$s backup_${kind}_role=${role:-missing} backup_${kind}_id=$id"
}

# Delete one standby's pod and data volume. The operator recreates both and the new, empty
# replica restores from the backup repository before it streams again.
# Prints "rebuild_ok=yes|no rebuild_s=N rebuild_zone=Z restore_logged=yes|no"; the pod name
# goes to <dir>/rebuild-pod.txt and its restore log lines to <dir>/rebuild-restore.log.
rebuild_replica() { # primary pod, drill dir
  local p pod="" uid pvc_uid new_uid cur t0 ok=no secs="" logged=no
  for p in $(pooler_pods); do
    [ "$p" = "$1" ] && continue
    [ "$(psql_on "$p" "select pg_is_in_recovery()")" = t ] && { pod="$p"; break; }
  done
  [ -n "$pod" ] || { echo "rebuild_ok=no rebuild_s= rebuild_zone= restore_logged=no"; return; }
  echo "$pod" > "$2/rebuild-pod.txt"
  uid="$(kubectl -n $ns get pod "$pod" -o jsonpath='{.metadata.uid}' 2>/dev/null)"
  pvc_uid="$(kubectl -n $ns get pvc "data-$pod" -o jsonpath='{.metadata.uid}' 2>/dev/null)"
  t0=$(date +%s.%N)
  kubectl -n $ns delete pvc "data-$pod" --wait=false >/dev/null 2>&1 || true
  kubectl -n $ns delete pod "$pod" --wait=false >/dev/null 2>&1 || true
  for _ in $(seq 1 360); do
    cur="$(kubectl -n $ns get pod "$pod" -o jsonpath='{.metadata.uid} {.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
    if [ -n "$cur" ] && [ "${cur% *}" != "$uid" ] && [ "${cur#* }" = True ] \
       && [ "$(psql_on "$pod" "select pg_is_in_recovery() and exists (select 1 from pg_stat_wal_receiver where status = 'streaming')")" = t ]; then
      ok=yes; secs="$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.0f", b-a}')"; break
    fi
    sleep 5
  done
  kubectl -n $ns logs "$pod" --all-containers --prefix 2>/dev/null | grep -i 'restor' | head -200 > "$2/rebuild-restore.log" || true
  # Proof the standby came from the repository, not its old volume: a new data claim, and the
  # multipooler's own "restoring from backup" (the line multigres-operator's e2e also checks).
  grep -qi 'restoring from backup' "$2/rebuild-restore.log" && logged=yes
  new_uid="$(kubectl -n $ns get pvc "data-$pod" -o jsonpath='{.metadata.uid}' 2>/dev/null)"
  echo "rebuild_ok=$ok rebuild_s=$secs rebuild_zone=$(zone_of "$pod") restore_logged=$logged pvc_replaced=$([ -n "$pvc_uid" ] && [ -n "$new_uid" ] && [ "$new_uid" != "$pvc_uid" ] && echo yes || echo no)"
}

# Rows of one writer run on a pod, read locally.
run_rows() { psql_on "$1" "select count(*) from ackcheck where run = '$2'"; }

# Every 2 s: "<unix> <pod>=<uid> ..." for the pool pods, to count how often each was replaced.
uid_sampler() {
  while :; do
    echo "$(now) $(kubectl -n $ns get pods --no-headers -o custom-columns=N:.metadata.name,U:.metadata.uid 2>/dev/null | grep -e '-inf-pool-' | awk '{printf "%s=%s ", $1, $2}')"
    sleep 2
  done
}

# From a uid_sampler log: "pod_rolls=<min>-<max> pods=<n>", the fewest and most times any one
# pool pod was replaced.
pod_rolls() {
  python3 - "$1" <<'PY'
import sys
seen = {}
for line in open(sys.argv[1]):
    for kv in line.split()[1:]:
        if "=" in kv:
            pod, uid = kv.split("=", 1)
            seen.setdefault(pod, [])
            if not seen[pod] or seen[pod][-1] != uid:
                seen[pod].append(uid)
rolls = [len(u) - 1 for u in seen.values()]
print(f"pod_rolls={min(rolls)}-{max(rolls)} pods={len(rolls)}" if rolls else "pod_rolls= pods=0")
PY
}

# --- candidate builds and the pgBackRest sidecar ---------------------------------------------

# An operator install.yaml whose default data-plane images are a candidate's: the operator reads
# MULTIGRES_IMAGE_* (pkg/images) at start, so a cluster that pins nothing runs these, the way a
# release pairs its operator with its images. pgbackrestd follows multipooler.
#   install_with_default_images <install.yaml> <multigres image> <pgctld image>
install_with_default_images() {
  python3 - "$1" "$2" "$3" <<'PY'
import sys
path, mg, pg = sys.argv[1:4]
lines = open(path).read().split("\n")
# The manager container of the controller-manager Deployment, and its env list.
i = lines.index("        name: manager")
c = max(k for k in range(i) if lines[k] == "      containers:")
envs = [k for k in range(c, i) if lines[k] == "        env:"]
assert len(envs) == 1, "manager container env list not found"
env = {"POSTGRES": pg, "MULTIADMIN": mg, "MULTIORCH": mg, "MULTIPOOLER": mg, "MULTIGATEWAY": mg}
add = []
for k, v in env.items():
    add += [f"        - name: MULTIGRES_IMAGE_{k}", f"          value: {v}"]
lines[envs[0] + 1:envs[0] + 1] = add
sys.stdout.write("\n".join(lines))
PY
}

# Whether a pool pod runs pgBackRest in its own sidecar container (multigres-operator#876).
has_backup_sidecar() {
  kubectl -n $ns get pod "$1" -o jsonpath='{range .spec.initContainers[*]}{.name}{"\n"}{end}' 2>/dev/null | grep -qx pgbackrest
}

# archive_command on a pod, reduced to the program it runs.
archive_program() {
  psql_on "$1" "show archive_command" | awk '{print $1}' | xargs -r basename
}

sidecar_restarts() {
  kubectl -n $ns get pod "$1" -o jsonpath='{.status.initContainerStatuses[?(@.name=="pgbackrest")].restartCount}' 2>/dev/null
}

# Kill the pgBackRest sidecar's main process on a pod, as the #876 qualification did
# (`kill 1`), and time its restart (up to 300 s). Then switch WAL and time the archive.
# Prints "sidecar=yes|no sidecar_restart_s=N sidecar_archive_ok=yes|no sidecar_archive_s=N
# sidecar_archive_failed=N". Call with errexit off.
sidecar_kill() { # pod
  local before t0 cur ready secs="" deadline
  has_backup_sidecar "$1" || { echo "sidecar=no"; return; }
  before="$(sidecar_restarts "$1")"
  t0=$(date +%s.%N); deadline=$(( $(date +%s) + 300 ))
  local killed=yes
  kubectl -n $ns exec "$1" -c pgbackrest -- kill 1 >/dev/null 2>&1 || killed=no
  while [ "$(date +%s)" -lt "$deadline" ]; do
    cur="$(sidecar_restarts "$1")"
    ready="$(kubectl -n $ns get pod "$1" -o jsonpath='{.status.initContainerStatuses[?(@.name=="pgbackrest")].ready}' 2>/dev/null)"
    if [ -n "$cur" ] && [ "$cur" -gt "${before:-0}" ] && [ "$ready" = true ]; then
      secs="$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}')"; break
    fi
    sleep 0.5
  done
  # The container's own restart (kubelet timestamps, 1 s resolution); sidecar_restart_s above also
  # runs until Ready.
  local times=""
  [ -n "$secs" ] && times="$(kubectl -n $ns get pod "$1" -o jsonpath='{.status.initContainerStatuses[?(@.name=="pgbackrest")].lastState.terminated.finishedAt} {.status.initContainerStatuses[?(@.name=="pgbackrest")].state.running.startedAt}' 2>/dev/null)"
  # A repeat kill on the same pod can meet the kubelet's restart back-off, which is Kubernetes', not the sidecar's.
  local backoff=no
  kubectl -n $ns get events --field-selector "involvedObject.name=$1,reason=BackOff" -o jsonpath='{range .items[*]}{.lastTimestamp}{" "}{.message}{"\n"}{end}' 2>/dev/null | grep 'container pgbackrest ' \
    | python3 -c 'import sys,datetime as d; t0=float(sys.argv[1]); sys.exit(0 if any(d.datetime.fromisoformat(l.split()[0].replace("Z","+00:00")).timestamp()>=t0-1 for l in sys.stdin if l.strip()) else 1)' "$t0" && backoff=yes
  echo "sidecar=yes sidecar_killed=$killed sidecar_backoff=$backoff sidecar_restart_s=$secs sidecar_process_restart_s=$(python3 -c 'import sys,datetime as d; a,b=sys.argv[1:3]; f=lambda s: d.datetime.fromisoformat(s.replace("Z","+00:00")); print(int((f(b)-f(a)).total_seconds()))' $times 2>/dev/null) $(archive_check | sed 's/archive_/sidecar_archive_/g')"
}

# What a qualification report states about the setup, read from the cluster.
setup_facts() { # pod
  echo "pg_version=$(psql_on "$1" "show server_version" | awk '{print $1}')"
  echo "arch=$(kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}' 2>/dev/null)"
}

# While a drill runs: the logs a crash leaves behind, before the pod is replaced and they are gone.
# Every 5 s, for each pool pod container that has restarted, its previous instance's log, once per
# pod uid, container and restart count. Writes into <dir>/crash-logs/.
crash_log_sampler() { # dir
  set +e
  mkdir -p "$1/crash-logs"
  while true; do
    kubectl -n $ns get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.uid}{" "}{range .status.containerStatuses[*]}{.name}{":"}{.restartCount}{" "}{end}{range .status.initContainerStatuses[*]}{.name}{":"}{.restartCount}{" "}{end}{"\n"}{end}' 2>/dev/null \
      | grep -- '-inf-pool-' | while read -r pod uid rest; do
        for cr in $rest; do
          c="${cr%%:*}"; n="${cr##*:}"
          [ "${n:-0}" -gt 0 ] || continue
          f="$1/crash-logs/${pod##*-pool-}_${uid:0:8}_${c}_${n}.log"
          [ -s "$f" ] || kubectl -n $ns logs "$pod" -c "$c" --previous --tail=300 > "$f" 2>&1 || true
        done
      done
    sleep 5
  done
}
