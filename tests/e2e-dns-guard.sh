#!/bin/bash
# End-to-end checks of the DNS guard (enable_dns_guard), run on a host
# with the guard as ansible_user, after the playbook (tests/e2e.sh runs
# it when the host has the guard). It checks that the host and its
# containers ask the guard, that the guard answers the first of its
# blocked domains and a name under it as not existing, and passes the
# first of its allowed domains and every other name on. Appends one line
# per check to the results file and exits 1 when any check failed.
#
# Usage: e2e-dns-guard.sh [results.tsv]
set -uo pipefail

RESULTS=${1:-$HOME/e2e-results.tsv}
CONF=/etc/janitor-dns-guard/dnsmasq.conf
# A name every resolver answers, which no guard setting blocks.
OTHER=${E2E_DNS_OTHER_NAME:-deb.debian.org}
XDG_RUNTIME_DIR=/run/user/$(id -u)
export XDG_RUNTIME_DIR

fails=0
check() {
  local name=$1; shift
  local out
  if out=$("$@" 2>&1); then
    printf 'ok\t%s\n' "$name" | tee -a "$RESULTS"
  else
    fails=$((fails + 1))
    printf 'FAIL\t%s\t%s\n' "$name" "$(printf '%s' "$out" | tail -n 3 | tr '\n\t' '  ' | cut -c1-300)" | tee -a "$RESULTS"
  fi
}
note() { printf 'info\t%s\n' "$*" | tee -a "$RESULTS"; }

ADDR=$(sed -n 's/^listen-address=//p' "$CONF")
CHECK=$(sed -n 's|^address=/\([^/]*\)/\(.*\)$|\1 \2|p' "$CONF" | head -n 1)
CHECK_NAME=${CHECK% *} CHECK_ADDR=${CHECK#* }
BLOCKED=$(sed -n 's|^local=/\([^/]*\)/$|\1|p' "$CONF" | head -n 1)
ALLOWED=$(sed -n 's|^server=/\([^/]*\)/.*$|\1|p' "$CONF" | head -n 1)
note "DNS guard on $ADDR, check name $CHECK_NAME, first blocked domain ${BLOCKED:-none}, first allowed domain ${ALLOWED:-none}"

check "DNS guard unit active" systemctl is-active --quiet janitor-dns-guard.service
check "/etc/resolv.conf names only the guard" bash -c "[ \"\$(sed -n 's/^nameserver //p' /etc/resolv.conf)\" = '$ADDR' ]"
# Each of: the host, the worker container, a fresh container.
resolves_to() { getent ahostsv4 "$1" | awk '{print $1}' | grep -qx "$2"; }
check "host asks the guard (its check name)" resolves_to "$CHECK_NAME" "$CHECK_ADDR"
if podman container exists janitor-worker 2>/dev/null; then
  check "worker container asks the guard" bash -c "podman exec janitor-worker getent ahostsv4 '$CHECK_NAME' | awk '{print \$1}' | grep -qx '$CHECK_ADDR'"
fi
check "a fresh container asks the guard" bash -c "podman run --rm --network host docker.io/library/debian:trixie-slim getent ahostsv4 '$CHECK_NAME' | awk '{print \$1}' | grep -qx '$CHECK_ADDR'"
# dig asks the guard directly, so the answer is its own and not glibc's.
status() { dig +time=3 +tries=2 @"$ADDR" "$1" A | sed -n 's/.*status: \([A-Z]*\),.*/\1/p'; }
if [ -n "$BLOCKED" ]; then
  check "blocked domain $BLOCKED is NXDOMAIN" test "$(status "$BLOCKED")" = NXDOMAIN
  check "a name under the blocked domain is NXDOMAIN" test "$(status "janitor-e2e-check.$BLOCKED")" = NXDOMAIN
  check "host cannot resolve the blocked domain" bash -c "! getent ahostsv4 '$BLOCKED'"
  check "a fresh container cannot resolve the blocked domain" bash -c "! podman run --rm --network host docker.io/library/debian:trixie-slim getent ahostsv4 '$BLOCKED'"
fi
if [ -n "$ALLOWED" ]; then
  check "allowed domain $ALLOWED resolves" bash -c "ADDR=$ADDR; $(declare -f status); [ \"\$(status '$ALLOWED')\" = NOERROR ] && getent ahostsv4 '$ALLOWED' > /dev/null"
fi
check "another name ($OTHER) resolves through the guard" bash -c "ADDR=$ADDR; $(declare -f status); [ \"\$(status '$OTHER')\" = NOERROR ] && getent ahostsv4 '$OTHER' > /dev/null"
if grep -q '^log-queries' "$CONF" && [ -n "$BLOCKED" ]; then
  check "the guard logs the blocked lookup" bash -c "sudo -n journalctl -u janitor-dns-guard.service --since -10min --no-pager -o cat | grep -q 'config $BLOCKED is NXDOMAIN'"
fi

[ "$fails" = 0 ]
