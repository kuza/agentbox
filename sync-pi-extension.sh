#!/usr/bin/env bash
# sync-pi-extension.sh: the old name of "agentbox sync-pi-extension". It
# runs that command with the same arguments and environment. This script
# goes in a later release: use "agentbox sync-pi-extension" (README, pi
# extensions).
#
# Usage:
#   ./sync-pi-extension.sh <name> <git-url> [ref]
#   ./sync-pi-extension.sh --remove <name>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/internal.sh
source "$SCRIPT_DIR/lib/internal.sh"
internal_binary || exit 2
exec "$AGENTBOX_BINARY" sync-pi-extension "$@"
