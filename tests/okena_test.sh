#!/usr/bin/env bash
# shellcheck disable=SC2329
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

hatch_services_come_from_okena_yaml() (
  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  cd "$tmp"
  cat > okena.yaml <<'YAML'
services:
  - name: admin # Admin
    command: hatch run admin
  - name: docs
    command: bun run docs
  - name: sb
    command: "/opt/hatch/bin/hatch run sb"
  - name: web
    command: hatch run api
YAML
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/okena.sh"
  [[ "$(_okena_hatch_services | tr '\n' ' ')" == "admin sb " ]] || fail "unexpected services: $(_okena_hatch_services)"
  _okena_declares admin || fail "commented name not matched"
  _okena_declares adm && fail "prefix matched"
  return 0
)

project_is_matched_by_exact_path() (
  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  mkdir -p "$tmp/ws"
  cd "$tmp/ws"
  : > okena.yaml
  local here
  here=$(pwd -P)
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/okena.sh"
  okena() {
    cat <<JSON
{
  "projects": [
    {
      "id": "p-other",
      "name": "x",
      "path": "${here}-2",
      "terminals": [{ "id": "t1" }]
    },
    {
      "id": "p-here",
      "name": "x",
      "path": "${here}",
      "git": { "branch": "x" }
    }
  ]
}
JSON
  }
  [[ "$(_okena_project_id)" == "p-here" ]] || fail "wrong project: $(_okena_project_id)"

  _HATCH_OKENA_PROJECT=""
  HATCH_OKENA=0 _okena_project_id >/dev/null && fail "HATCH_OKENA=0 did not disable delegation"
  return 0
)

no_okena_yaml_means_no_delegation() (
  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  cd "$tmp"
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/okena.sh"
  okena() { fail "okena must not be called without okena.yaml"; }
  _okena_manages admin && fail "managed without okena.yaml"
  return 0
)

run_env_reaches_a_supervised_server() (
  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  cd "$tmp"
  mkdir -p .hatch
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/core.sh"
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/process.sh"
  HATCH_RUN_ENV='ALLOWED_HOST=box.example.ts.net MODE=a=b' _write_run_env admin
  (
    _load_run_env admin
    [[ "$ALLOWED_HOST" == "box.example.ts.net" ]] || fail "ALLOWED_HOST not forwarded"
    [[ "$MODE" == "a=b" ]] || fail "value with = mangled"
  )
  HATCH_RUN_ENV='' _write_run_env admin
  [[ ! -f .hatch/run-env/admin ]] || fail "run env not cleared"
  if (HATCH_RUN_ENV='bad-key=1' _write_run_env admin) 2>/dev/null; then
    fail "invalid key accepted"
  fi
  return 0
)

hatch_services_come_from_okena_yaml
run_env_reaches_a_supervised_server
project_is_matched_by_exact_path
no_okena_yaml_means_no_delegation
echo "okena delegation tests passed"
