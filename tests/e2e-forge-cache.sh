#!/bin/bash
# End-to-end checks of the forge cache (enable_forge_cache), run on a host
# that is both the control host and a worker, as ansible_user, after the
# playbook (tests/e2e.sh runs it when the host has the cache). It checks
# that the worker container reaches GitHub (and gitlab.com) only through
# the cache: the names resolve to the cache, its certificate is the one
# its own CA signed and the worker image trusts, a second fetch is served
# from the cache, signature probes and plain HTTP are answered without
# asking the forge, and other ports are refused. Then it queues a real
# generic run of a codebase hosted on GitHub and checks that the worker's
# clone went through the cache. Appends one line per check to the
# results file and exits 1 when any check failed.
#
# Usage: e2e-forge-cache.sh [results.tsv]
set -uo pipefail

RESULTS=${1:-$HOME/e2e-results.tsv}
RUN_TIMEOUT=${E2E_RUN_TIMEOUT:-3600}
# A small Python project on GitHub, which the generic campaign builds.
GH_NAME=${E2E_GITHUB_CODEBASE:-pywakeonlan}
GH_URL=${E2E_GITHUB_URL:-https://github.com/remcohaszing/pywakeonlan}
# A file at a fixed commit, fetched twice: the second answer comes from the cache.
GH_RAW=${E2E_GITHUB_RAW:-https://raw.githubusercontent.com/remcohaszing/pywakeonlan/4.0.0/README.rst}
GH_SIG=${E2E_GITHUB_SIGNATURE_PROBE:-https://github.com/remcohaszing/pywakeonlan/archive/refs/tags/4.0.0.tar.gz.asc}
GL_URL=${E2E_GITLAB_URL:-https://gitlab.com/gitlab-org/gitlab-foss.git}
L=127.0.0.1
CONF=$HOME/janitor/janitor.conf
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
in_worker() { podman exec janitor-worker "$@"; }
# The cache's log lines since $1 (a time podman logs takes).
cache_log() { podman logs --since "$1" janitor-forge-cache 2>&1; }
psql_j() { psql "$DB" -XAtq -c "$1"; }
wait_for() {
  local what=$1 secs=$2; shift 2
  local end=$(( $(date +%s) + secs ))
  until "$@" > /dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$end" ]; then echo "timed out waiting for $what"; return 1; fi
    sleep 10
  done
}
# fetch URL: GET it with Python in the worker container, printing the
# status; the container's own CA bundle decides whether TLS is trusted.
fetch() {
  in_worker python3 -c '
import sys, urllib.request, urllib.error
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args): return None
opener = urllib.request.build_opener(NoRedirect)
try:
    r = opener.open(sys.argv[1], timeout=60); print(r.status); r.read()
except urllib.error.HTTPError as e:
    print(e.code, e.headers.get("Location", ""))
' "$1"
}

UNIT=$HOME/.config/containers/systemd/janitor-worker.container
ADDR=$(sed -n 's/^AddHost=github[.]com:\(.*\)$/\1/p' "$UNIT" | head -n 1)
note "forge cache address in the worker's unit: ${ADDR:-none}"
check "forge cache unit active" systemctl --user is-active --quiet janitor-forge-cache.service
check "forge cache nftables table loaded" sudo -n nft list table ip janitor_forge_cache
check "worker container resolves github.com to the cache" bash -c "podman exec janitor-worker getent hosts github.com | grep -q '^$ADDR '"
issuer() {
  in_worker python3 -c '
import socket, ssl
ctx = ssl.create_default_context()
with socket.create_connection(("github.com", 443), timeout=30) as s:
    with ctx.wrap_socket(s, server_hostname="github.com") as t:
        print(dict(x[0] for x in t.getpeercert()["issuer"])["commonName"])
'
}
check "worker image trusts the cache's certificate for github.com, signed by its own CA" bash -c "$(declare -f issuer in_worker); issuer | grep -q '^Janitor forge cache CA'"
check "worker: git's ref advertisement of a GitHub repository through the cache" bash -c "$(declare -f fetch in_worker); fetch '${GH_URL}/info/refs?service=git-upload-pack' | grep -q '^200'"

T=$(date -u +%Y-%m-%dT%H:%M:%SZ)
check "first fetch of a GitHub file" bash -c "$(declare -f fetch in_worker); fetch '$GH_RAW' | grep -q '^200'"
check "second fetch of the same file is served from the cache" bash -c "$(declare -f fetch in_worker cache_log); fetch '$GH_RAW' | grep -q '^200' && sleep 2 && cache_log '$T' | grep 'front cache=HIT' | grep -q '${GH_RAW#https://raw.githubusercontent.com}'"
T=$(date -u +%Y-%m-%dT%H:%M:%SZ)
check "signature probe answered 404 by the cache, not sent to GitHub" bash -c "$(declare -f fetch in_worker cache_log); fetch '$GH_SIG' | grep -q '^404' && sleep 2 && cache_log '$T' | grep -F '${GH_SIG#https://github.com}' | grep -q 'front cache=- status=404 up=-' && ! cache_log '$T' | grep '^limiter' | grep -qF '${GH_SIG#https://github.com}'"
check "plain HTTP to github.com sent to HTTPS by the cache" bash -c "$(declare -f fetch in_worker); fetch http://github.com/ | grep -q '^301 https://github.com/'"
refused() {
  in_worker python3 -c '
import socket, time
t = time.time()
try:
    socket.create_connection(("github.com", 22), timeout=5); print("connected"); raise SystemExit(1)
except ConnectionRefusedError:
    print("refused in %.2f s" % (time.time() - t))
'
}
check "other ports of the cache address refused at once (git over SSH)" bash -c "$(declare -f refused in_worker); refused"
if grep -q '^AddHost=gitlab[.]com:' "$UNIT"; then
  T=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  check "worker: git's ref advertisement of a gitlab.com repository through the cache" bash -c "$(declare -f fetch in_worker); fetch '${GL_URL}/info/refs?service=git-upload-pack' | grep -q '^200' && sleep 2 && podman logs --since '$T' janitor-forge-cache 2>&1 | grep 'lane=gitlab_git' | grep -q 'info/refs'"
fi

# A real run: the generic campaign on a codebase hosted on GitHub.
DB=$(sed -n 's/^database_location: "\(.*\)"$/\1/p' "$CONF")
if [ -n "$DB" ] && grep -q 'name: "generic"' "$CONF"; then
  GH_BRANCH=${E2E_GITHUB_BRANCH:-main}
  note "GitHub codebase $GH_NAME $GH_URL branch $GH_BRANCH"
  post() { curl -fsS -X POST -H 'Content-Type: application/json' "http://$L:9911/$1" -d "$2"; }
  T0=$(psql_j "SELECT now() AT TIME ZONE 'UTC'")
  T=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  check "runner: add the codebase $GH_NAME" post codebases \
    "[{\"name\": \"$GH_NAME\", \"vcs_type\": \"git\", \"branch\": \"$GH_BRANCH\", \"url\": \"$GH_URL\", \"branch_url\": \"$GH_URL,branch=$GH_BRANCH\"}]"
  check "runner: add the candidate" post candidates "[{\"codebase\": \"$GH_NAME\", \"campaign\": \"generic\", \"publish-policy\": \"build-only\"}]"
  check "runner: schedule generic for $GH_NAME" post schedule "{\"codebase\": \"$GH_NAME\", \"campaign\": \"generic\"}"
  finished() { [ -n "$(psql_j "SELECT id FROM run WHERE campaign = 'generic' AND codebase = '$GH_NAME' AND finish_time IS NOT NULL AND start_time >= '$T0' LIMIT 1")" ]; }
  check "generic run of $GH_NAME finishes" wait_for "the generic run" "$RUN_TIMEOUT" finished
  RUN=$(psql_j "SELECT id FROM run WHERE campaign = 'generic' AND codebase = '$GH_NAME' AND start_time >= '$T0' ORDER BY finish_time DESC LIMIT 1")
  note "generic run: $(psql_j "SELECT id || ' ' || result_code || ' ' || coalesce(left(description, 300), '') FROM run WHERE id = '$RUN'")"
  check "generic run of the GitHub codebase succeeded" test "$(psql_j "SELECT result_code FROM run WHERE id = '$RUN'")" = success
  path=${GH_URL#https://github.com}
  check "the worker's clone went through the cache (front and limiter)" bash -c "podman logs --since '$T' janitor-forge-cache 2>&1 | grep '^front' | grep -qF '$path/info/refs' && podman logs --since '$T' janitor-forge-cache 2>&1 | grep '^limiter lane=github_git' | grep -qF '$path/info/refs'"
  check "the run's worker log names the GitHub URL" bash -c "curl -fsS http://$L:9911/log/$RUN/worker.log | grep -qF 'github.com$path'"
fi
note "forge cache upstream requests since the deploy, by lane and status: $(podman logs janitor-forge-cache 2>&1 | awk '$1 == "limiter" { print $2, $3 }' | sort | uniq -c | tr -s ' ' | paste -sd ';')"

[ "$fails" = 0 ]
