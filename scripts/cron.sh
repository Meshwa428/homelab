#!/bin/bash
# =============================================================================
# cron.sh — Install the homelab's scheduled jobs from system/crontab
# =============================================================================
# The jobs live in the repo (system/crontab); this script renders them for the
# current repo path and writes them into the user's crontab inside a managed
# block. Idempotent: re-running replaces the block. Lines outside the block are
# kept, except stray lines that run something from this repo (those are
# adopted by the block so nothing runs twice).
#
# USAGE: cron.sh install | show | remove
# =============================================================================

set -euo pipefail

HOMELAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMPLATE="$HOMELAB_DIR/system/crontab"
BEGIN="# >>> homelab (managed by ./lab cron — edit system/crontab) >>>"
END="# <<< homelab <<<"

GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; RED=$'\033[0;31m'
CYAN=$'\033[0;36m'; NC=$'\033[0m'
info()  { echo -e "  ${GREEN}✓${NC}  $*"; }
warn()  { echo -e "  ${YELLOW}!${NC}  $*"; }
error() { echo -e "  ${RED}✗${NC}  $*" >&2; exit 1; }
step()  { echo -e "  ${CYAN}→${NC}  $*"; }

# Current crontab with the managed block removed
_outside_block() {
  crontab -l 2>/dev/null | awk -v b="$BEGIN" -v e="$END" '
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    !skip'
}

_render() {
  [[ -f "$TEMPLATE" ]] || error "Missing $TEMPLATE"
  # Drop the template's header (everything up to the first blank line);
  # keep job lines + their comments
  sed -e "s|@HOMELAB@|$HOMELAB_DIR|g" "$TEMPLATE" | awk 'body; /^[[:space:]]*$/ { body = 1 }'
}

cmd_install() {
  command -v crontab >/dev/null || error "crontab not found. Install it: sudo apt install cron"
  systemctl is-enabled --quiet cron 2>/dev/null \
    || warn "cron service is not enabled — @reboot jobs won't run. Fix: sudo systemctl enable --now cron"
  id -nG | grep -qw docker \
    || warn "$(id -un) is not in the docker group — jobs will fail. Fix: sudo usermod -aG docker $(id -un)"
  mkdir -p "$HOMELAB_DIR/logs"

  local kept adopted
  # Keep unrelated lines; drop repo jobs AND the comment lines directly above them
  kept=$(_outside_block | awk -v dir="$HOMELAB_DIR/" '
    /^[[:space:]]*#/ { buf = buf $0 "\n"; next }
    index($0, dir)   { buf = ""; next }
                     { printf "%s", buf; buf = ""; print }
    END              { printf "%s", buf }')
  adopted=$(_outside_block | grep -F "$HOMELAB_DIR/" | grep -v '^\s*#' || true)

  if [[ -n "$adopted" ]]; then
    step "replacing unmanaged lines that ran this repo's scripts:"
    echo "$adopted" | sed 's/^/       /'
  fi

  { [[ -n "$kept" ]] && echo "$kept"; echo "$BEGIN"; _render; echo "$END"; } | crontab -
  info "installed $(_render | grep -cvE '^\s*(#|$)') job(s) from system/crontab for $HOMELAB_DIR"
}

cmd_show() {
  crontab -l 2>/dev/null | awk -v b="$BEGIN" -v e="$END" '$0 == b {p=1} p; $0 == e {p=0}' \
    | grep . || warn "No managed block installed. Run: ./lab cron install"
}

cmd_remove() {
  local rest
  rest=$(_outside_block)   # read fully before writing: never pipe crontab -l into crontab -
  if [[ -n "$rest" ]]; then echo "$rest" | crontab -; else crontab -r 2>/dev/null || true; fi
  info "removed managed homelab jobs (other crontab lines kept)"
}

case "${1:-}" in
  install) cmd_install ;;
  show)    cmd_show ;;
  remove)  cmd_remove ;;
  *) echo "Usage: ./lab cron install | show | remove"; exit 1 ;;
esac
