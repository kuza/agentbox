#!/usr/bin/env bash
# agentbox: run a coding agent (Claude Code or pi) inside an isolated
# rootless Podman container.
#
# Usage:
#   run.sh [repo-dir] [agent args...]          Claude Code
#   pi.sh  [repo-dir] [agent args...]          pi (same as AB_AGENT=pi run.sh)
#
# If the first argument is an existing directory, it is mounted as the repo.
# Otherwise the current directory is used and all arguments go to the agent.
#
# Examples:
#   run.sh                                       # current directory
#   run.sh ~/src/myrepo --dangerously-skip-permissions
#   run.sh mcp list                              # current dir, any claude subcommand
#
# Settings come from config.toml in AB_HOME (see config.toml.example), or from
# the file named by AB_CONFIG. Environment variables override the file. Your
# files live in AB_HOME, apart from this code (lib/paths.sh).
#
# Settings / environment overrides:
#   AB_HOME           directory with your files (default: ~/.config/agentbox)
#   AB_CONFIG         path of the config file (default: <AB_HOME>/config.toml)
#   AB_LOGIN=1        only sign in: a Claude Code token into the claude_oauth
#                     secret (agentbox login), no session
#   AB_AGENT          claude (default), pi, or shell: bash in the same box
#                     instead of an agent, arguments go to bash (README,
#                     Escape checks)
#   AB_MCP            MCP modules to enable, e.g. "grafana graylog github"; each
#                     from <AB_HOME>/mcp.local/<name>/ or mcp/<name>/, with its own
#                     settings (GRAFANA_URL, ...). context7 is always on.
#   AB_EGRESS         egress host groups to enable, e.g. "pypi go gcs"; each
#                     from <AB_HOME>/egress.local.d/ or egress.d/ (default:
#                     anthropic openai pypi go)
#   AB_UPDATE=1       force an update of the agent before starting
#   AB_UPDATE_EVERY   minimum seconds between automatic updates (default: 6h)
#   AB_RESTART=1      recreate sidecar containers (needed after config changes)
#   AB_UPGRADE=1      upgrade everything: pull sidecar images, rebuild the base
#                     image from scratch, update Claude Code, recreate sidecars
#   AB_CHECK_UPDATES=0  skip the check for newer sidecar images and vendored
#                     skills before the session (check-updates.sh), and for
#                     new versions of the MCP modules from git
#   AB_SERVICES       your dev containers the session may reach by name,
#                     e.g. "redis rabbitmq" (README, Local services)
#   AB_FORWARD        services outside the box the session may reach by name,
#                     e.g. "db=db.test.example:5432"; also per repo in
#                     <env dir>/<repo dir name>.toml (README, Test servers)
#   AB_LLM_LOCAL_PORT a port of a model server on 127.0.0.1 of the host, e.g.
#                     8080; the session reaches it as ab-llm-local:<port>
#                     (README, Setup: local model server)
#   AB_TRIVY=1        Trivy in the image, its database kept current outside
#                     the session (README, Trivy)
#   AB_GRAPHIFY_EXTRAS  graphify extras baked into the image, e.g. "[terraform]"
#                     (default: none)
#   AB_PYTHON_VERSIONS, AB_GO_VERSION, AB_GOLANGCI_LINT_VERSION
#                     tool versions baked into the image (default: the
#                     Containerfile's)
#                     A change to these or to a Containerfile rebuilds the
#                     image at the next start.
#   AB_SKILLS_DIR     host directory with personal skills, mounted read-only
#                     into the agent's skills directory (default: <AB_HOME>/skills)
#   AB_ENV_DIR        host directory with per-project environment files,
#                     <repo dir name>.env (default: <AB_HOME>/env)
#
#
# The steps live in lib/*.sh, MCP servers in mcp/<name>/ (README, MCP servers),
# egress host groups in egress.d/ (README, Egress).
# See README.md for first-time setup (networks, secrets).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/paths.sh
source "$SCRIPT_DIR/lib/paths.sh"
for lib in config toml convert release images agent sidecars mcp mcp-git egress forward services git-source skills pi-extensions trivy session; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/lib/$lib.sh"
done
# The binary of the TOML reader, one time in this shell: each subshell
# gets it (lib/internal.sh). ./run.sh of a clone has no AGENTBOX_BINARY.
internal_binary || exit 2

# This start's warnings, for warnings_review before the session. The EXIT
# trap removes the file when the start or the session stops; warnings_review
# removes it before the session starts. It also releases the use lock of
# the modules from git (lib/mcp-git.sh), if a stop comes before the release.
AB_WARNINGS_FILE="$(mktemp)"
trap 'mcp_git_use_release; rm -f -- "$AB_WARNINGS_FILE" "$AB_WARNINGS_FILE.err"' EXIT

# Which agentbox runs: the release, or a clone and where it is.
RUNNING_VERSION="$(agentbox_version)"
if [[ "$RUNNING_VERSION" == dev ]]; then echo "agentbox dev ($(realpath -- "$SCRIPT_DIR"))" >&2; else echo "agentbox $RUNNING_VERSION" >&2; fi

# ---------------------------------------------------------------------------
# Arguments. If the first argument is an existing directory, it is the repo;
# otherwise the repo is the current directory and ALL arguments go to the
# agent. Paths are resolved relative to the CALLER's working directory, before
# anything else, so "." and "../repo" mount what you expect.
# ---------------------------------------------------------------------------
# AB_LOGIN=1 (agentbox login) only gets a Claude Code token: no repository.
if [[ "${AB_LOGIN:-}" == 1 ]]; then
  REPO=""
elif [[ $# -gt 0 && -d "$1" ]]; then
  REPO="$(realpath -e -- "$1")"
  shift
else
  REPO="$(realpath -e -- "$PWD")"
fi
[[ -n "$REPO" ]] && echo "agentbox: repo $REPO" >&2
# Mount point inside the session, named after the repo directory. Agents key
# their per-project state by working directory (Claude Code: memory, session
# history, project permissions), so one fixed path for every repo would make
# all repos one project. Two repos with the same name still share that state.
WORK_DIR="/work/$(basename "$REPO")"

# ---------------------------------------------------------------------------
# Configuration: agentbox's settings, then the enabled MCP modules' settings.
# ---------------------------------------------------------------------------
user_paths_check_old
convert_old_files
config_first_pass
UPDATE_EVERY="${AB_UPDATE_EVERY:-$((6 * 3600))}"
# A number of seconds; anything else would be evaluated as an arithmetic
# expression, which can run commands. Before the sync of the modules from
# git: its update check uses AB_UPDATE_EVERY too.
if [[ ! "$UPDATE_EVERY" =~ ^[0-9]+$ ]]; then
  echo "error: AB_UPDATE_EVERY must be a number of seconds, got '$UPDATE_EVERY'" >&2
  exit 2
fi
# The repository: refused if it overlaps agentbox's own files, else added
# to the list of mounted repositories (lib/session.sh), before the first
# check of a module. agentbox login has no repository.
if [[ -n "$REPO" ]]; then
  user_paths_check_repo "$REPO" "${AB_ENV_DIR:-$USER_ENV_DIR}" "${AB_SKILLS_DIR:-$USER_SKILLS_DIR}" "$CONFIG_FILE"
  session_git_record
fi
# The modules from git (lib/mcp-git.sh): first the sync (not at agentbox
# login), then the version of each module for this start. A failure of the
# sync gives a warning and does not stop the start. The use lock keeps the
# version directories of this start until mcp_write_configs ends: that is
# the last read of a manifest before the session.
mcp_git_sync || true
mcp_git_use_hold
mcp_git_links_fix
mcp_init
config_second_pass ${MCP_CONFIG_KEYS[@]+"${MCP_CONFIG_KEYS[@]}"} -- ${MCP_QUIET_KEYS[@]+"${MCP_QUIET_KEYS[@]}"}
# Image build settings from config.toml; unset ones keep the Containerfile's
# defaults (an empty AB_GO_VERSION or AB_GOLANGCI_LINT_VERSION means latest).
BUILD_ARGS=(--build-arg "GRAPHIFY_EXTRAS=${AB_GRAPHIFY_EXTRAS:-}")
[[ "${AB_TRIVY:-}" == 1 ]] && BUILD_ARGS+=(--build-arg WITH_TRIVY=1)
for arg in PYTHON_VERSIONS GO_VERSION GOLANGCI_LINT_VERSION; do
  var="AB_$arg"
  [[ -n "${!var+x}" ]] && BUILD_ARGS+=(--build-arg "$arg=${!var}")
done

# agentbox login: the image and Claude Code, then a browser sign-in for a
# token, stored as the claude_oauth secret. Nothing else starts.
if [[ "${AB_LOGIN:-}" == 1 ]]; then
  agent_select
  networks_create
  image_ensure "$IMAGE" "$(agentbox_fingerprint)" build_image
  agent_update
  agent_login
  exit 0
fi

skills_init

agent_select
# The secret list, here and not lazily: loaded first inside a $(...) or a
# pipeline, a failed listing would end only that subshell.
secret_ids_load
agent_check_secrets
mcp_check_secrets
egress_init
forward_init
llm_local_check
networks_create
services_attach

# ---------------------------------------------------------------------------
# Update check: newer sidecar images and vendored skills, with an offer to
# update them (check-updates.sh), at most every UPDATE_EVERY seconds like the
# agent update. Before the sidecars start, so recreated ones come up on the
# new image. AB_UPGRADE updates everything anyway.
# ---------------------------------------------------------------------------
if [[ "${AB_CHECK_UPDATES:-1}" != 0 && "${AB_UPGRADE:-}" != 1 ]]; then
  AB_UPDATE_EVERY="$UPDATE_EVERY" AB_SKILLS_DIR="$SKILLS_DIR" AB_WARNINGS_TO="$AB_WARNINGS_FILE" \
    AB_PI_EXTENSIONS_ENABLED=" ${AB_PI_EXTENSIONS:-} " AB_CHECK_AGENT="$AGENT" \
    "$SCRIPT_DIR/check-updates.sh" --if-due
fi

# ---------------------------------------------------------------------------
# Full upgrade. podman never re-pulls an image it already has, and a cached
# build never re-runs apt-get, so without this nothing but the agent updates.
# ---------------------------------------------------------------------------
if [[ "${AB_UPGRADE:-}" == 1 ]]; then
  echo "agentbox: upgrading images..." >&2
  # podman exits with status 1 after Ctrl-C, as after a failed pull. Without
  # the trap, the loop would continue.
  trap 'exit 130' INT
  for img in $(printf '%s\n' "$IMG_NGINX" ${MCP_IMAGES_ALL[@]+"${MCP_IMAGES_ALL[@]}"} | sort -u); do
    # An image can come from a setting (an image pin): one that podman
    # cannot pull does not stop the upgrade.
    image_retire "$img"
    podman pull -q "$img" >/dev/null || ab_warn "pull of $img failed: this start does not upgrade it"
  done
  trap - INT
  image_retire "$IMAGE"
  build_image --pull --no-cache
  image_retire "$IMG_SQUID"
  build_squid_image --pull --no-cache
  AB_UPDATE=1
  AB_RESTART=1
fi

# Images: tooling only (node, git, ripgrep, ...), the agents are NOT baked
# in; and the egress proxy (Containerfile.squid). Rebuilt when their
# Containerfile or build settings change.
ensure_images
# Its ID, once, before the first use (skills, forward, modules): the later
# calls of agentbox_image_id only read it, also in mcp_start's subshells.
agentbox_image_id || { ab_error "no image $IMAGE after the build"; exit 1; }

agent_update
# No token yet and you said yes at agent_check_secrets: sign in now.
[[ -n "${AGENT_NEEDS_LOGIN:-}" ]] && agent_login
agent_prepare_home
trivy_update

# The secret IDs were read before the image builds and the update prompt:
# read again, so a token renewed meanwhile recreates its sidecar.
secret_ids_reload
# Before the agents' MCP config and squid's hosts: a module whose start
# fails is left out of both (egress_init again, for its hosts).
mcp_start_all
egress_init
mcp_write_configs
mcp_git_use_release
egress_write_conf
egress_start
openai_start
llm_local_start
forward_start
sidecars_cleanup
host_units_cleanup
forward_cleanup
images_cleanup

skills_prepare
# Only pi mounts them: a start of Claude Code does not clone or run npm.
if [[ "$AGENT" == pi ]]; then pi_extensions_sources; fi
session_git_env
session_tz
session_git_mounts
session_env_file
session_agent_args
# Late: a start that stops before this point does not use up the reminder.
old_files_remind
warnings_review "$@"
session_exec "$@"
