#!/usr/bin/env bash
set -euo pipefail
# process.sh - Manifest-driven process management for dev servers
# Depends on: core.sh, manifest.sh, ports.sh, okena.sh (sourced below)

# shellcheck source=lib/okena.sh
source "$(dirname "${BASH_SOURCE[0]}")/okena.sh"

# Stable ownership handle inherited by every Hatch-started service descendant.
# Unlike PID files, an open descriptor survives re-parenting and cannot become
# stale via PID reuse. lsof resolves the exact file inode, so workspace paths
# containing spaces or regex metacharacters are safe.
_hatch_owner_file() {
  printf '%s/.hatch/owner' "$(pwd -P)"
}

_hatch_service_owner_file() {
  printf '%s/.hatch/owners/%s' "$(pwd -P)" "$1"
}

_owner_file_pids() {
  local owner_file="$1"
  [[ -f "$owner_file" ]] || return 0
  lsof -t "$owner_file" 2>/dev/null | sort -u
}

_pid_holds_owner_file() {
  local pid="$1"
  local owner_file="$2"
  [[ -f "$owner_file" ]] || return 1
  lsof -t -a -p "$pid" "$owner_file" 2>/dev/null | grep -qx "$pid"
}

# _pid_is_hatch_owned PID
# Verify that a live process still holds this workspace's ownership descriptor.
_pid_is_hatch_owned() {
  _pid_holds_owner_file "$1" "$(_hatch_owner_file)"
}

# _stop_targeted_servers service1 [service2 ...]
# Stops only the named servers from .hatch/pids, preserving other entries.
_stop_targeted_servers() {
  local targets=("$@")
  local tmp_pids
  tmp_pids=$(mktemp)

  while IFS=: read -r name pid port directory; do
    [[ -z "$pid" ]] && continue

    local should_stop=0
    local target
    for target in "${targets[@]}"; do
      if [[ "$target" == "$name" ]]; then
        should_stop=1
        break
      fi
    done

    if [[ $should_stop -eq 1 ]]; then
      local service_owner_file
      service_owner_file=$(_hatch_service_owner_file "$name")
      _info "Stopping $name (PID: $pid)"
      if kill -0 "$pid" 2>/dev/null; then
        if _pid_holds_owner_file "$pid" "$service_owner_file"; then
          # Kill via tree walk (not process group — targeted stop must not affect other servers)
          _kill_tree "$pid"
          sleep 0.5
          if kill -0 "$pid" 2>/dev/null; then
            _kill_tree "$pid" 9
          fi
        else
          _warn "Skipping stale or unowned PID $pid for $name"
        fi
      fi
      if [[ -n "$port" ]] && _check_port "$port"; then
        _force_free_port "$port" "$service_owner_file"
      fi
      _sweep_owner_file "$service_owner_file"
      _success "Stopped $name"
    else
      # Preserve this entry
      echo "$name:$pid:$port:$directory" >> "$tmp_pids"
    fi
  done < .hatch/pids

  mv "$tmp_pids" .hatch/pids
}

# hatch_start_servers [services...]
# Reads DEV_SERVERS from manifest. Format per entry: "name:directory:command:port_offset"
# If services args given, start only those matching by name
# If no args, start all
# For each server: check port, replace {PORT} in command with actual port, start in subshell
# Save PIDs and port info to .hatch/pids
# Print startup URL for each
hatch_start_servers() {
  local target_services=("$@")
  local has_targets=0

  if [[ ${#target_services[@]} -gt 0 ]]; then
    has_targets=1
  fi

  # Create runtime state and the stable process-ownership inode. Truncating an
  # existing file preserves its inode for services still winding down.
  mkdir -p .hatch/owners
  : > .hatch/owner

  # Stop existing servers before starting new ones
  if [[ -f .hatch/pids ]] && [[ -s .hatch/pids ]]; then
    if [[ $has_targets -eq 1 ]]; then
      # Only stop targeted servers, preserve others
      _stop_targeted_servers "${target_services[@]}"
    else
      hatch_stop_servers
      # Clear pid file only when restarting all
      : > .hatch/pids
    fi
  else
    : > .hatch/pids
  fi

  _header "Starting dev servers"

  # Resolve the Okena project once in this shell (cached for the loop below)
  _okena_project_id >/dev/null || true
  local okena_started=0

  # Process dev servers
  while IFS= read -r server_spec; do
    [[ -z "$server_spec" ]] && continue

    # Parse format: "name:directory:command:port_offset"
    local name directory command
    name=$(echo "$server_spec" | cut -d: -f1)
    directory=$(echo "$server_spec" | cut -d: -f2)
    command=$(echo "$server_spec" | cut -d: -f3)

    # Skip if target services specified and this isn't one of them
    if [[ $has_targets -eq 1 ]]; then
      local matched=0
      local target
      for target in "${target_services[@]}"; do
        if [[ "$target" == "$name" ]]; then
          matched=1
          break
        fi
      done
      if [[ $matched -eq 0 ]]; then
        continue
      fi
    fi

    _write_run_env "$name"

    # An okena.yaml service of the same name runs under Okena, visible there
    if _okena_manages "$name"; then
      hatch_okena_start "$name" && okena_started=$((okena_started + 1))
      continue
    fi

    # Resolve port
    local port
    port=$(hatch_resolve_port "$name") || _die "Failed to resolve port for $name"

    # Check if port is available — offer to reclaim if occupied
    if _check_port "$port"; then
      _try_reclaim_port "$port" "Port $port for '$name' is in use by" || true
      if _check_port "$port"; then
        _error "Port $port for service '$name' is already in use"
        _report_port_user "$port"
        continue
      fi
    fi

    # Replace the {PORT} and {BIND_HOST} placeholders in the command
    local resolved_command owner_file service_owner_file
    resolved_command=$(_resolve_dev_command "$command" "$port")
    owner_file=$(_hatch_owner_file)
    service_owner_file=$(_hatch_service_owner_file "$name")
    : > "$service_owner_file"

    _info "Starting $name in $directory on port $port"

    # Start server in background, detached so it survives parent exit. Every
    # descendant inherits the workspace and per-service ownership descriptors,
    # including tools that re-parent after the PID file is lost.
    local log_file="$PWD/.hatch/${name}.log"
    (
      _load_run_env "$name"
      cd "$directory" || exit 1
      # The manifest command is intentionally shell-split into argv here.
      # shellcheck disable=SC2086
      _pkg_run $resolved_command 8<"$owner_file" 9<"$service_owner_file" > "$log_file" 2>&1
    ) &

    local pid=$!
    disown "$pid" 2>/dev/null || true
    _watch_workspace "$pid"

    # Save PID and info
    echo "$name:$pid:$port:$directory" >> .hatch/pids

    _success "Started $name (PID: $pid) - http://localhost:$port?_hatch=$(_urlencode "$WORKSPACE_NAME")"
  done < <(_parse_services DEV_SERVERS)

  if [[ ! -s .hatch/pids ]] && [[ $okena_started -eq 0 ]]; then
    _warn "No servers started"
  fi
}

# _tree_snapshot PID
# Prints "pid<TAB>command" for PID and every descendant (depth-first).
_tree_snapshot() {
  local pid="$1" child cmd
  cmd=$(ps -o command= -p "$pid" 2>/dev/null) || return 0
  printf '%s\t%s\n' "$pid" "$cmd"
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do
    _tree_snapshot "$child"
  done
}

# _signal_snapshot SIGNAL SNAPSHOT
# Signals each snapshot PID whose command line is unchanged, so a PID reused by
# an unrelated process since the snapshot is never hit.
_signal_snapshot() {
  local sig="$1" snapshot="$2" pid cmd
  while IFS=$'\t' read -r pid cmd; do
    [[ -z "$pid" ]] && continue
    [[ "$(ps -o command= -p "$pid" 2>/dev/null || true)" == "$cmd" ]] || continue
    kill -"$sig" "$pid" 2>/dev/null || true
  done <<< "$snapshot"
}

# _watch_workspace PID
# Detached guard against orphans: when the workspace's .hatch directory
# disappears while PID still runs (worktree deleted without `hatch down`), it
# kills PID's tree, including descendants that re-parented since the last look.
# Ends by itself with PID. Costs one sleeping shell per server.
_watch_workspace() {
  local pid="$1" root
  root=$(pwd -P)
  # Double fork: the guard re-parents to init, so it is neither a descendant of
  # the server (a supervisor's tree kill, its own snapshot) nor of this shell.
  (
    (
      # Hold no ownership descriptors or terminal: sweeps must not count the
      # guard as a server, and it must outlive the shell that started it.
      exec 8<&- 9<&- </dev/null >/dev/null 2>&1
      trap '' HUP
      local snapshot="" current
      while kill -0 "$pid" 2>/dev/null; do
        current=$(_tree_snapshot "$pid")
        if [[ ! -d "$root/.hatch" ]]; then
          _signal_snapshot TERM "$current"$'\n'"$snapshot"
          sleep 3
          _signal_snapshot KILL "$current"$'\n'"$snapshot"
          exit 0
        fi
        snapshot="$current"
        sleep "${HATCH_WATCH_INTERVAL:-10}"
      done
    ) &
  )
}

# _write_run_env NAME
# Records HATCH_RUN_ENV ("KEY=value KEY2=value", values without spaces) for
# NAME, or clears an earlier record when it is unset. A server started by a
# supervisor (Okena) does not inherit the caller's environment, so this is how
# a per-call override (e.g. an allowed dev host) reaches it.
_write_run_env() {
  local name="$1" file assignment
  file=".hatch/run-env/${name}"
  if [[ -z "${HATCH_RUN_ENV:-}" ]]; then
    rm -f "$file"
    return 0
  fi
  mkdir -p .hatch/run-env
  : > "$file"
  for assignment in $HATCH_RUN_ENV; do
    [[ "$assignment" == *=* ]] || _die "HATCH_RUN_ENV entry '$assignment' is not KEY=value"
    [[ "${assignment%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || _die "HATCH_RUN_ENV key '${assignment%%=*}' is not a variable name"
    printf 'export %s=%q\n' "${assignment%%=*}" "${assignment#*=}" >> "$file"
  done
}

# _load_run_env NAME
_load_run_env() {
  local file=".hatch/run-env/$1"
  # shellcheck source=/dev/null
  [[ -f "$file" ]] && source "$file"
  return 0
}

# hatch_run_server NAME
# Execs one DEV_SERVERS entry in the foreground (replaces the shell; never
# returns). No .hatch/pids entry: the supervisor owns the process. It holds the
# workspace and per-service ownership descriptors like a `hatch up` server, so
# stop/down sweeps still reach it, and _watch_workspace ends it if the worktree
# is deleted under a supervisor that keeps running.
hatch_run_server() {
  local target="$1"
  local server_spec name directory command found=0

  while IFS= read -r server_spec; do
    [[ -z "$server_spec" ]] && continue
    name=$(echo "$server_spec" | cut -d: -f1)
    if [[ "$name" == "$target" ]]; then
      directory=$(echo "$server_spec" | cut -d: -f2)
      command=$(echo "$server_spec" | cut -d: -f3)
      found=1
      break
    fi
  done < <(_parse_services DEV_SERVERS)

  if [[ $found -eq 0 ]]; then
    _die "Unknown dev server '$target'. DEV_SERVERS: $(_parse_services DEV_SERVERS | cut -d: -f1 | tr '\n' ' ')"
  fi

  local port
  port=$(hatch_resolve_port "$target") || _die "Failed to resolve port for $target"
  if _check_port "$port"; then
    _error "Port $port for '$target' is already in use (another 'hatch up'/'hatch run' of this service?)"
    _report_port_user "$port"
    exit 1
  fi

  mkdir -p .hatch/owners
  [[ -f .hatch/owner ]] || : > .hatch/owner
  local owner_file service_owner_file
  owner_file=$(_hatch_owner_file)
  service_owner_file=$(_hatch_service_owner_file "$target")
  [[ -f "$service_owner_file" ]] || : > "$service_owner_file"

  _watch_workspace "$$"
  _load_run_env "$target"

  _info "Running $target in $directory on http://localhost:$port" >&2
  # Same log file as a `hatch up` server, so tools that read .hatch/<name>.log
  # keep working; the supervisor's terminal still shows the output.
  local log_file
  log_file="$(pwd -P)/.hatch/${target}.log"
  exec > >(tee "$log_file") 2>&1
  cd "$directory" || _die "Directory not found: $directory"
  exec 8<"$owner_file" 9<"$service_owner_file"
  # The manifest command is intentionally shell-split into argv here.
  # shellcheck disable=SC2086
  _pkg_exec $(_resolve_dev_command "$command" "$port")
}

# _resolve_dev_command COMMAND PORT
# Replaces the DEV_SERVERS placeholders: {PORT} with the allocated port, {BIND_HOST} with the manifest's interface.
_resolve_dev_command() {
  local resolved=${1//\{PORT\}/$2}
  printf '%s\n' "${resolved//\{BIND_HOST\}/${BIND_HOST:-127.0.0.1}}"
}

# hatch_stop_servers
# Reads .hatch/pids, kills each PID and its children, removes pid file.
# Uses three ownership-checked layers to handle orphaned descendants:
#   1. Recursive tree kill via pgrep -P
#   2. Port-based sweep via lsof (only Hatch-marked listeners)
#   3. Ownership-marker sweep (catches daemonized/non-listening descendants)
hatch_stop_servers() {
  # Okena-supervised servers first: Okena would otherwise report them crashed
  _okena_project_id >/dev/null || true
  hatch_okena_stop_all

  if [[ ! -f .hatch/pids ]]; then
    _warn "PID metadata is missing; sweeping workspace processes instead"
    hatch_sweep_orphans
    _success "Workspace orphan sweep complete"
    return 0
  fi

  _header "Stopping dev servers"

  while IFS=: read -r name pid port directory; do
    [[ -z "$pid" ]] && continue

    _info "Stopping $name (PID: $pid)"

    if kill -0 "$pid" 2>/dev/null; then
      if _pid_is_hatch_owned "$pid"; then
        # Layer 1: Kill the tree via parent-child walk. Do not signal the
        # process group: Hatch does not own it, and it may include the user's
        # terminal or unrelated tools.
        _kill_tree "$pid"

        # Wait a moment for graceful shutdown
        sleep 0.5

        # Force kill if root is still running
        if kill -0 "$pid" 2>/dev/null; then
          _kill_tree "$pid" 9
        fi
      else
        _warn "Skipping stale or unowned PID $pid for $name"
      fi
    fi

    # Layer 2: Sweep the port for orphaned processes (e.g. esbuild)
    if [[ -n "$port" ]] && _check_port "$port"; then
      _force_free_port "$port"
    fi

    # Layer 3: Kill any remaining descendants attributed to this service.
    # Catches non-listening orphans (e.g. esbuild bundler) that escaped layers 1-2
    # because they called setsid() and don't hold a port.
    if [[ -n "$directory" ]]; then
      _sweep_owner_file "$(_hatch_service_owner_file "$name")"
    fi

    _success "Stopped $name"
  done < .hatch/pids

  # Remove pid file
  rm -f .hatch/pids

  # Final sweep: catch any remaining orphans from the project root
  # (covers processes spawned from root node_modules/ that individual
  # server-directory sweeps above may have missed)
  _sweep_workspace_processes "."

  _success "All servers stopped"
}

# hatch_sweep_orphans
# Standalone orphan sweep that works without .hatch/pids. It targets only
# processes holding the ownership descriptor opened by hatch_start_servers.
# Safe to call repeatedly and cannot match paths from unrelated command lines.
hatch_sweep_orphans() {
  _sweep_workspace_processes "."
}

# _kill_tree PID [SIGNAL]
# Recursively kill a process and all its descendants (depth-first)
_kill_tree() {
  local pid=$1
  local sig=${2:-TERM}
  local children
  children=$(pgrep -P "$pid" 2>/dev/null) || true
  local child
  for child in $children; do
    _kill_tree "$child" "$sig"
  done
  kill -"$sig" "$pid" 2>/dev/null || true
}

# _force_free_port PORT [OWNER_FILE]
# Non-interactive: kills only listeners holding the requested ownership file
# (workspace-wide by default). A stale port record must never terminate a
# process that merely reused the same port or belongs to a sibling service.
_force_free_port() {
  local port="$1"
  local owner_file="${2:-$(_hatch_owner_file)}"
  local pids p killed_any=0
  pids=$(lsof -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null) || true
  [[ -z "$pids" ]] && return 0

  for p in $pids; do
    if _pid_holds_owner_file "$p" "$owner_file"; then
      _kill_tree "$p"
      killed_any=1
    else
      _warn "Skipping unowned listener PID $p on stale port $port"
    fi
  done
  [[ $killed_any -eq 0 ]] && return 0
  sleep 0.5

  # Force kill only owned survivors.
  pids=$(lsof -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null) || true
  for p in $pids; do
    if _pid_holds_owner_file "$p" "$owner_file"; then
      _kill_tree "$p" 9
    fi
  done

  # Wait for an owned listener to release the port (up to 3s).
  local attempts=0
  while _check_port "$port" && [[ $attempts -lt 6 ]]; do
    sleep 0.5
    attempts=$((attempts + 1))
  done
}

# _sweep_owner_file FILE
# Kill every marked anchor and its current descendants. Tree walking matters for
# children that deliberately close inherited descriptors but remain attached to
# an owned wrapper.
_sweep_owner_file() {
  local owner_file="$1"
  local owner_pids p
  owner_pids=$(_owner_file_pids "$owner_file") || true
  [[ -z "$owner_pids" ]] && return 0

  for p in $owner_pids; do
    [[ "$p" == "$$" ]] && continue
    _kill_tree "$p"
  done
  sleep 0.3

  owner_pids=$(_owner_file_pids "$owner_file") || true
  for p in $owner_pids; do
    [[ "$p" == "$$" ]] && continue
    _kill_tree "$p" 9
  done
}

# _sweep_workspace_processes DIRECTORY
# Last-resort cleanup by inherited ownership descriptor. DIRECTORY is retained in
# the API for compatibility with existing callers; ownership is workspace-wide.
_sweep_workspace_processes() {
  : "${1:-.}"
  _sweep_owner_file "$(_hatch_owner_file)"
}

# _try_reclaim_port PORT [WARNING_PREFIX]
# Finds the process listening on PORT via lsof, warns with the given prefix,
# and interactively offers to kill it. Returns 0 if killed, 1 otherwise.
# Note: lsof -t may return multiple PIDs (fork-based servers, SO_REUSEPORT);
# we take the first and rely on _kill_tree to handle the process tree.
_try_reclaim_port() {
  local port="$1"
  local warn_prefix="${2:-Port $port is in use by}"
  local stale_pid
  stale_pid=$(lsof -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null | head -1)
  [[ -z "$stale_pid" ]] && return 1

  _warn "${warn_prefix} PID $stale_pid"

  if [[ -t 0 ]]; then
    local confirm
    read -r -p "  Kill PID $stale_pid to free port $port? [y/N] " confirm || confirm=n
    if [[ "$confirm" == "y" ]] || [[ "$confirm" == "Y" ]]; then
      _kill_tree "$stale_pid"
      sleep 0.5
      if kill -0 "$stale_pid" 2>/dev/null; then
        _kill_tree "$stale_pid" 9
        sleep 0.5
      fi
      # Wait for port to actually be released (up to 3s)
      local attempts=0
      while _check_port "$port" && [[ $attempts -lt 6 ]]; do
        sleep 0.5
        attempts=$((attempts + 1))
      done
      return 0
    fi
  else
    _info "Run 'kill $stale_pid' to free port $port"
  fi
  return 1
}

# _service_listening NAME PORT
# True when a listener on PORT belongs to service NAME: it or an ancestor holds
# the service's ownership descriptor (bun does not pass inherited descriptors
# to its children, so the listener itself often lacks it). Covers servers
# without a .hatch/pids entry (`hatch run`, Okena services).
_service_listening() {
  local name="$1" port="$2" owner p depth
  owner=$(_hatch_service_owner_file "$name")
  for p in $(lsof -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null || true); do
    depth=0
    while [[ -n "$p" ]] && [[ "$p" -gt 1 ]] && [[ $depth -lt 8 ]]; do
      _pid_holds_owner_file "$p" "$owner" && return 0
      p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ') || break
      depth=$((depth + 1))
    done
  done
  return 1
}

# hatch_server_status
# Reads .hatch/pids, checks each PID, prints running/stopped status and URLs
hatch_server_status() {
  _header "Server status"

  local server_spec name port pid has_running=0 has_known=0 how
  while IFS= read -r server_spec; do
    [[ -z "$server_spec" ]] && continue
    name=$(echo "$server_spec" | cut -d: -f1)
    port=$(hatch_resolve_port "$name" 2>/dev/null) || port=""
    pid=$(grep "^${name}:" .hatch/pids 2>/dev/null | tail -1 | cut -d: -f2) || pid=""
    how=""
    _okena_manages "$name" && how="Okena service"

    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null \
      && _pid_holds_owner_file "$pid" "$(_hatch_service_owner_file "$name")"; then
      _success "$name (PID: $pid) - RUNNING - http://localhost:$port?_hatch=$(_urlencode "$WORKSPACE_NAME")"
      has_running=1
    elif [[ -n "$port" ]] && _service_listening "$name" "$port"; then
      _success "$name (${how:-hatch run}) - RUNNING - http://localhost:$port?_hatch=$(_urlencode "$WORKSPACE_NAME")"
      has_running=1
    elif [[ -n "$pid" ]] || [[ -n "$how" ]]; then
      _warn "$name${how:+ ($how)} - STOPPED"
      has_known=1
    fi
  done < <(_parse_services DEV_SERVERS)

  if [[ $has_running -eq 0 ]] && [[ $has_known -eq 0 ]]; then
    _info "No servers are running"
  elif [[ $has_running -eq 0 ]]; then
    _info "No servers are currently running"
  fi
}
