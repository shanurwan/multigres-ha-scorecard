#!/usr/bin/env bash
# Nightly entry point. Runs on the machine that hosts the Kind VM, from a clone
# of this repository with push access:
#   1. pull, 2. copy the code and past results into the VM, 3. score the newest
#   `current` build there (run.sh skips a build already scored), 4. copy the
#   results back, 5. commit and push them.
#
# VM_SSH is a command that runs its arguments in the VM (default: vssh next to
# the VM image). VM_BOOT starts the VM if it is not running.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
VM_SSH="${VM_SSH:?set VM_SSH to a command that runs its arguments in the VM}"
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

if [ ! -x tools/ackcheck/ackcheck ]; then
  docker run --rm -v "$repo/tools/ackcheck":/src -w /src -e CGO_ENABLED=0 -e GOFLAGS=-mod=mod \
    golang:1.26 sh -c 'go build -o ackcheck . && chown 0:0 ackcheck'
fi

# Code and past results in, so run.sh knows what is already scored.
tar czf - --exclude=.git --exclude=.nightly.log --exclude=.kubeconfig --exclude=.backups . \
  | $VM_SSH 'mkdir -p ~/multigres-ha-scorecard && cd ~/multigres-ha-scorecard && rm -rf scorecard analysis tools results docs && tar xzf -'
$VM_SSH 'cd ~/multigres-ha-scorecard && bash scorecard/run.sh' || echo "run.sh exited $?"
$VM_SSH 'cd ~/multigres-ha-scorecard && tar czf - results docs' | tar xzf -

git add results docs
if git diff --cached --quiet; then echo "nothing new"; exit 0; fi
build="$(ls -t results/runs | head -1 | sed 's/.*_//')"
git commit -q -m "Score build $build"
git push -q
echo "pushed build $build"
