#!/usr/bin/env bash
# The bash parts of the sync of the Modules from git. The sync runs in Go
# (internal/gitsource, agentbox internal git-sync). It runs this script
# for the work that is still in bash:
#
#   bash lib/mcp-git-helper.sh screen <name> <menu> <choices> <old tree> <url> <subdir> <commit> <tree>
#       The consent screen or the update screen, and the prompt
#       (mcp_git_screen, lib/mcp-git.sh). Ticket 21 moves it to Go.
#   bash lib/mcp-git-helper.sh module-remove <owner key>
#       Stops what a module runs (module_remove, lib/sidecars.sh). The
#       runtime in Go replaces it.
#
# The environment gives AB_HOME and AB_WARNINGS_FILE of the start.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/.." && pwd)"
# lib/config.sh sets AB_WARNINGS_FILE to empty.
warnings="${AB_WARNINGS_FILE:-}"
# shellcheck source=lib/paths.sh
source "$SCRIPT_DIR/lib/paths.sh"
for lib in config toml sidecars git-source mcp mcp-git; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/lib/$lib.sh"
done
AB_WARNINGS_FILE="$warnings"

case "${1:-}" in
  screen)
    shift
    rc=0
    mcp_git_screen "$@" || rc=$?
    exit "$rc" ;;
  module-remove)
    # As in the bash sync before: a signal does not stop the removal part
    # way, and a failed command does not stop the rest. The children of
    # this script get the default actions of the signals.
    trap ':' INT TERM HUP
    module_remove "$2" || true ;;
  *)
    echo "usage: mcp-git-helper.sh screen <name> <menu> <choices> <old tree> <url> <subdir> <commit> <tree> | module-remove <owner key>" >&2
    exit 2 ;;
esac
