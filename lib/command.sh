#!/usr/bin/env bash
# The bash part of the agentbox command. The launcher (the file agentbox at
# the top) starts the Go binary, and the binary runs this script with exec:
# bash lib/command.sh <arguments>. Run the command as agentbox, not this
# script.
#
#   agentbox [repo-dir] [agent args...]   Claude Code in the box (run.sh)
#   agentbox pi [repo-dir] [args...]      pi
#   agentbox shell [repo-dir] [args...]   bash in the box instead of an agent
#   agentbox login                        a Claude Code token (browser sign-in),
#                                         stored as the claude_oauth secret
#   agentbox version                      this version
#   agentbox update [--yes]               the newest signed release, after
#                                         showing its changes
#   agentbox rollback                     back to the version before
#   agentbox setup                        a menu to edit config.toml: MCP
#                                         modules, skills, egress, settings
#                                         (lib/setup.sh)
#   agentbox uninstall [--yes] [--all]    remove agentbox from this host
#                                         (lib/uninstall.sh)
#   agentbox sync-skills [--remove] <git-url> [ref]
#                                         install skills from a git
#                                         repository (Go, internal/skills)
#   agentbox sync-pi-extension <name> <git-url> [ref]
#   agentbox sync-pi-extension --remove <name>
#                                         install a pi extension from git
#                                         (Go, internal/piext)
#
# The words above are commands; a repository directory with such a name is
# opened as ./pi, ./update and so on. The binary runs update, rollback,
# sync-skills and sync-pi-extension itself, and keeps the word internal
# (agentbox internal: commands for the bash scripts).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/.." && pwd)"
# shellcheck source=lib/release.sh
source "$SCRIPT_DIR/lib/release.sh"

# Tab completion and the environment.d file: an update from an older
# version did not make them. Not before an uninstall, which removes them.
if release_installed && [[ "${1:-}" != uninstall ]]; then
  release_sync_completion 2>/dev/null || true
  release_sync_environment || true
fi

case "${1:-}" in
  pi)       shift; exec env AB_AGENT=pi "$SCRIPT_DIR/run.sh" "$@" ;;
  shell)    shift; exec env AB_AGENT=shell "$SCRIPT_DIR/run.sh" "$@" ;;
  login)    shift; exec env AB_LOGIN=1 "$SCRIPT_DIR/run.sh" "$@" ;;
  version)  agentbox_version ;;
  # The binary runs update, rollback, sync-skills and sync-pi-extension.
  # The launcher gives rollback to bash only on a system with no build of
  # the binary. Thus only a direct call of this script gets the others
  # here.
  update|sync-skills|sync-pi-extension)
    echo "error: agentbox $1 needs the Go binary of agentbox. This system has no build of it: only Linux on x86_64 has one." >&2
    exit 2 ;;
  rollback) release_rollback ;;
  setup)
    shift
    # shellcheck source=lib/paths.sh
    source "$SCRIPT_DIR/lib/paths.sh"
    # shellcheck source=lib/config.sh
    source "$SCRIPT_DIR/lib/config.sh"
    for lib in toml convert sidecars mcp mcp-git git-source egress skills pi-extensions setup; do
      # shellcheck source=/dev/null
      source "$SCRIPT_DIR/lib/$lib.sh"
    done
    convert_old_files
    agentbox_setup "$@" ;;
  uninstall)
    shift
    # shellcheck source=lib/paths.sh
    source "$SCRIPT_DIR/lib/paths.sh"
    # shellcheck source=lib/config.sh
    source "$SCRIPT_DIR/lib/config.sh"
    # shellcheck source=lib/toml.sh
    source "$SCRIPT_DIR/lib/toml.sh"
    # shellcheck source=lib/sidecars.sh
    source "$SCRIPT_DIR/lib/sidecars.sh"
    # shellcheck source=lib/egress.sh
    source "$SCRIPT_DIR/lib/egress.sh"
    # shellcheck source=lib/mcp.sh
    source "$SCRIPT_DIR/lib/mcp.sh"
    # shellcheck source=lib/mcp-git.sh
    source "$SCRIPT_DIR/lib/mcp-git.sh"
    # shellcheck source=lib/uninstall.sh
    source "$SCRIPT_DIR/lib/uninstall.sh"
    agentbox_uninstall "$@" ;;
  *)        exec "$SCRIPT_DIR/run.sh" "$@" ;;
esac
