#!/usr/bin/env bash
# Nightly entry point. Runs on the machine that hosts the Kind VM, from a clone
# of this repository with push access:
#   1. pull, 2. copy the code and past results into the VM, 3. score the newest
#   `current` build there (run.sh skips a build already scored), 4. copy the
#   results back, 5. commit and push them.
#
# VM_SSH is a command that runs its arguments in the VM (default: vssh next to
# the VM image). VM_BOOT starts the VM if it is not running.
#
# A night on which the test environment is not fit (host busy, a scorecard run
# already active in the VM, or run.sh's own checks: VM disk or load) scores and
# commits nothing; the reason goes to .nightly.log.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
VM_SSH="${VM_SSH:?set VM_SSH to a command that runs its arguments in the VM}"
MAX_HOST_LOAD="${MAX_HOST_LOAD:-8}"     # 1-min load average on the host
RETRY_AFTER="${RETRY_AFTER:-900}"       # seconds before the one retry of the checks below
log="$repo/.nightly.log"
exec >> "$log" 2>&1
echo "=== $(date -u +%FT%TZ) nightly"

cd "$repo"
git pull -q --ff-only

if ! $VM_SSH true 2>/dev/null; then
  [ -n "${VM_BOOT:-}" ] || { echo "VM unreachable and no VM_BOOT"; exit 1; }
  eval "$VM_BOOT"
  for _ in $(seq 1 60); do $VM_SSH true 2>/dev/null && break; sleep 5; done
fi

# Why this is not a fair night to score on; nothing if it is. A loaded host slows the
# writer and the control plane, and that would be scored as Multigres.
unfit() {
  local load busy
  load="$(cut -d' ' -f1 /proc/loadavg)"
  if awk -v l="$load" -v m="$MAX_HOST_LOAD" 'BEGIN {exit !(l >= m)}'; then
    echo "host 1-min load $load >= $MAX_HOST_LOAD"; return
  fi
  # Brackets so pgrep does not match the shell that runs it.
  busy="$($VM_SSH "pgrep -af 'scorecard/[r]un\.sh|scorecard/[q]ualify\.sh'" || true)"
  [ -z "$busy" ] || echo "a scorecard run is already active in the VM: $(echo "$busy" | head -1)"
}
why="$(unfit)"
if [ -n "$why" ]; then
  echo "pre-flight: $why; checking again in $RETRY_AFTER s"
  sleep "$RETRY_AFTER"; why="$(unfit)"
fi
if [ -n "$why" ]; then echo "SKIPPED, nothing scored or committed: $why"; exit 0; fi

# Observer images of older builds: the scorecard builds one per build and run.sh rebuilds any
# it needs. Only those, never other images in the VM; the newest two stay (this build, the previous).
$VM_SSH "docker images --format '{{.CreatedAt}}|{{.Repository}}:{{.Tag}}' scorecard-observer | sort -r | tail -n +3 | cut -d'|' -f2 | xargs -r docker rmi" >/dev/null || true

if [ ! -x tools/ackcheck/ackcheck ]; then
  docker run --rm -v "$repo/tools/ackcheck":/src -w /src -e CGO_ENABLED=0 -e GOFLAGS=-mod=mod \
    golang:1.26 sh -c 'go build -o ackcheck . && chown 0:0 ackcheck'
fi

# Code and past results in, so run.sh knows what is already scored.
tar czf - --exclude=.git --exclude=.nightly.log --exclude=.kubeconfig --exclude=.backups . \
  | $VM_SSH 'mkdir -p ~/multigres-ha-scorecard && cd ~/multigres-ha-scorecard && rm -rf scorecard analysis tools results docs && tar xzf -'
rc=0; $VM_SSH 'cd ~/multigres-ha-scorecard && bash scorecard/run.sh' || rc=$?
# 75: run.sh found the test environment unfit (before or during the run) and recorded no rows.
if [ "$rc" = 75 ]; then echo "NOT SCORED, nothing committed: the test environment was not fit (reason above)"; exit 0; fi
[ "$rc" = 0 ] || echo "run.sh exited $rc"
$VM_SSH 'cd ~/multigres-ha-scorecard && tar czf - results docs' | tar xzf -

git add results docs
if git diff --cached --quiet; then echo "nothing new"; exit 0; fi
build="$(ls -t results/runs | head -1 | sed 's/.*_//')"
git commit -q -m "Score build $build"
git push -q
echo "pushed build $build"
