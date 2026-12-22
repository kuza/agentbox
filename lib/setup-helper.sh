#!/usr/bin/env bash
# The bash part of agentbox setup. The menu runs in Go (internal/setupmenu).
# It runs this script for the code of a Script module (its mcp.sh), until
# Script modules stop loading:
#
#   bash lib/setup-helper.sh check <name> <place...>
#       Writes the first line of what the mcp_check of the module finds
#       (mcp_bind_check, lib/mcp.sh). Nothing when it finds nothing.
#   bash lib/setup-helper.sh secret-value <name> <secret> <place...>
#       Writes the value of the secret that the mcp_secret_value of the
#       module makes from the typed value. Exit 1: the code cannot make it.
#
# The places are the directories where the menu reads the module
# (MCP_DIRS). The standard input gives the typed value first (secret-value
# only), then the settings of the module as the menu has them now: records
# of two fields, the key and the value. Each field ends with a NUL. A
# variable of the environment wins over a record, as at a start. The
# environment gives AGENTBOX_BINARY, the path of the Go binary.
# The menu runs this script only for a module that it can read, and never
# for a module from git with no valid consent.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/.." && pwd)"
# shellcheck source=lib/paths.sh
source "$SCRIPT_DIR/lib/paths.sh"
for lib in config toml sidecars git-source egress mcp mcp-git; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/lib/$lib.sh"
done

usage() {
  echo "usage: setup-helper.sh check <name> <place...> | secret-value <name> <secret> <place...>" >&2
  exit 2
}

mode="${1:-}"
typed=""
case "$mode" in
  check) (( $# >= 3 )) || usage; name="$2"; MCP_DIRS=("${@:3}") ;;
  secret-value) (( $# >= 4 )) || usage; name="$2"; secret="$3"; MCP_DIRS=("${@:4}")
    LC_ALL=C IFS= read -r -d '' typed || exit 1 ;;
  *) usage ;;
esac
while LC_ALL=C IFS= read -r -d '' k && LC_ALL=C IFS= read -r -d '' v; do
  [[ -z "${!k+x}" ]] || continue
  printf -v "$k" '%s' "$v"
done

rc=0
if [[ "$mode" == check ]]; then
  # The menu asks only at status 0 of its own read.
  mcp_load "$name" >/dev/null 2>&1 || rc=$?
  (( rc == 0 )) || exit 0
  why="$(mcp_bind_check "$name" 2>/dev/null)" || true
  why="${why%%$'\n'*}"
  [[ -z "$why" ]] || printf '%s\n' "$why"
  exit 0
fi
# It works also at status 1: you can type the token before the setting is
# saved.
mcp_load "$name" >/dev/null 2>&1 || rc=$?
(( rc <= 1 )) || exit 1
mcp_bind "$name" >/dev/null 2>&1 || exit 1
if declare -F mcp_secret_value >/dev/null; then
  mcp_secret_value "$secret" "$typed"
else
  printf '%s' "$typed"
fi
