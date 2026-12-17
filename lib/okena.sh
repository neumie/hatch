#!/usr/bin/env bash
# okena.sh - Dev servers as Okena services
# Depends on: core.sh
#
# Okena (terminal multiplexer) supervises the services a workspace declares in
# its okena.yaml: it shows them, stops them (SIGKILL of the whole tree) and
# kills them when the worktree is closed or removed. When a DEV_SERVERS entry
# has an okena.yaml service of the same name (whose command is
# `hatch run <name>`), `hatch up` / `restart` / `stop` / `down` drive that
# service through the okena CLI instead of daemonizing the server, so no dev
# server runs outside Okena's view. Without Okena (CI, another terminal app,
# a workspace Okena does not know) everything works as before.
#
# HATCH_OKENA=0 turns the delegation off.

_HATCH_OKENA_PROJECT=""

# _okena_project_id
# Prints the Okena project id whose path is this workspace, or returns 1.
# Matches by id, never by name: `okena service` resolves names first-match, and
# worktrees of different repos can share a branch name.
_okena_project_id() {
  if [[ "$_HATCH_OKENA_PROJECT" == "-" ]]; then
    return 1
  elif [[ -n "$_HATCH_OKENA_PROJECT" ]]; then
    echo "$_HATCH_OKENA_PROJECT"
    return 0
  fi

  _HATCH_OKENA_PROJECT="-"
  [[ "${HATCH_OKENA:-1}" == "0" ]] && return 1
  [[ -f okena.yaml ]] || return 1
  command -v okena >/dev/null 2>&1 || return 1

  local here json id
  here=$(pwd -P)
  json=$(okena ls --json 2>/dev/null) || return 1
  # Each project object starts with "id", "name", "path"; nested objects come
  # later, so after joining the pretty-printed lines, splitting at "{" keeps a
  # project's id and path in one chunk.
  id=$(printf '%s' "$json" | tr -d '\n' | tr -s ' ' | tr '{' '\n' \
    | grep -F "\"path\": \"$here\"" \
    | sed -n 's/^ *"id": "\([^"]*\)".*/\1/p' | head -1) || true
  [[ -n "$id" ]] || return 1

  _HATCH_OKENA_PROJECT="$id"
  echo "$id"
}

# _okena_declares NAME
# True when okena.yaml declares a service called NAME.
_okena_declares() {
  local name="$1"
  [[ -f okena.yaml ]] || return 1
  grep -Eq "^[[:space:]]*-?[[:space:]]*name:[[:space:]]*[\"']?${name}[\"']?[[:space:]]*(#.*)?$" okena.yaml
}

# _okena_manages NAME
# True when an okena.yaml service runs `hatch run NAME` and Okena knows this
# workspace as a project.
_okena_manages() {
  _okena_hatch_services | grep -qx -- "$1" && _okena_project_id >/dev/null
}

# _okena_service_status NAME
# Prints stopped|starting|running|crashed|restarting (empty when unknown).
_okena_service_status() {
  local name="$1" project
  project=$(_okena_project_id) || return 1
  okena services "$project" 2>/dev/null | awk -F '\t' -v n="$name" '$2 == n && $4 == "okena" { print $3; exit }'
}

# hatch_okena_start NAME
# Starts (or restarts, when already up) the Okena service NAME.
hatch_okena_start() {
  local name="$1" project action=start
  project=$(_okena_project_id) || return 1
  local status
  status=$(_okena_service_status "$name") || true
  if [[ -z "$status" ]]; then
    # okena.yaml gained the service after Okena loaded the project: reload it
    okena action "{\"action\":\"reload_services\",\"project_id\":\"$project\"}" >/dev/null 2>&1 || true
    sleep 1
    status=$(_okena_service_status "$name") || true
  fi
  case "$status" in
    running | starting | restarting) action=restart ;;
  esac
  _info "Okena service $name: $action"
  if okena service "$action" "$name" "$project" >/dev/null; then
    _success "Started $name as an Okena service (stop: 'hatch stop' or 'okena service stop $name $project')"
  else
    _error "Okena service $name did not start; see its terminal in Okena"
    return 1
  fi
}

# _okena_hatch_services
# Names of the okena.yaml services named like the server their command runs:
# `name: X` followed by `command: [.../]hatch run X`. A service named otherwise
# is not delegated (Hatch addresses it by the server's name).
_okena_hatch_services() {
  [[ -f okena.yaml ]] || return 0
  awk '
    /^[[:space:]]*-?[[:space:]]*name:/ {
      line = $0; sub(/^[[:space:]]*-?[[:space:]]*name:[[:space:]]*/, "", line)
      sub(/[[:space:]]*#.*$/, "", line); gsub(/["\047]/, "", line); name = line; next
    }
    /^[[:space:]]*command:/ {
      if (match($0, /hatch run [A-Za-z0-9_-]+/)) {
        server = substr($0, RSTART + 10, RLENGTH - 10)
        if (server == name) print server
      }
    }
  ' okena.yaml
}

# hatch_okena_stop_all
# Stops every running Okena service of this workspace that runs a Hatch dev
# server. Needs no manifest: the names come from okena.yaml.
hatch_okena_stop_all() {
  local project name status
  project=$(_okena_project_id) || return 0
  for name in $(_okena_hatch_services); do
    status=$(_okena_service_status "$name") || true
    case "$status" in
      running | starting | restarting | crashed)
        _info "Stopping Okena service $name"
        okena service stop "$name" "$project" >/dev/null 2>&1 || _warn "Could not stop Okena service $name"
        ;;
    esac
  done
}
