#!/usr/bin/env bash
# sync-skills.sh: the old name of "agentbox sync-skills". It runs that
# command with the same arguments and environment. This script goes in a
# later release: use "agentbox sync-skills" (README, Skills).
#
# Usage:
#   ./sync-skills.sh <git-url> [ref]
#   ./sync-skills.sh --remove <git-url>     remove what it installed from there
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/internal.sh
source "$SCRIPT_DIR/lib/internal.sh"
internal_binary || exit 2
exec "$AGENTBOX_BINARY" sync-skills "$@"
