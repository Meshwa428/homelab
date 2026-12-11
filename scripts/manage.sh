#!/bin/bash
# =============================================================================
# manage.sh — Homelab Service Manager
# =============================================================================
# Services are auto-discovered by finding all compose.yml files in the repo.
# Boot order is derived automatically via topological sort.
# Only services with dependencies need to be declared — in scripts/services.dep
# Circular dependencies are detected and blocked before anything starts.
# =============================================================================

set -euo pipefail

# --- Config ------------------------------------------------------------------
HOMELAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPS_FILE="$HOMELAB_DIR/scripts/services.dep"

# --- Parse HEAL_BLACKLIST from shared/.env if present -------------------------
HEAL_BLACKLIST=""
if [[ -f "$HOMELAB_DIR/shared/.env" ]]; then
  HEAL_BLACKLIST=$(grep -E "^HEAL_BLACKLIST=" "$HOMELAB_DIR/shared/.env" | cut -d'=' -f2- | sed "s/^[ '\"\t]*//;s/[ '\"\t]*$//" || true)
fi

# --- Colors ------------------------------------------------------------------
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
RED=$'\033[0;31m'
BLUE=$'\033[0;34m'
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
NC=$'\033[0m'

info()   { echo -e "  ${GREEN}✓${NC}  $*"; }
warn()   { echo -e "  ${YELLOW}!${NC}  $*"; }
error()  { echo -e "  ${RED}✗${NC}  $*" >&2; exit 1; }
step()   { echo -e "  ${BLUE}→${NC}  $*"; }
header() { echo -e "\n${BOLD}${CYAN}$*${NC}\n"; }

# =============================================================================
# Auto-discovery
# =============================================================================
# Scans the repo for compose.yml files and builds SERVICES[name]=path.
# Service name = the directory containing the compose.yml.
# e.g. services/ollama/compose.yml → ollama

declare -A SERVICES=()

_discover() {
  while IFS='|' read -r name path; do
    if [[ -n "${SERVICES[$name]+_}" ]]; then
      error "Duplicate service name '$name' found at:
       existing: ${SERVICES[$name]}
       conflict: $path
      Rename one of the directories to resolve."
    fi
    SERVICES["$name"]="$path"
  done < <(
    find "$HOMELAB_DIR" -name "compose.yml" -not -path "*/.git/*" 2>/dev/null \
      | while read -r f; do
          rel="${f#$HOMELAB_DIR/}"
          name=$(basename "$(dirname "$f")")
          echo "$name|$rel"
        done \
      | sort
  )
}

# =============================================================================
# Dependency loading
# =============================================================================
# Reads scripts/services.dep and builds DEPS[service]="dep1 dep2"
# Only services listed in the file are tracked — all others have no deps.

declare -A DEPS=()

_load_deps() {
  [[ -f "$DEPS_FILE" ]] || return 0

  while IFS= read -r line; do
    # Skip comments and blank lines
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]]  && continue

    local service deps_str
    service=$(echo "$line" | awk -F'->' '{ gsub(/[[:space:]]/,"",$1); print $1 }')
    deps_str=$(echo "$line" | awk -F'->' '{ gsub(/^[[:space:]]+/,"",$2); print $2 }')

    [[ -z "$service" || -z "$deps_str" ]] && continue
    DEPS["$service"]="$deps_str"
  done < "$DEPS_FILE"
}

# =============================================================================
# Topological sort — Kahn's algorithm
# =============================================================================
# Input:  list of service names
# Output: sorted order printed to stdout, one per line
# Exits with a clear error message if a cycle is detected.
#
# Services with no deps are sorted alphabetically among themselves.
# Deps always come before the services that need them.

_topo_sort() {
  local -a services=("$@")

  # Validate all declared deps actually exist
  for s in "${services[@]}"; do
    for dep in ${DEPS[$s]:-}; do
      local found=false
      for svc in "${services[@]}"; do [[ "$svc" == "$dep" ]] && found=true && break; done
      if ! $found; then
        error "services.dep: '$s' depends on '$dep', but '$dep' has no compose.yml.
       Check the spelling or create the service."
      fi
    done
  done

  # Build in-degree table and adjacency list
  declare -A indegree=()
  declare -A adj=()

  for s in "${services[@]}"; do
    indegree["$s"]=0
    adj["$s"]=""
  done

  for s in "${services[@]}"; do
    for dep in ${DEPS[$s]:-}; do
      adj["$dep"]+=" $s"
      indegree["$s"]=$(( indegree[$s] + 1 ))
    done
  done

  # Seed the queue with all zero-indegree services, alphabetically
  local -a queue=()
  for s in "${services[@]}"; do
    [[ "${indegree[$s]}" -eq 0 ]] && queue+=("$s")
  done
  mapfile -t queue < <(printf '%s\n' "${queue[@]}" | sort)

  # Process
  local -a result=()
  while [[ "${#queue[@]}" -gt 0 ]]; do
    local node="${queue[0]}"
    queue=("${queue[@]:1}")
    result+=("$node")

    for neighbor in ${adj[$node]}; do
      indegree["$neighbor"]=$(( indegree[$neighbor] - 1 ))
      if [[ "${indegree[$neighbor]}" -eq 0 ]]; then
        queue+=("$neighbor")
        mapfile -t queue < <(printf '%s\n' "${queue[@]}" | sort)
      fi
    done
  done

  # Cycle detection — if any services were not added to result, they're in a cycle
  if [[ "${#result[@]}" -ne "${#services[@]}" ]]; then
    local -a cycled=()
    for s in "${services[@]}"; do
      local in_result=false
      for r in "${result[@]}"; do [[ "$s" == "$r" ]] && in_result=true && break; done
      $in_result || cycled+=("$s")
    done

    echo "" >&2
    echo -e "  ${RED}${BOLD}✗  Circular dependency detected in scripts/services.dep!${NC}" >&2
    echo -e "  ${DIM}The following services form a cycle and cannot be started:${NC}" >&2
    for s in "${cycled[@]}"; do
      echo -e "    ${RED}• $s${NC}  ${DIM}(depends on: ${DEPS[$s]:-nothing})${NC}" >&2
    done
    echo "" >&2
    echo -e "  Open ${BOLD}scripts/services.dep${NC} and fix the cycle." >&2
    echo "" >&2
    exit 1
  fi

  printf '%s\n' "${result[@]}"
}

# =============================================================================
# Initialise — run at startup
# =============================================================================
_init() {
  _discover
  _load_deps

  if [[ "${#SERVICES[@]}" -eq 0 ]]; then
    error "No compose.yml files found under $HOMELAB_DIR"
  fi

  # Build the full boot order via topo sort
  mapfile -t BOOT_ORDER < <(_topo_sort "${!SERVICES[@]}")
}

# =============================================================================
# Helpers
# =============================================================================

_compose() {
  local service="$1"; shift
  docker compose     --env-file "$HOMELAB_DIR/shared/.env"     -f "$HOMELAB_DIR/${SERVICES[$service]}"     "$@"
}

_validate() {
  for s in "$@"; do
    [[ -n "${SERVICES[$s]+_}" ]] || error "Unknown service: '$s'. Run './lab list' to see valid names."
  done
}

# Returns services from BOOT_ORDER that match the given list, preserving order
_ordered() {
  local -a wanted=("$@")
  for s in "${BOOT_ORDER[@]}"; do
    for w in "${wanted[@]}"; do
      [[ "$s" == "$w" ]] && echo "$s" && break
    done
  done
}

# Returns one of: running | partial | exited | missing
_health() {
  local service="$1"
  local compose_file="$HOMELAB_DIR/${SERVICES[$service]}"

  local expected
  expected=$(docker compose --env-file "$HOMELAB_DIR/shared/.env" -f "$compose_file" config --services 2>/dev/null | wc -l)

  local running
  running=$(docker compose --env-file "$HOMELAB_DIR/shared/.env" -f "$compose_file" ps --status running -q 2>/dev/null | wc -l)

  local total
  total=$(docker compose --env-file "$HOMELAB_DIR/shared/.env" -f "$compose_file" ps -a -q 2>/dev/null | wc -l)

  if   [[ "$total"   -eq 0 ]];                         then echo "missing"
  elif [[ "$running" -eq "$expected" && "$expected" -gt 0 ]]; then echo "running"
  elif [[ "$running" -gt 0 ]];                         then echo "partial"
  else                                                       echo "exited"
  fi
}

# Prints the compose service names, within $1, of containers whose shared
# network namespace (network_mode: service:X / container:X) is stale: the
# parent is gone or has (re)started AFTER the child. Such a child shows as
# "running" but is attached to a dead netns, so its ports are unreachable.
_stale_netns() {
  local service="$1" cid mode parent child_start parent_start
  for cid in $(_compose "$service" ps -q 2>/dev/null); do
    mode=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$cid" 2>/dev/null) || continue
    [[ "$mode" == container:* ]] || continue
    parent="${mode#container:}"
    child_start=$(docker inspect -f '{{.State.StartedAt}}' "$cid")
    if ! parent_start=$(docker inspect -f '{{.State.StartedAt}}' "$parent" 2>/dev/null) \
       || [[ $(date -d "$parent_start" +%s%N) -gt $(date -d "$child_start" +%s%N) ]]; then
      docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$cid"
    fi
  done
}

# Recreates (child only, --no-deps) any stale-netns containers in $1.
# Returns 0 if something was recreated, 1 if nothing needed fixing.
_heal_netns() {
  local s="$1"
  local -a stale
  mapfile -t stale < <(_stale_netns "$s")
  [[ "${#stale[@]}" -gt 0 ]] || return 1
  if _is_blacklisted "$s"; then
    step "$s has stale netns: ${stale[*]} (blacklisted — skipping)"
    return 1
  fi
  warn "$s has stale shared netns: ${stale[*]} — recreating..."
  _compose "$s" up -d --no-deps --force-recreate "${stale[@]}" 2>&1 | grep -E "Started|Created|Recreated|Running|Warning|Error" | sed 's/^/     /' || true
  return 0
}

_is_blacklisted() {
  local service="$1"
  local clean_list
  clean_list=" ${HEAL_BLACKLIST//,/ } "
  if [[ "$clean_list" =~ " $service " ]]; then
    return 0
  fi
  return 1
}

# =============================================================================
# Smart start — checks state before doing anything
# =============================================================================
_start_service() {
  local s="$1"
  local health
  health=$(_health "$s")

  case "$health" in
    running)
      echo ""
      echo -e "  ${YELLOW}${BOLD}⚠  $s is already running.${NC}"
      echo -ne "  Recreate it? This will briefly stop the container. [y/N]: "
      read -r confirm
      if [[ "$confirm" =~ ^[Yy]$ ]]; then
        step "recreating $s..."
        _compose "$s" up -d --force-recreate 2>&1 | grep -E "Started|Running|Created|Warning|Error" | sed 's/^/     /' || true
        info "$s recreated"
      else
        info "$s skipped"
      fi
      ;;

    exited)
      echo ""
      echo -e "  ${YELLOW}${BOLD}⚠  $s exists but is stopped.${NC}"
      echo -ne "  Start it? [y/N]: "
      read -r confirm
      if [[ "$confirm" =~ ^[Yy]$ ]]; then
        step "starting $s..."
        _compose "$s" start 2>&1 | grep -E "Started|Warning|Error" | sed 's/^/     /' || true
        info "$s started"
      else
        info "$s skipped"
      fi
      ;;

    partial)
      echo ""
      echo -e "  ${YELLOW}${BOLD}⚠  $s is partially running (some containers are down).${NC}"
      echo -ne "  Recreate the whole service? [y/N]: "
      read -r confirm
      if [[ "$confirm" =~ ^[Yy]$ ]]; then
        step "recreating $s..."
        _compose "$s" up -d --force-recreate 2>&1 | grep -E "Started|Running|Created|Warning|Error" | sed 's/^/     /' || true
        info "$s recreated"
      else
        step "starting missing containers for $s..."
        _compose "$s" up -d 2>&1 | grep -E "Started|Running|Created|Warning|Error" | sed 's/^/     /' || true
        info "$s partially recovered"
      fi
      ;;

    missing)
      step "pulling images for $s..."
      _compose "$s" pull 2>&1 | sed 's/^/     /' || true
      step "creating $s..."
      _compose "$s" up -d 2>&1 | grep -E "Started|Running|Created|Warning|Error" | sed 's/^/     /' || true
      info "$s started"
      ;;
  esac
}

# =============================================================================
# Commands
# =============================================================================

cmd_up() {
  local -a targets
  if [[ "$#" -eq 0 ]]; then
    targets=("${BOOT_ORDER[@]}")
    header "Starting all services"
  else
    _validate "$@"
    mapfile -t targets < <(_ordered "$@")
    header "Starting: ${targets[*]}"
  fi

  for s in "${targets[@]}"; do
    _start_service "$s"
  done

  echo ""
  info "Done. Run './lab status' to verify."
}

cmd_down() {
  local -a targets

  if [[ "$#" -eq 0 ]]; then
    mapfile -t targets < <(printf '%s\n' "${BOOT_ORDER[@]}" | tac)
    echo ""
    echo -e "  ${RED}${BOLD}⚠  WARNING: This will stop ALL running services.${NC}"
    echo -e "  ${DIM}This includes vpn — you will lose remote/SSH access if connected via Tailscale.${NC}"
  else
    _validate "$@"
    mapfile -t targets < <(_ordered "$@" | tac)
    echo ""
    echo -e "  ${YELLOW}${BOLD}⚠  WARNING: This will stop: ${targets[*]}${NC}"
    if [[ " ${targets[*]} " == *" vpn "* ]]; then
      echo -e "  ${RED}${DIM}vpn is in the list — you will lose remote/SSH access if connected via Tailscale.${NC}"
    fi
  fi

  echo ""
  echo -ne "  Type ${BOLD}yes${NC} to continue: "
  read -r confirm
  [[ "$confirm" != "yes" ]] && { echo -e "\n  Aborted."; exit 0; }

  if [[ "$#" -eq 0 ]]; then
    header "Stopping all services"
  else
    header "Stopping: ${targets[*]}"
  fi

  for s in "${targets[@]}"; do
    step "$s"
    _compose "$s" down 2>&1 | grep -E "Stopped|Removed|Warning|Error" | sed 's/^/     /' || true
  done

  echo ""
  info "Done."
}

cmd_restart() {
  [[ "$#" -eq 0 ]] && error "Usage: ./lab restart <service>"
  _validate "$@"

  header "Restarting: $*"
  for s in "$@"; do
    step "restarting $s..."
    _compose "$s" up -d --force-recreate 2>&1 | grep -E "Started|Running|Created|Recreated|Warning|Error" | sed 's/^/     /' || true
    info "$s restarted"
  done
}

# ------------------------------------------------------------------------------
# remove — Stop and remove containers but keep files on disk
# ------------------------------------------------------------------------------
cmd_remove() {
  [[ "$#" -eq 0 ]] && error "Usage: ./lab remove <service>"
  _validate "$@"

  for s in "$@"; do
    echo ""
    echo -e "  ${YELLOW}${BOLD}⚠  This will stop and remove all containers for: $s${NC}"
    echo -e "  ${DIM}Config, data, and compose files are kept on disk.${NC}"
    echo ""
    echo -ne "  Type ${BOLD}yes${NC} to continue: "
    read -r confirm
    [[ "$confirm" != "yes" ]] && { info "$s skipped"; continue; }

    step "removing $s..."
    _compose "$s" down 2>&1 | grep -E "Stopped|Removed|Warning|Error" | sed 's/^/     /' || true
    info "$s containers removed. Files kept at: ${SERVICES[$s]%/compose.yml}"
  done
}

# ------------------------------------------------------------------------------
# delete — Stop containers AND delete the entire service directory from disk
# ------------------------------------------------------------------------------
cmd_delete() {
  [[ "$#" -eq 0 ]] && error "Usage: ./lab delete <service>"
  _validate "$@"

  for s in "$@"; do
    local service_dir="$HOMELAB_DIR/${SERVICES[$s]%/compose.yml}"

    echo ""
    echo -e "  ${RED}${BOLD}⚠  DANGER: This will permanently delete: $s${NC}"
    echo -e "  ${RED}Directory: $service_dir${NC}"
    echo -e "  ${DIM}All containers, config, and data will be destroyed. This cannot be undone.${NC}"
    echo ""
    echo -ne "  Type the service name ${BOLD}$s${NC} to confirm: "
    read -r confirm
    [[ "$confirm" != "$s" ]] && { info "$s skipped"; continue; }

    step "stopping containers for $s..."
    _compose "$s" down 2>&1 | grep -E "Stopped|Removed|Warning|Error" | sed 's/^/     /' || true

    step "deleting $service_dir..."
    sudo rm -rf "$service_dir"
    info "$s deleted."

    # Remove from services.dep if it has an entry
    if grep -q "^${s}[[:space:]]*->" "$DEPS_FILE" 2>/dev/null; then
      sed -i "/^${s}[[:space:]]*->/d" "$DEPS_FILE"
      info "Removed $s from services.dep"
    fi
  done

  echo ""
  warn "If $s was a dependency for other services, update scripts/services.dep manually."
}

cmd_status() {
  header "Homelab Status"

  # Fetch all container states in one docker ps call
  declare -A container_states
  while IFS='|' read -r name state; do
    [[ -n "$name" ]] && container_states["$name"]="$state"
  done < <(docker ps -a --format "{{.Names}}|{{.State}}" 2>/dev/null)

  printf "  ${BOLD}%-22s %-12s %s${NC}\n" "SERVICE" "HEALTH" "CONTAINERS"
  printf "  ${DIM}%-22s %-12s %s${NC}\n"  "───────────────────" "──────────" "──────────────────────────────"

  local all_healthy=true
  local output=""

  for s in "${BOOT_ORDER[@]}"; do
    # Get expected container names for this service from compose config
    local expected_names
    expected_names=$(docker compose --env-file "$HOMELAB_DIR/shared/.env"       -f "$HOMELAB_DIR/${SERVICES[$s]}" config --format json 2>/dev/null       | grep -oP '"container_name":\s*"\K[^"]+' || true)

    # Fall back to compose ps if config parsing fails
    if [[ -z "$expected_names" ]]; then
      expected_names=$(docker compose --env-file "$HOMELAB_DIR/shared/.env"         -f "$HOMELAB_DIR/${SERVICES[$s]}" ps -a --format "{{.Name}}" 2>/dev/null || true)
    fi

    local running=0 total=0 container_list=""
    while IFS= read -r cname; do
      [[ -z "$cname" ]] && continue
      (( total++ )) || true
      local state="${container_states[$cname]:-missing}"
      [[ "$state" == "running" ]] && (( running++ )) || true
      container_list+="${cname}(${state})  "
    done <<< "$expected_names"

    container_list="${container_list%  }"
    [[ -z "$container_list" ]] && container_list="${DIM}none${NC}"

    local health color label
    if   [[ $total -eq 0 ]];                    then health="missing"
    elif [[ $running -eq $total ]];             then health="running"
    elif [[ $running -eq 0 && $total -gt 0 ]];  then health="exited"
    else                                              health="partial"
    fi

    case "$health" in
      running)  color="$GREEN";  label="● running"  ;;
      partial)  color="$YELLOW"; label="◑ partial"  ; all_healthy=false ;;
      exited)   color="$RED";    label="○ exited"   ; all_healthy=false ;;
      missing)  color="$YELLOW"; label="- missing"  ; all_healthy=false ;;
    esac

    output+=$(printf "  %-22s ${color}%-12s${NC} %b\n" "$s" "$label" "$container_list")
    output+=$'\n'
  done

  printf "%b" "$output"

  echo ""
  if $all_healthy; then
    info "All services running."
  else
    warn "Some services are not healthy. Run './lab heal' to fix."
  fi
}

cmd_heal_blacklist() {
  local env_file="$HOMELAB_DIR/shared/.env"

  if [[ $# -eq 0 ]]; then
    header "Heal Blacklist"
    local raw_val=""
    if [[ -f "$env_file" ]]; then
      raw_val=$(grep -E "^HEAL_BLACKLIST=" "$env_file" | cut -d'=' -f2- | sed "s/^[ '\"\t]*//;s/[ '\"\t]*$//" || true)
    fi

    local -a items=()
    if [[ -n "$raw_val" ]]; then
      # Convert commas to spaces and split into array
      IFS=' ,' read -r -a items <<< "$raw_val"
    fi

    local -a clean_items=()
    for item in "${items[@]}"; do
      [[ -n "$item" ]] && clean_items+=("$item")
    done

    if [[ ${#clean_items[@]} -eq 0 ]]; then
      info "No services are currently blacklisted from healing."
    else
      info "The following services are blacklisted from './lab heal':"
      for item in "${clean_items[@]}"; do
        step "$item"
      done
    fi
    echo ""
    return 0
  fi

  local action="$1"; shift
  case "$action" in
    add)
      [[ $# -lt 1 ]] && error "Usage: ./lab heal blacklist add <service>"
      local service="$1"
      [[ -n "${SERVICES[$service]+_}" ]] || error "Unknown service: '$service'. Run './lab list' to see valid names."

      local res
      res=$(python3 - "$env_file" "$service" "add" <<'PYEOF'
import sys
env_path, service, action = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(env_path) as f:
        lines = f.readlines()
except Exception:
    lines = []

blacklist_val = ""
blacklist_line_idx = -1
for i, line in enumerate(lines):
    if line.strip().startswith("HEAL_BLACKLIST="):
        blacklist_val = line.split("=", 1)[1].strip()
        if blacklist_val.startswith(('"', "'")) and blacklist_val.endswith(('"', "'")):
            blacklist_val = blacklist_val[1:-1]
        blacklist_line_idx = i
        break

items = [x.strip() for x in blacklist_val.replace(',', ' ').split() if x.strip()]
if service in items:
    print("EXISTS")
    sys.exit(0)

items.append(service)
new_val = ",".join(items)

if blacklist_line_idx != -1:
    lines[blacklist_line_idx] = f"HEAL_BLACKLIST={new_val}\n"
else:
    if lines and not lines[-1].endswith('\n'):
        lines[-1] += '\n'
    lines.append("\n# ── Heal Blacklist ─────────────────────────────────────────────\n")
    lines.append(f"HEAL_BLACKLIST={new_val}\n")

with open(env_path, 'w') as f:
    f.writelines(lines)
print("SUCCESS")
PYEOF
)
      if [[ "$res" == "EXISTS" ]]; then
        warn "'$service' is already blacklisted."
      else
        # Force reload our in-memory variable for this run
        HEAL_BLACKLIST=$(grep -E "^HEAL_BLACKLIST=" "$env_file" | cut -d'=' -f2- | sed "s/^[ '\"\t]*//;s/[ '\"\t]*$//" || true)
        info "Added '$service' to the heal blacklist."
      fi
      ;;

    remove|rm)
      [[ $# -lt 1 ]] && error "Usage: ./lab heal blacklist remove <service>"
      local service="$1"

      local res
      res=$(python3 - "$env_file" "$service" "remove" <<'PYEOF'
import sys
env_path, service, action = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(env_path) as f:
        lines = f.readlines()
except Exception:
    lines = []

blacklist_val = ""
blacklist_line_idx = -1
for i, line in enumerate(lines):
    if line.strip().startswith("HEAL_BLACKLIST="):
        blacklist_val = line.split("=", 1)[1].strip()
        if blacklist_val.startswith(('"', "'")) and blacklist_val.endswith(('"', "'")):
            blacklist_val = blacklist_val[1:-1]
        blacklist_line_idx = i
        break

items = [x.strip() for x in blacklist_val.replace(',', ' ').split() if x.strip()]
if service not in items:
    print("NOT_EXISTS")
    sys.exit(0)

items.remove(service)
new_val = ",".join(items)

if blacklist_line_idx != -1:
    lines[blacklist_line_idx] = f"HEAL_BLACKLIST={new_val}\n"
else:
    pass

with open(env_path, 'w') as f:
    f.writelines(lines)
print("SUCCESS")
PYEOF
)
      if [[ "$res" == "NOT_EXISTS" ]]; then
        warn "'$service' is not blacklisted."
      else
        # Force reload our in-memory variable for this run
        HEAL_BLACKLIST=$(grep -E "^HEAL_BLACKLIST=" "$env_file" | cut -d'=' -f2- | sed "s/^[ '\"\t]*//;s/[ '\"\t]*$//" || true)
        info "Removed '$service' from the heal blacklist."
      fi
      ;;

    *)
      error "Unknown blacklist action: '$action'. Valid actions: 'add', 'remove'"
      ;;
  esac
}

cmd_heal() {
  if [[ $# -gt 0 ]]; then
    local sub="$1"; shift
    case "$sub" in
      blacklist)
        cmd_heal_blacklist "$@"
        ;;
      netns)
        # Safe for cron/boot: ONLY re-attaches containers stuck on a stale
        # shared netns. Never starts stopped/missing services.
        local fixed=0
        for s in "${BOOT_ORDER[@]}"; do
          [[ "$(_health "$s")" == "running" ]] || continue
          _heal_netns "$s" && fixed=$((fixed + 1))
        done
        info "netns check done — fixed $fixed service(s)."
        ;;
      *)
        error "Unknown heal subcommand: '$sub'. Usage: ./lab heal [blacklist [add|remove <service>]]"
        ;;
    esac
    return 0
  fi

  header "Healing unhealthy services"

  local healed=0

  for s in "${BOOT_ORDER[@]}"; do
    local health
    health=$(_health "$s")

    case "$health" in
      running)
        if _heal_netns "$s"; then
          healed=$((healed + 1))
        else
          info "$s ${DIM}(healthy)${NC}"
        fi
        ;;
      partial|exited|missing)
        if _is_blacklisted "$s"; then
          step "$s is ${health} (blacklisted — skipping)"
        else
          warn "$s is ${health} — starting..."
          _compose "$s" up -d 2>&1 | grep -E "Started|Created|Running|Warning|Error" | sed 's/^/     /' || true
          healed=$((healed + 1))
        fi
        ;;
    esac
  done

  echo ""
  if [[ "$healed" -eq 0 ]]; then
    info "Nothing to heal — all services are healthy."
  else
    info "Healed $healed service(s). Run './lab status' to verify."
  fi
}

cmd_logs() {
  [[ "$#" -eq 0 ]] && error "Usage: ./lab logs <service>"
  local service="$1"; shift
  _validate "$service"
  echo -e "\n${DIM}Logs for: $service${NC}\n"
  _compose "$service" logs "$@"
}

cmd_pull() {
  local -a targets
  if [[ "$#" -eq 0 ]]; then
    targets=("${BOOT_ORDER[@]}")
    header "Pulling latest images for all services"
  else
    _validate "$@"
    targets=("$@")
    header "Pulling: ${targets[*]}"
  fi

  for s in "${targets[@]}"; do
    step "pulling $s..."
    _compose "$s" pull
  done

  echo ""
  info "Images updated. Restart with: ./lab restart <service>"
}

cmd_list() {
  header "Registered services  ${DIM}(boot order)${NC}"
  {
    echo "NAME|COMPOSE FILE|DEPENDS ON"
    echo "────|────────────|──────────"
    for s in "${BOOT_ORDER[@]}"; do
      local deps="${DEPS[$s]:-—}"
      echo "$s|${SERVICES[$s]}|$deps"
    done
  } | column -t -s '|' | sed 's/^/  /'
  echo ""
}

# =============================================================================
# Usage
# =============================================================================

usage() {
  cat <<EOF

${BOLD}Homelab Service Manager${NC}
${DIM}(internal engine — use ./lab from the repo root instead; run this file directly only for debugging)${NC}

${BOLD}GLOBAL COMMANDS${NC}
  ${CYAN}./lab up${NC}                    Start all services (auto boot order)
  ${CYAN}./lab down${NC}                  Stop all services (warns first)
  ${CYAN}./lab status${NC}                Health table for all services
  ${CYAN}./lab heal${NC}                  Start any crashed or missing services
  ${CYAN}./lab list${NC}                  List all services with deps and boot order

${BOLD}PER-SERVICE COMMANDS${NC}
  ${CYAN}./lab up <service>${NC}          Start service (resolves deps automatically)
  ${CYAN}./lab down <service>${NC}        Stop service
  ${CYAN}./lab restart <service>${NC}     Restart service (recreates container)
  ${CYAN}./lab logs <service>${NC}        Follow logs (ctrl+c to exit)
  ${CYAN}./lab pull <service>${NC}        Pull latest image
  ${CYAN}./lab remove <service>${NC}      Stop and remove containers (keep files)
  ${CYAN}./lab delete <service>${NC}      Remove containers AND delete service directory

${BOLD}ADDING A SERVICE${NC}
  1. Create the compose.yml anywhere under homelab/
  2. If it has dependencies, add one line to scripts/services.dep:
       myservice -> dep1 dep2
  3. That's it. It is auto-discovered on next run.

${BOLD}EXAMPLES${NC}
  ./lab up
  ./lab down
  ./lab up llama-swap       # starts llama-swap
  ./lab up open-webui       # starts llama-swap first (dep), then open-webui
  ./lab up dns              # starts vpn first (dep), then dns
  ./lab status
  ./lab heal

EOF
}

# =============================================================================
# Entry point
# =============================================================================

# Boot order is populated here — BOOT_ORDER is used by all commands
declare -a BOOT_ORDER=()
_init

COMMAND="${1:-help}"
[[ $# -gt 0 ]] && shift

case "$COMMAND" in
  up)      cmd_up "$@"      ;;
  down)    cmd_down "$@"    ;;
  restart) cmd_restart "$@" ;;
  remove)  cmd_remove "$@"  ;;
  delete)  cmd_delete "$@"  ;;
  status)  cmd_status       ;;
  heal)    cmd_heal "$@"    ;;
  logs)    cmd_logs "$@"    ;;
  pull)    cmd_pull "$@"    ;;
  list)    cmd_list         ;;
  help|--help|-h) usage     ;;
  *) error "Unknown command: '$COMMAND'. Run './lab help'" ;;
esac
