# Sidecars. Started once and reused across sessions, so several sessions can
# run in parallel. A sidecar is recreated when what it is started with
# changes: its podman run arguments (settings, labels, image tag), the
# content of the files it mounts, or the Podman secrets it holds (their IDs).
# Changes nobody can see from here, such as a server that restarted on its
# own and got a new address, need AB_RESTART=1.
#
# For a module of format 2, the Go package internal/runtime does the same,
# with the same names, labels, config hash and owner rule. Change both.
# One difference: before Go removes a container that runs, it pulls a missing
# image. Here podman run pulls it, after the rm.

SIDECARS_WANTED=()

# What a sidecar or host service is started with, as a short hash: the
# arguments, and the content of each file an argument names (a path, or the
# source of a "src:dst" mount).
config_hash() {  # <arguments...>
  local arg src
  {
    printf '%s\n' "$@"
    for arg in "$@"; do
      src="${arg%%:*}"
      if [[ "$src" == /* && -f "$src" ]]; then cat -- "$src"; fi
    done
  } | sha256sum | cut -c1-16
}

# The IDs of all Podman secrets, read by one podman call (secret_ids_load).
# A secret agentbox makes goes in with its ID; one stored in a pipeline
# (printf ... | secret_store, which runs in a subshell) does not reach this
# list, so the caller reads it again (secret_ids_reload).
declare -A SECRET_IDS=()
SECRET_IDS_LOADED=""

# A failed listing stops the start: taken for "no secrets", it would report
# every secret missing and recreate every sidecar that holds one.
secret_ids_load() {
  [[ -n "$SECRET_IDS_LOADED" ]] && return 0
  if ! secret_ids_read; then
    ab_error "cannot list the Podman secrets (podman secret ls failed)"
    exit 1
  fi
}

# The list read now; 1 if podman cannot list them (agentbox setup goes on).
secret_ids_read() {
  local name id out
  out="$(podman secret ls --format '{{.Name}} {{.ID}}')" || return 1
  SECRET_IDS=()
  while read -r name id; do
    [[ -n "$name" ]] && SECRET_IDS["$name"]="$id"
  done <<<"$out"
  SECRET_IDS_LOADED=1
}

secret_ids_reload() {
  SECRET_IDS_LOADED=""
  secret_ids_load
}

# A secret agentbox just made, added to the list with the ID podman secret
# create printed.
secret_ids_add() {  # <secret name> <ID>
  SECRET_IDS["$1"]="$2"
}

secret_exists() {  # <secret name>: 0 if it exists, from the IDs read once
  secret_ids_load
  [[ -n "${SECRET_IDS[$1]+x}" ]]
}

# The IDs of the Podman secrets in <podman run arguments>: a secret made
# anew (a renewed token through agentbox setup) has a new ID, and the
# sidecar holding the old value is recreated. Needs secret_ids_load first.
secret_ids() {  # <podman run arguments...>
  local prev="" arg name
  for arg in "$@"; do
    name=""
    if [[ "$prev" == --secret ]]; then name="${arg%%,*}"
    elif [[ "$arg" == --secret=* ]]; then name="${arg#--secret=}"; name="${name%%,*}"
    fi
    if [[ -n "$name" ]]; then
      printf 'secret %s %s\n' "$name" "${SECRET_IDS[$name]:-}"
    fi
    prev="$arg"
  done
}

# The owner key of the MCP module whose mcp_start runs now (lib/mcp.sh,
# mcp_owner_key): its sidecars, their copies in the cache and its host
# services are marked with it, and found by that mark, never by a name that
# only starts like it.
AB_CURRENT_MODULE=""

# The rule for the names of sidecars and host services: a module cannot use
# a name that the mark of another module holds. <owner> is the owner key in
# the mark of <name>. A name with no mark is free. A mark of a module that is
# not in AB_MCP (MCP_LISTED_KEYS, lib/mcp.sh) does not count either. The
# cleanup at the end of the start removes the items of such a module. A
# module in AB_MCP keeps its names, also when this start leaves it out.
# Returns 0 and gives the reason (ab_error) if the rule refuses the name.
# If the owner is a module from git (key "git:<name>"), the reason tells
# the user how to free the name. The code of the module cannot change it.
owner_refuses() {  # <container or unit name> <owner key, may be empty>
  local k
  [[ -n "$AB_CURRENT_MODULE" && -n "$2" && "$2" != "$AB_CURRENT_MODULE" ]] || return 1
  for k in ${MCP_LISTED_KEYS[@]+"${MCP_LISTED_KEYS[@]}"}; do
    if [[ "$k" != "$2" ]]; then
      continue
    elif [[ "$2" == git:* ]]; then
      ab_error "$1 belongs to MCP module '${2#git:}' (from git):" \
               "remove '${2#git:}' from AB_MCP or rename its source file"
    else
      ab_error "$1 belongs to MCP module '$2': use another name"
    fi
    return 0
  done
  return 1
}

# The owner rule applies (owner_refuses). A refusal stops the start of the
# module with exit 1, also in an "if" or after "|| true" in its code.
start_sidecar() {  # <name> <podman run arguments...>
  local name="$1" hash state owner
  shift
  # One podman call for the owner and for sidecar_current.
  state="$(podman inspect \
    -f '{{.State.Running}}|{{index .Config.Labels "agentbox.config"}}|{{.ImageName}}|{{.Image}}|{{index .Config.Labels "agentbox.module"}}' \
    "$name" 2>/dev/null)" || state=""
  owner="${state##*|}"
  [[ "$state" == *"|"* ]] || owner=""
  owner="$(sidecar_owner "$name" "$owner")"
  if owner_refuses "$name" "$owner"; then exit 1; fi
  SIDECARS_WANTED+=("$name")
  [[ -n "$AB_CURRENT_MODULE" ]] && set -- --label "agentbox.module=$AB_CURRENT_MODULE" "$@"
  secret_ids_load
  hash="$(config_hash "$@" "$(secret_ids "$@")")"
  if [[ "${AB_RESTART:-}" != 1 ]] && sidecar_current "$hash" "${state%|*}"; then
    return 0
  fi
  # -v: with the container's anonymous volumes (squid declares some), which
  # would otherwise stay behind on every recreation.
  podman rm -f -v "$name" >/dev/null 2>&1 || true
  # podman's output goes to the terminal as it comes (an image pull shows
  # its progress); its error is also the reason the warning about the
  # module gives (lib/mcp.sh).
  local errf rc=0 why
  errf="$(mktemp)"
  podman run -d --replace --name "$name" --label "agentbox.config=$hash" "$@" 2>&1 >/dev/null \
    | tee "$errf" >&2 || rc=$?
  if (( rc )); then
    why="$(sed -n 's/^Error: //p' "$errf" | head -1)"
    [[ -n "$why" ]] || why="$(sed '/^[[:space:]]*$/d' "$errf" | tail -1)"
    rm -f -- "$errf"
    [[ -z "$why" ]] || ab_reason "could not start $name: $why"
    return 1
  fi
  rm -f -- "$errf"
}

# 0 if the container runs, was started with <hash> (its agentbox.config
# label), and runs the image its tag names now: a rebuilt squid image
# (image_ensure) or a pulled one keeps the tag, so the arguments alone do not
# show it. <state> is "<running>|<config label>|<tag>|<image id>" from
# podman inspect (start_sidecar). One podman call.
sidecar_current() {  # <hash> <state>
  local running label tag image id
  IFS='|' read -r running label tag image <<<"$2"
  [[ "$running" == true && "$label" == "$1" && -n "$tag" ]] || return 1
  id="$(podman image inspect -f '{{.Id}}' "$tag" 2>/dev/null)" || return 1
  [[ -n "$id" && "$image" == "$id" ]]
}

# Sidecars with the module that owns them, "<name> <module>" per line; the
# module is empty for ab-egress, ab-llm-* and sidecars made before the mark.
# The labels come from inspect. In podman 6, ps has a method Labels that
# returns a string, so index on .Labels fails; podman 4 has no .Label.
# A sidecar removed between the two calls is left out: podman prints the
# others, then "no such container" and status 125. Other errors stay on
# stderr.
sidecars_list() {
  local names=()
  mapfile -t names < <(podman ps -a --format '{{.Names}}' \
    | awk '$1 == "ab-egress" || $1 ~ /^ab-mcp-/ || $1 ~ /^ab-llm-/ { print $1 }')
  (( ${#names[@]} )) || return 0
  podman container inspect --format '{{.Name}} {{index .Config.Labels "agentbox.module"}}' "${names[@]}" || true
}

# Removes a sidecar now, with its copies in the cache: some hold passwords
# (mcp/dbhub).
sidecar_remove() {  # <container>
  podman rm -f -v "$1" >/dev/null
  rm -rf -- "${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/sidecars/$1"
}

# 0 if <module> is one this start left out with "keep" (MCP_SKIPPED,
# lib/mcp.sh): what it runs stays for the sessions using it. <module> and
# the lists hold owner keys (mcp_owner_key), not module names. A sidecar
# made before the mark has no module: its name tells, ab-mcp-<module>[-*].
# A key with ":" never matches a name: such a module has nothing from before
# the marks. For a module this version does not have (MCP_UNKNOWN), only the
# mark counts.
skipped_keeps() {  # <owner key, may be empty> <container or unit name>
  local m
  for m in ${MCP_UNKNOWN[@]+"${MCP_UNKNOWN[@]}"}; do
    [[ -n "$1" && "$1" == "$m" ]] && return 0
  done
  for m in ${MCP_SKIPPED[@]+"${MCP_SKIPPED[@]}"}; do
    if [[ -n "$1" ]]; then
      [[ "$1" == "$m" ]] && return 0
    elif [[ "$2" == "ab-mcp-$m" || "$2" == "ab-mcp-$m"-* || "$2" == "agentbox-mcp-$m" || "$2" == "agentbox-mcp-$m"-* ]]; then
      return 0
    fi
  done
  return 1
}

# Removes agentbox sidecars this start did not ask for: those of MCP modules
# no longer in AB_MCP, ab-llm-openai once its key is gone. Sidecars are named
# ab-egress, ab-mcp-* or ab-llm-*. A second agentbox setup with another
# AB_CONFIG on the same host would remove the other's sidecars.
sidecars_cleanup() {
  local name module wanted=" ${SIDECARS_WANTED[*]} "
  while read -r name module; do
    [[ -n "$name" ]] || continue
    [[ "$wanted" == *" $name "* ]] && continue
    # $module is the owner key of the mark, not a module name.
    skipped_keeps "$module" "$name" && continue
    sidecar_remove "$name" && echo "agentbox: removed $name, no longer enabled" >&2
  done < <(sidecars_list)
}

# Everything of <module>, now: its sidecars and their copies (also copies
# whose container is gone), its host services. For a module whose access
# goes (MCP_TAKE_AWAY, lib/mcp.sh). Found by the mark alone: the owner key
# of the module (mcp_owner_key).
module_remove() {  # <owner key>
  local name module unit d
  while read -r name module; do
    [[ -n "$name" && "$module" == "$1" ]] && sidecar_remove "$name"
  done < <(sidecars_list)
  for d in "${XDG_CACHE_HOME:-$HOME/.cache}"/agentbox/sidecars/*/; do
    [[ "$(cat "$d.module" 2>/dev/null)" == "$1" ]] && rm -rf -- "$d"
  done
  command -v systemctl >/dev/null || return 0
  while read -r unit module; do
    [[ -n "$unit" && "$module" == "$1" ]] && systemctl --user stop "$unit" >/dev/null 2>&1
  done < <(host_units_list)
  return 0
}

# Config files reach sidecars as copies in the cache, never from the repo:
# a sidecar mounts its files with ":Z", a label private to that container,
# which on the repo's own file would lock out agent sessions and git in them
# (README, Troubleshooting). Each container gets a copy of its own. The copy
# keeps the base name of <file>, or gets [name]. Give a file of the user a
# fixed name: its own name can be .module or the name of a template, or hold
# a ":" that breaks the -v mount. [name] has only letters, digits, ".", "_"
# and "-", and no "." at the start: it cannot leave the directory or replace
# the owner mark (.module).
sidecar_copy() {  # <container> <file> [name]: prints the path of a fresh copy
  if [[ -n "${3:-}" && ! "$3" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*$ ]]; then
    ab_error "sidecar_copy: bad name of the copy: '$3' (use letters, digits, '.', '_' and '-', with no '.' at the start)"
    return 1
  fi
  sidecar_dir "$1" >/dev/null || return 1
  cache_copy "sidecars/$1" "$2" "${3:-}"
}

# The owner key of sidecar <container>: <label> (its mark agentbox.module),
# or, with no mark, the .module file of its copies. Thus a container that is
# gone keeps its name while its copies stay.
sidecar_owner() {  # <container> <label, may be empty>
  if [[ -n "$2" ]]; then printf '%s\n' "$2"; return 0; fi
  cat -- "${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/sidecars/$1/.module" 2>/dev/null || true
}

# The directory of <container>'s copies in the cache, marked with the owner
# key of the module that owns it (.module), so module_remove finds it with
# no container left. The owner rule applies (owner_refuses) before a write,
# with the owner from sidecar_owner. On a refusal it returns 1 and writes
# nothing. It does not exit: a module calls sidecar_copy in "$(...)", and
# start_sidecar then stops the module.
sidecar_dir() {  # <container>: prints its path
  local dir="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/sidecars/$1" owner=""
  # Copies that the current module owns already: no podman call. If another
  # module took the container since, start_sidecar refuses the name.
  if [[ -n "$AB_CURRENT_MODULE" && "$(cat -- "$dir/.module" 2>/dev/null)" != "$AB_CURRENT_MODULE" ]]; then
    owner="$(podman inspect -f '{{index .Config.Labels "agentbox.module"}}' "$1" 2>/dev/null)" || owner=""
    owner="$(sidecar_owner "$1" "$owner")"
    if owner_refuses "$1" "$owner"; then return 1; fi
  fi
  mkdir -p "$dir" || { ab_error "cannot write in $dir"; return 1; }
  if [[ -n "$AB_CURRENT_MODULE" ]]; then printf '%s\n' "$AB_CURRENT_MODULE" > "$dir/.module"; fi
  printf '%s\n' "$dir"
}

# A fresh copy of <file> in the cache, under <subdir>: what a container
# mounts instead of a file of agentbox's code. An installed version's files
# are read-only, so podman cannot relabel them for SELinux (":z" and ":Z"
# need write access) and the container could not read them. Written anew and
# renamed into place: a container already running keeps the copy it mounted
# (its bind mount holds the old file), even when sessions share one path.
cache_copy() {  # <subdir> <file> [name]: prints the path of the copy; 1 on failure
  [[ -f "$2" ]] || { ab_error "$2 is missing"; return 1; }
  [[ -r "$2" ]] || { ab_error "cannot read $2"; return 1; }
  cache_write "$1" "${3:-$(basename "$2")}" < "$2"
}

# Writes stdin to <cache>/agentbox/<subdir>/<name>, anew and renamed into
# place (a new inode: a running container keeps the version it mounted),
# with <mode> (default 644). Prints the path; 1 on failure.
cache_write() {  # <subdir> <name> [mode]
  local dir="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/$1" dst tmp
  dst="$dir/$2"
  mkdir -p "$dir" && tmp="$(mktemp "$dst.XXXXXX")" || { ab_error "cannot write in $dir"; return 1; }
  if ! { cat > "$tmp" && chmod "${3:-644}" "$tmp" && mv -f -- "$tmp" "$dst"; }; then
    rm -f -- "$tmp"
    ab_error "cannot write $dst"
    return 1
  fi
  printf '%s\n' "$dst"
}

# A file in the cache, under <subdir>, holding <text>, written like
# cache_copy's copies: for a session path that is always mounted, with
# nothing of the user's to put there.
cache_text() {  # <subdir> <name> <text>: prints the path; 1 on failure
  local dst="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/$1/$2"
  # Already so, and readable for the container: not written again at each
  # start.
  if [[ -f "$dst" && ! -L "$dst" && "$(stat -c %a -- "$dst" 2>/dev/null)" == 644 \
        && "$(cat -- "$dst" 2>/dev/null; printf x)" == "$3x" ]]; then
    printf '%s\n' "$dst"; return 0
  fi
  printf '%s' "$3" | cache_write "$1" "$2"
}

# Caller tokens: a random secret per sidecar that proves the caller may talk
# to it. Not a credential for the service behind it. Generated once.
ensure_caller_secret() {  # <secret name>
  local id
  secret_exists "$1" && return 0
  id="$(random_token | podman secret create "$1" -)" || return 1
  secret_ids_add "$1" "$id"
  echo "agentbox: created secret $1" >&2
}

random_token() {  # prints 32 random bytes as base64 letters and digits
  head -c 32 /dev/urandom | base64 | tr -d '/+=\n'
}

secret_store() {  # <secret name>: create or replace it with stdin
  local id
  # --replace came with podman 4.7; before, the old secret goes first.
  # Only for an existing secret: podman 4.7-4.9 fail --replace on a new
  # name ("deleting secret : : no secret data with ID").
  # Asked live, not from the loaded list, which may be out of date.
  if podman secret inspect "$1" >/dev/null 2>&1 \
     && podman secret create --help 2>/dev/null | grep -q -- '--replace'; then
    id="$(podman secret create --replace "$1" -)" || return 1
  else
    podman secret rm "$1" >/dev/null 2>&1 || true
    id="$(podman secret create "$1" -)" || return 1
  fi
  secret_ids_add "$1" "$id"
}

# Host services: programs a module runs on the host itself, not in a
# container (mcp/tabularis: a bridge to a desktop app's stdio MCP server).
# Each is a transient systemd user service named agentbox-*, started with
# systemd-run: no unit file on disk, gone when you log out, started again by
# the next agentbox start. Like a sidecar, it is restarted when its command,
# environment or the content of a file named in its command changes
# (config_hash). A module checks for a systemd user session first
# (host_units_available).

HOST_UNITS_WANTED=()
HOST_UNIT_DESCRIPTION="agentbox host service"

host_units_available() {  # 0 if systemd user services can be started here
  command -v systemd-run >/dev/null && systemctl --user show-environment >/dev/null 2>&1
}

# How systemd runs a host service. A program that keeps failing (a crash
# on start, say) gets three tries a minute, then stays down until the
# next agentbox start.
HOST_UNIT_PROPERTIES=(
  --property=Restart=on-failure --property=RestartSec=5
  --property=StartLimitIntervalSec=60 --property=StartLimitBurst=3
)

# The owner rule applies (owner_refuses), with exit 1 as in start_sidecar. A
# unit that is loaded but does not run (a restart wait after a crash) holds
# its name too. If systemctl cannot show the unit, the start of the module
# stops: the owner is not known.
start_host_unit() {  # <name> [VAR=value...] -- <command...>
  local name="$1" desc env=() now="" key value load="" active="" text="" shown
  shift
  while (( $# )) && [[ "$1" != -- ]]; do env+=("--setenv=$1"); shift; done
  shift
  # One call: the owner, and if it runs as asked already.
  if ! shown="$(systemctl --user show -p LoadState -p ActiveState -p Description "$name.service" 2>/dev/null)"; then
    ab_error "could not read the host service $name (systemctl --user status $name)"
    exit 1
  fi
  while IFS='=' read -r key value; do
    case "$key" in
      LoadState) load="$value" ;;
      ActiveState) active="$value" ;;
      Description) text="$value" ;;
    esac
  done <<<"$shown"
  if [[ "$load" == loaded ]]; then
    if owner_refuses "$name" "$(host_unit_desc_owner "$text")"; then exit 1; fi
    if [[ "$active" == active ]]; then now="$text"; fi
  fi
  HOST_UNITS_WANTED+=("$name")
  desc="$HOST_UNIT_DESCRIPTION${AB_CURRENT_MODULE:+ of $AB_CURRENT_MODULE} [$(config_hash "${HOST_UNIT_PROPERTIES[@]}" ${env[@]+"${env[@]}"} "$@")]"
  if [[ "${AB_RESTART:-}" != 1 && "$now" == "$desc" ]]; then
    return 0
  fi
  systemctl --user stop "$name.service" >/dev/null 2>&1 || true
  # --collect: a unit that failed is unloaded, so the next start can reuse
  # the name. A start running at the same time may have started the same
  # unit in between: then the name is taken, and that is fine.
  if ! systemd-run --user --quiet --collect --unit="$name" --description="$desc" \
         "${HOST_UNIT_PROPERTIES[@]}" ${env[@]+"${env[@]}"} -- "$@" \
     && ! host_unit_is "$name" "$desc"; then
    ab_error "could not start the host service $name (systemctl --user status $name)"
    exit 1
  fi
}

host_unit_is() {  # <name> <description>: 0 if it runs with that description
  systemctl --user is-active --quiet "$1.service" \
    && [[ "$(systemctl --user show -p Description --value "$1.service")" == "$2" ]]
}

# Stops agentbox host services this start did not ask for: those of MCP
# modules no longer in AB_MCP. Only units agentbox started (by their
# description), never one of yours that happens to share the prefix.
host_units_cleanup() {
  local unit module wanted=" ${HOST_UNITS_WANTED[*]} "
  command -v systemctl >/dev/null || return 0
  while read -r unit module; do
    [[ -n "$unit" ]] || continue
    [[ "$wanted" == *" ${unit%.service} "* ]] && continue
    # $module is the owner key of the mark, not a module name.
    skipped_keeps "$module" "${unit%.service}" && continue
    if systemctl --user stop "$unit" >/dev/null 2>&1; then
      echo "agentbox: stopped $unit, no longer enabled" >&2
    fi
  done < <(host_units_list)
}

# agentbox's host services that are loaded, "<unit> <module>" per line: the
# owner key of the module from the description ("agentbox host service of
# <key> [...]"; a key can have a ":"), empty for one started before the mark.
host_units_list() {
  local unit desc
  for unit in $(systemctl --user list-units --all --plain --no-legend 'agentbox-*.service' 2>/dev/null | awk '{ print $1 }'); do
    desc="$(systemctl --user show -p Description --value "$unit" 2>/dev/null)"
    [[ "$desc" == "$HOST_UNIT_DESCRIPTION "* ]] || continue
    echo "$unit $(host_unit_desc_owner "$desc")"
  done
}

# The owner key in the description of a host service; empty if it has none.
host_unit_desc_owner() {  # <description>
  if [[ "$1" =~ ^"$HOST_UNIT_DESCRIPTION of "([^ ]+)" " ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  fi
}

# Networks
#   ab-internal: --internal, no route to the outside world. The agent lives here.
#   ab-egress:   normal network. Only sidecars are attached to it.
networks_create() {
  podman network exists ab-internal || podman network create --internal ab-internal >/dev/null
  podman network exists ab-egress   || podman network create ab-egress >/dev/null
}

# OpenAI for pi (optional): enabled only if the openai_api_key secret exists.
#   ab-llm-openai  nginx on both networks: checks the caller token, replaces it
#                  with the real API key and forwards to api.openai.com with
#                  certificate verification (pi/llm-openai.conf.template).
# pi points its built-in openai provider at this sidecar (pi/models.json), so
# the API key never enters the agent container.
openai_start() {
  secret_exists openai_api_key || return 0
  ensure_caller_secret llm_openai_caller
  start_sidecar ab-llm-openai \
    --network ab-internal --network ab-egress \
    --secret openai_api_key,type=env,target=OPENAI_API_KEY \
    --secret llm_openai_caller,type=env,target=OPENAI_CALLER_TOKEN \
    -v "$(sidecar_copy ab-llm-openai "$SCRIPT_DIR/pi/llm-openai.conf.template"):/etc/nginx/templates/default.conf.template:ro,Z" \
    "$IMG_NGINX"
}

# A model server on the host (optional): enabled when AB_LLM_LOCAL_PORT is
# set, for example Strata, llama.cpp or LM Studio on 127.0.0.1:8080. The
# server stays on the loopback address of the host; two sidecars bring it to
# the session, as for the tabularis module:
#   ab-llm-local-relay  socat on the host network: a unix socket in the
#                       volume ab-llm-local-sock, forwarded to
#                       127.0.0.1:AB_LLM_LOCAL_PORT. A container holds the
#                       socket because SELinux stops containers from
#                       connecting to one that a host process holds
#   ab-llm-local        nginx on ab-internal only: listens on the same port
#                       and forwards to the socket only the API under /v1/,
#                       with GET and POST (pi/llm-local.conf.template). The
#                       session reaches the server as http://ab-llm-local:<port>
# No sidecar holds a secret. The server gets no token from agentbox: if it
# wants a key, put the key into your pi-models.json (lib/paths.sh).

# Checks AB_LLM_LOCAL_PORT. Run after the config passes, before anything
# starts. A port from 1024: a model server that runs as your user cannot
# listen on a lower port.
llm_local_check() {
  local port="${AB_LLM_LOCAL_PORT:-}"
  [[ -n "$port" ]] || return 0
  if [[ ! "$port" =~ ^[1-9][0-9]{3,4}$ ]] || (( port < 1024 || port > 65535 )); then
    echo "error: AB_LLM_LOCAL_PORT must be a port from 1024 to 65535, got '$port'" >&2
    exit 2
  fi
}

# Starts the two sidecars. Run once the image exists. When the setting is
# gone, sidecars_cleanup removes them (they are not in SIDECARS_WANTED).
llm_local_start() {
  local port="${AB_LLM_LOCAL_PORT:-}" image_id conf
  [[ -n "$port" ]] || return 0
  # The server may start later: the sidecars start all the same, and the
  # requests of the agent fail until it listens.
  if ! (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
    ab_warn "no program listens on 127.0.0.1:$port (AB_LLM_LOCAL_PORT);" \
         "start the model server (README, Setup: local model server)"
  fi
  agentbox_image_id; image_id="$AGENTBOX_IMAGE_ID"
  # Root inside the user namespace (your user on the host) to own the
  # socket; no capability, read-only. The image ID label makes start_sidecar
  # recreate it on a rebuilt image. socat connects to the server only when
  # the agent opens a connection.
  if ! start_sidecar ab-llm-local-relay \
    --network host \
    --label "agentbox.image=$image_id" \
    --user=0 --cap-drop=ALL --security-opt=no-new-privileges --read-only \
    -v ab-llm-local-sock:/run/llm-local \
    --entrypoint=socat "$IMAGE" \
    "UNIX-LISTEN:/run/llm-local/llm.sock,fork,mode=666,unlink-early" "TCP:127.0.0.1:$port"; then
    # socat came into the image with AB_FORWARD; an older image lacks it.
    echo "error: could not start the sidecars of AB_LLM_LOCAL_PORT; if podman says socat is not found, rebuild the image: AB_UPGRADE=1 ./run.sh" >&2
    exit 1
  fi
  conf="$(sidecar_copy ab-llm-local "$SCRIPT_DIR/pi/llm-local.conf.template")" || exit 1
  if ! start_sidecar ab-llm-local \
    --network ab-internal \
    -e "AB_LLM_LOCAL_PORT=$port" \
    -v ab-llm-local-sock:/run/llm-local \
    -v "$conf:/etc/nginx/templates/default.conf.template:ro,Z" \
    "$IMG_NGINX"; then
    echo "error: could not start the sidecar ab-llm-local of AB_LLM_LOCAL_PORT" >&2
    exit 1
  fi
}
