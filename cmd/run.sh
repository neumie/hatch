#!/usr/bin/env bash
# run.sh - Run one dev server in the foreground (for process managers, e.g. Okena services)
# Sources: manifest, ports, docker, process
#
# `hatch up` daemonizes servers so they outlive the shell; a supervisor (Okena
# service, systemd, a terminal tab) needs the opposite: the server in the
# foreground, exiting with its supervisor. `hatch run <name>` resolves the same
# DEV_SERVERS entry and port as `hatch up <name>`, then execs the command. It
# also inherits the workspace ownership descriptors, so `hatch stop`/`hatch down`
# still sweep it.

source "$HATCH_LIB/manifest.sh"
source "$HATCH_LIB/ports.sh"
source "$HATCH_LIB/docker.sh"
source "$HATCH_LIB/process.sh"

SERVICE_NAME="${1:-}"
if [[ -z "$SERVICE_NAME" ]] || [[ $# -gt 1 ]]; then
  _die "Usage: hatch run <service>   (one DEV_SERVERS name; see 'hatch status')"
fi

PROJECT_NAME=$(hatch_detect_project)
WORKSPACE_NAME=$(hatch_resolve_workspace)
hatch_load_manifest "$PROJECT_NAME" >/dev/null
hatch_generate_ports "$WORKSPACE_NAME" "$PROJECT_NAME" >/dev/null
hatch_allocate_ports >/dev/null

# Unlike `hatch up`, never starts Docker: a Storybook needs none, and a
# supervisor (Okena) shows and starts the Compose services itself.
if ! hatch_docker_running; then
  _warn "Docker services of this workspace are not running (Okena lists them as services; 'hatch up' starts them too)" >&2
fi

hatch_run_server "$SERVICE_NAME"
