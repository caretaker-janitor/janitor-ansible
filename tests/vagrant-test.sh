#!/bin/bash
# vagrant-test.sh: the deploy test with the repository's own Vagrantfile
# (ansible_local in the VM), the other documented way to run the
# playbook. Brings the VM up with tests/deploy-test-vars.yml (every
# optional part on), provisions it again (nothing may change), runs
# tests/e2e.sh in it and keeps the logs. The VM is left running: destroy
# it with "vagrant destroy -f".
#
# Usage: tests/vagrant-test.sh [LOG_DIR]   (default: vagrant-test-logs)
# Environment: the Vagrantfile's own (JANITOR_USE_PREBUILT, JANITOR_BRANCH,
# JANITOR_VM_CPUS, JANITOR_VM_MEMORY, JANITOR_VM_DISK, ...) and
# VAGRANT_VAGRANTFILE for a wrapper that sets a network or storage pool.
set -uo pipefail
top=$(cd "$(dirname "$0")/.." && pwd)
logs=$(realpath -m "${1:-$top/vagrant-test-logs}")
mkdir -p "$logs"
cd "$top" || exit 2
export JANITOR_EXTRA_VARS_FILE=${JANITOR_EXTRA_VARS_FILE:-tests/deploy-test-vars.yml}
export JANITOR_USE_PREBUILT=${JANITOR_USE_PREBUILT:-true}
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "$logs/summary.txt"; }
recap() { grep -A1 'PLAY RECAP' "$logs/$1.log" | tail -1 | tr -s ' '; }

log "vagrant up (first deploy)"
start=$(date +%s)
vagrant up > "$logs/up.log" 2>&1 || { tail -n 60 "$logs/up.log"; log "FAIL: vagrant up"; exit 1; }
log "first deploy: $(recap up) in $(( $(date +%s) - start )) s"

log "provision again: nothing may change"
start=$(date +%s)
vagrant provision --provision-with ansible_local > "$logs/rerun.log" 2>&1 || { tail -n 60 "$logs/rerun.log"; log "FAIL: rerun"; exit 1; }
log "rerun: $(recap rerun) in $(( $(date +%s) - start )) s"
changed=$(recap rerun | grep -o 'changed=[0-9]*' | cut -d= -f2)
# Janitor's CI publishes images all day: one published between the two
# runs is pulled and restarts its service. Then a third run must change
# nothing.
if [ "$changed" != 0 ] && grep -A20 'TASK \[janitor_source : Pull the pre-built images\]' "$logs/rerun.log" | grep -q '^changed:'; then
  log "an image was published between the runs: provision a third time"
  vagrant provision --provision-with ansible_local > "$logs/rerun2.log" 2>&1 || { tail -n 60 "$logs/rerun2.log"; log "FAIL: rerun 2"; exit 1; }
  log "rerun 2: $(recap rerun2)"
  cp "$logs/rerun.log" "$logs/rerun1.log"
  cp "$logs/rerun2.log" "$logs/rerun.log"
  changed=$(recap rerun | grep -o 'changed=[0-9]*' | cut -d= -f2)
fi
if [ "$changed" != 0 ]; then
  grep -B1 -E '^changed:' "$logs/rerun.log" > "$logs/rerun-changed.txt"
  log "FAIL: the rerun changed $changed tasks (rerun-changed.txt)"
  exit 1
fi

domain=$(sed -n 's/^VM_IP = ENV.fetch("JANITOR_VM_IP", "\(.*\)")$/\1/p' Vagrantfile)
domain=${JANITOR_VM_IP:-$domain}
log "end-to-end checks (tests/e2e.sh $domain)"
rc=0
vagrant ssh -c "bash /vagrant/tests/e2e.sh $domain /home/vagrant/e2e-results.tsv" > "$logs/e2e.txt" 2>&1 || rc=$?
vagrant ssh -c 'cat /home/vagrant/e2e-results.tsv' > "$logs/e2e-results.tsv" 2>/dev/null || true
# shellcheck disable=SC2016  # expanded in the VM
vagrant ssh -c 'export XDG_RUNTIME_DIR=/run/user/$(id -u)
  echo "janitor checkout: $(git -C ~/janitor rev-parse HEAD)"
  podman images --format "{{.Repository}}:{{.Tag}} {{.ID}} {{.Created}}" | sort
  for u in $(systemctl --user list-units --plain --no-legend --all "janitor-*" "gitea*" "garage*" "jaeger*" "prometheus*" "grafana*" | cut -d" " -f1); do
    echo "== $u"; journalctl --user -u "$u" -n 200 --no-pager
  done' > "$logs/journal.txt" 2>&1 || true
tail -n 1 "$logs/e2e.txt" | tee -a "$logs/summary.txt"
if [ "$rc" != 0 ]; then
  log "FAIL: end-to-end checks (e2e.txt)"
  exit 1
fi
log "PASS"
