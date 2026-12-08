#!/usr/bin/env bash
# Timed-out heartbeat writes vs connection slots, with the synchronous standbys partitioned off.
#   drill.sh <base|pr> <run#>
# Fresh Kind cluster, operator `current` (a1830a6b) with core images from the arm's commit,
# default durability policy. Partitions both standby pods off the network (iptables DROP in
# their Kind nodes' FORWARD chain), samples, heals, samples recovery, collects logs, deletes the cluster.
set -euo pipefail
arm="$1"; n="$2"
case "$arm" in base) c=8aea4eec ;; pr) c=246f9874 ;; *) echo "arm?"; exit 2 ;; esac
here="$(cd "$(dirname "$0")" && pwd)"; sc="$here/../../scorecard"
CLUSTER=m13
export KUBECONFIG="$here/kubeconfig"
started="$(date -u +%Y%m%dT%H%M%SZ)"
out="$here/results/${arm}-${n}_$started"; mkdir -p "$out"
root="$here"
. "$sc/lib.sh"
FAULT_MAX="${FAULT_MAX:-900}"        # s of partition at most
AFTER_EXHAUST="${AFTER_EXHAUST:-120}" # s to keep sampling after slots run out
RECOVER_MAX="${RECOVER_MAX:-600}"
mgimg="local/multigres:m13-$c"; pgimg="local/pgctld:m13-$c"
echo "arm=$arm run=$n core=$c multigres_image=$mgimg pgctld_image=$pgimg operator=a1830a6beaacc9d6924c9e38135a8458d1bd2b52 started=$started fault_max=$FAULT_MAX" > "$out/build.txt"
docker image inspect -f '{{.Id}}' "$mgimg" "$pgimg" >> "$out/build.txt"

rules=()
cleanup() {
  set +e
  for r in "${rules[@]}"; do docker exec ${r%%|*} iptables -D FORWARD ${r#*|} 2>/dev/null; done
  kill $(jobs -p) 2>/dev/null
  if [ -z "${KEEP:-}" ]; then
    kind delete cluster --name $CLUSTER >/dev/null 2>&1
    docker run --rm -v "$here/backups:/b" alpine:3.20 rm -rf "/b/$started" >/dev/null 2>&1
  fi
}
trap cleanup EXIT

# --- bring up -----------------------------------------------------------------
kind delete cluster --name $CLUSTER >/dev/null 2>&1 || true
mkdir -p "$here/backups/$started"; chmod 0777 "$here/backups/$started"
sed "s|BACKUP_DIR|$here/backups/$started|" "$sc/kind.yaml" > "$out/kind-rendered.yaml"
kind create cluster --name $CLUSTER --config "$out/kind-rendered.yaml" --kubeconfig "$KUBECONFIG" >/dev/null
for img in "$mgimg" "$pgimg"; do kind load docker-image --name $CLUSTER "$img" >/dev/null; done
install_with_default_images "$here/install-current.yaml" "$mgimg" "$pgimg" > "$out/install.yaml"
kubectl apply -f "$sc/manifests/backup-volume.yaml" >/dev/null
kubectl apply --server-side -f "$out/install.yaml" >/dev/null
kubectl wait --for=condition=Available deployment --all -A --timeout=10m >/dev/null
log "operator ready: $(kubectl -n multigres-operator get deploy multigres-operator-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}')"
kubectl create namespace $ns >/dev/null
kubectl -n $ns create secret generic multigres-admin-password --from-literal=password="$(openssl rand -hex 16)" >/dev/null
for _ in $(seq 1 30); do kubectl apply -f "$here/cluster.yaml" >/dev/null 2>&1 && break; sleep 10; done
wait_ready 1500 || { log "never Healthy"; kubectl -n $ns get pods -o wide > "$out/bootstrap-pods.txt"; exit 1; }
sed "s|PROBE_IMAGE|$pgimg|" "$here/probe.yaml" | kubectl apply -f - >/dev/null
kubectl -n $ns wait pod/m13probe --for=condition=Ready --timeout=5m >/dev/null
read -r pz P pnode <<< "$(primary)"
PIP="$(kubectl -n $ns get pod "$P" -o jsonpath='{.status.podIP}')"
log "Healthy; primary $P ($PIP) on $pnode ($pz); images: $(pooler_images)"
kubectl -n $ns get pods -o wide > "$out/pods-before.txt"
kubectl -n $ns get shard -o yaml > "$out/shard-before.yaml"
psql_on "$P" "select name||'='||setting from pg_settings where name in ('max_connections','superuser_reserved_connections','reserved_connections','synchronous_standby_names','synchronous_commit','wal_sender_timeout','wal_receiver_timeout','statement_timeout','tcp_keepalives_idle','server_version')" > "$out/settings.txt"
psql_on "$P" "select rolname, rolsuper, rolconnlimit from pg_roles where rolcanlogin" >> "$out/settings.txt"
cat "$out/settings.txt" >&2
grep -q "synchronous_standby_names=." "$out/settings.txt" || log "WARNING: synchronous_standby_names empty"
maxc="$(grep '^max_connections=' "$out/settings.txt" | cut -d= -f2)"
sures="$(grep '^superuser_reserved_connections=' "$out/settings.txt" | cut -d= -f2)"

# --- samplers -----------------------------------------------------------------
# Primary: one persistent superuser session (opened while slots are free), \watch 2.
# Rows: S,<epoch>,<client backends>,<active heartbeat>,<SyncRep waiters>,<repl conns>,<repl detail>,<ssn>
#       B,<epoch>,<state>,<wait type>,<wait event>,<app>,<user>,<query>,<count>,<oldest s>
cat > "$out/watch.sql" <<'SQL'
select 'S', extract(epoch from clock_timestamp())::numeric(14,1)::text,
  (select count(*) from pg_stat_activity where backend_type='client backend')::text,
  (select count(*) from pg_stat_activity where backend_type='client backend' and state='active' and query ilike '%heartbeat%' and pid<>pg_backend_pid())::text,
  (select count(*) from pg_stat_activity where wait_event='SyncRep')::text,
  (select count(*) from pg_stat_replication)::text,
  coalesce((select string_agg(application_name||':'||state||':'||coalesce(sync_state,'')||':'||coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(),flush_lsn)::text,''),' ') from pg_stat_replication),''),
  current_setting('synchronous_standby_names'), ''::text, ''::text, ''::text
union all
select 'B', extract(epoch from clock_timestamp())::numeric(14,1)::text, coalesce(state,''), coalesce(wait_event_type,''), coalesce(wait_event,''),
  application_name::text, usename::text, regexp_replace(left(query,60),'[\n\r|]',' ','g'), count(*)::text, max(extract(epoch from clock_timestamp()-query_start))::int::text, ''::text
from pg_stat_activity where backend_type='client backend' and pid<>pg_backend_pid()
group by 3,4,5,6,7,8
\watch 2
SQL
pg_session() {
  kubectl -n $ns exec -i "$P" -c postgres -- sh -c \
    'PGPASSWORD="$(cat /etc/postgres-password/* | head -1)" PGAPPNAME=m13-observer psql -X -h /var/lib/pooler/pg_sockets -U postgres -d postgres -At -F"|" -f -' \
    < "$out/watch.sql" >> "$out/primary-activity.psv" 2>> "$out/primary-session.err"
  echo "$(stamp) session ended rc=$?" >> "$out/primary-session.err"
}
pg_session & pgpid=$!

# Clients through the gateway Service, every 10 s, at once, each on a new connection with a
# 10 s limit: login (select 1), write (insert), read (count); and direct: a new login straight to
# the primary's Postgres (pod IP, port 5432, as postgres), bypassing the gateway.
probe_round() {
  kubectl -n $ns exec m13probe -- env PIP="$PIP" bash -c '
    p() { local k=$1 q=$2 t0 t1 e rc; t0=$(date +%s.%N)
      e=$(PGCONNECT_TIMEOUT=8 timeout 10 psql "$DATABASE_URL" -X -Atqc "$q" 2>&1); rc=$?
      t1=$(date +%s.%N); echo "$k|$(awk -v a=$t0 -v b=$t1 "BEGIN{printf \"%.1f|%.2f\", a, b-a}")|$rc|$(echo "$e" | tr "\n|" "  " | cut -c1-220)"; }
    p login "select 1" & p write "insert into m13w(note) values ('"'"'probe'"'"')" & p read "select count(*) from m13w" &
    DATABASE_URL="postgres://postgres:$PGPASSWORD@$PIP:5432/postgres?sslmode=disable" p direct "select 1" & wait' 2>&1 || echo "exec|$(date +%s)|0|99|kubectl exec failed"
}
status_line() {
  local sh pods
  sh="$(kubectl -n $ns get shard -o json 2>/dev/null | python3 -c '
import json,sys
try:
    s=json.load(sys.stdin)["items"][0]["status"]
except Exception: print("?|?"); sys.exit()
r=s.get("podRoles") or {}
print((s.get("phase") or "?")+"|"+",".join(k.split("-pool-")[-1]+"="+v for k,v in sorted(r.items())))' )"
  pods="$(kubectl -n $ns get pods --no-headers 2>/dev/null | awk '{printf "%s=%s/%s/%s ", $1, $2, $3, $4}')"
  echo "$(date +%s)|$sh|$pods"
}

# Continuous writer: one insert per second, each on a new connection, 15 s limit.
kubectl -n $ns exec m13probe -- bash -c 'psql "$DATABASE_URL" -X -qc "create table if not exists m13w(id bigserial primary key, ts timestamptz default now(), note text)"'
kubectl -n $ns exec m13probe -- bash -c 'cat > /tmp/w.sh <<"EOF"
i=0
while :; do i=$((i+1)); t0=$(date +%s.%N)
  e=$(PGCONNECT_TIMEOUT=8 timeout 15 psql "$DATABASE_URL" -X -Atqc "insert into m13w(note) values ('"'"'w$i'"'"')" 2>&1); rc=$?
  t1=$(date +%s.%N); echo "$i|$(awk -v a=$t0 -v b=$t1 "BEGIN{printf \"%.1f|%.2f\", a, b-a}")|$rc|$(echo "$e" | tr "\n|" "  " | cut -c1-220)"
  sleep 1; done
EOF
nohup bash /tmp/w.sh > /tmp/writer.psv 2>&1 &'

sample_loop() { # seconds phase
  local end=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    local t=$(date +%s)
    probe_round | sed "s/^/$2|/" >> "$out/probes.psv" & local a=$!
    status_line | sed "s/^/$2|/" >> "$out/status.psv" & local b=$!
    sleep 9; wait $a $b 2>/dev/null || true
    wait_phase_stop "$2" && return 0
    local left=$(( 10 - ($(date +%s) - t) )); if [ "$left" -gt 0 ]; then sleep "$left"; fi
  done
  return 0
}

# Stop rules. fault: stop AFTER_EXHAUST s after slots first ran out. recover: stop after 6
# consecutive good samples (60 s): every probe ok, heartbeat backends <= 1, 2 replication conns.
exhausted_at=""; good=0
wait_phase_stop() {
  local last s
  last="$(grep '^S|' "$out/primary-activity.psv" 2>/dev/null | tail -1)"
  if [ "$1" = fault ]; then
    if [ -z "$exhausted_at" ]; then
      s="$(echo "$last" | cut -d'|' -f3)"
      if { [ -n "$s" ] && [ "$s" -ge $(( maxc - sures )) ]; } || grep -q 'too many clients\|remaining connection slots' "$out/probes.psv" 2>/dev/null; then
        exhausted_at=$(date +%s); log "slots exhausted (client backends=$s, max=$maxc, su_reserved=$sures)"
      fi
    fi
    [ -n "$exhausted_at" ] && [ $(( $(date +%s) - exhausted_at )) -ge "$AFTER_EXHAUST" ] && return 0
    return 1
  elif [ "$1" = recover ]; then
    local hb repl lastprobes
    hb="$(echo "$last" | cut -d'|' -f4)"; repl="$(echo "$last" | cut -d'|' -f6)"
    lastprobes="$(tail -4 "$out/probes.psv" | awk -F'|' '$5!=0' | wc -l)"
    if [ "${hb:-9}" -le 1 ] && [ "${repl:-0}" -ge 2 ] && [ "$lastprobes" = 0 ]; then good=$((good+1)); else good=0; fi
    [ "$good" -ge 6 ]
  else
    return 1
  fi
}

log "baseline 60 s"
sample_loop 60 base

# --- fault: partition both standby pods -----------------------------------------
for p in $(pooler_pods); do
  [ "$p" = "$P" ] && continue
  ip="$(kubectl -n $ns get pod "$p" -o jsonpath='{.status.podIP}')"; node="$(kubectl -n $ns get pod "$p" -o jsonpath='{.spec.nodeName}')"
  echo "$p $ip $node" >> "$out/standbys.txt"
done
t_fault=$(date +%s.%N)
while read -r p ip node; do
  docker exec "$node" iptables -I FORWARD 1 -s "$ip" -j DROP; rules+=("$node|-s $ip -j DROP")
  docker exec "$node" iptables -I FORWARD 1 -d "$ip" -j DROP; rules+=("$node|-d $ip -j DROP")
done < "$out/standbys.txt"
log "FAULT at $t_fault: standbys partitioned: $(awk '{print $1"("$2")"}' "$out/standbys.txt" | paste -sd' ')"
echo "t_fault=$t_fault" >> "$out/build.txt"
sample_loop "$FAULT_MAX" fault
log "fault phase over (exhausted_at=${exhausted_at:-never})"
echo "exhausted_at=${exhausted_at}" >> "$out/build.txt"
kubectl -n $ns get pods -o wide > "$out/pods-fault-end.txt" 2>&1 || true

# --- heal -----------------------------------------------------------------------
t_heal=$(date +%s.%N)
for r in "${rules[@]}"; do docker exec ${r%%|*} iptables -D FORWARD ${r#*|}; done; rules=()
log "HEAL at $t_heal"; good=0
echo "t_heal=$t_heal" >> "$out/build.txt"
sample_loop "$RECOVER_MAX" recover
log "recover phase over (good=$good)"
echo "t_end=$(date +%s.%N)" >> "$out/build.txt"

# --- collect ----------------------------------------------------------------------
kubectl -n $ns exec m13probe -- cat /tmp/writer.psv > "$out/writer.psv" 2>/dev/null || true
kubectl -n $ns get pods -o wide > "$out/pods-after.txt"
kubectl -n $ns get shard -o yaml > "$out/shard-after.yaml"
kubectl -n $ns get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
mkdir -p "$out/logs"
for pod in $(kubectl -n $ns get pods --no-headers -o custom-columns=N:.metadata.name); do
  for ct in $(kubectl -n $ns get pod "$pod" -o jsonpath='{.spec.containers[*].name} {.spec.initContainers[*].name}'); do
    kubectl -n $ns logs "$pod" -c "$ct" > "$out/logs/$pod.$ct.log" 2>&1 || true
    kubectl -n $ns logs "$pod" -c "$ct" --previous > "$out/logs/$pod.$ct.prev.log" 2>/dev/null || rm -f "$out/logs/$pod.$ct.prev.log"
  done
done
kubectl -n multigres-operator logs deploy/multigres-operator-controller-manager > "$out/logs/operator.log" 2>&1 || true
kill $pgpid 2>/dev/null || true
log "done: $out"
