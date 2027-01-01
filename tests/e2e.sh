#!/bin/bash
# End-to-end checks of a deployed Janitor, run on the control host as
# ansible_user after the playbook (tests/deploy-test.sh runs it in CI; by
# hand: bash tests/e2e.sh <janitor_domain>). It queues real runs and
# checks every service on the way: the build, the stores, the artifacts,
# the logs, the diff, the apt archive, the site and cupboard, review and
# publishing, auto-upload, the dependency server, the monitoring and each
# optional service the host runs. Prints one line per check and a
# summary, and exits 1 when any check failed.
#
# The codebase is a real Debian package: with Gitea, the copy of sl in
# the test organisation, into which it first pushes a fix lintian-brush
# makes (Priority: extra), so the lintian-fixes run has a change to
# propose; otherwise sysvbanner from salsa.debian.org, built only.
set -uo pipefail

DOMAIN=${1:?usage: e2e.sh <janitor_domain> [results.tsv]}
RESULTS=${2:-$HOME/e2e-results.tsv}
RUN_TIMEOUT=${E2E_RUN_TIMEOUT:-3600}
L=127.0.0.1
SITE=https://$DOMAIN
CONF=$HOME/janitor/janitor.conf
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
XDG_RUNTIME_DIR=/run/user/$(id -u)
export XDG_RUNTIME_DIR

: > "$RESULTS"
fails=0
check() {
  # check <name> <command...>: run the command, record ok or FAIL.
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
has_unit() { systemctl --user cat "$1" > /dev/null 2>&1; }
http_ok() { curl -fsS -o /dev/null --max-time 30 "$@"; }
psql_j() { psql "$DB" -XAtq -c "$1"; }
# Waits up to $2 seconds for the command in the rest of the arguments.
wait_for() {
  local what=$1 secs=$2; shift 2
  local end=$(( $(date +%s) + secs ))
  until "$@" > /dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$end" ]; then echo "timed out waiting for $what"; return 1; fi
    sleep 10
  done
}

DB=$(sed -n 's/^database_location: "\(.*\)"$/\1/p' "$CONF")
[ -n "$DB" ] || { echo "no database_location in $CONF"; exit 2; }

# 1. Every unit and health route.
units() {
  local failed
  failed=$(systemctl --user list-units --state=failed --plain --no-legend 'janitor-*' 'gitea*' 'garage*' 'jaeger*' 'prometheus*' 'grafana*' 'alertmanager*')
  [ -z "$failed" ] || { echo "failed units: $failed"; return 1; }
  # Every long-running unit; the timers' oneshot services are covered by the failed check.
  local u
  for u in $(systemctl --user list-unit-files --plain --no-legend '*.service' | awk '{print $1}' \
             | grep -E '^(janitor-[a-z_]+|gitea|garage|jaeger|prometheus|grafana|alertmanager)[.]service$' \
             | grep -v -E '^janitor-(sbuild-chroot|run-metrics|unit-metrics)[.]service$'); do
    systemctl --user is-active --quiet "$u" || { echo "$u is not active"; return 1; }
  done
}
check "no failed unit, every janitor-* service active" units
declare -A PORT=([git_store]=9923 [bzr_store]=9929 [differ]=9920 [archive]=9914 [runner]=9911
  [publish]=9912 [site]=8080 [cupboard]=8081 [auto_upload]=9933 [ognibuild_dep]=9934 [worker]=9821)
for s in "${!PORT[@]}"; do
  has_unit "janitor-$s.service" && check "health $s" http_ok "http://$L:${PORT[$s]}/health"
done
check "site through Caddy (HTTPS)" http_ok "$SITE/"
check "cupboard through Caddy" http_ok "$SITE/cupboard/"
check "plain HTTP sends the site to HTTPS" bash -c "curl -s -o /dev/null -w '%{http_code} %{redirect_url}' http://$DOMAIN/ | grep -q '^301 https://'"

# 2. The codebase. Only runs that start from here on count, so the script
# can run again on the same host.
T0=$(psql_j "SELECT now() AT TIME ZONE 'UTC'")
GITEA=
if has_unit gitea.service; then
  GITEA=$(sed -n 's/^DOMAIN = //p' "$HOME/gitea/app.ini")
fi
if [ -n "$GITEA" ]; then
  ORG=packages NAME=sl
  TOKEN=$(cat "$HOME/gitea/secrets/maintainer.token")
  BRANCH=$(curl -fsS -H "Authorization: token $TOKEN" "https://$GITEA/api/v1/repos/$ORG/$NAME" | jq -r .default_branch)
  URL=https://$GITEA/$ORG/$NAME.git
  plant() {
    git clone -q "$URL" "$WORK/$NAME" &&
    cd "$WORK/$NAME" &&
    if grep -q '^Priority: extra' debian/control; then exit 0; fi &&
    if grep -q '^Priority:' debian/control; then
      sed -i 's/^Priority: .*/Priority: extra/' debian/control
    else
      # lintian-brush drops a Priority: optional, the default.
      sed -i '/^Source:/a Priority: extra' debian/control
    fi &&
    git -c user.name=Maintainer -c user.email="maintainer@$GITEA" commit -qam 'Test: an obsolete priority' &&
    git -c http.extraHeader="Authorization: token $TOKEN" push -q origin "HEAD:$BRANCH"
  }
  check "push a lintian-brush fix to the Gitea copy of $NAME" bash -c "$(declare -f plant); WORK=$WORK NAME=$NAME URL=$URL GITEA=$GITEA TOKEN=$TOKEN BRANCH=$BRANCH; plant"
  # Janitor's images have Breezy 3.3, which has no Gitea forge, so
  # publish cannot open a pull request there: with a "push" publish
  # policy (tests/deploy-test-vars.yml) it pushes the change instead.
  POLICY=propose
  curl -fsS "http://$L:9912/policy" | jq -e 'has("push")' > /dev/null && POLICY=push
else
  NAME=sysvbanner BRANCH=master URL=https://salsa.debian.org/debian/sysvbanner.git
  POLICY=build-only
fi
note "codebase $NAME $URL branch $BRANCH, lintian-fixes publish-policy $POLICY"
post() { curl -fsS -X POST -H 'Content-Type: application/json' "http://$L:9911/$1" -d "$2"; }
codebase() { printf '{"name": "%s", "vcs_type": "git", "branch": "%s", "url": "%s", "branch_url": "%s,branch=%s"}' "$1" "$2" "$3" "$3" "$2"; }
check "runner: add the codebase $NAME" post codebases "[$(codebase "$NAME" "$BRANCH" "$URL")]"
GENERIC=
if grep -q 'name: "generic"' "$CONF"; then
  # The generic campaign builds with ognibuild on the worker: a small
  # Python package, whose build needs nothing beyond the worker image.
  GENERIC=python-wakeonlan
  GURL=https://salsa.debian.org/python-team/packages/python-wakeonlan.git
  GBRANCH=$(git ls-remote --symref "$GURL" HEAD | sed -n 's|^ref: refs/heads/\([^[:space:]]*\)[[:space:]]*HEAD$|\1|p')
  note "generic codebase $GENERIC $GURL branch $GBRANCH"
  check "runner: add the codebase $GENERIC" post codebases "[$(codebase "$GENERIC" "$GBRANCH" "$GURL")]"
fi
cands="{\"codebase\": \"$NAME\", \"campaign\": \"lintian-fixes\", \"publish-policy\": \"$POLICY\"}"
[ -n "$GENERIC" ] && cands+=", {\"codebase\": \"$GENERIC\", \"campaign\": \"generic\", \"publish-policy\": \"build-only\"}"
check "runner: add the candidates" post candidates "[$cands]"
check "runner: schedule lintian-fixes for $NAME" post schedule "{\"codebase\": \"$NAME\", \"campaign\": \"lintian-fixes\"}"
[ -n "$GENERIC" ] && check "runner: schedule generic for $GENERIC" post schedule "{\"codebase\": \"$GENERIC\", \"campaign\": \"generic\"}"

# 3. The runs.
finished() { [ -n "$(psql_j "SELECT id FROM run WHERE campaign = '$1' AND codebase = '$2' AND finish_time IS NOT NULL AND start_time >= '$T0' LIMIT 1")" ]; }
last_run() { psql_j "SELECT id FROM run WHERE campaign = '$1' AND codebase = '$2' AND start_time >= '$T0' ORDER BY finish_time DESC LIMIT 1"; }
result() { psql_j "SELECT result_code FROM run WHERE id = '$1'"; }
describe() { psql_j "SELECT id || ' ' || result_code || ' ' || coalesce(left(description, 300), '') FROM run WHERE id = '$1'"; }
check "lintian-fixes run of $NAME finishes" wait_for "the lintian-fixes run" "$RUN_TIMEOUT" finished lintian-fixes "$NAME"
RUN=$(last_run lintian-fixes "$NAME")
note "lintian-fixes run: $(describe "$RUN")"
if [ "$(result "$RUN")" = nothing-new-to-do ]; then
  # Run again on a host that has already built this change: the checks
  # below take the run that made it.
  RUN=$(psql_j "SELECT id FROM run WHERE campaign = 'lintian-fixes' AND codebase = '$NAME' AND result_code = 'success' ORDER BY finish_time DESC LIMIT 1")
  note "nothing new to do: the checks below take the earlier run $(describe "$RUN")"
fi
check "lintian-fixes run succeeded" test "$(result "$RUN")" = success
if [ -n "$GENERIC" ]; then
  check "generic run of $GENERIC finishes" wait_for "the generic run" "$RUN_TIMEOUT" finished generic "$GENERIC"
  GRUN=$(last_run generic "$GENERIC")
  note "generic run: $(describe "$GRUN")"
  check "generic run succeeded" test "$(result "$GRUN")" = success
fi

# 4. What the lintian-fixes run left behind.
ART=$HOME/janitor/data/artifacts/$RUN
check "artifacts stored: .deb and .changes" bash -c "ls $ART/*.deb && ls $ART/*.changes"
check "debian_build recorded" test -n "$(psql_j "SELECT version FROM debian_build WHERE run_id = '$RUN'")"
check "runner serves the worker log" http_ok "http://$L:9911/log/$RUN/worker.log"
check "runner serves the build log" http_ok "http://$L:9911/log/$RUN/build.log"
check "site serves the build log" http_ok "$SITE/lintian-fixes/pkg/$NAME/$RUN/build.log"
check "site shows the codebase" http_ok "$SITE/lintian-fixes/c/$NAME/"
check "site's API shows the run" bash -c "curl -fsS '$SITE/api/run/$RUN' | jq -e '.run_id // .id' | grep -q '$RUN'"
check "cupboard shows the run" http_ok "$SITE/cupboard/c/$NAME/$RUN/"
check "git store has the result branch" bash -c "git ls-remote '$SITE/git/$NAME' | grep -q lintian-fixes"
check "bzr store answers" http_ok "http://$L:9929/health"

# 5. The diff against the control run, which the runner queues after a success.
# The control run the runner queued after $RUN.
control_finished() { [ -n "$(psql_j "SELECT id FROM run WHERE campaign = 'control' AND codebase = '$NAME' AND finish_time IS NOT NULL AND start_time >= (SELECT finish_time FROM run WHERE id = '$RUN') LIMIT 1")" ]; }
check "control run finishes" wait_for "the control run" "$RUN_TIMEOUT" control_finished
CRUN=$(psql_j "SELECT id FROM run WHERE campaign = 'control' AND codebase = '$NAME' AND finish_time IS NOT NULL AND start_time >= (SELECT finish_time FROM run WHERE id = '$RUN') ORDER BY finish_time LIMIT 1")
note "control run: $(describe "$CRUN")"
check "differ: debdiff of the run against its control run" http_ok "http://$L:9920/debdiff/$CRUN/$RUN"
check "differ: diffoscope of the run against its control run" http_ok -H 'Accept: application/json' "http://$L:9920/diffoscope/$CRUN/$RUN"

# 6. The apt archive: apt-get update in a fresh container, with the archive's key.
check "archive serves its public key" bash -c "curl -fsS http://$L:9914/gpg-key > $WORK/archive.asc && grep -q 'BEGIN PGP PUBLIC KEY BLOCK' $WORK/archive.asc"
check "archive: publish now" curl -fsS -o /dev/null -X POST --data-urlencode campaign=lintian-fixes "http://$L:9914/publish"
inrelease() { curl -fsS "http://$DOMAIN/dists/lintian-fixes/InRelease" | grep -q "^-----BEGIN PGP SIGNED MESSAGE"; }
check "archive publishes a signed InRelease for lintian-fixes" wait_for "InRelease" 900 inrelease
apt_check() {
  podman run --rm --network host -v "$WORK/archive.asc:/etc/apt/keyrings/janitor.asc:ro" docker.io/library/debian:trixie-slim sh -ec "
    echo 'deb [signed-by=/etc/apt/keyrings/janitor.asc] http://$DOMAIN/ lintian-fixes main' > /etc/apt/sources.list.d/janitor.list
    apt-get update -o APT::Update::Error-Mode=any > /dev/null
    apt-cache policy $NAME | grep -q 'jan+lint'"
}
check "apt-get update against the archive, with its key, finds the build" wait_for "the build in the archive" 900 apt_check

# 7. Auto-upload.
if has_unit janitor-auto_upload.service; then
  uploaded() { ls "$HOME"/janitor/data/upload-incoming/*.changes; }
  check "auto-upload: the build is in the incoming directory" wait_for "the upload" 600 uploaded
  check "auto-upload: the upload is signed" bash -c "gpg --homedir $HOME/janitor/gnupg-auto-upload --verify \$(ls $HOME/janitor/data/upload-incoming/*.changes | head -n 1)"
fi

# 8. Review and publishing.
check "publisher (dry run): the run is in the publish-ready list" bash -c "curl -fsS http://$L:9912/publish-ready | grep -q '$RUN'"
if [ -n "$GITEA" ]; then
  # The site's login through Gitea's OAuth2, as the first test user (an
  # owner of the test organisation, so an admin and QA reviewer).
  login() {
    local jar=$WORK/cookies auth loc
    loc=$(curl -fsS -c "$jar" -b "$jar" -o /dev/null -w '%{redirect_url}' "$SITE/login")
    case $loc in "https://$GITEA/login/oauth/authorize"*) ;; *) echo "login sends to $loc"; return 1;; esac
    # Gitea checks the Origin of a form post instead of a CSRF token.
    curl -fsS -c "$jar" -b "$jar" -o /dev/null "https://$GITEA/user/login"
    curl -fsS -c "$jar" -b "$jar" -o /dev/null -H "Origin: https://$GITEA" --data-urlencode user_name=maintainer \
      --data-urlencode "password=$(cat "$HOME/gitea/secrets/maintainer.password")" "https://$GITEA/user/login"
    auth=$(curl -fsS -c "$jar" -b "$jar" -o "$WORK/grant.html" -w '%{redirect_url}' "$loc")
    if [ -z "$auth" ]; then
      # The first time, Gitea asks the user to grant the application access.
      local fields=()
      mapfile -t fields < <(sed -n 's/.*<input type="hidden" name="\([a-z_]*\)" value="\([^"]*\)".*/\1=\2/p' "$WORK/grant.html")
      local args=() f
      for f in "${fields[@]}"; do args+=(--data-urlencode "$f"); done
      auth=$(curl -fsS -c "$jar" -b "$jar" -o /dev/null -w '%{redirect_url}' -H "Origin: https://$GITEA" "${args[@]}" \
        --data-urlencode granted=true "https://$GITEA/login/oauth/grant")
    fi
    case $auth in "$SITE/oauth/callback"*) ;; *) echo "Gitea sends back to $auth"; return 1;; esac
    curl -fsS -c "$jar" -b "$jar" -o /dev/null "$auth"
    # Logged in: the page offers to log out.
    curl -fsS -c "$jar" -b "$jar" "$SITE/cupboard/review" > "$WORK/review.html"
    grep -q 'action="/logout"' "$WORK/review.html"
  }
  check "site login through Gitea, and the cupboard review page as a QA reviewer" login
  check "cupboard: approve the run" curl -fsS -b "$WORK/cookies" -o /dev/null --data-urlencode "run_id=$RUN" \
    --data-urlencode verdict=Approve --data-urlencode review_comment=e2e "$SITE/cupboard/review"
  check "runner: the review is stored" bash -c "curl -fsS http://$L:9911/runs/$RUN/reviews | grep -q approved"
  check "publisher: consider the run now" curl -fsS -o /dev/null -X POST "http://$L:9912/consider/$RUN"
  if [ "$POLICY" = push ]; then
    pushed() { ! curl -fsS -H "Authorization: token $TOKEN" "https://$GITEA/$ORG/$NAME/raw/branch/$BRANCH/debian/control" | grep -q '^Priority: extra'; }
    check "publish pushes the fix to $NAME in Gitea" wait_for "the push" 1200 pushed
    note "Gitea $NAME $BRANCH: $(curl -fsS -H "Authorization: token $TOKEN" "https://$GITEA/api/v1/repos/$ORG/$NAME/commits?sha=$BRANCH&limit=1" | jq -r '.[0] | .sha[:12] + " " + .commit.author.name + ": " + (.commit.message | split("\n")[0])')"
  else
    proposed() { curl -fsS -H "Authorization: token $TOKEN" "https://$GITEA/api/v1/repos/$ORG/$NAME/pulls?state=all" | jq -e 'length > 0'; }
    check "publish opens a pull request in Gitea" wait_for "the pull request" 1200 proposed
  fi
  check "publish records a successful publish of the run" test "$(psql_j "SELECT result_code FROM publish WHERE run_id = '$RUN' ORDER BY timestamp DESC LIMIT 1")" = success
else
  check "cupboard review page answers" bash -c "curl -s -o /dev/null -w '%{http_code}' '$SITE/cupboard/review' | grep -qE '^(200|302|401)$'"
fi

# 9. The dependency server.
if has_unit janitor-ognibuild_dep.service; then
  check "dependency server resolves a requirement" bash -c "curl -fsS -X POST -H 'Content-Type: application/json' http://$L:9934/resolve-apt \
    -d '{\"requirement\": [\"binary\", {\"binary_name\": \"make\"}]}' | jq -e 'index(\"make\") != null'"
fi

# 10. Monitoring.
if has_unit prometheus.service; then
  targets_up() { curl -fsS "http://$L:9090/api/v1/targets?state=active" | jq -e '[.data.activeTargets[] | select(.health != "up")] | length == 0'; }
  check "Prometheus: every target up" wait_for "every target up" 300 targets_up
  note "Prometheus targets down: $(curl -fsS "http://$L:9090/api/v1/targets?state=active" | jq -r '[.data.activeTargets[] | select(.health != "up") | .labels.job + " " + .lastError] | join("; ")')"
  check "Prometheus: the alert rules are valid" podman exec prometheus promtool check rules /etc/prometheus/janitor.rules /etc/prometheus/playbook.rules
  check "Prometheus: the alert rules are loaded" bash -c "curl -fsS http://$L:9090/api/v1/rules | jq -e '.data.groups | length > 0'"
  if has_unit alertmanager.service; then
    check "Alertmanager: ready" http_ok "http://$L:9093/-/ready"
    check "Prometheus sends its alerts to Alertmanager" bash -c "curl -fsS http://$L:9090/api/v1/alertmanagers | jq -e '.data.activeAlertmanagers | length == 1'"
  fi
  GPASS=$(sed -n 's/^GF_SECURITY_ADMIN_PASSWORD=//p' "$HOME/grafana/grafana.env")
  gf() { curl -fsS -u "admin:$GPASS" "http://$L:3300$1"; }
  check "Grafana: both data sources healthy" bash -c "$(declare -f gf); L=$L GPASS='$GPASS'; gf /api/datasources/uid/prometheus/health | jq -e '.status == \"OK\"' && gf /api/datasources/uid/postgres/health | jq -e '.status == \"OK\"'"
  # Every Prometheus query of every dashboard the playbook deployed, as
  # Grafana would send it (its variables set to match everything): each
  # must be valid for Prometheus, and the count with no data yet is noted.
  cat > "$WORK/promq.py" <<'PY'
import glob, json, re, sys, urllib.parse, urllib.request
bad, empty, total = [], 0, 0
for f in sorted(glob.glob(sys.argv[1] + '/*.json')):
    for p in json.load(open(f)).get('panels', []):
        for t in p.get('targets', []):
            if 'expr' not in t or t.get('datasource', {}).get('uid') != 'prometheus':
                continue
            q = re.sub(r'\$\{?__(rate_interval|interval|range)\}?', '5m', t['expr'])
            q = re.sub(r'\$\{?[A-Za-z_]+(:[a-z]+)?\}?', '.*', q)
            total += 1
            try:
                r = json.load(urllib.request.urlopen('http://127.0.0.1:9090/api/v1/query?' + urllib.parse.urlencode({'query': q}), timeout=60))
                empty += not r['data']['result']
            except Exception as e:
                bad.append('%s "%s": %s' % (f.rsplit('/', 1)[-1], p.get('title'), getattr(e, 'read', lambda: str(e).encode())()[:200]))
print('%d queries, %d with no data yet, %d invalid' % (total, empty, len(bad)))
for b in bad[:3]: print(b)
sys.exit(1 if bad else 0)
PY
  check "Grafana: every Prometheus query of the dashboards is valid" python3 "$WORK/promq.py" "$HOME/grafana/dashboards"
  note "dashboard queries: $(python3 "$WORK/promq.py" "$HOME/grafana/dashboards" | head -n 1)"
  for uid in $(gf '/api/search?type=dash-db' | jq -r '.[].uid'); do
    check "Grafana: dashboard $uid loads" bash -c "$(declare -f gf); L=$L GPASS='$GPASS'; gf /api/dashboards/uid/$uid | jq -e '.dashboard.panels | length > 0'"
  done
fi
if curl -fsS -o /dev/null "http://$L:9100/metrics" 2>/dev/null; then
  check "node exporter serves Janitor's pipeline counts" bash -c "curl -fsS http://$L:9100/metrics | grep -q '^janitor_pipeline_items'"
fi
if has_unit jaeger.service; then
  check "Jaeger: traces from the Janitor services" bash -c "curl -fsS http://$L:16686/api/v3/services | jq -e '[.services[] | select(test(\"janitor\"))] | length > 0'"
fi
if has_unit garage.service; then
  check "Garage: the logs are in the bucket" bash -c "podman exec garage /garage bucket info janitor-logs | grep -E 'Objects: *[1-9]'"
fi
if systemctl cat apt-cacher-ng.service > /dev/null 2>&1; then
  check "apt cache: served the builds" bash -c "curl -fsS http://$L:3142/acng-report.html > /dev/null && sudo -n grep -c . /var/log/apt-cacher-ng/apt-cacher.log"
fi
if [ -n "$GITEA" ] && [ -x /usr/local/bin/janitor-mail-filter ] && [ -x /usr/sbin/sendmail ]; then
  mailed() { journalctl --user --since "-10min" -u 'janitor-mail-filter@*' --no-pager -o cat | grep -q .; }
  check "MTA hands the bot's mail to the mail filter" bash -c "printf 'From: gitea@%s\nTo: janitor-bot@%s\nSubject: e2e\n\ne2e\n' $GITEA $GITEA | /usr/sbin/sendmail janitor-bot@$GITEA"
  check "mail filter ran on it" wait_for "the mail filter" 120 mailed
fi
if curl -fsS -o /dev/null "http://$L:9091/-/ready" 2>/dev/null; then
  check "Pushgateway has the worker's metrics" bash -c "curl -fsS http://$L:9091/metrics | grep -q 'job=\"'"
fi

# 11. The DNS guard and the forge cache, each with checks of its own
# (tests/e2e-dns-guard.sh, tests/e2e-forge-cache.sh next to this script).
here=$(dirname "$0")
if systemctl cat janitor-dns-guard.service > /dev/null 2>&1; then
  bash "$here/e2e-dns-guard.sh" "$RESULTS"
fi
if has_unit janitor-forge-cache.service; then
  bash "$here/e2e-forge-cache.sh" "$RESULTS"
fi

total=$(grep -c -E '^(ok|FAIL)' "$RESULTS")
fails=$(grep -c '^FAIL' "$RESULTS")
echo "e2e: $((total - fails)) of $total checks passed"
[ "$fails" = 0 ]
