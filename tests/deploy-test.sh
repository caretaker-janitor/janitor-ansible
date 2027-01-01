#!/bin/bash
# deploy-test.sh: deploy the playbook into a fresh Debian 13 VM and check it.
#
# Boots the official Debian 13 cloud image under QEMU with KVM, then runs
# ansible-playbook from this machine over SSH, the way USAGE.md deploys a
# real host: every inventory group on the one VM, the test values of
# ansible/group_vars/vagrant.yml and tests/deploy-test-vars.yml (every
# optional part on), and the images Janitor publishes for its main
# branch. Then it runs the playbook again, which must change nothing, and
# runs tests/e2e.sh in the VM, which queues real runs and checks every
# service. The VM is thrown away at the end.
#
# Usage: tests/deploy-test.sh [JANITOR_REF]   (default: main)
# Needs: /dev/kvm, qemu-system-x86_64, qemu-img, ssh-keygen, curl,
# cloud-localds or xorriso, ansible-playbook with the collections in
# ansible/requirements.yml. About 90 minutes and 30 GB of disk.
#
# Environment (all optional):
#   WORK        work directory (default: deploy-test-work), removed first
#   VM_CPUS     default 4
#   VM_MEMORY   MiB, default 12288
#   VM_DISK     GiB, default 80 (a thin qcow2 overlay)
#   SSH_PORT    local port forwarded to the VM's SSH, default 2222
#   JANITOR_REPO  default https://github.com/janitor-team/janitor.git
#   IMAGE_URL   default the latest Debian 13 genericcloud amd64 image
set -euo pipefail

ref=${1:-main}
top=$(cd "$(dirname "$0")/.." && pwd)
work=${WORK:-$top/deploy-test-work}
cpus=${VM_CPUS:-4}
memory=${VM_MEMORY:-12288}
disk=${VM_DISK:-80}
port=${SSH_PORT:-2222}
repo=${JANITOR_REPO:-https://github.com/janitor-team/janitor.git}
image_dir=https://cloud.debian.org/images/cloud/trixie/latest
image_url=${IMAGE_URL:-$image_dir/debian-13-genericcloud-amd64.qcow2}
# The VM's own address on QEMU's user network, also janitor_domain.
vm_ip=10.0.2.15

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }

if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then echo "/dev/kvm is missing or not usable" >&2; exit 2; fi

rm -rf "$work"
mkdir -p "$work/seed" "$work/logs"
cd "$work"

log "Resolving Janitor $ref"
if [[ $ref =~ ^[0-9a-f]{40}$ ]]; then
  sha=$ref
else
  sha=$(git ls-remote "$repo" "refs/heads/$ref" | cut -f1)
  [ -n "$sha" ] || { echo "no branch $ref in $repo" >&2; exit 2; }
fi
echo "$sha" > janitor-commit

log "Downloading the Debian 13 cloud image"
curl -fsSL -o base.qcow2 "$image_url"
if [ -z "${IMAGE_URL:-}" ]; then
  curl -fsSL -o SHA512SUMS "$image_dir/SHA512SUMS"
  want=$(awk '$2 == "debian-13-genericcloud-amd64.qcow2" {print $1}' SHA512SUMS)
  have=$(sha512sum base.qcow2 | cut -d' ' -f1)
  if [ -z "$want" ] || [ "$want" != "$have" ]; then echo "image checksum mismatch" >&2; exit 3; fi
fi
qemu-img create -q -f qcow2 -b base.qcow2 -F qcow2 disk.qcow2 "${disk}G"

# A login key and a host key of this run only, so the host key is known
# before the first connection (host_key_checking stays on).
ssh-keygen -q -t ed25519 -N '' -C deploy-test -f client-key
ssh-keygen -q -t ed25519 -N '' -C deploy-test-host -f host-key
printf '[127.0.0.1]:%s %s\n' "$port" "$(cut -d' ' -f1,2 host-key.pub)" > known_hosts

cat > seed/meta-data <<EOF
instance-id: deploy-test-$(date -u +%s)
local-hostname: deploy-test
EOF
{
  echo '#cloud-config'
  echo 'users:'
  echo '  - name: janitor'
  echo '    shell: /bin/bash'
  echo '    sudo: "ALL=(ALL) NOPASSWD:ALL"'
  echo '    ssh_authorized_keys:'
  echo "      - $(cat client-key.pub)"
  echo 'ssh_deletekeys: true'
  echo 'ssh_keys:'
  echo '  ed25519_private: |'
  sed 's/^/    /' host-key
  echo "  ed25519_public: $(cat host-key.pub)"
  echo 'ssh_genkeytypes: []'
  # USAGE.md: the deploy user needs subordinate ids for rootless podman.
  echo 'runcmd:'
  echo "  - [sh, -c, \"grep -q '^janitor:' /etc/subuid || usermod --add-subuids 100000-165535 --add-subgids 100000-165535 janitor\"]"
} > seed/user-data
if command -v cloud-localds >/dev/null; then
  cloud-localds seed.iso seed/user-data seed/meta-data
else
  xorriso -as mkisofs -quiet -o seed.iso -V cidata -J -r seed
fi

log "Booting the VM ($cpus CPUs, $memory MiB, $disk GiB)"
qemu-system-x86_64 -name deploy-test -machine q35,accel=kvm -cpu host \
  -smp "$cpus" -m "$memory" \
  -drive file=disk.qcow2,if=virtio,discard=unmap \
  -drive file=seed.iso,if=virtio,format=raw,readonly=on \
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$port-:22" \
  -device virtio-net-pci,netdev=net0 \
  -display none -serial file:logs/console.log \
  -daemonize -pidfile qemu.pid
stop_vm() {
  if [ -f "$work/qemu.pid" ]; then
    kill "$(cat "$work/qemu.pid")" 2>/dev/null || true
    rm -f "$work/qemu.pid"
  fi
}
trap stop_vm EXIT

ssh_vm() {
  ssh -o BatchMode=yes -o ConnectTimeout=5 -o UserKnownHostsFile="$work/known_hosts" \
    -i "$work/client-key" -p "$port" janitor@127.0.0.1 "$@"
}
log "Waiting for SSH and cloud-init"
for _ in $(seq 60); do ssh_vm true 2>/dev/null && break; sleep 5; done
ssh_vm 'cloud-init status --wait >/dev/null; grep "^janitor:" /etc/subuid; df -h /'

cat > inventory.ini <<EOF
[control]
deploy-test ansible_host=127.0.0.1 ansible_port=$port ansible_user=janitor ansible_ssh_private_key_file=$work/client-key ansible_ssh_common_args='-o UserKnownHostsFile=$work/known_hosts'

[worker]
deploy-test

# ansible/group_vars/vagrant.yml: test values and secrets for a local VM.
[vagrant]
deploy-test

[janitor:children]
control
worker
EOF
cat > extra-vars.yml <<EOF
use_prebuilt_images: true
janitor_repo: $repo
janitor_branch: $sha
janitor_domain: $vm_ip
EOF

play() {
  ANSIBLE_CONFIG=$top/ansible/ansible.cfg ANSIBLE_FORCE_COLOR=0 \
    ansible-playbook -i "$work/inventory.ini" "$top/ansible/site.yml" -e @"$work/extra-vars.yml" \
      -e @"$top/tests/deploy-test-vars.yml" \
    > "logs/$1.log" 2>&1
}
recap() { grep -A1 '^PLAY RECAP' "logs/$1.log" | tail -1 | tr -s ' '; }

log "Deploy (first run)"
if ! play deploy; then tail -n 60 logs/deploy.log; exit 1; fi
log "$(recap deploy)"

log "Deploy again: nothing may change"
if ! play rerun; then tail -n 60 logs/rerun.log; exit 1; fi
log "$(recap rerun)"
rerun_changed=$(recap rerun | grep -o 'changed=[0-9]*' | cut -d= -f2)
# Janitor's CI publishes images all day: one published between the two
# runs is pulled and restarts its service. Then a third run must change
# nothing.
if [ "$rerun_changed" != 0 ] && grep -A20 'TASK \[janitor_source : Pull the pre-built images\]' logs/rerun.log | grep -q '^changed:'; then
  log "An image was published between the runs; deploy a third time"
  if ! play rerun2; then tail -n 60 logs/rerun2.log; exit 1; fi
  log "$(recap rerun2)"
  rerun_changed=$(recap rerun2 | grep -o 'changed=[0-9]*' | cut -d= -f2)
fi
if [ "$rerun_changed" != 0 ]; then
  grep -E '^changed:' logs/rerun.log >&2 || true
  echo "the second run changed $rerun_changed tasks" >&2
  exit 1
fi

log "Checking every service end to end (tests/e2e.sh)"
scp_vm() {
  scp -q -o BatchMode=yes -o UserKnownHostsFile="$work/known_hosts" -i "$work/client-key" -P "$port" "$@"
}
scp_vm "$top/tests/e2e.sh" janitor@127.0.0.1:e2e.sh
e2e_rc=0
ssh_vm "bash e2e.sh $vm_ip" > logs/e2e.txt 2>&1 || e2e_rc=$?
cat logs/e2e.txt
scp_vm janitor@127.0.0.1:e2e-results.tsv logs/ || true
# shellcheck disable=SC2016  # expanded in the VM
ssh_vm 'echo "janitor checkout: $(git -C ~/janitor rev-parse HEAD)"
  podman images --format "{{.Repository}}:{{.Tag}} {{.ID}} {{.Created}}" | sort' > logs/images.txt 2>&1 || true

log "Collecting the logs"
# shellcheck disable=SC2016  # expanded in the VM
ssh_vm 'export XDG_RUNTIME_DIR=/run/user/$(id -u)
  for u in $(systemctl --user list-units --plain --no-legend --all "janitor-*" "gitea*" "garage*" "jaeger*" "prometheus*" "grafana*" | cut -d" " -f1); do
    echo "== $u"; journalctl --user -u "$u" -n 100 --no-pager
  done' > logs/journal.txt 2>&1 || true

if [ "$e2e_rc" != 0 ]; then
  echo "tests/e2e.sh failed (logs/e2e.txt)" >&2
  exit 1
fi
log "PASS: Janitor $sha deployed, the rerun changed nothing, every end-to-end check passed"
