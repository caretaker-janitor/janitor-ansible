#!/bin/bash
# lint.sh: every static check, the same locally and in CI (.github/workflows/lint.yml).
# Runs each check, prints ok or FAIL per check, and exits 1 when any failed.
# Needs the tools of .github/requirements-ci.txt (ansible-core, ansible-lint,
# yamllint, zizmor, actionlint) with the collections of ansible/requirements.yml,
# plus ruby and shellcheck. Without an actionlint binary it runs actionlint's
# image from Docker Hub with podman or docker.
set -uo pipefail
top=$(cd "$(dirname "$0")/.." && pwd)
cd "$top" || exit 2
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
fails=0

check() {
  local name=$1; shift
  if "$@" > "$out/log" 2>&1; then
    echo "ok    $name"
  else
    fails=$((fails + 1))
    echo "FAIL  $name"
    sed 's/^/      /' "$out/log" | tail -n 40
  fi
}

pinned() {
  # Every action as owner/repo@<40 hex> # vX.Y.Z.
  ! grep -rnE '^\s*(- )?uses:' .github/workflows | grep -vE '@[0-9a-f]{40} # v[0-9]'
}
render() {
  local scenario=$1 dir extra=()
  dir=$(mktemp -d -p "$out")
  [ "$scenario" = all-on ] && extra=(-e @tests/render-all-on.yml)
  ansible-playbook -i tests/render-inventory.ini tests/render.yml -e "render_out=$dir" "${extra[@]}"
}
run_actionlint() {
  # The files named, so it also runs outside a git checkout.
  local files=(.github/workflows/*.yml)
  if command -v actionlint > /dev/null; then
    actionlint "${files[@]}"
  else
    local engine
    engine=$(command -v podman || command -v docker) || { echo "no actionlint, podman or docker"; return 1; }
    "$engine" run --rm -v "$top:/repo:ro" -w /repo docker.io/rhysd/actionlint:1.7.12 "${files[@]}"
  fi
}

check "every action pinned by commit SHA" pinned
check "yamllint --strict" yamllint --strict .
check "ansible-lint (production profile)" ansible-lint --nocolor
check "syntax check" bash -c "cd ansible && ansible-playbook --syntax-check site.yml"
check "inventory" bash -c "cd ansible && ansible-inventory --graph"
check "render every template, options off" render default
check "render every template, options on" render all-on
check "Vagrantfiles parse" ruby -c Vagrantfile Vagrantfile.multi-host
check "shellcheck" shellcheck tests/*.sh
check "actionlint" run_actionlint
check "zizmor (offline)" zizmor --offline --no-progress .github/

echo "lint: $fails failed"
[ "$fails" = 0 ]
