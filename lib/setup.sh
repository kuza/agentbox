# agentbox setup: a menu to edit config.toml (README, Setup menu).
#
#   agentbox setup
#
# Lists the MCP modules, skill sources, pi extensions and egress groups there are (shared
# and yours) with what is enabled, and agentbox's other settings; under a
# module, its settings and secrets and whether they are there. A number
# toggles an entry or edits a value; turning a module on asks for its
# settings and for the Podman secrets it lacks, "e <number>" asks for all of
# them again, replacing a secret only for a new value. Setup writes nothing
# before "s". Then config_set changes config.toml line by line. Comments
# and the order of the lines stay. For a key that is not set, setup uses
# its "#KEY =" line from the example. Setup keeps the old file as config.toml.bak, and stores
# the secrets. Setup does not change config.env of v0.1.x. Tokens never go into
# config.toml. The item "o" shows when an old file of v0.1.x can go
# (lib/convert.sh, old_files_list). It lists the old files, and removes
# them at once after a yes. "s" is not necessary, and "q" does not restore
# them. A module may say what to type for a setting and a secret
# (MCP_SETTING_HELP, MCP_SECRET_HELP_OF) and how that becomes the secret
# (mcp_secret_value).
#
# A module from git (lib/mcp-git.sh) shows its state (mcp_git_state) and
# its origin text. The item "a <number>" installs it, allows it, or allows
# its update: the consent screen, and a yes installs at once. The item "g"
# adds a module from git: it writes the source file, clones the module and
# shows the consent screen. The menu reads a module from git with no valid
# consent from its module.toml only, and runs no code of it.
#
# Reads its input from stdin: piped input works too, for scripts and tests.
# Needs SCRIPT_DIR and lib/paths.sh, config.sh, sidecars.sh (secret_store),
# mcp.sh, mcp-git.sh, git-source.sh, egress.sh, skills.sh and
# pi-extensions.sh.

# Settings in "Other": key, kind (flag: on or unset; flagon: a flag that is
# on when unset; else a value), text.
SETUP_OTHER=(
  "AB_TRIVY flag Trivy in the box (rebuilds the image)"
  "AB_SERVICES value your dev containers the agent may reach, e.g. redis postgres"
  "AB_FORWARD value services outside the box, e.g. db=db.test.example:5432"
  "AB_LLM_LOCAL_PORT value port of a model server on 127.0.0.1 of this computer, e.g. 8080"
  "AB_PYTHON_VERSIONS value Python versions in the image, e.g. 3.12 3.13"
  "AB_GO_VERSION value Go version in the image (empty: latest)"
  "AB_GOLANGCI_LINT_VERSION value golangci-lint version (empty: latest)"
  "AB_GRAPHIFY_EXTRAS value graphify extras, e.g. [terraform]"
  "AB_UPDATE_EVERY value seconds between update checks (default 21600)"
  "AB_CHECK_UPDATES flagon update checks before a session (images, skills, modules from git)"
)

# Pending changes: SETUP_NEW[key]="set <value>" or "unset"; secrets to store
# in SETUP_SECRETS[name]=value. The other variables are caches. A save
# empties them, and setup_prime fills them again: the values and places of
# config.toml (SETUP_FILE, SETUP_AT), the module info (SETUP_INFO,
# SETUP_REASON), the secrets, the list settings of the modules and the
# error of config.toml.
declare -A SETUP_NEW=() SETUP_SECRETS=() SETUP_FILE=() SETUP_AT=() SETUP_INFO=() SETUP_REASON=() SETUP_HAS=() SETUP_PROBLEM=()
SETUP_ERROR="" SETUP_LISTS=" "
# The number of old files that can go, from setup_show; empty: no item "o".
SETUP_OLD_FILES=""
# The modules from git, from setup_git_prime: SETUP_GIT[<name>] is the
# state (mcp_git_state). SETUP_GIT_ORIGIN has the origin text, and
# SETUP_GIT_URL the URL of the version that the menu reads, both in their
# visible form. SETUP_GIT_REASON has the reason of a bad source, and
# SETUP_GIT_CLASH "shared" or "yours" for a name clash. SETUP_GIT_GONE is
# 1 for "no consent" when the version directory of the link is gone.
# SETUP_GIT_SKIP is 1 when you skipped the pending version
# (mcp_git_skipped).
declare -A SETUP_GIT=() SETUP_GIT_ORIGIN=() SETUP_GIT_URL=() SETUP_GIT_REASON=() SETUP_GIT_CLASH=() SETUP_GIT_GONE=() SETUP_GIT_SKIP=()
# 1 when setup_show shows an item "a <number>", else empty.
SETUP_GIT_ITEMS=""

# The names of the MCP entries, sorted, each once. They come from the
# modules (mcp_names), and from the source files, mcp.git/ and the records
# of the modules from git.
setup_mcp_names() {
  local f n
  {
    mcp_names
    for f in "$USER_MCP_SOURCES_DIR"/*.toml; do
      [[ -f "$f" ]] || continue
      n="${f##*/}"
      printf '%s\n' "${n%.toml}"
    done
    for f in "$USER_MCP_GIT_DIR"/* "$USER_MCP_GIT_DATA"/records/*; do
      [[ -e "$f" || -L "$f" ]] || continue
      n="${f##*/}"
      n="${n%%.*}"
      [[ ! "$n" =~ $AB_NAME_RE ]] || printf '%s\n' "$n"
    done
  } | sort -u
}

# Fills SETUP_GIT and the other SETUP_GIT_* arrays for each MCP entry.
setup_git_prime() {
  local n url origin reason
  local -A r=()
  SETUP_GIT=(); SETUP_GIT_ORIGIN=(); SETUP_GIT_URL=(); SETUP_GIT_REASON=(); SETUP_GIT_CLASH=(); SETUP_GIT_GONE=(); SETUP_GIT_SKIP=()
  while IFS= read -r n; do
    [[ "$n" =~ $AB_NAME_RE ]] && mcp_git_state "$n" || continue
    SETUP_GIT[$n]="$MCP_GIT_STATE"
    SETUP_GIT_CLASH[$n]="$MCP_GIT_CLASH"
    [[ "$MCP_GIT_STATE" != "no consent" || -n "$MCP_GIT_LINK_DIR" ]] || SETUP_GIT_GONE[$n]=1
    [[ "$MCP_GIT_STATE" != "not allowed yet" && "$MCP_GIT_STATE" != "update waits" ]] \
      || ! mcp_git_skipped "$n" || SETUP_GIT_SKIP[$n]=1
    mcp_shown_into reason "$MCP_GIT_REASON"
    SETUP_GIT_REASON[$n]="$reason"
    origin="$MCP_GIT_ORIGIN"
    url="$MCP_GIT_URL"
    if [[ -n "$MCP_GIT_LINK_DIR" ]] \
       && mcp_git_record "$USER_MCP_GIT_DATA/records/$n.${MCP_GIT_LINK_DIR##*/"$n".}.install" r; then
      url="${r[URL]-}"
    fi
    # "not allowed yet": the menu reads the pending version, so its URL
    # and its commit. "update waits": the menu reads the installed version,
    # and the line under the entry names the commit of the update.
    if [[ "$MCP_GIT_STATE" == "not allowed yet" || "$MCP_GIT_STATE" == "update waits" ]] \
       && mcp_git_record "$USER_MCP_GIT_DATA/records/$n.pending" r; then
      if [[ "$MCP_GIT_STATE" == "not allowed yet" ]]; then
        url="${r[URL]-}"
        origin="$(mcp_shown_text "$url")"
        [[ ! "${r[COMMIT]-}" =~ ^[0-9a-f]{40}$ ]] || origin+=", commit ${r[COMMIT]:0:7}"
      elif [[ "${r[COMMIT]-}" =~ ^[0-9a-f]{40}$ ]]; then
        origin+=" · the update: commit ${r[COMMIT]:0:7}"
      fi
    fi
    SETUP_GIT_ORIGIN[$n]="$origin"
    SETUP_GIT_URL[$n]="$(mcp_shown_text "$url")"
  done < <(setup_mcp_names)
}

# Sets MCP_DIRS of the caller to the place where the menu reads module
# <name>. Call it in a subshell or with a local MCP_DIRS. Nothing for a
# module that is not from git. For a module from git:
#   - "not allowed yet": its pending directory;
#   - "removed" with a name clash: the other module (mcp.local/, mcp/);
#   - else mcp.git/. In "update waits", that is the installed version,
#     which the start uses. The pending version shows only on the update
#     screen.
setup_git_dirs() {  # <name>
  case "${SETUP_GIT[$1]-}" in
    "") ;;
    "not allowed yet") MCP_DIRS=("$USER_MCP_GIT_DATA/pending") ;;
    removed)
      if [[ -n "${SETUP_GIT_CLASH[$1]}" ]]; then
        MCP_DIRS=("$USER_MCP_DIR" "$SCRIPT_DIR/mcp")
      else
        MCP_DIRS=("$USER_MCP_GIT_DIR")
      fi ;;
    *) MCP_DIRS=("$USER_MCP_GIT_DIR") ;;
  esac
}

# 0 if the menu reads module <name> as a module from git with no valid
# consent. Then it reads only its module.toml, and runs no code of it.
setup_git_no_code() {  # <name>
  [[ "${SETUP_GIT[$1]-}" == "not allowed yet" || "${SETUP_GIT[$1]-}" == "no consent" ]]
}

# The other module with the name of module from git <name>, in words.
setup_git_clash() {  # <name>
  local src="$USER_MCP_SOURCES_DIR/$1.toml"
  if [[ "${SETUP_GIT_CLASH[$1]-}" == yours ]]; then
    echo "your module '$1' in $USER_MCP_DIR; rename $src"
  else
    echo "the shared module '$1'; rename $src"
  fi
}

# The text of a module from git <name> that the menu does not read. These
# are a bad source, a name clash, "not installed", "removed", and "no
# consent" with no version directory. Status 1 for each other module. A
# removed module with a name clash does not hide the other module: the
# menu reads that one (setup_git_dirs).
setup_git_text() {  # <name>
  case "${SETUP_GIT[$1]-}" in
    "bad source") echo "${SETUP_GIT_REASON[$1]}" ;;
    "name clash") echo "NOT USABLE: name clash with $(setup_git_clash "$1")" ;;
    "not installed") echo "not installed${SETUP_GIT_REASON[$1]:+ (${SETUP_GIT_REASON[$1]})}" ;;
    "no consent")
      [[ -n "${SETUP_GIT_GONE[$1]-}" ]] || return 1
      echo "(not allowed yet) the files of its version are gone" ;;
    removed)
      [[ -z "${SETUP_GIT_CLASH[$1]}" ]] || return 1
      setup_git_removed "$1" ;;
    *) return 1 ;;
  esac
}

# The text of a module from git <name> in the state "removed". The start
# removes it only when its source file is surely gone (mcp_git_source_gone).
# A dangling link, or a directory that agentbox cannot read, keeps it.
setup_git_removed() {  # <name>
  if mcp_git_source_gone "$1"; then
    echo "removed: the next start removes it"
  else
    echo "removed: its source file is not a file that agentbox can read; the files stay"
  fi
}

# 0 if module from git <name> can come on with no read of its manifest:
# "not installed", or "no consent" with no version directory. Its item
# brings the files.
setup_git_no_files() {  # <name>
  [[ "${SETUP_GIT[$1]-}" == "not installed" || -n "${SETUP_GIT_GONE[$1]-}" ]]
}

# The item of module from git <name> (the state table of the spec). Status
# 1 if it has none.
setup_git_item() {  # <name>
  case "${SETUP_GIT[$1]-}" in
    "not installed") echo "Install and allow" ;;
    "not allowed yet"|"no consent") echo "Allow this module" ;;
    "update waits") echo "Allow the update" ;;
    *) return 1 ;;
  esac
}

# The line under module from git <name>, number <n>: "from git", the
# origin text, and the item "a <n>" if it has one. A bad source with the
# name of another module shows the name clash too. A version that you
# skipped shows "skipped", and its item still allows it.
setup_git_line() {  # <name> <n>
  local line="from git${SETUP_GIT_ORIGIN[$1]:+, ${SETUP_GIT_ORIGIN[$1]}}" item
  if [[ "${SETUP_GIT[$1]}" == "bad source" && -n "${SETUP_GIT_CLASH[$1]}" ]]; then
    line+=" · NOT USABLE: name clash with $(setup_git_clash "$1")"
  elif [[ "${SETUP_GIT[$1]}" == removed && -n "${SETUP_GIT_CLASH[$1]}" ]]; then
    if mcp_git_source_gone "$1"; then
      line+=" · $(setup_git_removed "$1") · NOT USABLE until then: the start leaves out both modules '$1'"
    else
      line+=" · $(setup_git_removed "$1") · NOT USABLE: the start leaves out both modules '$1'"
    fi
  fi
  [[ -z "${SETUP_GIT_SKIP[$1]-}" ]] || line+=" · skipped: no start asks for this version"
  item="$(setup_git_item "$1")" && line+=" · a $2: $item"
  echo "$line"
}

# The item "a <number>" of module from git <name>: the consent screen or
# the update screen, and the install after a yes (mcp_git_allow). The
# install message names AB_MCP: as the menu has it now, unless the
# environment sets it. Then the menu reads the modules again.
setup_git_allow() {  # <name>
  local mcp
  mcp="$(setup_get AB_MCP)"
  AB_MCP="${AB_MCP-$mcp}" mcp_git_allow "$1"
  SETUP_INFO=(); SETUP_REASON=(); SETUP_PROBLEM=()
  setup_prime
}

# The item "g": adds a module from git. It asks for the URL, the name and
# an optional subdir, with no ref. A value that a rule refuses ends the
# item with the reason, before the write (mcp_git_add). Then the item
# clones the module and shows the consent screen (setup_git_allow). After
# a no, or with no network, the source file stays, and the menu shows the
# module in its state.
setup_git_add() {
  local url name sub t
  setup_git_ask url "URL of the git repository (https://, ssh:// or user@host:path; empty: cancel): " || return 0
  if [[ -z "$url" ]]; then
    echo "  nothing added"
    return 0
  fi
  if ! mcp_git_values_check "$url" "" "" url ref subdir; then
    mcp_shown_into t "$MCP_GIT_REASON" 400 || t+="..."
    echo "  not added: $t"
    return 0
  fi
  setup_git_ask name "name of the module (a-z, 0-9 and single '-'): " || return 0
  if ! mcp_git_add_name_ok "$name"; then
    mcp_shown_into t "$MCP_GIT_REASON" 400 || t+="..."
    echo "  not added: $t"
    return 0
  fi
  setup_git_ask sub "directory of the module in the repository (empty: the root): " || return 0
  if ! mcp_git_add "$name" "$url" "$sub"; then
    mcp_shown_into t "$MCP_GIT_REASON" 400 || t+="..."
    echo "  not added: $t"
    return 0
  fi
  echo "agentbox: wrote $USER_MCP_SOURCES_DIR/$name.toml"
  setup_git_allow "$name"
}

# setup_read into <variable>, with no space at the start and at the end.
setup_git_ask() {  # <variable> <prompt>
  local -n _sga_out="$1"
  setup_read _sga_out "$2" || return 1
  _sga_out="${_sga_out#"${_sga_out%%[![:space:]]*}"}"
  _sga_out="${_sga_out%"${_sga_out##*[![:space:]]}"}"
}

# The value of <key> in config.toml, as run.sh reads it: "set <value>" or
# "unset". The environment does not count here. From setup_prime.
setup_file_value() {  # <key>
  echo "${SETUP_FILE[$1]:-unset}"
}

# Fills the caches, in this shell: every module's info, one read of
# config.toml for agentbox's keys and every module's, and the secrets there
# are. Run at the start and after a save.
setup_prime() {
  local n info keys=("${CONFIG_KEYS[@]}") more=() k line err
  # Once here, not in each setup_describe, which runs in a subshell. (Setup
  # stops before this without Python: TOML_PYTHON is already set.)
  toml_version
  # Made again from the modules: a list setting that a module dropped goes.
  SETUP_LISTS=" "
  setup_git_prime
  while IFS= read -r n; do
    info="$(setup_module_info "$n")" || { SETUP_INFO[$n]="!"; continue; }
    SETUP_INFO[$n]="$info"
    read -ra more <<<"$(sed -n 2p <<<"$info")"
    # A reserved name (lib/config.sh) is not read: unset in the subshell
    # below, PATH or IFS would break it.
    read -ra more <<<"$(settings_not_reserved "$n" ${more[@]+"${more[@]}"})"
    keys+=(${more[@]+"${more[@]}"})
    SETUP_LISTS+="$(sed -n 8p <<<"$info") "
  done < <(setup_mcp_names)
  # A file with an error gives no values; the menu shows the error and continues.
  err="$(mktemp)" || return 1
  while IFS= read -r line; do
    k="${line%%$'\t'*}"
    if [[ "$k" == @* ]]; then SETUP_AT[${k#@}]="${line#*$'\t'}"; else SETUP_FILE[$k]="${line#*$'\t'}"; fi
  done < <(
    for k in "${keys[@]}"; do unset "$k"; done
    SETTING_AT=()
    [[ -f "$CONFIG_FILE" ]] && settings_load "$CONFIG_FILE" 0 "${keys[@]}" 2> "$err"
    for k in "${keys[@]}"; do
      if [[ -n "${!k+x}" ]]; then printf '%s\tset %s\n' "$k" "${!k}"; else printf '%s\tunset\n' "$k"; fi
    done
    for k in "${!SETTING_AT[@]}"; do printf '@%s\t%s\n' "$k" "${SETTING_AT[$k]}"; done
  )
  SETUP_ERROR="$(cat -- "$err")"
  rm -f -- "$err"
  # Again, now with the values of config.toml: a module's secrets can follow
  # a setting there (github: GH_OWNERS).
  SETUP_INFO=(); SETUP_REASON=()
  while IFS= read -r n; do setup_module_info "$n" >/dev/null || true; done < <(setup_mcp_names)
  # Read anew after each save: a secret stored in a pipeline (setup_save)
  # does not reach this shell's list. A failed listing marks none, and the
  # menu still works on config.toml.
  if secret_ids_read 2>/dev/null; then
    for k in "${!SECRET_IDS[@]}"; do SETUP_HAS[$k]=1; done
  else
    echo "agentbox setup: cannot list the Podman secrets; they show as MISSING" >&2
  fi
}

setup_current() {  # <key>: "set <value>" or "unset", pending changes included
  if [[ -n "${SETUP_NEW[$1]+x}" ]]; then echo "${SETUP_NEW[$1]}"; else setup_file_value "$1"; fi
}
setup_get() {  # <key> [default when unset]
  local c; c="$(setup_current "$1")"
  if [[ "$c" == set* ]]; then echo "${c#set }"; else echo "${2:-}"; fi
}

setup_has_secret() {  # <secret>: 0 if it exists or one is pending
  [[ -n "${SETUP_SECRETS[$1]+x}" || -n "${SETUP_HAS[$1]+x}" ]]
}

# Records a change of <key>; one that brings back the file's value is no
# change. For a list setting of a module, the order and the commas do not
# count.
setup_record() {  # <key> <"set <value>" | unset>
  local f; f="$(setup_file_value "$1")"
  # A setting changed: the module info (its secrets can follow a setting)
  # and setup_module_problem are made again.
  SETUP_PROBLEM=(); SETUP_INFO=(); SETUP_REASON=()
  if [[ "$2" == "$f" ]] || { in_list "$1" "$SETUP_LISTS" && [[ "$2" == set* && "$f" == set* ]] && same_set "${2#set }" "${f#set }"; }; then
    unset "SETUP_NEW[$1]"
  else
    SETUP_NEW[$1]="$2"
  fi
}

# The same names, whatever the order or the commas.
same_set() {  # <list> <list>
  [[ "$(tr ', ' '\n\n' <<<"$1" | sed '/^$/d' | sort -u)" == "$(tr ', ' '\n\n' <<<"$2" | sed '/^$/d' | sort -u)" ]]
}

# Records a list key (AB_MCP, AB_SKILLS, AB_PI_EXTENSIONS, AB_EGRESS) toggled to <list>: no
# change if it names what the file gives, the default for an unset key
# included, so an unset AB_EGRESS keeps following EGRESS_DEFAULT.
setup_record_list() {  # <key> <list> [default when unset]
  local f; f="$(setup_file_value "$1")"
  if [[ "$f" == set* ]] && same_set "${f#set }" "$2"; then unset "SETUP_NEW[$1]"
  elif [[ "$f" == unset ]] && same_set "${3:-}" "$2"; then unset "SETUP_NEW[$1]"
  else SETUP_NEW[$1]="set $2"; fi
}

# What an egress group opens: its hosts. What a skill source or a pi
# extension source is: its URL. "(yours)" for a file in your directory.
setup_describe() {  # <egress|skill|piext> <file>
  local text rc=0 err kind key
  local -A desc=()
  case "$1" in
    egress) kind=egress-group key=hosts ;;
    skill) kind=skill-source key=url ;;
    piext) kind=pi-extension-source key=url ;;
    *) echo "error: setup_describe: no kind '$1'" >&2; return 2 ;;
  esac
  if [[ "$2" == *.conf ]]; then
    text="(not converted, see the warning above)"
  else
    # In a subshell already ($(...)): the temp file goes with it.
    err="$(mktemp)"
    toml_load "$kind" "$2" desc 2>"$err" || rc=$?
    case "$rc" in
      0) text="${desc[$key]}" ;;
      *) text="$(head -n 1 "$err")"; text="(${text#"${2%/*}/"})" ;;
    esac
    rm -f -- "$err"
  fi
  # At most 60 characters, cut at a space. The cut does not split a UTF-8
  # character, also with LC_ALL=C.
  mcp_shown_into text "$text" 60 || text="${text% *} ..."
  [[ "$2" == "$AB_HOME_DIR"/* ]] && text="(yours) $text"
  echo "$text"
}

# Names of <dir>/*.toml over all <dirs>, sorted, once each, and each old
# file of yours (the first dir) that is not converted (lib/convert.sh).
setup_names() {  # <extension> <dirs: yours, then shared>
  local ext="$1" d f yours="$2"
  shift
  for d in "$@"; do
    for f in "$d"/*."$ext"; do [[ -f "$f" ]] && basename "$f" ".$ext"; done
    if [[ "$ext" == toml && "$d" == "$yours" ]]; then
      for f in "$d"/*.conf; do convert_pending "$f" && basename "$f" .conf; done
    fi
  done | sort -u
}


# The info of a module, in ten lines:
#   1. the description
#   2. the settings (MCP_CONFIG)
#   3. the required settings
#   4. the secrets
#   5. the help of the secrets: "<secret>: <help>" entries, split by a tab
#   6. the help of the settings: "<KEY>: <help>" entries, split by a tab
#   7. the settings with no value that the module needs (MCP_MISSING)
#   8. the list settings (MCP_LIST_CONFIG)
#   9. the for_each secrets (MCP_FOR_EACH_SECRETS)
#  10. 1 if the module has an mcp.sh (MCP_HAS_CODE)
# A subshell reads the module, so a broken module of yours does not stop
# the menu. Status 1 if mcp_load gives status 2 or more. Then the cache
# holds "!", and SETUP_REASON[<name>] holds the first line of MCP_PROBLEM
# for status 2 (setup_module_reason).
setup_module_info() {  # <name>
  local info
  if [[ -z "${SETUP_INFO[$1]+x}" ]]; then
    if info="$(
      setup_load_or_exit "$1"
      # Its settings as they are now in the menu, then again: secrets and
      # servers can follow a setting (github: GH_OWNERS).
      setup_apply_settings "$1" ${MCP_CONFIG[@]+"${MCP_CONFIG[@]}"}
      setup_load_or_exit "$1"
      echo "${MCP_DESCRIPTION:-}"
      echo "${MCP_CONFIG[*]-}"
      echo "${MCP_REQUIRED_CONFIG[*]-}"
      echo "${MCP_SECRETS[*]-}"
      # A tab or a new line in a help text would break the lines.
      breaks=$'\t\n'
      for k in "${!MCP_SECRET_HELP_OF[@]}"; do printf '%s: %s\t' "$k" "${MCP_SECRET_HELP_OF[$k]//[$breaks]/ }"; done; echo
      for k in "${!MCP_SETTING_HELP[@]}"; do printf '%s: %s\t' "$k" "${MCP_SETTING_HELP[$k]//[$breaks]/ }"; done; echo
      echo "${MCP_MISSING[*]-}"
      echo "${MCP_LIST_CONFIG[*]-}"
      echo "${MCP_FOR_EACH_SECRETS[*]-}"
      echo "${MCP_HAS_CODE:-}"
    )" 2>/dev/null; then
      SETUP_INFO[$1]="$info"
    else
      SETUP_INFO[$1]="!"; SETUP_REASON[$1]="$info"
    fi
  fi
  [[ "${SETUP_INFO[$1]}" != "!" ]] && echo "${SETUP_INFO[$1]}"
}

# For the subshell of setup_module_info: runs mcp_load <name>. If the
# status is 2 or more, it exits 1. For status 2, it prints the first line
# of MCP_PROBLEM first. A module from git that the menu does not read
# (setup_git_text): it prints the text, and exits 1.
setup_load_or_exit() {  # <name>
  local rc=0
  setup_git_text "$1" && exit 1
  setup_git_dirs "$1"
  mcp_load "$1" >/dev/null 2>&1 || rc=$?
  (( rc <= 1 )) && return 0
  (( rc == 2 )) && echo "${MCP_PROBLEM%%$'\n'*}"
  exit 1
}

# Why module <name> cannot be read: the reason of mcp_load, or a general
# text when there is none. Status 1 if the module can be read. It reads the
# module if the cache does not have it.
setup_module_reason() {  # <name>
  local why
  setup_module_info "$1" >/dev/null && return 1
  why="${SETUP_REASON[$1]:-}"
  echo "${why:-cannot be read (run agentbox to see why)}"
}

# Line <n> of the module info (setup_module_info gives the lines).
setup_module_line() {  # <name> <n>
  setup_module_info "$1" | sed -n "${2}p"
}

# The reason of the start for a module with a setting with a reserved name
# (setting_reserved_reason): the first such setting of the manifest. Status
# 1 if it has none. The menu does not run the code of such a module
# (mcp_bind): the code of a module without git rules gets the settings as
# variables.
setup_module_reserved() {  # <name>
  # shellcheck disable=SC2046  # the keys are words
  setting_reserved_reason "$1" $(setup_module_line "$1" 2)
}

# The help of <name> from line <n> of the module info; empty if none.
setup_help() {  # <module> <n> <name>
  local h
  while IFS= read -r h; do
    [[ "$h" == "$3: "* ]] && { echo "${h#"$3: "}"; return; }
  done < <(setup_module_line "$1" "$2" | tr '\t' '\n')
}

setup_secret_help() {  # <module> <secret>: what to type, from MCP_SECRET_HELP_OF
  local h; h="$(setup_help "$1" 5 "$2")"
  [[ -n "$h" ]] || h="see the module's README section"
  echo "$h"
}

# The value of secret <secret> for what was typed: the module's
# mcp_secret_value, or as typed. Also at mcp_load status 1: you can type
# the token before the setting is saved. The module code gets the settings
# as they are now in the menu. A module from git with no valid consent
# (setup_git_no_code): as typed, and status 1 if it has an mcp.sh.
setup_secret_value() {  # <module> <secret> <typed>
  (
    setup_module_reserved "$1" >/dev/null && exit 1
    # shellcheck disable=SC2046  # the keys are words
    setup_apply_settings "$1" $(setup_module_line "$1" 2)
    setup_git_dirs "$1"
    rc=0; mcp_load "$1" >/dev/null 2>&1 || rc=$?
    (( rc <= 1 )) || exit 1
    if setup_git_no_code "$1"; then
      [[ ! -f "$MCP_DIR/mcp.sh" ]] || exit 1
      printf '%s' "$3"
      exit 0
    fi
    mcp_bind "$1" >/dev/null 2>&1 || exit 1
    if declare -F mcp_secret_value >/dev/null; then mcp_secret_value "$2" "$3"; else printf '%s' "$3"; fi
  )
}

# read -p shows its prompt only when the input is a terminal: printed
# here, it shows with piped input too.
setup_read() {  # <variable> <prompt> [-s]
  # Bytes, not characters: in a UTF-8 locale, read takes a byte that is
  # not UTF-8 (a terminal in Latin-1) and the newline after it as one
  # character, and the next line joins the reply.
  local LC_ALL=C
  printf '%s' "$2"
  if [[ "${3:-}" == -s ]]; then
    IFS= read -r -s "$1" || return 1
    echo
  else
    IFS= read -r "$1" || return 1
  fi
}

in_list() { [[ " $2 " == *" $1 "* ]]; }   # <word> <list>
list_toggle() {  # <word> <list>: the list with <word> added or removed
  local w out=""
  if in_list "$1" "$2"; then
    for w in $2; do [[ "$w" == "$1" ]] || out+="$w "; done
  else
    out="$2 $1"
  fi
  out="${out# }"; echo "${out% }"
}

setup_ask_value() {  # <key> <text> [required]: asks, records in SETUP_NEW
  local key="$1" cur reply shown notutf8
  cur="$(setup_get "$key")"
  while :; do
    setup_read reply "  $key ($2) [${cur}]; Enter keeps it, - unsets: " || return 0
    reply="${reply#"${reply%%[![:space:]]*}"}"
    reply="${reply%"${reply##*[![:space:]]}"}"
    if [[ -z "$reply" ]]; then
      [[ -n "${3:-}" && -z "$cur" && -z "${!key:-}" ]] && { echo "  $key is needed"; continue; }
      return 0
    fi
    if [[ "$reply" == - ]]; then
      [[ -n "${3:-}" ]] && { echo "  $key is needed"; continue; }
      setup_record "$key" unset; return 0
    fi
    # config.toml refuses a terminal control character in a value
    # (lib/terminal_text.py), and bytes that are not UTF-8.
    mcp_shown_into shown "$reply" "" notutf8
    if (( notutf8 )); then echo "  a value in UTF-8: this value has bytes that are not UTF-8"; continue; fi
    if [[ "$shown" != "$reply" ]]; then echo "  a value without control characters"; continue; fi
    if [[ "$key" == AB_UPDATE_EVERY && ! "$reply" =~ ^(0|[1-9][0-9]*)$ ]]; then echo "  a number of seconds"; continue; fi
    if [[ "$key" == AB_LLM_LOCAL_PORT ]] && { [[ ! "$reply" =~ ^[1-9][0-9]{3,4}$ ]] || (( reply < 1024 || reply > 65535 )); }; then
      echo "  a port from 1024 to 65535"; continue
    fi
    setup_record "$key" "set $reply"; return 0
  done
}

# Asks for secret <secret> of <module>: when missing, or with "replace"
# when it exists too, then a new value replaces it. Before the prompt of
# a module from git with a help text, a fixed sentence says that its
# author wrote the help.
setup_ask_secret() {  # <secret> <module> [replace]
  local reply value prompt
  if setup_has_secret "$1" && [[ -z "${3:-}" ]]; then return 0; fi
  # Only for a version from git: a removed module with a name clash shows
  # the other module.
  if [[ "${SETUP_GIT[$2]-}" =~ ^(installed|update\ waits|not\ allowed\ yet|no\ consent)$ \
        && -n "$(setup_help "$2" 5 "$1")" ]]; then
    echo "  The author of module $2 (${SETUP_GIT_URL[$2]}) wrote this help, not agentbox."
  fi
  if setup_has_secret "$1"; then
    local state=stored
    [[ -n "${SETUP_SECRETS[$1]+x}" ]] && state="entered, not saved yet"
    prompt="  secret $1 is $state; a new value replaces it ($(setup_secret_help "$2" "$1"); hidden; Enter keeps it): "
  else
    prompt="  secret $1 for $2 ($(setup_secret_help "$2" "$1"); hidden; Enter: later): "
  fi
  setup_read reply "$prompt" -s || reply=""
  reply="${reply#"${reply%%[![:space:]]*}"}"
  reply="${reply%"${reply##*[![:space:]]}"}"
  [[ -n "$reply" ]] || return 0
  if ! value="$(setup_secret_value "$2" "$1" "$reply")" || [[ -z "$value" ]]; then
    echo "  module $2 cannot make the secret from that; not stored"
    return 0
  fi
  SETUP_SECRETS[$1]="$value"
}

# Settings and secrets of module <name>, number <n>; with "all", existing
# secrets too.
setup_module_settings() {  # <name> <n> [all]
  local keys req missing k s h why
  if ! setup_module_info "$1" >/dev/null; then echo "  module $1: $(setup_module_reason "$1")"; return; fi
  keys="$(setup_module_line "$1" 2)"; req="$(setup_module_line "$1" 3)"
  # The menu does not edit a setting with a reserved name.
  for k in $keys; do why="$(setting_reserved_reason "$1" "$k")" && echo "  $why"; done
  for k in $(settings_not_reserved "$1" $keys); do
    # In this shell: a changed setting empties the cache, and $(...) would
    # make the info again for each call.
    setup_module_info "$1" >/dev/null
    h="$(setup_help "$1" 6 "$k")"; missing="$(setup_module_line "$1" 7)"
    # A setting that the module needs but that is not required (a server
    # URL uses it) can stay empty for now.
    if in_list "$k" "$req"; then setup_ask_value "$k" "setting of $1${h:+: $h}" required
    elif in_list "$k" "$missing"; then setup_ask_value "$k" "setting of $1, needed${h:+: $h}"
    else setup_ask_value "$k" "setting of $1, optional${h:+: $h}"; fi
  done
  setup_module_info "$1" >/dev/null
  # Its secrets can come from its code (mcp_secret_value), which does not
  # run.
  if setup_git_no_code "$1" && [[ -n "$(setup_module_line "$1" 10)" ]]; then
    [[ -z "$(setup_module_line "$1" 4)" ]] || echo "  the secrets of $1: allow it first (a $2), then use e $2. Its code (mcp.sh) can make them, and it runs only after your consent"
    return 0
  fi
  if why="$(setup_module_reserved "$1")"; then
    [[ -z "$(setup_module_line "$1" 4)" ]] || echo "  the menu does not ask for the secrets of $1 until you rename the setting: $why"
    return 0
  fi
  for s in $(setup_module_line "$1" 4); do setup_ask_secret "$s" "$1" ${3:+replace}; done
}

# Sets <keys> of the module <module> as they are now in the menu, saved or
# not; the environment wins, as for run.sh. It does not set a key with a
# reserved name (setting_name_reserved). SETTING_AT gets the place of each
# value: its line in config.toml, or "setup (not saved)". For a subshell
# that loads a module.
setup_apply_settings() {  # <module> <keys...>
  local k v
  for k in $(settings_not_reserved "$@"); do
    [[ -n "${!k+x}" ]] && continue
    v="$(setup_get "$k")"
    [[ -n "$v" ]] || continue
    printf -v "$k" '%s' "$v"
    if [[ -n "${SETUP_NEW[$k]+x}" ]]; then SETTING_AT[$k]="setup (not saved)"; else SETTING_AT[$k]="${SETUP_AT[$k]:-}"; fi
  done
  return 0
}

# What run.sh would leave module <name> out for, with the settings as they
# are now in the menu (saved or not; the environment wins, as for run.sh):
# its mcp_load and its mcp_check (lib/mcp.sh), the first problem only. No
# mcp_check for a module from git with no valid consent.
# A setting with a reserved name comes first (setup_module_reserved). Then
# nothing while a setting is missing (MCP_MISSING): the status says NEEDED.
# Kept in SETUP_PROBLEM[<name>] until a setting changes: call it in the
# menu's own shell, not in $(...), and read the array.
setup_module_problem() {  # <name>
  [[ -n "${SETUP_PROBLEM[$1]+x}" ]] || SETUP_PROBLEM[$1]="$(setup_module_problem_now "$1")"
}

setup_module_problem_now() {  # <name>
  (
    local v="" rc
    setup_module_info "$1" >/dev/null || exit 0
    setup_module_reserved "$1" && exit 0
    # shellcheck disable=SC2046  # the keys are words
    setup_apply_settings "$1" $(setup_module_line "$1" 2)
    setup_git_dirs "$1"
    rc=0; mcp_load "$1" >/dev/null 2>&1 || rc=$?
    (( rc == 1 && ${#MCP_MISSING[@]} )) && exit 0
    (( rc == 1 )) && { echo "$MCP_PROBLEM"; exit 0; }
    (( rc == 0 )) || exit 0
    # No code of a module from git with no valid consent (mcp_check).
    setup_git_no_code "$1" && exit 0
    v="$(mcp_bind_check "$1" 2>/dev/null)" || true
    v="${v%%$'\n'*}"
    [[ -z "$v" ]] || echo "$v"
  ) 2>/dev/null | head -1
}

# Says so when run.sh would leave out module <name>, number <n>. A module
# from git that is not installed or not allowed yet gets a note with its
# item.
setup_module_warn() {  # <name> <n>
  local problem
  case "${SETUP_GIT[$1]-}" in
    "not installed"|"not allowed yet"|"no consent")
      echo "  note: agentbox leaves $1 out of the start until you allow it: a $2 ($(setup_git_item "$1"))" ;;
  esac
  setup_module_problem "$1"; problem="${SETUP_PROBLEM[$1]}"
  [[ -z "$problem" ]] || echo "  note: agentbox leaves $1 out of the start until this is fixed: $problem"
}

# Forgets the pending settings and secrets of module <name>, turned off
# before they were saved.
setup_module_forget() {  # <name>
  local k
  for k in $(setup_module_line "$1" 4); do unset "SETUP_SECRETS[$k]"; done
  # Not a reserved name: AB_MCP holds the change that turned it off.
  # shellcheck disable=SC2046  # the keys are words
  for k in $(settings_not_reserved "$1" $(setup_module_line "$1" 2)); do unset "SETUP_NEW[$k]"; done
  # Its settings changed: its info (secrets from a setting) is made again.
  SETUP_INFO=(); SETUP_REASON=(); SETUP_PROBLEM=()
}

# The status line under module <name>, number <n>: its settings, whether
# its secrets are there. Empty for a module with neither. A setting with a
# reserved name does not show: the reason of NOT USABLE names it.
setup_module_status() {  # <name> <n>
  local keys missing secrets k v out="" problem
  keys="$(setup_module_line "$1" 2)"; missing="$(setup_module_line "$1" 7)"; secrets="$(setup_module_line "$1" 4)"
  problem="${SETUP_PROBLEM[$1]:-}"   # setup_show fills it
  [[ -n "$keys$secrets$problem" ]] || return 0
  for k in $(settings_not_reserved "$1" $keys); do
    v="$(setup_get "$k")"
    if [[ -n "${!k+x}" ]]; then out+=" · $k=$(mcp_shown_text "${!k}") (environment)"
    elif [[ -n "$v" ]]; then out+=" · $k=$v"
    elif in_list "$k" "$missing"; then out+=" · $k NEEDED"
    else out+=" · $k (default)"; fi
  done
  for k in $secrets; do
    if [[ -n "${SETUP_SECRETS[$k]+x}" ]]; then out+=" · secret $k: new"
    elif setup_has_secret "$k"; then out+=" · secret $k: stored"
    else out+=" · secret $k: MISSING"; fi
  done
  [[ -z "$problem" ]] || out+=" · NOT USABLE: $problem"
  if [[ -n "$keys$secrets" ]]; then echo "${out# · } · e $2"; else echo "${out# · }"; fi
}

# The menu, one entry per line: "<kind> <key or name>"; printed by
# setup_show, acted on by setup_act.
setup_entries() {
  local n
  # Line by line: a file name with a space or * stays one name.
  # context7 is always on. A source file with its name shows (a name
  # clash).
  while IFS= read -r n; do
    [[ "$n" != context7 || -n "${SETUP_GIT[$n]+x}" ]] && echo "mcp $n"
  done < <(setup_mcp_names)
  while IFS= read -r n; do echo "skill $n"; done < <(setup_names toml "${SKILLS_SOURCE_DIRS[@]}")
  while IFS= read -r n; do echo "piext $n"; done < <(setup_names toml "${PI_EXTENSION_SOURCE_DIRS[@]}")
  while IFS= read -r n; do echo "egress $n"; done < <(setup_names toml "${EGRESS_DIRS[@]}")
  for n in "${SETUP_OTHER[@]}"; do echo "other ${n%% *}"; done
}

setup_show() {
  local i=0 kind name d section="" mcp skills piexts egress mark text status gitline entry key env="" keys=() more=() cmds
  mcp="$(setup_get AB_MCP)"; mcp="${mcp//,/ }"
  skills="$(setup_get AB_SKILLS)"; skills="${skills//,/ }"
  piexts="$(setup_get AB_PI_EXTENSIONS)"; piexts="${piexts//,/ }"
  egress="$(setup_get AB_EGRESS "$EGRESS_DEFAULT")"; egress="${egress//,/ }"
  echo
  echo -n "agentbox setup: $CONFIG_FILE"
  (( ${#SETUP_NEW[@]} + ${#SETUP_SECRETS[@]} )) && echo -n " (changed, not saved)"
  echo
  [[ -z "$SETUP_ERROR" ]] || printf '  Setup cannot read %s:\n%s\n  Setup cannot save changes to settings until it can read the file.\n' "$CONFIG_FILE" "$SETUP_ERROR"
  SETUP_GIT_ITEMS=""
  while read -r kind name; do
    i=$((i + 1))
    status=""
    gitline=""
    if [[ "$kind" != "$section" ]]; then
      section="$kind"
      case "$kind" in
        mcp) echo "MCP servers (AB_MCP; context7 is always on)" ;;
        skill) echo "Skill sources (AB_SKILLS)" ;;
        piext) echo "pi extensions (AB_PI_EXTENSIONS; code that pi runs: read it first)" ;;
        egress) echo "Hosts the agent may reach (AB_EGRESS)" ;;
        other) echo "Other settings" ;;
      esac
    fi
    case "$kind" in
      mcp) in_list "$name" "$mcp" && mark="[x]" || mark="[ ]"
           if [[ -n "${SETUP_GIT[$name]+x}" ]]; then
             gitline="$(setup_git_line "$name" "$i")"
             ! setup_git_item "$name" >/dev/null || SETUP_GIT_ITEMS=1
           fi
           # In this shell first: the cache keeps the result, also for a
           # module that cannot be read.
           if text="$(setup_git_text "$name")"; then
             :
           elif setup_module_info "$name" >/dev/null; then
             text="$(setup_module_line "$name" 1)"
             case "${SETUP_GIT[$name]-}" in
               "not allowed yet"|"no consent") text="(not allowed yet)${text:+ $text}" ;;
               "update waits") text="(update waits)${text:+ $text}" ;;
               ""|removed) d="$(mcp_find "$name")" && [[ "$(mcp_kind "$d")" == local ]] && text="(yours) $text" ;;
             esac
             setup_module_problem "$name"
             status="$(setup_module_status "$name" "$i")"
             # The note does not show a reserved name (PATH) from the environment.
             # shellcheck disable=SC2046  # the keys are words
             read -ra more <<<"$(settings_not_reserved "$name" $(setup_module_line "$name" 2))"
             keys+=(${more[@]+"${more[@]}"})
           else
             text="($(setup_module_reason "$name"))"
           fi ;;
      skill) in_list "$name" "$skills" && mark="[x]" || mark="[ ]"
             text="$(setup_describe skill "$(convert_toml_find "$name" "${SKILLS_SOURCE_DIRS[@]}")")" ;;
      piext) in_list "$name" "$piexts" && mark="[x]" || mark="[ ]"
             text="$(setup_describe piext "$(convert_toml_find "$name" "${PI_EXTENSION_SOURCE_DIRS[@]}")")" ;;
      egress) in_list "$name" "$egress" && mark="[x]" || mark="[ ]"
              text="$(setup_describe egress "$(convert_toml_find "$name" "${EGRESS_DIRS[@]}")")" ;;
      other)
        for entry in "${SETUP_OTHER[@]}"; do [[ "${entry%% *}" == "$name" ]] && break; done
        entry="${entry#* }"
        if [[ "${entry%% *}" == flag* ]]; then
          mark="[ ]"
          [[ "$(setup_get "$name")" == 1 || ( "${entry%% *}" == flagon && "$(setup_get "$name" 1)" != 0 ) ]] && mark="[x]"
          text="$name: ${entry#* }"
        else
          mark="   "
          text="$name=$(setup_get "$name")  (${entry#* })"
        fi
        ;;
    esac
    if [[ "$kind" != other && ! "$name" =~ $AB_NAME_RE ]]; then
      mark="[-]"; text="cannot be used: names are a-z, 0-9 and - only"; status=""; gitline=""
    fi
    printf '%3d %s %-14s %s\n' "$i" "$mark" "$([[ "$kind" == other ]] || echo "$name")" "$text"
    [[ -n "$gitline" ]] && printf '        %s\n' "$gitline"
    [[ -n "$status" ]] && printf '        %s\n' "$status"
  done < <(setup_entries)
  for key in "${CONFIG_KEYS[@]}" ${keys[@]+"${keys[@]}"}; do [[ -n "${!key+x}" ]] && env+=" $key"; done
  echo "  g  Add a module from git"
  SETUP_OLD_FILES=""
  if old_files_list; then
    SETUP_OLD_FILES=0
    for mark in "${OLD_FILES_CAN[@]}"; do SETUP_OLD_FILES=$((SETUP_OLD_FILES + mark)); done
    if (( SETUP_OLD_FILES == 1 )); then text="file"; else text="files"; fi
    echo "  o  Remove the old files of v0.1.x ($SETUP_OLD_FILES $text)"
  fi
  [[ -n "$env" ]] && echo "Note: set in your environment, which wins over config.toml:$env"
  cmds="number: toggle or edit; e <number>: settings and secrets of a module"
  [[ -z "$SETUP_GIT_ITEMS" ]] || cmds+="; a <number>: install or allow a module from git"
  cmds+="; g: add a module from git"
  [[ -z "$SETUP_OLD_FILES" ]] || cmds+="; o: remove the old files"
  echo "$cmds; s: save; q: quit"
}

# The item "o": shows the old files that can go and the files that stay,
# with their reasons, and removes the first ones after a yes. The removal
# acts at once, and the pending changes of the menu stay.
setup_old_files() {
  local i reply go=() kept=()
  old_files_list || { echo "  no old file can go now"; return; }
  for i in "${!OLD_FILES_PATH[@]}"; do
    if (( OLD_FILES_CAN[i] )); then go+=("${OLD_FILES_PATH[i]}"); else kept+=("${OLD_FILES_PATH[i]}: ${OLD_FILES_REASON[i]}"); fi
  done
  echo "These old files of v0.1.x can go:"
  printf '  %s\n' "${go[@]}"
  if (( ${#kept[@]} )); then
    echo "Not removed:"
    printf '  %s\n' "${kept[@]}"
  fi
  echo "After this, agentbox rollback to v0.1.x does not find your settings."
  echo "A rollback to v0.2.x still works: it reads the TOML files."
  setup_read reply "remove these files? [y/N] " || reply=n
  [[ "$reply" == [yY]* ]] || return 0
  old_files_remove "${go[@]}"
}

# Acts on entry <number>: toggles it or edits its value. With "e", the
# settings and secrets of a module. With "a", the item of a module from
# git (setup_git_allow).
setup_act() {  # <number> [e|a]
  local kind name list entry
  kind=""; name=""
  read -r kind name < <(setup_entries | sed -n "${1}p")
  [[ -n "$kind" ]] || { echo "no entry $1"; return; }
  if [[ "${2:-}" == a && "$kind" != mcp ]]; then echo "  a is for the modules from git; $1 is not one"; return; fi
  if [[ -n "${2:-}" && "$kind" != mcp ]]; then echo "  e is for MCP modules; $1 is not one"; return; fi
  if [[ "$kind" != other && ! "$name" =~ $AB_NAME_RE ]]; then
    echo "  '$name' cannot be used: run.sh takes names of a-z, 0-9 and - only; rename its file"; return
  fi
  case "$kind" in
    mcp)
      if [[ "${2:-}" == a ]]; then
        if setup_git_item "$name" >/dev/null; then
          setup_git_allow "$name"
        elif [[ -n "${SETUP_GIT[$name]+x}" ]]; then
          echo "  module $name: nothing to install or allow now"
        else
          echo "  a is for the modules from git; $name is not one"
        fi
        return
      fi
      if [[ -n "${2:-}" ]]; then setup_module_settings "$name" "$1" all; setup_module_warn "$name" "$1"; return; fi
      # The entry of context7 shows only the name clash of a source file.
      if [[ "$name" == context7 ]]; then echo "  context7 is always on; rename the source file of the name clash"; return; fi
      list="$(setup_get AB_MCP)"; list="${list//,/ }"
      # One that cannot be read can only go: the start would leave it out.
      # A module from git that is not installed yet can come on.
      if ! in_list "$name" "$list" && ! setup_git_no_files "$name" \
         && ! setup_module_info "$name" >/dev/null; then
        echo "  module $name: $(setup_module_reason "$name"); not turned on"; return
      fi
      setup_record_list AB_MCP "$(list_toggle "$name" "$list")"
      if in_list "$name" "$list"; then
        setup_module_forget "$name"
      else
        setup_git_no_files "$name" || setup_module_settings "$name" "$1"
        setup_module_warn "$name" "$1"
      fi ;;
    skill)
      list="$(setup_get AB_SKILLS)"; list="${list//,/ }"
      setup_record_list AB_SKILLS "$(list_toggle "$name" "$list")" ;;
    piext)
      list="$(setup_get AB_PI_EXTENSIONS)"; list="${list//,/ }"
      setup_record_list AB_PI_EXTENSIONS "$(list_toggle "$name" "$list")" ;;
    egress)
      list="$(setup_get AB_EGRESS "$EGRESS_DEFAULT")"; list="${list//,/ }"
      setup_record_list AB_EGRESS "$(list_toggle "$name" "$list")" "$EGRESS_DEFAULT"
      if [[ "$name" == anthropic ]] && in_list anthropic "$list"; then
        echo "  note: Claude Code does not start without anthropic"
      fi ;;
    other)
      for entry in "${SETUP_OTHER[@]}"; do [[ "${entry%% *}" == "$name" ]] && break; done
      entry="${entry#* }"
      if [[ "${entry%% *}" == flagon ]]; then
        # On again, and the file does not set it: no change (on is the default).
        if [[ "$(setup_get "$name" 1)" != 0 ]]; then setup_record "$name" "set 0"
        elif [[ "$(setup_file_value "$name")" == unset ]]; then setup_record "$name" unset
        else setup_record "$name" "set 1"; fi
      elif [[ "${entry%% *}" == flag ]]; then
        if [[ "$(setup_get "$name")" == 1 ]]; then setup_record "$name" unset; else setup_record "$name" "set 1"; fi
      else
        setup_ask_value "$name" "${entry#* }"
      fi ;;
  esac
}

# Applies SETUP_NEW to <file> with config_set, one key at a time; stops at
# the first key that config_set refuses (it says why). 1 then. A list
# setting of a module (MCP_LIST_CONFIG) becomes an array.
setup_apply() {  # <file: a work copy of CONFIG_FILE>
  local key c CONFIG_SET_NAME="$CONFIG_FILE" CONFIG_SET_LISTS="$SETUP_LISTS"
  local -A check=()
  # Read the real file first: an error then names it, not the work copy.
  [[ ! -f "$CONFIG_FILE" ]] || toml_load config "$CONFIG_FILE" check || return 1
  for key in "${!SETUP_NEW[@]}"; do
    c="${SETUP_NEW[$key]}"
    if [[ "$c" == unset ]]; then config_set "$1" "$key" || return 1
    else config_set "$1" "$key" "${c#set }" || return 1; fi
  done
}

# Adds the for_each secret <secret> to the cache index of module <name>
# (mcp_index_save), in the place where the menu reads the module.
setup_index_add() {  # <name> <secret>
  local -a MCP_DIRS=("${MCP_DIRS[@]}")
  setup_git_dirs "$1"
  mcp_index_save "$1" --add "$2"
}

# Writes the pending changes. All changes go into a work copy, and one mv
# puts it over the file: a stop half way leaves the file as it was. A
# config.toml that is a link stays one: setup changes the file that it
# points to. On a failure, setup stores no secret and keeps the changes:
# "s" tries again.
setup_save() {
  local target work="" name failed="" note="$AB_HOME_DIR/.setup-toml-noted"
  if (( ${#SETUP_NEW[@]} + ${#SETUP_SECRETS[@]} == 0 )); then
    echo "agentbox: nothing to save"
    return 0
  fi
  if (( ${#SETUP_NEW[@]} )); then
    target="$(realpath -m -- "$CONFIG_FILE")"
    # The work copy: of the file, or of the example for a new file (mktemp
    # gives mode 600).
    # A Ctrl-C during the save removes the work copy; the file stays as it was.
    trap 'rm -f -- "$work" "$work".??????; exit 130' INT TERM
    if ! { mkdir -p -- "$(dirname -- "$target")" && work="$(mktemp "$target.XXXXXX")"; }; then
      failed=1
    elif [[ -f "$target" ]]; then
      cp -- "$target" "$work" && chmod --reference="$target" -- "$work" || failed=1
    else
      cp -- "$SCRIPT_DIR/config.toml.example" "$work" || failed=1
    fi
    [[ -z "$failed" ]] && { setup_apply "$work" || failed=1; }
    if [[ -z "$failed" && -f "$target" ]] && cmp -s -- "$work" "$target"; then
      rm -f -- "$work"
    elif [[ -z "$failed" && -f "$target" ]]; then
      if cp -p -- "$target" "$target.bak" && mv -f -- "$work" "$target"; then
        echo "agentbox: saved $CONFIG_FILE (the previous one is $target.bak)"
      else
        failed=1
      fi
    elif [[ -z "$failed" ]]; then
      mv -f -- "$work" "$target" && echo "agentbox: saved $CONFIG_FILE" || failed=1
    fi
    trap - INT TERM
    if [[ -n "$failed" ]]; then
      [[ -n "$work" ]] && rm -f -- "$work"
      echo "error: could not write $CONFIG_FILE; nothing saved" >&2
      return 1
    fi
    # Once: setup no longer changes config.env of v0.1.x.
    if [[ -f "$CONFIG_OLD_FILE" && ! -e "$note" ]]; then
      echo "agentbox: note: setup now saves your settings only in $CONFIG_FILE. It does not change $CONFIG_OLD_FILE. The old files stay. To remove them, use agentbox setup, item o."
      { : > "$note"; } 2>/dev/null
    fi
  fi
  # Only the secrets that a module lists now, enabled or not: one typed
  # for an owner that was then taken out of GH_OWNERS is not stored, and
  # the save says so.
  local wanted=" " m s
  local -a fe=()
  local -A for_each=()
  while IFS= read -r m; do
    wanted+="$(setup_module_line "$m" 4) "
    read -ra fe <<<"$(setup_module_line "$m" 9)"
    for s in ${fe[@]+"${fe[@]}"}; do for_each[$s]="$m"; done
  done < <(setup_mcp_names)
  for name in "${!SETUP_SECRETS[@]}"; do
    if [[ "$wanted" != *" $name "* ]]; then
      echo "agentbox: not storing the Podman secret $name: no module uses it now"
      unset "SETUP_SECRETS[$name]"
      continue
    fi
    if printf '%s' "${SETUP_SECRETS[$name]}" | secret_store "$name"; then
      echo "agentbox: stored the Podman secret $name"
      # The index of the module keeps the name for agentbox uninstall.
      if [[ -n "${for_each[$name]+x}" ]] && ! setup_index_add "${for_each[$name]}" "$name"; then
        ab_warn "cannot write the index of MCP module '${for_each[$name]}': agentbox uninstall can leave $name"
      fi
      unset "SETUP_SECRETS[$name]"
    else
      echo "error: could not store the Podman secret $name" >&2
      failed=1
    fi
  done
  SETUP_NEW=(); SETUP_FILE=(); SETUP_AT=(); SETUP_HAS=(); SETUP_LISTS=" "
  setup_prime
  [[ -n "$failed" ]] && return 1
  echo "agentbox: the next agentbox start applies it; open sessions keep what they started with"
}

# The commands of the menu, for a reply that is not one.
setup_hint() {
  local h="a number, e <number>"
  [[ -z "$SETUP_GIT_ITEMS" ]] || h+=", a <number>"
  h+=", g"
  [[ -z "$SETUP_OLD_FILES" ]] || h+=", o"
  echo "$h, s or q"
}

agentbox_setup() {
  local reply
  # The menu handles failures itself; many of its tests are meant to fail.
  set +e
  setup_prime
  while :; do
    setup_show
    setup_read reply "> " || reply=q
    reply="${reply#"${reply%%[![:space:]]*}"}"
    reply="${reply%"${reply##*[![:space:]]}"}"
    if [[ "$reply" =~ ^([ea])\ ?([0-9]+)$ ]]; then setup_act "${BASH_REMATCH[2]}" "${BASH_REMATCH[1]}"; continue; fi
    if [[ "$reply" =~ ^[0-9]+$ ]]; then setup_act "$reply"; continue; fi
    case "$reply" in
      s) setup_save && return 0 ;;
      q)
        if (( ${#SETUP_NEW[@]} + ${#SETUP_SECRETS[@]} )); then
          setup_read reply "quit without saving the changes? [y/N] " || reply=y
          [[ "$reply" == [yY]* ]] || continue
        fi
        return 0 ;;
      o) if [[ -n "$SETUP_OLD_FILES" ]]; then setup_old_files; else setup_hint; fi ;;
      g) setup_git_add ;;
      "") ;;
      *) setup_hint ;;
    esac
  done
}
