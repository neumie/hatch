#!/usr/bin/env bash
# shellcheck disable=SC2329
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# Keep the real ~/.config/hatch (port registry, secrets) out of the tests.
HATCH_TEST_HOME=$(mktemp -d)
trap 'rm -rf "$HATCH_TEST_HOME"' EXIT
export HATCH_CONFIG="$HATCH_TEST_HOME/config" HATCH_SECRETS="$HATCH_TEST_HOME/secrets" HATCH_PROJECTS="$HATCH_TEST_HOME/projects"
export HATCH_DATA="$HATCH_TEST_HOME/data"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

load_libs() {
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/core.sh"
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/manifest.sh"
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/ports.sh"
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/docker.sh"
  # shellcheck source=/dev/null
  source "$REPO_ROOT/lib/process.sh"
  _info() { :; }
  _success() { :; }
}

write_manifest() {
  mkdir -p .hatch
  {
    echo 'PROJECT_NAME="bind-test"'
    echo 'DOCKER_SERVICES="'
    echo '  postgres:5432'
    echo '  minio:9000,9001'
    echo '"'
    echo 'DOCKER_EXTRAS="adminer:8080"'
    echo "$1"
  } > .hatch/hatch.conf
}

manifest_defaults_to_loopback() (
  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  cd "$tmp"
  load_libs
  unset BIND_HOST HATCH_BIND_HOST
  write_manifest ''
  hatch_load_manifest bind-test
  [[ "$BIND_HOST" == "127.0.0.1" ]] || fail "default BIND_HOST is '$BIND_HOST'"
)

manifest_and_env_override_bind_host() (
  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  cd "$tmp"
  load_libs
  unset BIND_HOST HATCH_BIND_HOST
  write_manifest 'BIND_HOST="0.0.0.0"'
  hatch_load_manifest bind-test
  [[ "$BIND_HOST" == "0.0.0.0" ]] || fail "manifest BIND_HOST ignored: '$BIND_HOST'"

  unset BIND_HOST
  HATCH_BIND_HOST=192.168.1.5 hatch_load_manifest bind-test
  [[ "$BIND_HOST" == "192.168.1.5" ]] || fail "HATCH_BIND_HOST does not win over the manifest: '$BIND_HOST'"
)

bind_prefix_per_host() (
  load_libs
  local host expected actual
  while IFS='|' read -r host expected; do
    actual=$(BIND_HOST="$host" _docker_bind_prefix)
    [[ "$actual" == "$expected" ]] || fail "BIND_HOST='$host': expected prefix '$expected', got '$actual'"
  done <<'EOF'
127.0.0.1|127.0.0.1:
192.168.1.5|192.168.1.5:
0.0.0.0|
|
::|
[::]|
::1|[::1]:
[::1]|[::1]:
EOF
)

override_publishes_on_bind_host() (
  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  cd "$tmp"
  load_libs
  DOCKER_SERVICES=$'\n  postgres:5432\n  minio:9000,9001\n'
  DOCKER_EXTRAS="adminer:8080"
  DOCKER_ENV=""

  BIND_HOST=127.0.0.1 hatch_write_docker_override ws
  grep -qF '      - "127.0.0.1:${PORTMAP_postgres_5432}:5432"' docker-compose.override.yaml || fail "postgres not on 127.0.0.1"
  grep -qF '      - "127.0.0.1:${PORTMAP_minio_9001}:9001"' docker-compose.override.yaml || fail "second minio port not on 127.0.0.1"
  grep -qF '      - "127.0.0.1:${PORTMAP_adminer_8080}:8080"' docker-compose.override.yaml || fail "extra not on 127.0.0.1"
  [[ $(grep -c '^      - "' docker-compose.override.yaml) -eq 4 ]] || fail "expected 4 port lines"

  BIND_HOST=0.0.0.0 hatch_write_docker_override ws
  grep -qF '      - "${PORTMAP_postgres_5432}:5432"' docker-compose.override.yaml || fail "0.0.0.0 must keep the unprefixed mapping"
  if grep -q '0\.0\.0\.0' docker-compose.override.yaml; then fail "0.0.0.0 must not be written"; fi
)

check_port_sees_docker_mappings_on_any_ip() (
  load_libs
  lsof() { return 1; }
  ss() { return 1; }
  HATCH_PLATFORM=darwin
  docker() {
    if [[ "$1" == "ps" ]]; then
      echo "127.0.0.1:43161->5432/tcp"
      echo "0.0.0.0:43162->9000/tcp, [::]:43162->9000/tcp"
      echo "[::1]:43163->8080/tcp"
      echo "127.0.0.1:143164->8025/tcp"
    fi
  }
  local port
  for port in 43161 43162 43163; do
    _check_port "$port" || fail "_check_port misses the Docker mapping on $port"
  done
  if _check_port 43164; then fail "_check_port matched 43164 inside 143164"; fi
)

dev_command_placeholders() (
  load_libs
  local out
  out=$(BIND_HOST=127.0.0.1 _resolve_dev_command "vite --port {PORT} --host {BIND_HOST}" 43170)
  [[ "$out" == "vite --port 43170 --host 127.0.0.1" ]] || fail "got '$out'"
  out=$(BIND_HOST=0.0.0.0 _resolve_dev_command "wrangler dev --ip {BIND_HOST} --port {PORT}" 8787)
  [[ "$out" == "wrangler dev --ip 0.0.0.0 --port 8787" ]] || fail "got '$out'"
  out=$(BIND_HOST=127.0.0.1 _resolve_dev_command "vite --port {PORT} --host 0.0.0.0" 5173)
  [[ "$out" == "vite --port 5173 --host 0.0.0.0" ]] || fail "a literal host must stay untouched, got '$out'"
)

manifest_defaults_to_loopback
manifest_and_env_override_bind_host
bind_prefix_per_host
override_publishes_on_bind_host
check_port_sees_docker_mappings_on_any_ip
dev_command_placeholders
echo "bind host tests passed"
