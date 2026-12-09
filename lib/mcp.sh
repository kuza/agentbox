# MCP servers as modules: mcp/<name>/ (shared, in git),
# <AB_HOME>/mcp.local/<name>/ (yours; wins over the others) or
# <AB_HOME>/mcp.git/<name> (a module from git, lib/mcp-git.sh). AB_MCP in
# config.toml lists the enabled ones; context7 is always enabled.
#
# A module with module.toml (a manifest) describes itself as data:
# mcp_load_manifest reads it, and runs no code of the module. A module with
# only mcp.sh is an old-format module: it does not load (mcp_old_format).
#
# The code of a module is its optional mcp.sh. mcp_bind sources it on the
# host, in a subshell, with the settings of the manifest as variables (a
# module with git rules: only in the arrays, by the short names). So
# it is code with the same trust as run.sh: read a module before you enable
# it. It must not set a variable of MCP_OLD_VARS: the manifest holds the
# data. Code outside the functions runs without set -e, and an exit there
# makes the module broken. The README section "The code: mcp.sh" gives its
# inputs (MCP_NAME, MCP_SECRET, MCP_IMAGE, MCP_VALUE, MCP_FIELD,
# MCP_ITEMS). It can define:
#
#   mcp_check()          optional: checks the module's settings once they
#                        are read; prints what is wrong, one line each, and
#                        nothing when they are fine. It must not start or
#                        change anything: agentbox setup runs it too. A
#                        problem leaves the module out of the start, and
#                        what it runs goes (as for an emptied setting).
#   mcp_secret_value()   optional: <secret> <what was typed> -> the secret's
#                        value, when it is not stored as typed (graylog)
#   mcp_start()          starts the module's sidecars with start_sidecar, if
#                        it has any. MCP_DIR is the module's directory. Mount
#                        its files through sidecar_copy <container> <file>
#                        [name], never directly. Give a file of the user a
#                        fixed [name]. Name the sidecars ab-mcp-<name> or
#                        ab-mcp-<name>-<part> (<name> is MCP_NAME): run.sh
#                        removes such containers that no enabled module
#                        started, except a skipped module's (mcp_skip). A
#                        program that must run on the host goes through
#                        start_host_unit
#                        (lib/sidecars.sh), named agentbox-mcp-<name>[-*]. It runs
#                        in a subshell: on an error it says why with
#                        ab_error (the reason the warning gives) and exits
#                        non-zero, and that module alone is left out
#                        of the start (mcp_skip); exit "$MCP_TAKE_AWAY" if
#                        what it runs must go too (access taken away).
#                        Sidecars, copies and host services it starts are
#                        marked as its own (agentbox.module, with the
#                        owner key of mcp_owner_key) and found by that mark.
#                        A name that another module's mark holds makes its
#                        start fail. Variables it sets
#                        do not come back, only the sidecars and host
#                        services it asked for.
#
# Sourced by run.sh. Provides mcp_init, mcp_check_secrets, mcp_write_configs,
# mcp_start_all, and for other files mcp_names (setup, uninstall),
# mcp_index_save (setup), mcp_index_tree (release.sh) and
# mcp_uninstall_names (uninstall). The results: MCP_ENABLED,
# MCP_CONFIG_KEYS, MCP_IMAGES_ALL, MCP_SESSION_ARGS, MCP_NO_PROXY,
# MCP_CLAUDE_JSON, MCP_PI_JSON, MCP_EGRESS_ALL ("host module" per entry,
# for lib/egress.sh), MCP_MANAGED (name and URL per line, for cleaning up
# old registrations). Needs lib/egress.sh (egress_host_ok) for mcp_load,
# also with --declared, and lib/mcp-git.sh when mcp.git/ has an entry.

# The places of the modules, in the order of the search: yours, the modules
# from git, the shared ones.
MCP_DIRS=("$USER_MCP_DIR" "$USER_MCP_GIT_DIR" "$SCRIPT_DIR/mcp")

# The directory of module <name> in <place>, one of MCP_DIRS: a directory
# with a module.toml or an mcp.sh. In mcp.git/, the version directory of
# the link (mcp_git_link, lib/mcp-git.sh): at a start, the version that
# the start read one time.
mcp_find_in() {  # <place> <name>: prints the directory; 1 if there is none
  local m="$1/$2"
  if [[ "$1" == "$USER_MCP_GIT_DIR" ]]; then
    [[ -n "${MCP_GIT_FIXED:-}" || -L "$m" || -e "$m" ]] || return 1
    mcp_git_link "$2" && [[ -n "$MCP_GIT_LINK_DIR" ]] || return 1
    m="$MCP_GIT_LINK_DIR"
  fi
  [[ -f "$m/module.toml" || -f "$m/mcp.sh" ]] || return 1
  printf '%s\n' "$m"
}

# The first match in MCP_DIRS.
mcp_find() {  # <name>: prints the module's directory; 1 if there is none
  local d
  for d in "${MCP_DIRS[@]}"; do
    mcp_find_in "$d" "$1" && return 0
  done
  return 1
}

# Each module once, in the order of MCP_DIRS (yours first).
mcp_names() {
  local d f name
  local -A found=()
  for d in "${MCP_DIRS[@]}"; do
    for f in "$d"/*; do
      name="${f##*/}"
      [[ "$name" =~ $AB_NAME_RE && -z "${found[$name]+x}" ]] || continue
      mcp_find_in "$d" "$name" >/dev/null || continue
      found[$name]=1
      printf '%s\n' "$name"
    done
  done
}

# Status 0 if the directory of module <name> has an mcp.sh and no
# module.toml (an old-format module). Then it prints the reason that the
# start and agentbox setup show. v0.3.0 does not load such a module.
mcp_old_format() {  # <name>
  local d
  d="$(mcp_find "$1")" && [[ -f "$d/mcp.sh" && ! -f "$d/module.toml" ]] || return 1
  echo "old format: see README, Converting a module"
}

# The kind of the module in <directory> (from mcp_find): local for a
# module of yours (mcp.local/), git for a version directory or the pending
# directory of a module from git (mcp.git.d/), else shared (mcp/).
mcp_kind() {  # <directory>
  case "${1%/*}" in
    "$USER_MCP_DIR") echo local ;;
    "$USER_MCP_GIT_DATA/versions"|"$USER_MCP_GIT_DATA/pending") echo git ;;
    *) echo shared ;;
  esac
}

# 0 if the mcp.sh in <directory> parses (bash -n).
mcp_parses() {  # <its directory, from mcp_find>
  bash -n "$1/mcp.sh" 2>/dev/null
}

# Loads again a module that mcp_check_secrets let through (status 0). A
# module that changed during the start stops the start, as before.
mcp_load_again() {  # <name>
  mcp_load "$1" && return 0
  echo "error: MCP module '$1': $MCP_PROBLEM" >&2
  exit 2
}

# Reads module <name> into the MCP_* variables, reset first. It never
# exits. Status: 0 usable, 1 a setting fails or is missing (MCP_MISSING;
# for a manifest, MCP_FAILED too),
# 2 broken, 3 no Python, 4 no such module. MCP_PROBLEM gives the reason.
# With --declared, it checks no setting values (status 0, 2, 3 or 4).
# A module with module.toml goes to mcp_load_manifest, which runs no module
# code (MCP_FORMAT=manifest). A module with only mcp.sh (an old-format
# module) gives 2, and MCP_PROBLEM is the text of mcp_old_format.
# MCP_SERVERS has the servers, only without --declared (with MCP_EGRESS).
# MCP_SECRET_HELP_OF[<secret>] holds the help of each secret. MCP_NAME
# gets <name>: the code of the module and the substitution {module} use it.
# MCP_SHORT[<full name>] gives the short name of each setting of a module
# with git rules (mcp_load_manifest). The MCP_DECL_* variables and
# MCP_HAS_CODE give the declared view of a manifest (mcp_load_manifest),
# also with --declared. A module of the kind git (mcp_kind) has the git
# rules. If it has no valid consent (mcp_git_consent_ok, lib/mcp-git.sh),
# MCP_NO_CONSENT is 1: the mark "no consent". mcp_load still reads its
# manifest and runs no code, and mcp_bind refuses it.
mcp_load() {  # <name> [--declared]
  unset -f mcp_start mcp_secret_value mcp_check
  MCP_NAME="$1"; MCP_PROBLEM=""; MCP_FORMAT=""; MCP_MANIFEST_SHA=""; MCP_MISSING=(); MCP_FAILED=(); MCP_LIST_CONFIG=(); MCP_FOR_EACH_SECRETS=()
  MCP_NO_CONSENT=""
  MCP_URL=""; MCP_DESCRIPTION=""; MCP_CALLER_SECRET=""; MCP_SERVERS=(); MCP_SECRETS_BY_SETTING=()
  MCP_CONFIG=(); MCP_REQUIRED_CONFIG=(); MCP_SECRETS=(); MCP_SECRET_HELP=(); MCP_OWN_SECRETS=(); MCP_EGRESS=(); MCP_IMAGES=()
  declare -gA MCP_SECRET_HELP_OF=() MCP_SETTING_HELP=() MCP_IMAGE=() MCP_SECRET=() MCP_VALUE=() MCP_FIELD=() MCP_ITEMS=() MCP_SHORT=()
  MCP_HAS_CODE=""; MCP_DECL_SECRETS=(); MCP_DECL_EGRESS=(); MCP_DECL_EGRESS_FROM=(); MCP_DECL_EGRESS_WARN=()
  MCP_DECL_SERVER_NAME=(); MCP_DECL_SERVER_URL=(); MCP_DECL_SERVER_CALLER=(); MCP_DECL_SERVER_FOR_EACH=()
  if ! MCP_DIR="$(mcp_find "$1")"; then
    MCP_PROBLEM="this agentbox has no such module (looked for module.toml or mcp.sh in $USER_MCP_DIR/$1, $USER_MCP_GIT_DIR/$1 and mcp/$1)"
    return 4
  fi
  if [[ "$(mcp_kind "$MCP_DIR")" == git ]] && ! mcp_git_consent_ok "$1" "$MCP_DIR"; then MCP_NO_CONSENT=1; fi
  if [[ -f "$MCP_DIR/module.toml" ]]; then
    mcp_load_manifest "$1" "${2:-}"
    return
  fi
  # A module with only mcp.sh: an old-format module does not load.
  MCP_PROBLEM="$(mcp_old_format "$1")" || MCP_PROBLEM="$MCP_DIR changed while agentbox read it: start again"
  return 2
}

# The variables of the old format. mcp_load resets them. mcp_bind refuses
# them in the mcp.sh of a manifest module: one file holds the data.
MCP_OLD_VARS=(MCP_URL MCP_DESCRIPTION MCP_CALLER_SECRET MCP_SERVERS MCP_SECRETS_BY_SETTING MCP_CONFIG
  MCP_REQUIRED_CONFIG MCP_SECRETS MCP_SECRET_HELP MCP_OWN_SECRETS MCP_EGRESS MCP_IMAGES)

# The short names that a module with git rules cannot have, as globs
# (reserved-short-name). The code of such a module gets no variable for a
# setting, so this list is a second defense only. It is a copy of a part of
# RESERVED_NAMES of v0.3.0: the first line of the prefixes, the shell names,
# the special variables of bash 5.3, and the block that bash reads or sets
# outside "Shell Variables" (TEXTDOMAIN, TEXTDOMAINDIR, COPROC_*). That
# block is in the list because these names also change the shell. The
# list can lose a name later, but it cannot get a new one.
# Frozen: this list does not grow after v0.4.0. A new name here would
# refuse a published module. Add a new name to RESERVED_NAMES only.
MCP_RESERVED_SHORT=(
  'AB_*' 'MCP_*' 'GITMOD_*' 'BASH*' 'GIT_*' 'LD_*' 'XDG_*' 'LC_*'
  HOME PATH IFS PWD OLDPWD SHELL USER LOGNAME TERM TZ LANG TMPDIR
  CDPATH CHILD_MAX COLUMNS COMPREPLY 'COMP_*' COPROC DIRSTACK EMACS ENV EPOCHREALTIME EPOCHSECONDS EUID
  EXECIGNORE FCEDIT FIGNORE FUNCNAME FUNCNEST GLOBIGNORE GLOBSORT GROUPS HISTCMD HISTCONTROL HISTFILE
  HISTFILESIZE HISTIGNORE HISTSIZE HISTTIMEFORMAT HOSTFILE HOSTNAME HOSTTYPE IGNOREEOF INPUTRC
  INSIDE_EMACS LINENO LINES MACHTYPE MAIL MAILCHECK MAILPATH MAPFILE OPTARG OPTERR OPTIND OSTYPE
  PIPESTATUS POSIXLY_CORRECT PPID PROMPT_COMMAND PROMPT_DIRTRIM PS0 PS1 PS2 PS3 PS4 RANDOM 'READLINE_*'
  REPLY SECONDS SHELLOPTS SHLVL SRANDOM TIMEFORMAT TMOUT UID
  TEXTDOMAIN TEXTDOMAINDIR 'COPROC_*'
)

# Runs the code of the manifest module that mcp_load loaded with status 0
# or 1. It sets the settings as variables and sources the mcp.sh. A module
# with git rules gets no variables: it gets the short names in the arrays
# (mcp_bind_short). With
# --check, it also runs mcp_check: give --check only after status 0.
# Status 0: usable, also for a module with no mcp.sh. Status 1: mcp_check
# found a problem. Status 2: the mcp.sh is broken, stops at its top level
# (exit, or an unset variable), or sets an old MCP_* variable. Status 2
# also for a module of the kind git with no valid consent: then no code
# runs. For 1 and 2, the reason goes to stdout. Other output of the module
# code goes to stderr. Run it in a subshell: what it sets stays there.
mcp_bind() {  # <name> [--check]
  # Names that the top level of mcp.sh does not use: it sees these locals.
  local _mcp_k _mcp_why _mcp_old
  # The check point before code runs: a module of the kind git with no
  # valid consent runs nothing. The test reads the disk again. It does not
  # trust MCP_NO_CONSENT.
  if [[ "$(mcp_kind "$MCP_DIR")" == git ]] && ! mcp_git_consent_ok "$1" "$MCP_DIR"; then
    echo "it is not allowed yet; run agentbox setup to read it and allow it"
    return 2
  fi
  if [[ ! -f "$MCP_DIR/mcp.sh" ]]; then
    # Only the code of a module starts its sidecars, with its images.
    (( ! ${#MCP_IMAGES[@]} )) ||
      ab_warn "MCP module '$1' has [images] in $MCP_DIR/module.toml and no mcp.sh, so no sidecar starts: copy the full directory of the module (README, Writing a module)"
    return 0
  fi
  if ! mcp_parses "$MCP_DIR"; then
    echo "its mcp.sh does not parse (bash -n $MCP_DIR/mcp.sh)"
    return 2
  fi
  if (( ${#MCP_SHORT[@]} )); then
    mcp_bind_short
  else
    for _mcp_k in ${MCP_CONFIG[@]+"${MCP_CONFIG[@]}"}; do printf -v "$_mcp_k" '%s' "${MCP_VALUE[$_mcp_k]-}"; done
  fi
  # A "declare -g" in mcp.sh goes past the locals of mcp_bind_source.
  _mcp_old="$(declare -p "${MCP_OLD_VARS[@]}" 2>/dev/null)" || true
  mcp_bind_source || return 2
  if [[ "$(declare -p "${MCP_OLD_VARS[@]}" 2>/dev/null)" != "$_mcp_old" ]]; then
    echo "$MCP_DIR/mcp.sh sets a variable of the old format with declare -g. The module has a module.toml: keep one of the two"
    return 2
  fi
  [[ "${2:-}" == --check ]] && declare -F mcp_check >/dev/null || return 0
  # Its status does not count, only what it prints.
  _mcp_why="$(mcp_check || true)"
  [[ -z "$_mcp_why" ]] || { printf '%s\n' "$_mcp_why"; return 1; }
}

# The values for the code of a module with git rules, for mcp_bind: no
# variable for a setting. MCP_VALUE, MCP_ITEMS and MCP_FIELD become copies
# with the short names (MCP_SHORT) as keys, so a short name cannot change
# PATH or a global of agentbox. The variables with the full names go too:
# they have the raw values of config.toml or the environment, and the code
# must not depend on the name of the module. Run it only in the subshell
# of mcp_bind.
mcp_bind_short() {
  local k s
  unset -v ${MCP_CONFIG[@]+"${MCP_CONFIG[@]}"}
  local -A short_val=() short_items=() short_field=()
  for k in "${!MCP_VALUE[@]}"; do short_val[${MCP_SHORT[$k]-$k}]="${MCP_VALUE[$k]}"; done
  for k in "${!MCP_ITEMS[@]}"; do short_items[${MCP_SHORT[$k]-$k}]="${MCP_ITEMS[$k]}"; done
  for k in "${!MCP_FIELD[@]}"; do s="${k%%.*}"; short_field[${MCP_SHORT[$s]-$s}.${k#*.}]="${MCP_FIELD[$k]}"; done
  MCP_VALUE=(); MCP_ITEMS=(); MCP_FIELD=()
  for k in "${!short_val[@]}"; do MCP_VALUE[$k]="${short_val[$k]}"; done
  for k in "${!short_items[@]}"; do MCP_ITEMS[$k]="${short_items[$k]}"; done
  for k in "${!short_field[@]}"; do MCP_FIELD[$k]="${short_field[$k]}"; done
}

# Sources the mcp.sh for mcp_bind. Locals hide the old MCP_* variables of
# mcp_load, so the check sees only what mcp.sh sets. The return of this
# function makes the normalized variables of mcp_load visible again.
mcp_bind_source() {
  local "${MCP_OLD_VARS[@]}" _mcp_var _mcp_out
  # An exit at the top level of mcp.sh, also "exit 0", is a broken module.
  # The trap writes the reason to the stdout of mcp_bind: an exit keeps the
  # redirection of the source to stderr.
  exec {_mcp_out}>&1
  trap 'echo "$MCP_DIR/mcp.sh stops at its top level with status $?: keep exit in its functions" >&'"$_mcp_out"'; trap - EXIT; exit 2' EXIT
  # Code outside the functions runs without set -e.
  # shellcheck source=/dev/null
  source "$MCP_DIR/mcp.sh" >&2 || true
  trap - EXIT
  exec {_mcp_out}>&-
  [[ "$(declare -p "${MCP_OLD_VARS[@]}" 2>/dev/null)" == *=* ]] || return 0
  for _mcp_var in "${MCP_OLD_VARS[@]}"; do
    if [[ "$(declare -p "$_mcp_var" 2>/dev/null)" == *=* ]]; then
      echo "$MCP_DIR/mcp.sh sets $_mcp_var of the old format. The module has a module.toml: keep one of the two"
      return 2
    fi
  done
}

# Runs mcp_bind --check in a subshell. The reason goes to stdout, the status
# is 0, 1 or 2 as for mcp_bind. Without a reason, a stop is status 2.
mcp_bind_check() {  # <name>
  local why rc=0 out
  # A file, not the pipe of $(...): a program that the top level of mcp.sh
  # starts keeps the stdout of mcp_bind open, and $(...) would wait for it.
  out="$(mktemp)" || { echo "cannot make a temporary file for the check of its mcp.sh"; return 2; }
  ( mcp_bind "$1" --check ) > "$out" || rc=$?
  why="$(cat -- "$out")"; rm -f -- "$out"
  (( ! rc )) || [[ -n "$why" ]] || { why="its mcp.sh stopped with status $rc"; rc=2; }
  [[ -z "$why" ]] || printf '%s\n' "$why"
  return $(( rc > 2 ? 2 : rc ))
}

# "<file>:<line>" of the key <path> for mcp_load_manifest (its f and l).
# A key with no line (in an inline table, or a table with no keys) gives
# "<file>" only; the message gives the path.
mcp_manifest_at() {  # <path>
  local at="${l[$1]:-0}"
  at="${at%% *}"
  if (( at )); then echo "$f:$at"; else echo "$f"; fi
}

# The built-in checks of a setting (check = "<name>"), each with the fields
# that it gives to MCP_FIELD and to the substitutions.
declare -gA MCP_CHECKS=([url]="scheme host port hostport base" [url-base]="scheme host port hostport base"
  [port]="" [name]="" [file]="")

# Puts the visible form of <text> into the variable <var>, by the rule of
# lib/terminal_text.py. A terminal control character becomes \x1b (C0,
# DEL, C1) or <U+202E> (a bidirectional mark), also a newline and a tab. A
# byte that is not part of valid UTF-8 becomes \x<2 hex digits> too. With
# <max>, it keeps the first <max> characters of <text> and returns 1 if it
# cut the text. With <badvar>, it sets that variable to 1 if the kept text
# has a byte that is not part of valid UTF-8, else to 0. It reads bytes
# with LC_ALL=C, so the result does not depend on the locale, and a cut
# never splits a UTF-8 character.
mcp_shown_into() {  # <var> <text> [max] [badvar]
  local LC_ALL=C
  local _st_t="$2" _st_max="${3:-}" _st_out="" _st_i=0 _st_n=0 _st_len _st_b _st_cp _st_need _st_lo _st_hi _st_j _st_c
  _st_len=${#_st_t}
  [[ -z "${4:-}" ]] || printf -v "$4" '%s' 0
  # Printable ASCII only: no loop.
  if [[ "$_st_t" != *[!\ -~]* ]]; then
    if [[ -z "$_st_max" ]] || (( _st_len <= _st_max )); then printf -v "$1" '%s' "$_st_t"; return 0; fi
    printf -v "$1" '%s' "${_st_t:0:_st_max}"; return 1
  fi
  while (( _st_i < _st_len )); do
    if [[ -n "$_st_max" ]] && (( _st_n == _st_max )); then printf -v "$1" '%s' "$_st_out"; return 1; fi
    # musl gives U+DF80 to U+DFFF for the bytes 0x80 to 0xff: keep the byte.
    printf -v _st_b '%d' "'${_st_t:_st_i:1}"; (( _st_b &= 0xff ))
    # The UTF-8 sequence that starts here: its length and the range of
    # its second byte (no overlong form, no surrogate, at most U+10FFFF).
    _st_need=0 _st_lo=128 _st_hi=191 _st_cp=$_st_b
    if (( _st_b >= 0xc2 && _st_b <= 0xdf )); then _st_need=1 _st_cp=$(( _st_b & 0x1f ))
    elif (( _st_b >= 0xe0 && _st_b <= 0xef )); then _st_need=2 _st_cp=$(( _st_b & 0x0f ))
      _st_lo=$(( _st_b == 0xe0 ? 160 : 128 )) _st_hi=$(( _st_b == 0xed ? 159 : 191 ))
    elif (( _st_b >= 0xf0 && _st_b <= 0xf4 )); then _st_need=3 _st_cp=$(( _st_b & 0x07 ))
      _st_lo=$(( _st_b == 0xf0 ? 144 : 128 )) _st_hi=$(( _st_b == 0xf4 ? 143 : 191 ))
    elif (( _st_b >= 0x80 )); then _st_cp=-1
    fi
    for (( _st_j = 1; _st_j <= _st_need && _st_cp >= 0; _st_j++ )); do
      if (( _st_i + _st_j >= _st_len )); then _st_cp=-1; break; fi
      printf -v _st_c '%d' "'${_st_t:_st_i+_st_j:1}"; (( _st_c &= 0xff ))
      if (( _st_c < _st_lo || _st_c > _st_hi )); then _st_cp=-1; break; fi
      _st_cp=$(( (_st_cp << 6) | (_st_c & 0x3f) )) _st_lo=128 _st_hi=191
    done
    if (( _st_cp < 0 )); then
      printf -v _st_c '\\x%02x' "$_st_b"; _st_need=0
      [[ -z "${4:-}" ]] || printf -v "$4" '%s' 1
    elif (( _st_cp < 0x20 || (_st_cp >= 0x7f && _st_cp <= 0x9f) )); then
      printf -v _st_c '\\x%02x' "$_st_cp"
    elif (( _st_cp == 0x61c || _st_cp == 0x200e || _st_cp == 0x200f || (_st_cp >= 0x202a && _st_cp <= 0x202e)
            || (_st_cp >= 0x2066 && _st_cp <= 0x2069) )); then
      printf -v _st_c '<U+%04X>' "$_st_cp"
    else
      _st_c="${_st_t:_st_i:_st_need+1}"
    fi
    _st_out+="$_st_c"
    (( _st_i += _st_need + 1, _st_n += 1 ))
  done
  printf -v "$1" '%s' "$_st_out"
  return 0
}

# Prints <text> in a form that a message can show (mcp_shown_into): the
# message stays on one line and cannot change the terminal. It prints at
# most 40 characters of <text> and then "...", because a value can hold a
# token.
mcp_shown_text() {  # <text>
  local shown
  mcp_shown_into shown "$1" 40 || shown+="..."
  printf '%s' "$shown"
}

# One function for each check: mcp_valid_<check>, with "_" in place of
# "-". It checks one value. If the value fails, it sets why to the reason
# and returns 1. The url checks put their fields into fld. The caller
# declares why and fld as locals.
# shortcut: no IPv6 address and no IDN host in a URL, add them when a module needs one.
mcp_valid_url() {  # <value> [base: no path]
  local label='[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?' path re head part
  re='^(https?)://('"$label(\\.$label)*"')(:([1-9][0-9]{0,4}))?(/[A-Za-z0-9._~:/%+=,!*-]*)?$'
  if [[ ! "$1" =~ $re ]] || (( 10#${BASH_REMATCH[7]:-1} > 65535 )); then
    why="not an http:// or https:// URL: a host, an optional port from 1 to 65535 and an optional path, with no user@, query or fragment"
    # A URL from the browser often has a query, such as ?orgId=1: name the part to remove.
    head="${1%%[?#]*}"
    if [[ "$head" != "$1" ]]; then
      part="$(mcp_shown_text "${1:${#head}}")"
      why+="; remove the part from \"${part:0:1}\": \"$part\""
    fi
    return 1
  fi
  path="${BASH_REMATCH[8]}"
  if [[ -n "${2:-}" && -n "$path" && "$path" != / ]]; then
    why="not an http:// or https:// URL with no path"
    return 1
  fi
  fld=([scheme]="${BASH_REMATCH[1]}" [host]="${BASH_REMATCH[2]}" [port]="${BASH_REMATCH[7]}"
       [hostport]="${BASH_REMATCH[2]}${BASH_REMATCH[6]}")
  while [[ "$path" == */ ]]; do path="${path%/}"; done
  fld[base]="${fld[scheme]}://${fld[hostport]}$path"
}

mcp_valid_url_base() {  # <value>
  mcp_valid_url "$1" base
}

mcp_valid_port() {  # <value>
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )) && return
  why="not a port: a number from 1 to 65535, with no 0 at the start"
  return 1
}

mcp_valid_name() {  # <value>: the rule of a GitHub name
  [[ ${#1} -le 39 && "$1" =~ ^[A-Za-z0-9]+(-[A-Za-z0-9]+)*$ ]] && return
  why="not a name: letters, digits and -, with no - at the start or the end, no --, and at most 39 characters"
  return 1
}

mcp_valid_file() {  # <value>
  [[ -f "$1" && -r "$1" ]] && return
  why="not a file that agentbox can read"
  return 1
}

# Expands the substitutions of <template> into sub, for mcp_load_manifest
# (its v, l and f): {SETTING}, {SETTING.field}, {item} with <item>,
# {module} with MCP_NAME, and {{ and }} for { and }. A setting goes in only
# when it has a check. A value with a |, a terminal control character
# (mcp_shown_into) or a space gives an error. Status 2, with MCP_PROBLEM,
# for a bad template or value. <path> names the key.
# The template names a setting as the manifest does (the short name, with
# git rules). The map full of mcp_load_manifest gives its full name.
# sub_unset lists the settings with no value that the template uses, and
# the settings in failed (of mcp_load_manifest), which give empty text.
# sub_empty is "<KEY>.<field>" for the first field of a setting with a value
# that gives empty text (port, for a URL with no port), or empty. These two
# use the full names.
mcp_manifest_subst() {  # <path> <template> [<item>]
  local t="$2" tok name key fk val why code=bad-substitution shown notutf8
  local re='^([^{}]*)(\{\{|\}\}|\{[^{}]*\}|\{|\})(.*)$' bad='[| ]'
  sub=""; sub_unset=""; sub_empty=""
  while [[ "$t" =~ $re ]]; do
    sub+="${BASH_REMATCH[1]}"; tok="${BASH_REMATCH[2]}"; t="${BASH_REMATCH[3]}"
    case "$tok" in
      '{{') sub+='{'; continue ;;
      '}}') sub+='}'; continue ;;
    esac
    name="${tok:1:${#tok}-1}"; name="${name%\}}"; key="${name%%.*}"; val=""
    fk=""; [[ -z "$key" ]] || fk="${full[$key]-}"
    if (( ${#tok} <= 2 )); then why="'$tok' is not a substitution: write {{ and }} for { and }"
    elif [[ "$name" == item ]]; then
      (( $# > 2 )) || why="{item} needs for_each in its table"
      val="${3:-}"
    elif [[ "$name" == module ]]; then val="$MCP_NAME"
    elif [[ "$key" == module ]]; then why="{$name}: {module} has no fields"
    elif [[ -z "$fk" ]]; then why="{$name}: $key is not a setting of the manifest"
    elif [[ -z "${v[settings.$key.check]:-}" ]]; then why="{$name}: the setting $key has no check"; code="unchecked-setting"
    elif [[ "${failed-}" == *" $fk "* ]]; then sub_unset+="$fk "  # it failed its check: empty text
    elif [[ "$name" == "$key" ]]; then val="${MCP_VALUE[$fk]-}"
    elif [[ " ${MCP_LIST_CONFIG[*]-} " == *" $fk "* || " ${MCP_CHECKS[${v[settings.$key.check]}]} " != *" ${name#*.} "* ]]; then
      why="{$name}: the check of $key gives no field ${name#*.}"
    else
      val="${MCP_FIELD[$fk.${name#*.}]-}"
      [[ -n "$val" || -n "$sub_empty" || -z "${MCP_VALUE[$fk]-}" ]] || sub_empty="$fk.${name#*.}"
    fi
    # A terminal control character: the value differs from its visible form.
    mcp_shown_into shown "$val" "" notutf8
    if [[ -z "${why:-}" ]] && (( notutf8 )); then why="{$name}: the value has bytes that are not UTF-8"; code="bad-value"
    elif [[ -z "${why:-}" ]] && [[ "$val" =~ $bad || "$shown" != "$val" ]]; then why="{$name}: the value has a |, a control character or a space"; code="bad-value"; fi
    if [[ -n "${why:-}" ]]; then
      MCP_PROBLEM="$(mcp_manifest_at "$1"): $1: $why ($code)"
      return 2
    fi
    [[ "$name" == item || "$name" == module || -n "${MCP_VALUE[$fk]-}" ]] || sub_unset+="$fk "
    sub+="$val"
  done
  sub+="$t"
}

# Adds <key> to MCP_MISSING and MCP_FAILED, one time, for mcp_load_manifest.
mcp_manifest_missing() {  # <key>
  [[ " ${MCP_MISSING[*]-} " != *" $1 "* ]] || return 0
  MCP_MISSING+=("$1")
  MCP_FAILED+=("$1: missing-setting")
  [[ -n "$MCP_PROBLEM" ]] || MCP_PROBLEM="it needs $1 in $CONFIG_FILE (agentbox setup)"
}

# The path that has the line of the header of [secrets.<name>], for
# mcp_manifest_at: a key in the table, or the name record (the line of
# the first table of secrets).
mcp_manifest_secret_at() {  # <name>
  local at="secrets.$1.help"
  [[ -n "${l[$at]+x}" ]] || at="secrets.$1.for_each"
  [[ -n "${l[$at]+x}" || "${v[secrets]%% *}" != "$1" ]] || at=secrets
  echo "$at"
}

# The path that has the line of the header of [settings.<name>], for
# mcp_manifest_at: a key in the table, or the name record (the line of
# the first table of settings). Else a path with no line.
mcp_manifest_setting_at() {  # <name>
  local key
  for key in required default check lowercase list help; do
    [[ -z "${l[settings.$1.$key]+x}" ]] || { echo "settings.$1.$key"; return 0; }
  done
  if [[ "${v[settings]%% *}" == "$1" ]]; then echo settings; else echo "settings.$1"; fi
}

# 0 if <name> can be a short setting name, for mcp_load_manifest with git
# rules. A short name with "__" (bad-short-name) or from MCP_RESERVED_SHORT
# (reserved-short-name) gives status 2, with MCP_PROBLEM.
mcp_manifest_short_ok() {  # <name>
  local glob at
  at="$(mcp_manifest_setting_at "$1")"
  if [[ "$1" == *__* ]]; then
    MCP_PROBLEM="$(mcp_manifest_at "$at"): settings.$1: with git rules, a setting name cannot have \"__\": rename this setting (bad-short-name)"
    return 2
  fi
  for glob in "${MCP_RESERVED_SHORT[@]}"; do
    # shellcheck disable=SC2053  # The item is a glob.
    if [[ "$1" == $glob ]]; then
      MCP_PROBLEM="$(mcp_manifest_at "$at"): settings.$1: with git rules, $1 is a reserved name: rename this setting (reserved-short-name)"
      return 2
    fi
  done
}

# The items of the setting that the for_each at <path> names, into items,
# for mcp_load_manifest. The setting needs list = true and a check. The
# for_each names the setting as the manifest does (mcp_manifest_subst).
mcp_manifest_items() {  # <path>
  local key="${v[$1]}" fk=""
  [[ -z "$key" ]] || fk="${full[$key]-}"
  items=()
  if [[ -z "$fk" || " ${MCP_LIST_CONFIG[*]-} " != *" $fk "* ]]; then
    MCP_PROBLEM="$(mcp_manifest_at "$1"): $1: '$key' is not a setting with list = true (bad-substitution)"
    return 2
  elif [[ -z "${v[settings.$key.check]:-}" ]]; then
    MCP_PROBLEM="$(mcp_manifest_at "$1"): $1: the setting $key has no check (unchecked-setting)"
    return 2
  fi
  read -ra items <<<"${MCP_ITEMS[$fk]-}"
}

# 0 if <host> after the substitutions is a correct egress host, for
# mcp_load_manifest (its git, f and l). Else status 2, with MCP_PROBLEM:
# bad-egress-host, then wide-egress-domain. Step 5 and step 11 use it.
mcp_manifest_egress_ok() {  # <host>
  # lib/egress.sh would stop the start for all modules.
  if ! egress_host_ok "$1"; then
    MCP_PROBLEM="$(mcp_manifest_at egress): egress: '$1' is not a host name, .domain or host:port (bad-egress-host)"
    return 2
  fi
  # With git rules, a .domain needs two labels or more: .com would allow
  # each host under com.
  if [[ -n "$git" && "$1" == .* && "${1%%:*}" != .*.* ]]; then
    MCP_PROBLEM="$(mcp_manifest_at egress): egress: with git rules, '$1' allows too many hosts: use a .domain with two labels or more (wide-egress-domain)"
    return 2
  fi
}

# A template (a server name, a URL, an egress host) for the declared view,
# into sub: {module}, {{ and }} become their text. {item} and the settings
# stay as the manifest writes them. mcp_manifest_subst checked the template
# first.
mcp_manifest_decl_text() {  # <template>
  local t="$1" tok re='^([^{}]*)(\{\{|\}\}|\{[^{}]*\}|\{|\})(.*)$'
  sub=""
  while [[ "$t" =~ $re ]]; do
    sub+="${BASH_REMATCH[1]}"; tok="${BASH_REMATCH[2]}"; t="${BASH_REMATCH[3]}"
    case "$tok" in
      '{{') sub+='{' ;;
      '}}') sub+='}' ;;
      '{module}') sub+="$MCP_NAME" ;;
      *) sub+="$tok" ;;
    esac
  done
  sub+="$t"
}

# The full name of server <i> into name, for mcp_load_manifest (its v and
# git). With git rules, it is the module name, and "-" and <name> when the
# server has a name. Without git rules, it is <name>.
mcp_manifest_server_name() {  # <i> <name>
  name="$2"
  [[ -n "$git" ]] || return 0
  if [[ -n "${v[servers.$1.name]+x}" ]]; then name="$MCP_NAME-$2"; else name="$MCP_NAME"; fi
}

# The manifest adapter of mcp_load: reads $MCP_DIR/module.toml and runs no
# module code. MCP_MANIFEST_SHA gets the sha256 of module.toml (for
# mcp_index) when toml_load reads it. A broken manifest gives status 2, and
# MCP_PROBLEM is "<file>:<line>: <reason> (<code>)" (tests/manifest/README
# lists the codes). MCP_LIST_CONFIG has the keys with list = true. Without
# --declared, also the resolved part: MCP_VALUE (the setting values after
# the defaults, lowercase and the split of the lists), MCP_FIELD, MCP_ITEMS,
# the for_each secrets (also in MCP_FOR_EACH_SECRETS), MCP_SERVERS and
# MCP_EGRESS. A setting that fails its check or is missing gives status 1.
# The for_each secrets of each list setting that passed its check are still
# set. MCP_FAILED has "<KEY>: <code>" for each failed setting, and
# MCP_PROBLEM the first reason, "<place>: <KEY>: <reason> (<check>)". For a
# list setting, the reason names the first item that fails: "<place>: <KEY>:
# '<item>': <reason> (<check>)". The place is SETTING_AT (lib/config.sh),
# "environment", or the line of the manifest for a default. A server URL
# that is "" in the file gives status 2 (empty-url). A server URL that is
# empty because a field of a set value is empty fails that setting
# ("<KEY>: empty-field", status 1).
# A module with git rules (rules = "git" in a module of yours) gets the
# full names of its settings, GITMOD_<MODULE>__<short name>: MCP_CONFIG,
# the lists from it, the values and the messages use them. MCP_SHORT gives
# the short name for each full name. The manifest, its templates and its
# for_each use the short names. Its secrets get the prefix git_<module>_,
# and its servers the full name <module> (no name) or <module>-<name>.
# The declared view needs no values, so the consent screen can show it
# before the settings have values. Also with --declared, it gives:
# - MCP_DECL_SERVER_NAME, MCP_DECL_SERVER_URL, MCP_DECL_SERVER_CALLER (1 or
#   empty) and MCP_DECL_SERVER_FOR_EACH (the full name of the setting, or
#   empty): one item for each [[servers]]. The name is the full name, as a
#   template. In the name and the URL, {module}, {{ and }} become their
#   text, and {item} and the settings stay.
# - MCP_DECL_EGRESS, MCP_DECL_EGRESS_FROM and MCP_DECL_EGRESS_WARN: one item
#   for each egress host, after the substitutions {module}, {{ and }}. A
#   host from a setting keeps its settings as the manifest writes them, and
#   FROM has their full names. WARN has the warnings, with a
#   space between them: "domain" (a .domain), "ip" (an IP address), "port"
#   (a port other than 443). For a host from a setting, only its literal
#   parts give warnings: "domain" for a "." at the start, "port" for a
#   literal port at the end.
# - MCP_DECL_SECRETS: the Podman name of each secret, in the order of the
#   manifest. A secret with for_each is a template (git_x_team_{item}).
# - MCP_HAS_CODE: 1 if the module has an mcp.sh.
# The view is complete only at status 0. At status 2, it can have a part.
# The own secrets, the images and the caller secret are in MCP_OWN_SECRETS,
# MCP_IMAGE, MCP_IMAGES and MCP_CALLER_SECRET.
mcp_load_manifest() {  # <name> [--declared]
  local f="$MCP_DIR/module.toml" rc=0 k s i n name desc auth at names=" " c val it seen sub sub_unset sub_empty unset fe url why failed=" " nfailed
  local empty=" " git="" pre="" spre="$1_" spath note host warn kind
  local -a items=() all=() each=()
  local -A v=() l=() fld=()
  # The full name of each setting, by its name in the manifest. Without
  # git rules, the two names are the same.
  local -A full=()
  # The place of the value of each setting (SETTING_AT, "environment", or
  # the line of the default), for the reason of an empty field.
  local -A place=()
  MCP_FORMAT=manifest
  [[ ! -f "$MCP_DIR/mcp.sh" ]] || MCP_HAS_CODE=1
  toml_load manifest "$f" v l 2>/dev/null || rc=$?
  if (( rc == 3 )); then
    MCP_PROBLEM="agentbox needs Python 3.11 or newer to read $f"
    return 3
  elif (( rc )); then
    # Read again for the message, the first error only. A failed read is
    # not in the cache, and $(...) loses the values (they are not needed).
    MCP_PROBLEM="$(toml_load manifest "$f" v 2>&1 >/dev/null | head -1)" || true
    MCP_PROBLEM="${MCP_PROBLEM#error: }"
    return 2
  fi
  MCP_MANIFEST_SHA="$TOML_SHA"
  # The reader accepts 0 and lower; the first format is 1.
  if (( v[format] < 1 )); then
    MCP_PROBLEM="$(mcp_manifest_at format): format: ${v[format]} is not a format; the first format is 1 (bad-format)"
    return 2
  fi
  # Its secrets would get the prefix git_ of the modules from git.
  if [[ "$1" == git ]]; then
    MCP_PROBLEM="$f: the name 'git' is for the modules from git: give the module another name (reserved-name)"
    return 2
  fi
  # The git rules: a module of the kind git, or a module of yours with
  # rules = "git". mcp_has_git_rules makes the same decision.
  kind="$(mcp_kind "$MCP_DIR")"
  if [[ -n "${v[rules]+x}" ]]; then
    if [[ "${v[rules]}" != git ]]; then
      MCP_PROBLEM="$(mcp_manifest_at rules): rules: '${v[rules]}' is not known: the only value is \"git\" (bad-rules)"
      return 2
    elif [[ "$kind" == shared ]]; then
      MCP_PROBLEM="$(mcp_manifest_at rules): rules: a shared module cannot have rules: remove the key (rules-in-shared)"
      return 2
    fi
    git=1
  fi
  [[ "$kind" != git ]] || git=1
  if [[ -n "$git" ]]; then
    pre="$(setting_git_prefix "$1")"
    spre="git_$1_"
  fi
  # The name makes the prefix of the full names. It must give a variable
  # name, and "a--b" and "a-" would give a "__" in the prefix.
  if [[ -n "$git" ]] && ! mcp_git_name_ok "$1"; then
    MCP_PROBLEM="$f: the name '$1' must have only a-z, 0-9 and single '-' characters, with no '-' at the end: with git rules, give the module another name (bad-module-name)"
    return 2
  fi
  MCP_DESCRIPTION="${v[description]:-}"
  read -ra all <<<"${v[settings]:-}"
  for s in ${all[@]+"${all[@]}"}; do
    [[ -z "$git" ]] || mcp_manifest_short_ok "$s" || return 2
    k="$pre$s"
    [[ -z "$git" ]] || MCP_SHORT[$k]="$s"
    full[$s]="$k"
    MCP_CONFIG+=("$k")
    [[ "${v[settings.$s.required]:-}" != 1 ]] || MCP_REQUIRED_CONFIG+=("$k")
    [[ "${v[settings.$s.list]:-}" != 1 ]] || MCP_LIST_CONFIG+=("$k")
    [[ -z "${v[settings.$s.help]:-}" ]] || MCP_SETTING_HELP[$k]="${v[settings.$s.help]}"
    c="${v[settings.$s.check]:-}"
    if [[ -n "$c" && -z "${MCP_CHECKS[$c]+x}" ]]; then
      MCP_PROBLEM="$(mcp_manifest_at "settings.$s.check"): settings.$s.check: '$c' is not a check: use url, url-base, port, name or file (unknown-check)"
      return 2
    fi
  done
  for k in ${v[secrets]:-}; do
    if [[ "$k" == mcp_caller ]]; then
      at="$(mcp_manifest_secret_at mcp_caller)"
      MCP_PROBLEM="$(mcp_manifest_at "$at"): secrets.mcp_caller: agentbox makes this secret for a server with caller = true; remove it (reserved-secret)"
      return 2
    fi
    # The resolved part adds the secrets with for_each. The declared view
    # has the template.
    if [[ -n "${v[secrets.$k.for_each]+x}" ]]; then
      MCP_DECL_SECRETS+=("$spre$k")
      continue
    fi
    if [[ "$k" == *"{"* ]]; then
      MCP_PROBLEM="$(mcp_manifest_at "$(mcp_manifest_secret_at "$k")"): secrets.$k: {item} needs for_each in its table (bad-substitution)"
      return 2
    fi
    MCP_SECRET[$k]="$spre$k"
    MCP_SECRETS+=("$spre$k")
    MCP_DECL_SECRETS+=("$spre$k")
    [[ -z "${v[secrets.$k.help]:-}" ]] || MCP_SECRET_HELP_OF[$spre$k]="${v[secrets.$k.help]}"
  done
  read -ra all <<<"${v[own_secrets]:-}"
  for k in ${all[@]+"${all[@]}"}; do
    if [[ "$k" == mcp_caller ]]; then
      MCP_PROBLEM="$(mcp_manifest_at own_secrets): own_secrets: agentbox makes mcp_caller for a server with caller = true; remove it (reserved-secret)"
      return 2
    elif [[ " ${MCP_OWN_SECRETS[*]-} " == *" $spre$k "* ]]; then
      MCP_PROBLEM="$(mcp_manifest_at own_secrets): own_secrets: '$k' is two times in own_secrets: keep it one time (duplicate-secret)"
      return 2
    elif [[ -n "${MCP_SECRET[$k]+x}" ]]; then
      MCP_PROBLEM="$(mcp_manifest_at own_secrets): own_secrets: '$k' is also in [secrets]: keep it in one place (duplicate-secret)"
      return 2
    fi
    MCP_SECRET[$k]="$spre$k"
    MCP_OWN_SECRETS+=("$spre$k")
  done
  for k in ${v[images]:-}; do
    MCP_IMAGE[$k]="${v[images.$k]}"
    MCP_IMAGES+=("${v[images.$k]}")
  done
  n="${v[servers.#]:-0}"
  if (( ! n )); then
    MCP_PROBLEM="$(mcp_manifest_at format): servers: a module needs at least one [[servers]] (no-server)"
    return 2
  fi
  for (( i = 0; i < n; i++ )); do
    [[ "${v[servers.$i.caller]:-}" != 1 ]] || MCP_CALLER_SECRET="${spre}mcp_caller"
  done
  [[ -z "$MCP_CALLER_SECRET" ]] || MCP_SECRET[mcp_caller]="$MCP_CALLER_SECRET"
  # The templates, with no values yet: a bad one is an error of the
  # manifest, also with --declared and before a setting fails.
  for k in ${v[secrets]:-}; do
    [[ -n "${v[secrets.$k.for_each]+x}" ]] || continue
    if [[ "$k" != *"{item}"* ]]; then
      MCP_PROBLEM="$(mcp_manifest_at "secrets.$k.for_each"): secrets.$k: a secret with for_each needs {item} in its name (bad-secret-name)"
      return 2
    fi
    mcp_manifest_items "secrets.$k.for_each" || return 2
    mcp_manifest_subst "secrets.$k.help" "${v[secrets.$k.help]:-}" x || return 2
  done
  for (( i = 0; i < n; i++ )); do
    each=()
    if [[ -n "${v[servers.$i.for_each]+x}" ]]; then
      mcp_manifest_items "servers.$i.for_each" || return 2
      each=(x)
    fi
    # Without git rules, a server needs a name. With git rules, a server
    # with no name gets the module name.
    if [[ -z "$git" && -z "${v[servers.$i.name]+x}" ]]; then
      MCP_PROBLEM="$(mcp_manifest_at "servers.$i.url"): servers.$i: a server needs a name (no-server-name)"
      return 2
    fi
    if [[ -z "${v[servers.$i.url]:-}" ]]; then
      MCP_PROBLEM="$(mcp_manifest_at "servers.$i.url"): servers.$i.url: the URL is empty (empty-url)"
      return 2
    fi
    for k in name url description; do
      mcp_manifest_subst "servers.$i.$k" "${v[servers.$i.$k]:-}" ${each[@]+"${each[@]}"} || return 2
    done
    mcp_manifest_decl_text "${v[servers.$i.name]-}"
    mcp_manifest_server_name "$i" "$sub"
    MCP_DECL_SERVER_NAME+=("$name")
    mcp_manifest_decl_text "${v[servers.$i.url]}"
    MCP_DECL_SERVER_URL+=("$sub")
    c=""; [[ "${v[servers.$i.caller]:-}" != 1 ]] || c=1
    MCP_DECL_SERVER_CALLER+=("$c")
    fe=""; [[ -z "${v[servers.$i.for_each]+x}" ]] || fe="${full[${v[servers.$i.for_each]}]}"
    MCP_DECL_SERVER_FOR_EACH+=("$fe")
  done
  read -ra all <<<"${v[egress]:-}"
  for k in ${all[@]+"${all[@]}"}; do
    mcp_manifest_subst egress "$k" || return 2
    warn=""
    # A host from a setting: the names of its settings, each once, and the
    # warnings of its literal parts.
    if [[ -n "$sub_unset" ]]; then
      fe=""
      for s in $sub_unset; do [[ " $fe " == *" $s "* ]] || fe+="${fe:+ }$s"; done
      [[ "$k" != .* ]] || warn+=" domain"
      [[ ! "$k" =~ :([0-9]+)$ || "${BASH_REMATCH[1]}" == 443 ]] || warn+=" port"
      mcp_manifest_decl_text "$k"
      MCP_DECL_EGRESS+=("$sub"); MCP_DECL_EGRESS_FROM+=("$fe"); MCP_DECL_EGRESS_WARN+=("${warn# }")
      continue
    fi
    # A literal host: its warnings. Its checks come after the templates.
    host="${sub%%:*}"
    [[ "$host" != .* ]] || warn+=" domain"
    [[ ! "${host#.}" =~ ^[0-9]+(\.[0-9]+)*$ ]] || warn+=" ip"
    [[ "$sub" != *:* || "${sub##*:}" == 443 ]] || warn+=" port"
    MCP_DECL_EGRESS+=("$sub"); MCP_DECL_EGRESS_FROM+=(""); MCP_DECL_EGRESS_WARN+=("${warn# }")
  done
  # Each literal host: bad-egress-host, then wide-egress-domain. A literal
  # host needs no value, so the declared view checks it. Step 11 checks the
  # hosts from a setting.
  for i in "${!MCP_DECL_EGRESS[@]}"; do
    [[ -z "${MCP_DECL_EGRESS_FROM[i]}" ]] || continue
    mcp_manifest_egress_ok "${MCP_DECL_EGRESS[i]}" || return 2
  done
  [[ "${2:-}" != --declared ]] || return 0
  for k in ${MCP_CONFIG[@]+"${MCP_CONFIG[@]}"}; do
    # The value comes from the full name k, the manifest has the name s.
    s="${MCP_SHORT[$k]:-$k}"
    # The start leaves out a module with a reserved setting name (mcp_init),
    # so only the menu gets here. A variable of its shell (HOSTNAME) is not
    # a value of the setting.
    # With git rules, each key has the prefix of this module, which is not
    # reserved (setting_name_reserved): the unit does not ask again.
    val=""
    if [[ -n "$git" ]] || ! setting_name_reserved "$k" "$1"; then val="${!k:-}"; fi
    at="${SETTING_AT[$k]:-environment}"
    if [[ -z "$val" ]]; then
      val="${v[settings.$s.default]:-}"
      at="$(mcp_manifest_at "settings.$s.default")"
    fi
    place[$k]="$at"
    [[ "${v[settings.$s.lowercase]:-}" != 1 ]] || val="${val,,}"
    items=("$val")
    if [[ " ${MCP_LIST_CONFIG[*]-} " == *" $k "* ]]; then
      # A list: an array (its items joined with a comma) or a string with
      # spaces, commas or new lines. Each item once. Only the environment
      # gives a new line or a carriage return: the reader of config.toml
      # refuses them.
      val="${val//[$'\r\n']/ }"
      read -ra all <<<"${val//,/ }"
      items=(); seen=" "
      for it in ${all[@]+"${all[@]}"}; do
        [[ "$seen" == *" $it "* ]] || { items+=("$it"); seen+="$it "; }
      done
      MCP_ITEMS[$k]="${items[*]-}"
      val="${MCP_ITEMS[$k]// /,}"
    fi
    MCP_VALUE[$k]="$val"
    if [[ -z "$val" ]]; then
      [[ " ${MCP_REQUIRED_CONFIG[*]-} " != *" $k "* ]] || { mcp_manifest_missing "$k"; failed+="$k "; }
      continue
    fi
    c="${v[settings.$s.check]:-}"
    [[ -n "$c" ]] || continue
    for it in "${items[@]}"; do
      fld=()
      "mcp_valid_${c//-/_}" "$it" && continue
      MCP_FAILED+=("$k: $c")
      failed+="$k "
      # The message of a list names the item that fails.
      [[ -z "${MCP_ITEMS[$k]+x}" ]] || why="'$(mcp_shown_text "$it")': $why"
      [[ -n "$MCP_PROBLEM" ]] || MCP_PROBLEM="$at: $k: $why ($c)"
      continue 2
    done
    # The fields of a list would be the fields of one item only.
    [[ -z "${MCP_ITEMS[$k]+x}" ]] || continue
    for it in "${!fld[@]}"; do MCP_FIELD[$k.$it]="${fld[$it]}"; done
  done
  # The secrets with for_each of a list that passed its check, also at
  # status 1: setup shows them (the github owner tokens).
  for k in ${v[secrets]:-}; do
    [[ -n "${v[secrets.$k.for_each]+x}" && "$failed" != *" ${full[${v[secrets.$k.for_each]}]-} "* ]] || continue
    mcp_manifest_items "secrets.$k.for_each" || return 2
    for it in ${items[@]+"${items[@]}"}; do
      mcp_manifest_subst "secrets.$k.for_each" "$k" "$it" || return 2
      name="$sub"
      # A check such as url lets characters through that a Podman name
      # cannot have. A name must not be the name of another secret.
      if [[ ! "$name" =~ ^[A-Za-z0-9_.-]+$ || -n "${MCP_SECRET[$name]+x}" ]]; then
        MCP_PROBLEM="$(mcp_manifest_at "secrets.$k.for_each"): secrets.$k: '$name' is not a secret name, or another secret has it (bad-secret-name)"
        return 2
      fi
      MCP_SECRET[$name]="$spre$name"
      MCP_SECRETS+=("$spre$name")
      MCP_FOR_EACH_SECRETS+=("$spre$name")
      [[ -n "${v[secrets.$k.help]:-}" ]] || continue
      mcp_manifest_subst "secrets.$k.help" "${v[secrets.$k.help]}" "$it" || return 2
      MCP_SECRET_HELP_OF[$spre$name]="$sub"
    done
  done
  # After a failed check, the servers only add their missing settings: the
  # menu then shows all of them as NEEDED.
  nfailed=${#MCP_FAILED[@]}
  for (( i = 0; i < n; i++ )); do
    fe=""; items=("")
    if [[ -n "${v[servers.$i.for_each]+x}" ]]; then
      # A list that failed its check gives no servers.
      [[ "$failed" != *" ${full[${v[servers.$i.for_each]}]-} "* ]] || continue
      fe=1
      mcp_manifest_items "servers.$i.for_each" || return 2
    fi
    for it in ${items[@]+"${items[@]}"}; do
      mcp_manifest_subst "servers.$i.name" "${v[servers.$i.name]-}" ${fe:+"$it"} || return 2
      unset="$sub_unset"
      mcp_manifest_server_name "$i" "$sub"
      mcp_manifest_subst "servers.$i.url" "${v[servers.$i.url]}" ${fe:+"$it"} || return 2
      url="$sub"; unset+="$sub_unset"
      # A setting with no value in a name or URL is missing (status 1).
      if [[ -n "$unset" ]]; then
        # A setting that failed its check is not missing.
        for k in $unset; do [[ "$failed" == *" $k "* ]] || mcp_manifest_missing "$k"; done
        continue
      fi
      # Step 5 refuses a URL that is "" in the file. Thus an empty URL here
      # comes from an empty field of a setting with a value: that setting
      # fails, one time.
      if [[ -z "$url" ]]; then
        k="${sub_empty%%.*}"
        if [[ "$empty" != *" $k "* ]]; then
          empty+="$k "
          MCP_FAILED+=("$k: empty-field")
          [[ -n "$MCP_PROBLEM" ]] || MCP_PROBLEM="${place[$k]}: $k: the value gives no ${sub_empty#*.} for servers.$i.url (empty-field)"
        fi
        continue
      fi
      (( ! nfailed )) || continue
      # With git rules, the full name passes the rule of the module names
      # (bad-module-name): "jira-" (name = "") fails.
      # A server with no name: the messages name the server, not the key.
      at="servers.$i.name"; spath="$at"; note=""
      if [[ -z "${v[$at]+x}" ]]; then
        at="servers.$i.url"; spath="servers.$i"; note=" (a server with no name has the module name)"
      fi
      if [[ ! "$name" =~ $AB_NAME_RE || ( -n "$git" && ( "$name" == *--* || "$name" == *- ) ) ]]; then
        why="use lowercase letters, digits and -"
        [[ -z "$git" ]] || why+=", with no -- and no - at the end"
        MCP_PROBLEM="$(mcp_manifest_at "$at"): $spath: '$name' is not a server name: $why (bad-server-name)"
        return 2
      fi
      if [[ "$names" == *" $name "* ]]; then
        MCP_PROBLEM="$(mcp_manifest_at "$at"): $spath: the server '$name' is in the manifest two times$note (duplicate-server)"
        return 2
      fi
      names+="$name "
      desc="$MCP_DESCRIPTION"; at=description
      if [[ -n "${v[servers.$i.description]+x}" ]]; then
        mcp_manifest_subst "servers.$i.description" "${v[servers.$i.description]}" ${fe:+"$it"} || return 2
        desc="$sub"; at="servers.$i.description"
      fi
      # The name check above refuses a | in a name.
      if [[ "$url" == *"|"* || "$desc" == *"|"* ]]; then
        [[ "$url" != *"|"* ]] || at="servers.$i.url"
        MCP_PROBLEM="$(mcp_manifest_at "$at"): $at: a server cannot have a | in its URL or description (pipe-in-server)"
        return 2
      fi
      auth=-
      [[ "${v[servers.$i.caller]:-}" != 1 ]] || auth=caller
      MCP_SERVERS+=("$name|$url|$auth|$desc")
    done
  done
  (( ! ${#MCP_FAILED[@]} )) || return 1
  read -ra all <<<"${v[egress]:-}"
  for k in ${all[@]+"${all[@]}"}; do
    mcp_manifest_subst egress "$k" || return 2
    # A setting that is not set gives no host.
    [[ -z "$sub_unset" ]] || continue
    mcp_manifest_egress_ok "$sub" || return 2
    MCP_EGRESS+=("$sub")
  done
}

# The servers of the module mcp_load loaded, "<name>|<url>|<caller or
# ->|<description>" per line.
mcp_servers() {
  (( ${#MCP_SERVERS[@]} )) || return 0
  printf '%s\n' "${MCP_SERVERS[@]}"
}

# What is wrong with the servers of the module mcp_load loaded, on stdout;
# nothing if they are fine. Names already taken by other modules are in
# <taken> (" server=module ..."). mcp_load refuses an empty URL, so only
# a server name that another module has is a problem here.
mcp_servers_problem() {  # <module name> <taken>
  local server owner
  while IFS='|' read -r server _; do
    if [[ "$2" == *" $server="* ]]; then
      owner="${2#* "$server"=}"; owner="${owner%% *}"
      echo "its server '$server' has the name of a server of module '$owner'"; return
    fi
  done < <(mcp_servers)
}

mcp_egress_has() {  # <host>: 0 if the loaded module's MCP_EGRESS lists it
  local h
  for h in ${MCP_EGRESS[@]+"${MCP_EGRESS[@]}"}; do [[ "${h%:*}" == "$1" ]] && return 0; done
  return 1
}

mcp_token_var() {  # <name>: environment variable of the caller token
  local v="${1^^}"
  echo "AB_MCP_TOKEN_${v//-/_}"
}

# The keys of the MCP_CONFIG=(...) line of <mcp.sh>, read as text: for a
# module that is not loaded (disabled, or one that does not parse).
mcp_config_keys_text() {  # <mcp.sh>
  sed -n 's/^MCP_CONFIG=(\([A-Za-z0-9_ ]*\))[[:space:]]*$/\1/p' "$1" | tr '\n' ' '
}

# mcp_init for <name> when it is a module from git (mcp_git_state,
# lib/mcp-git.sh). Status 1: mcp_init goes on with the name. Then it is not
# a module from git, or it is one in the state "installed" or "update
# waits", and mcp_find gives its version directory. Status 0: the start
# leaves out the module from git, with the message of its state. Such a
# module does not go to MCP_UNKNOWN.
#
# A link with no valid consent: what the module runs goes first
# (module_remove), in each state. At agentbox login, nothing goes: the
# next start does that. Else the owner key of the module from git goes
# into MCP_SKIPPED, so its sidecars and host services stay.
#
# Another module with the name (G23, also in the state "removed"): the
# start leaves out that module too. One warning names both. Its owner key
# goes into MCP_SKIPPED, so its sidecars and host services stay.
#
# The sync of this start removed module <name> (MCP_GIT_REMOVED): its
# warning came then. If no other module has the name, the start leaves it
# out with no second warning.
#
# No Python: the start stops.
mcp_init_git() {  # <name>
  local rc=0 key from why src="$USER_MCP_SOURCES_DIR/$1.toml"
  mcp_git_state "$1" || rc=$?
  if (( rc == 3 )); then
    toml_no_python "read $src"
    exit 2
  fi
  if (( rc )); then
    # The sync of this start removed the module, and gave the warning. No
    # other module has the name: no second warning.
    [[ -n "${MCP_GIT_REMOVED[$1]+x}" ]] && ! mcp_find "$1" >/dev/null && return 0
    return 1
  fi
  key="$(mcp_owner_key "$1" git)"
  from="from git${MCP_GIT_ORIGIN:+, $MCP_GIT_ORIGIN}"
  case "$MCP_GIT_STATE" in
    installed|"update waits")
      mcp_find_in "$USER_MCP_GIT_DIR" "$1" >/dev/null && return 1
      # The files of the version are gone: left out, and what it runs
      # stays.
      MCP_LISTED_KEYS+=("$key")
      MCP_SKIPPED+=("$key")
      ab_warn "MCP module '$1' ($from) left out of this session: $MCP_GIT_LINK_DIR has no module.toml and no mcp.sh"
      return 0 ;;
  esac
  MCP_LISTED_KEYS+=("$key")
  if [[ -n "$MCP_GIT_HAS_LINK" && -z "$MCP_GIT_CONSENT" && "${AB_LOGIN:-}" != 1 ]]; then
    module_remove "$key"
  else
    MCP_SKIPPED+=("$key")
  fi
  if [[ -n "$MCP_GIT_CLASH" ]]; then
    MCP_LISTED_KEYS+=("$(mcp_owner_key "$1" local)")
    MCP_SKIPPED+=("$(mcp_owner_key "$1" local)")
  fi
  if [[ -n "$MCP_GIT_CLASH" && "$MCP_GIT_STATE" != removed ]]; then
    ab_warn "MCP modules '$1' (from git${MCP_GIT_URL:+, $MCP_GIT_URL}) and '$1' ($MCP_GIT_CLASH) left out of this session: they have one name;" \
            "rename $src"
  fi
  case "$MCP_GIT_STATE" in
    "bad source") ab_warn "MCP module '$1' left out of this session: $MCP_GIT_REASON" ;;
    "not installed")
      ab_warn "MCP module '$1' left out of this session: it is not installed${MCP_GIT_REASON:+ ($MCP_GIT_REASON)};" \
              "run agentbox setup" ;;
    "not allowed yet"|"no consent")
      ab_warn "MCP module '$1' ($from) left out of this session: it is not allowed yet;" \
              "run agentbox setup to read it and allow it" ;;
    # The removal (mcp_git_remove) runs in the sync of a start. Its files
    # stay here at agentbox login, or when another start uses them. When
    # the sync gave its warning, only a name clash gets a warning here.
    # A dangling source link stops the removal, and so does a directory
    # that agentbox cannot read. Then the warning names the path.
    removed)
      if mcp_git_source_gone "$1"; then
        why="is gone, and a later start removes the module from git"
      else
        why="is not a file that agentbox can read, so agentbox keeps the files of the module from git"
      fi
      if [[ -n "$MCP_GIT_CLASH" ]]; then
        ab_warn "MCP modules '$1' ($from) and '$1' ($MCP_GIT_CLASH) left out of this session: they have one name." \
                "The source file $src of the module from git $why"
      elif ! mcp_git_source_gone "$1"; then
        ab_warn "MCP module '$1' ($from) left out of this session: its source file $src $why"
      elif [[ -z "${MCP_GIT_REMOVED[$1]+x}" ]]; then
        ab_warn "MCP module '$1' ($from) left out of this session: its source file $src is gone;" \
                "a later start removes it"
      fi ;;
  esac
  return 0
}

# The keys and the cache index of module <name> for mcp_init, with
# MCP_DIRS set to <place>...: MCP_QUIET_KEYS gets its settings, and
# mcp_index_save writes its index when it changed.
mcp_init_quiet() {  # <name> <place>...
  local d
  local -a keys=() MCP_DIRS=("${@:2}")
  d="$(mcp_find "$1")" || return 0
  if [[ -f "$d/module.toml" ]]; then
    if mcp_load "$1" --declared; then
      keys=(${MCP_CONFIG[@]+"${MCP_CONFIG[@]}"})
      mcp_index_save "$1" || ab_warn "cannot write the index of MCP module '$1': agentbox uninstall can leave its secrets"
    fi
  else
    read -ra keys <<<"$(mcp_config_keys_text "$d/mcp.sh")"
  fi
  MCP_QUIET_KEYS+=(${keys[@]+"${keys[@]}"})
}

# Enabled modules from AB_MCP, and the config keys they read. Run after the
# first config pass (AB_MCP may come from config.toml), before the second.
# Needs lib/mcp-git.sh and lib/git-source.sh for the modules from git.
mcp_init() {
  local name rc d why seen=" " list="${AB_MCP:-}"
  MCP_ENABLED=()
  MCP_CONFIG_KEYS=()
  for name in context7 ${list//,/ }; do
    if [[ ! "$name" =~ $AB_NAME_RE ]]; then
      echo "error: AB_MCP: invalid module name '$name'" >&2
      exit 2
    fi
    [[ "$seen" == *" $name "* ]] && continue
    seen+="$name "
    # A module from git that the start does not use (lib/mcp-git.sh).
    rc=0; mcp_init_git "$name" || rc=$?
    (( rc == 1 )) || continue
    # An old-format module: left out, and what it runs goes now. agentbox
    # does not manage it. An old copy of a shared module in mcp.local/
    # keeps the shared module out too, so the warning names the copy.
    if why="$(mcp_old_format "$name")"; then
      d="$(mcp_find "$name")"
      if [[ "$d" == "$USER_MCP_DIR/$name" && -f "$SCRIPT_DIR/mcp/$name/module.toml" ]]; then
        why+="; remove $d to use the shared module"
      fi
      ab_warn "MCP module '$name' left out of this session: $why"
      module_remove "$(mcp_owner_key "$name")"
      continue
    fi
    MCP_LISTED_KEYS+=("$(mcp_owner_key "$name")")
    # A module this version does not have (a newer or older one's, or a
    # typo): left out, with a warning, like a module that cannot run.
    # What it runs (another version's sessions) stays.
    rc=0; mcp_load "$name" --declared || rc=$?
    case "$rc" in
      0) ;;
      4) ab_warn "MCP module '$name' left out of this session: $MCP_PROBLEM. Sidecars of it that run stay;" \
                 "take it out of AB_MCP to have them removed"
         MCP_UNKNOWN+=("$(mcp_owner_key "$name")")
         continue ;;
      3) toml_no_python "read $MCP_DIR/module.toml"; exit 2 ;;
      *) ab_warn "MCP module '$name' left out of this session: $MCP_PROBLEM"
         # Its settings are not read. They get no warning (MCP_QUIET_KEYS)
         # only for a manifest that loads. An old-format module does not
         # get here: the check above leaves it out.
         MCP_SKIPPED+=("$(mcp_owner_key "$name")")
         continue ;;
    esac
    # A setting with a reserved name would change agentbox or the shell
    # (lib/config.sh, RESERVED_NAMES): left out, and its sidecars stay.
    # The warning names the first such setting of the manifest.
    if why="$(setting_reserved_reason "$name" ${MCP_CONFIG[@]+"${MCP_CONFIG[@]}"})"; then
      ab_warn "MCP module '$name' left out of this session: $why"
      MCP_SKIPPED+=("$(mcp_owner_key "$name")")
      continue
    fi
    MCP_ENABLED+=("$name")
    MCP_CONFIG_KEYS+=(${MCP_CONFIG[@]+"${MCP_CONFIG[@]}"})
  done
  # The settings of each module that this version has (bb4 configured, then
  # removed from AB_MCP): config.toml may keep them, and the second pass
  # ignores them without a warning. Each manifest module that loads also
  # gets its cache index: mcp_index_save writes it when it changed. Each
  # name once, as mcp_find finds it: a module of yours replaces the shared
  # one of that name. A module from git is its own entry. This is also
  # so when a module of yours or a shared module has its name (G23). It
  # is also so with no valid consent. A key that no module has still
  # warns. The keys come from the [settings] of a manifest (none when it
  # cannot be read), and from the mcp.sh of a module of the old format as
  # text: it is not sourced.
  MCP_QUIET_KEYS=()
  while IFS= read -r name; do
    [[ "$name" =~ $AB_NAME_RE ]] || continue
    mcp_init_quiet "$name" "$USER_MCP_DIR" "$SCRIPT_DIR/mcp"
    mcp_init_quiet "$name" "$USER_MCP_GIT_DIR"
  done < <(mcp_names)
  # A module from git with a source file and no link (not installed, not
  # allowed yet): its manifest is not known, so each key with its prefix
  # is quiet (settings_load). After the removal, the source file is gone,
  # and its keys warn again.
  for d in "$USER_MCP_SOURCES_DIR"/*.toml; do
    [[ -f "$d" ]] || continue
    name="${d##*/}"; name="${name%.toml}"
    mcp_git_name_ok "$name" || continue
    mcp_find_in "$USER_MCP_GIT_DIR" "$name" >/dev/null && continue
    MCP_QUIET_KEYS+=("$(setting_git_prefix "$name")*")
  done
}

# The index of a manifest module: a snapshot of its declared part, so that
# agentbox uninstall finds its images and secrets without Python. It is a
# data contract (also for a later Go core). Format 1: pairs of fields, each
# field ends with a NUL ("<key>\0<value>\0"), the keys in this order:
#   index.format      1
#   manifest.sha      the sha256 of module.toml, in hex
#   images            the images, split by a space
#   secrets           the Podman names of the secrets without for_each
#   own_secrets       the Podman names of the own secrets
#   caller_secret     the Podman name of the caller token, or empty
#   secrets.for_each  the Podman names that agentbox made through for_each,
#                     sorted, each once. agentbox adds names. Only
#                     uninstall removes them.
# A list is empty when the module has none. A reader ignores a key that it
# does not know. A file that agentbox setup made before the first start
# has index.format and secrets.for_each only. The places:
#   <cache>/agentbox/modules/<name>   mcp_init, mcp_check_secrets and
#                                     agentbox setup write it when it
#                                     changed (mcp_index_save)
#   <cache>/agentbox/modules/git/<name>  the same, for a module from git
#                                     (mcp_index_file). No module has the
#                                     name git, so no index is in the way.
#   mcp/<name>/module.index           in git, for each shared manifest;
#                                     release.sh --index writes it, with
#                                     no for_each names
# The index of the module that mcp_load --declared loaded, with the given
# for_each names, on stdout. Status 1 when the load gave no hash of
# module.toml.
mcp_index() {  # [<for_each name>...]
  local -a pairs=()
  mcp_index_fields pairs "$(mcp_index_names "$@")" || return 1
  printf '%s\0' "${pairs[@]}"
}

# The fields of mcp_index in the array <array>, with <for_each>, the
# for_each names as mcp_index_names gives them. The hash comes from the
# load (MCP_MANIFEST_SHA): this runs no sha256sum.
mcp_index_fields() {  # <array> <for_each>
  local -n _mif_out="$1"
  if [[ -z "$MCP_MANIFEST_SHA" ]]; then
    echo "error: $MCP_DIR/module.toml: no hash for the index" >&2
    return 1
  fi
  _mif_out=(index.format 1 manifest.sha "$MCP_MANIFEST_SHA" images "${MCP_IMAGES[*]-}" secrets "${MCP_SECRETS[*]-}"
    own_secrets "${MCP_OWN_SECRETS[*]-}" caller_secret "$MCP_CALLER_SECRET" secrets.for_each "$2")
}

mcp_index_names() {  # [<for_each name>...]: sorted, each once, on one line
  printf '%s\n' "$@" | sed '/^$/d' | LC_ALL=C sort -u | paste -sd' ' -
}

# Writes the cache index of module <name> when it changed: a file that is
# current (mcp_index_current) stays as it is. It keeps the for_each names of
# the earlier file. Without --add, the other pairs come from the module
# that mcp_load --declared loaded. With --add, it adds the given for_each
# names and copies each other pair of the earlier file, also a pair that
# this version does not know. The lock stops two starts at the same time
# from losing names. Status 1 when it cannot write the file: the caller
# warns and continues, because only uninstall needs the index.
mcp_index_save() {  # <name> [--add <for_each name>...]
  local dir="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/modules" f k i lock tmp rc=0
  local -a names=() order=() pairs=()
  local -A old=()
  f="$(mcp_index_file "$1")"
  ! mcp_index_current "$f" "${@:2}" || return 0
  { mkdir -p "${f%/*}" && exec {lock}>> "$dir.lock"; } 2>/dev/null || return 1
  if ! flock "$lock" || ! tmp="$(mktemp "$f.XXXXXX" 2>/dev/null)"; then
    exec {lock}>&-
    return 1
  fi
  if [[ -f "$f" ]]; then
    # A damaged file (status 1) gives the pairs that it has.
    mcp_index_read "$f" pairs || (( $? == 1 )) || rc=1
    for (( i = 0; i < ${#pairs[@]}; i += 2 )); do
      k="${pairs[i]}"
      [[ -n "$k" ]] || continue
      [[ -n "${old[$k]+x}" ]] || order+=("$k")
      old[$k]="${pairs[i+1]}"
    done
  fi
  mcp_index_list names "${old[secrets.for_each]-}"
  if (( rc )); then
    :
  elif [[ "${2:-}" == --add ]]; then
    [[ -n "${old[index.format]+x}" ]] || order=(index.format ${order[@]+"${order[@]}"})
    [[ -n "${old[secrets.for_each]+x}" ]] || order+=(secrets.for_each)
    old[index.format]="${old[index.format]:-1}"
    old[secrets.for_each]="$(mcp_index_names ${names[@]+"${names[@]}"} "${@:3}")"
    for k in "${order[@]}"; do printf '%s\0' "$k" "${old[$k]}"; done > "$tmp" || rc=1
  else
    mcp_index ${names[@]+"${names[@]}"} > "$tmp" || rc=1
  fi
  (( rc )) || mv -f -- "$tmp" "$f" 2>/dev/null || rc=1
  (( ! rc )) || rm -f -- "$tmp"
  exec {lock}>&-
  return "$rc"
}

# The path of the cache index of module <name>, as mcp_find finds it: in
# modules/git/ for a module of the kind git (mcp_kind).
mcp_index_file() {  # <name>
  local dir="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/modules" d
  if d="$(mcp_find "$1")" && [[ "$(mcp_kind "$d")" == git ]]; then dir+=/git; fi
  printf '%s\n' "$dir/$1"
}

# The fields of the index file <file> in the array <array>, as pairs: a
# key with no value at the end goes away. Status 2 when it cannot read
# the file. Status 1 when the file is damaged: the last field has no NUL
# at the end, the last key has no value, or a key is empty. A field with
# no NUL at the end stays in the array.
mcp_index_read() {  # <file> <array>
  local -n _mir_out="$2"
  local _mir_x="" _mir_i _mir_rc=0
  _mir_out=()
  { while IFS= read -r -d '' _mir_x; do _mir_out+=("$_mir_x"); done < "$1"; } 2>/dev/null || return 2
  if [[ -n "$_mir_x" ]]; then _mir_out+=("$_mir_x"); _mir_rc=1; fi
  if (( ${#_mir_out[@]} % 2 )); then
    _mir_out=("${_mir_out[@]:0:${#_mir_out[@]}-1}")
    _mir_rc=1
  fi
  for (( _mir_i = 0; _mir_i < ${#_mir_out[@]}; _mir_i += 2 )); do
    [[ -n "${_mir_out[_mir_i]}" ]] || _mir_rc=1
  done
  return "$_mir_rc"
}

# The names of the list value <value> of an index field in the array
# <array>. Each white space separates names, also a new line: agentbox
# writes one line, but a file from outside agentbox can have more.
mcp_index_list() {  # <array> <value>
  local -n _mil_out="$1"
  _mil_out=()
  # read returns 1 at the end of the input.
  read -rd '' -a _mil_out <<<"$2" || true
}

# 0 when the cache index file <file> needs no write. Without --add, the
# file is byte-equal to mcp_index with the for_each names of the file.
# With --add, the file has index.format and each given for_each name.
# It takes no lock and makes no file: a skip writes nothing, so it cannot
# lose a name. Any doubt gives 1, and mcp_index_save writes.
mcp_index_current() {  # <file> [--add <for_each name>...]
  local fe n i
  local -a got=() want=() names=()
  local -A old=()
  [[ -f "$1" ]] && mcp_index_read "$1" got || return 1
  for (( i = 0; i < ${#got[@]}; i += 2 )); do old[${got[i]}]="${got[i+1]}"; done
  mcp_index_list names "${old[secrets.for_each]-}"
  if [[ "${2:-}" == --add ]]; then
    [[ -n "${old[index.format]+x}" ]] || return 1
    for n in "${@:3}"; do
      [[ " ${names[*]-} " == *" $n "* ]] || return 1
    done
    return 0
  fi
  # The names as mcp_index_names gives them. One name or none needs no sort.
  if (( ${#names[@]} < 2 )); then fe="${names[*]-}"; else fe="$(mcp_index_names "${names[@]}")"; fi
  mcp_index_fields want "$fe" 2>/dev/null || return 1
  (( ${#got[@]} == ${#want[@]} )) || return 1
  for (( i = 0; i < ${#got[@]}; i++ )); do
    [[ "${got[i]}" == "${want[i]}" ]] || return 1
  done
}

# The index files of the shared modules in <tree>: mcp/<name>/module.index
# for each module with module.toml (release.sh --index). It removes a
# module.index with no module.toml next to it. With --check (the drift
# check), it writes nothing. Then it returns 1 when a file is missing, is
# not the index of its manifest, or has no manifest.
mcp_index_tree() {  # <tree> [--check]
  local d name rc=0
  local -a MCP_DIRS=("$1/mcp")
  for d in "$1"/mcp/*/module.index; do
    [[ -f "$d" && ! -f "${d%/*}/module.toml" ]] || continue
    name="${d%/module.index}"; name="${name##*/}"
    if [[ "${2:-}" != --check ]]; then
      rm -f -- "$d"
      echo "removed mcp/$name/module.index"
    else
      echo "error: mcp/$name/module.index has no module.toml: run release.sh --index" >&2
      rc=1
    fi
  done
  for d in "$1"/mcp/*/module.toml; do
    [[ -f "$d" ]] || continue
    d="${d%/module.toml}"; name="${d##*/}"
    if ! mcp_load "$name" --declared; then
      echo "error: MCP module '$name': $MCP_PROBLEM" >&2
      rc=1
    elif [[ "${2:-}" != --check ]]; then
      if ! mcp_index > "$d/module.index"; then
        rm -f -- "$d/module.index"
        rc=1
        continue
      fi
      echo "wrote mcp/$name/module.index"
    elif ! mcp_index > /dev/null; then
      rc=1
    elif ! cmp -s <(mcp_index) "$d/module.index"; then
      echo "error: mcp/$name/module.index is missing or is not the index of its module.toml: run release.sh --index" >&2
      rc=1
    fi
  done
  return "$rc"
}

# The images or the secrets of the manifest modules, for agentbox
# uninstall: names on stdout, what it cannot find on stderr. Without
# Python, the names come from the index files: mcp/<name>/module.index of
# this release and the cache files, also the file of a module that is gone.
# With Python, also from each manifest, and the for_each secrets of the
# settings in <values> (the values of config.toml; no <values>: agentbox
# cannot read UNINSTALL_CONFIG). A module of the old format is not here (uninstall reads
# its mcp.sh as text). Needs lib/egress.sh (egress_host_ok). The kinds:
#   images      the images of the shared modules and of the modules in
#               mcp.local/
#   git-images  the images of the modules from git: the manifests in
#               mcp.git/ and the index files in modules/git/ of the cache.
#               An image that the kind images gives too is not here.
#   secrets     the secrets of all modules, also of the modules from git
mcp_uninstall_names() {  # images|git-images|secrets [<values>]
  local fields=images what=images d f k v name ix cache="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/modules"
  # <the reason>, <the module>: for_each secrets that can stay.
  local keep="agentbox: %s, so it removes only the secrets of the list settings of MCP module '%s' that its index has. If you have other such secrets, remove them yourself (podman secret ls).\n"
  # mcp.git/ is a directory of its own: a module from git and a module of
  # yours can have one name.
  local -a dirs=("$USER_MCP_DIR" "$SCRIPT_DIR/mcp") files=() MCP_DIRS=() names=() pairs=() w=()
  local i
  case "$1" in
    images) files=("$SCRIPT_DIR"/mcp/*/module.index "$cache"/*) ;;
    git-images) dirs=("$USER_MCP_GIT_DIR"); files=("$cache"/git/*) ;;
    *)
      fields="secrets own_secrets caller_secret secrets.for_each" what=secrets
      dirs+=("$USER_MCP_GIT_DIR")
      files=("$SCRIPT_DIR"/mcp/*/module.index "$cache"/* "$cache"/git/*) ;;
  esac
  for f in "${files[@]}"; do
    name="${f%/module.index}"; name="${name##*/}"
    # A name with a dot is a temporary file of mcp_index_save.
    [[ -f "$f" && "$name" =~ $AB_NAME_RE ]] || continue
    # A damaged file (status 1) gives the pairs that it has.
    mcp_index_read "$f" pairs || (( $? == 1 )) || {
      echo "agentbox: cannot read $f, so its $what stay: if they are on this host, remove them yourself (podman ${what/secrets/secret ls})." >&2
      continue
    }
    for (( i = 0; i < ${#pairs[@]}; i += 2 )); do
      k="${pairs[i]}" v="${pairs[i+1]}"
      [[ " $fields " != *" $k "* ]] || { mcp_index_list w "$v"; names+=(${w[@]+"${w[@]}"}); }
    done
  done
  for d in "${dirs[@]}"; do
    # One directory at a time: a module of yours and the shared one of that
    # name both count.
    MCP_DIRS=("$d")
    for f in "$d"/*/module.toml; do
      name="${f%/module.toml}"; name="${name##*/}"
      [[ -f "$f" && "$name" =~ $AB_NAME_RE ]] || continue
      if ! mcp_load "$name" --declared; then
        # The release index is of the shared module, not of yours.
        ix="$cache/$name"
        [[ "$d" != "$USER_MCP_GIT_DIR" ]] || ix="$cache/git/$name"
        if [[ -f "$ix" || ( "$d" == "$SCRIPT_DIR/mcp" && -f "$SCRIPT_DIR/mcp/$name/module.index" ) ]]; then
          # The index has only the for_each names of the starts and of
          # setup, not those of a token from before v0.2.1.
          [[ "$what" != secrets ]] || ! grep -qE '^[[:space:]]*for_each[[:space:]]*=' "$f" ||
            printf "$keep" "$MCP_PROBLEM" "$name" >&2
        else
          if [[ "$d" == "$USER_MCP_GIT_DIR" ]]; then ix="$cache/git"; else ix="$SCRIPT_DIR/mcp or $cache"; fi
          echo "agentbox: $MCP_PROBLEM. There is no index of MCP module '$name' (in $ix) either, so agentbox keeps its $what. If they are on this host, remove them yourself (podman ${what/secrets/secret ls})." >&2
        fi
        continue
      fi
      if [[ "$what" == images ]]; then
        names+=(${MCP_IMAGES[@]+"${MCP_IMAGES[@]}"})
        continue
      fi
      names+=(${MCP_SECRETS[@]+"${MCP_SECRETS[@]}"} ${MCP_OWN_SECRETS[@]+"${MCP_OWN_SECRETS[@]}"} "$MCP_CALLER_SECRET")
      (( ${#MCP_LIST_CONFIG[@]} )) || continue
      if [[ -z "${2:-}" ]]; then
        printf "$keep" "agentbox cannot read ${UNINSTALL_CONFIG:-config.toml}" "$name" >&2
        continue
      fi
      # The for_each secrets from the values in config.toml, not from the
      # environment.
      mapfile -t -O "${#names[@]}" names < <(
        local -n values="$2"
        for k in "${MCP_CONFIG[@]}"; do
          unset "$k" 2>/dev/null || true
          [[ -z "${values[$k]+x}" ]] || printf -v "$k" '%s' "${values[$k]}"
        done
        mcp_load "$name" || true
        # A list setting that fails its check gives no names.
        for k in ${MCP_FAILED[@]+"${MCP_FAILED[@]}"}; do
          [[ " ${MCP_LIST_CONFIG[*]} " != *" ${k%%:*} "* ]] || { printf "$keep" "$MCP_PROBLEM" "$name" >&2; break; }
        done
        printf '%s\n' ${MCP_FOR_EACH_SECRETS[@]+"${MCP_FOR_EACH_SECRETS[@]}"}
      )
    done
  done
  if [[ "$1" == git-images ]]; then
    # An image of both kinds goes into the kind images only.
    LC_ALL=C comm -23 <(printf '%s\n' ${names[@]+"${names[@]}"} | grep -E '^[a-zA-Z0-9][a-zA-Z0-9._:/@-]*$' | LC_ALL=C sort -u) \
      <(mcp_uninstall_names images 2>/dev/null | LC_ALL=C sort -u) || true
    return 0
  fi
  printf '%s\n' ${names[@]+"${names[@]}"} | grep -E '^[a-zA-Z0-9][a-zA-Z0-9._:/@-]*$' | sort -u || true
}

# A module that cannot run is left out of this start, with a warning: the
# session starts without it rather than not at all. With "keep" (sidecars
# and host services only: its MCP_EGRESS hosts leave squid), what it
# already runs (marked with its name, lib/sidecars.sh) stays for the
# sessions using it: the cleanups skip MCP_SKIPPED. That is for a start that
# failed. Access goes for a setting or secret that is gone, a setting that
# mcp_check refuses (check settings there, not in mcp_start), a setting
# that fails in mcp_load (also empty-field), and an mcp_start that exits
# $MCP_TAKE_AWAY (mcp/dbhub, mcp/woodpecker): then
# mcp_skip removes its sidecars, their copies in the cache and its host
# services at once, like a disabled module's.
# The status of an mcp_start that wants its module's access taken away.
# Not 1-3, which common tools use (systemctl is-active returns 3).
MCP_TAKE_AWAY=97
MCP_SKIPPED=()
# Modules this version does not have: what of theirs carries their mark
# stays, nothing by name alone (a typo "git" would keep ab-mcp-git-lab).
# MCP_SKIPPED and MCP_UNKNOWN hold owner keys (mcp_owner_key).
MCP_UNKNOWN=()
# The owner keys of the modules in AB_MCP, also of those left out: the rule
# for sidecar names (owner_refuses, lib/sidecars.sh) reads it.
MCP_LISTED_KEYS=()

# The owner key of module <name>: the mark on what the module runs (the
# label agentbox.module, the .module file of the copies in the cache, the
# description of a host service). AB_CURRENT_MODULE, MCP_SKIPPED,
# MCP_UNKNOWN and module_remove use it too. The key is the name, and
# "git:<name>" for a module of the kind git (mcp_kind). A module name
# cannot have a ":", so the key of a module from git cannot be the key of
# another module. Without <kind>, the kind comes from the directory that
# mcp_find gives. In a name clash (G23), the name alone does not tell which
# module is meant: there the caller gives <kind> (git, local or shared).
mcp_owner_key() {  # <name> [kind]
  local kind="${2:-}" d
  if [[ -z "$kind" ]] && d="$(mcp_find "$1")"; then kind="$(mcp_kind "$d")"; fi
  if [[ "$kind" == git ]]; then printf 'git:%s\n' "$1"; else printf '%s\n' "$1"; fi
}

# 0 if <name> can be the name of a module with git rules: the rule of
# module names, with no "--" and no "-" at the end. Such a name makes the
# prefix of the full names of its settings (setting_git_prefix), and "a--b"
# and "a-" would give a "__" in it. A module from git has the same rule
# (lib/mcp-git.sh).
mcp_git_name_ok() {  # <name>
  [[ "$1" =~ $AB_NAME_RE && "$1" != *--* && "$1" != *- ]]
}
mcp_skip() {  # <name> <why> [keep]
  local n kept=()
  ab_warn "MCP module '$1' left out of this session: $2"
  # Without "keep", what it runs goes now, not at the cleanup at the end of
  # the start: a later step that fails would leave it serving.
  if [[ "${3:-}" == keep ]]; then MCP_SKIPPED+=("$(mcp_owner_key "$1")"); else module_remove "$(mcp_owner_key "$1")"; fi
  for n in "${MCP_ENABLED[@]}"; do [[ "$n" == "$1" ]] || kept+=("$n"); done
  MCP_ENABLED=("${kept[@]}")
}

# Required settings and secrets of every enabled module; a module without
# them is skipped (mcp_skip). Caller tokens are created when missing. Also
# collects images, session arguments, NO_PROXY hosts, remote hosts and the
# registrations to clean up. The modules go in the order of mcp_start_order:
# a module with git rules thus loses each clash of server names with a
# module without git rules. MCP_ENABLED keeps its order.
mcp_check_secrets() {
  local name s missing server why rc taken=" " order=()
  mapfile -t order < <(mcp_start_order)
  for name in ${order[@]+"${order[@]}"}; do
    rc=0; mcp_load "$name" || rc=$?
    # mcp_init leaves out such a module. This is a second defense.
    if [[ -n "$MCP_NO_CONSENT" ]]; then
      mcp_skip "$name" "it is not allowed yet; run agentbox setup to read it and allow it"
      continue
    elif (( rc == 1 )); then
      mcp_skip "$name" "$MCP_PROBLEM"
      continue
    elif (( rc )); then
      mcp_skip "$name" "$MCP_PROBLEM" keep
      continue
    fi
    # Also before the secrets exist: uninstall removes the names that exist.
    if (( ${#MCP_FOR_EACH_SECRETS[@]} )) && ! mcp_index_save "$name" --add "${MCP_FOR_EACH_SECRETS[@]}"; then
      ab_warn "cannot write the index of MCP module '$name': agentbox uninstall can leave its secrets"
    fi
    # Settings that do not check out: access goes, as for an emptied one.
    # The code of a manifest module runs here, in a subshell. For a broken
    # module (status 2), its sidecars stay (mcp_skip keep).
    rc=0; why="$(mcp_bind_check "$name")" || rc=$?
    if [[ -n "$why" ]]; then
      why="$(printf '%s\n' "$why" | head -3 | paste -sd ';' -)"
      if (( rc == 2 )); then mcp_skip "$name" "$why" keep; else mcp_skip "$name" "$why"; fi
      continue
    fi
    missing=()
    for s in ${MCP_SECRETS[@]+"${MCP_SECRETS[@]}"}; do
      secret_exists "$s" || missing+=("$s")
    done
    if (( ${#missing[@]} )); then
      mcp_skip "$name" "missing podman secrets ${missing[*]} (agentbox setup, or README, Setup in detail, step 5)"
      continue
    fi
    # A module with a server that has the name of a server of a module
    # before it (in the order above) is left out, and its sidecars stay.
    # Only modules that are not left out for another reason take names.
    why="$(mcp_servers_problem "$name" "$taken")"
    if [[ -n "$why" ]]; then
      mcp_skip "$name" "$why" keep
      continue
    fi
    while IFS='|' read -r server _; do taken+="$server=$name "; done < <(mcp_servers)
  done
  mcp_collect
}

# Images, session arguments, NO_PROXY hosts, remote hosts and registrations
# of the enabled modules; caller tokens are created when missing.
mcp_collect() {
  local name host var h server url
  MCP_IMAGES_ALL=()
  MCP_SESSION_ARGS=()
  MCP_NO_PROXY=()
  MCP_EGRESS_ALL=()
  MCP_MANAGED=""
  for name in "${MCP_ENABLED[@]}"; do
    # Only modules that passed mcp_check_secrets: status 0.
    mcp_load_again "$name"
    if [[ -n "$MCP_CALLER_SECRET" ]]; then
      ensure_caller_secret "$MCP_CALLER_SECRET"
      var="$(mcp_token_var "$name")"
      MCP_SESSION_ARGS+=(--secret "$MCP_CALLER_SECRET,type=env,target=$var")
    fi
    MCP_IMAGES_ALL+=(${MCP_IMAGES[@]+"${MCP_IMAGES[@]}"})
    for h in ${MCP_EGRESS[@]+"${MCP_EGRESS[@]}"}; do MCP_EGRESS_ALL+=("$h $name"); done
    while IFS='|' read -r server url _; do
      # Sidecars are reached by container name, without the proxy. A host
      # the module lists in MCP_EGRESS is a remote server: through squid,
      # also when its name has no dot.
      host="${url#*://}"; host="${host%%[:/]*}"
      # Each host one time: the servers of a module can share a host (the
      # server github and each owner server).
      if [[ "$host" != *.* && " ${MCP_NO_PROXY[*]-} " != *" $host "* ]] && ! mcp_egress_has "$host"; then
        MCP_NO_PROXY+=("$host")
      fi
      MCP_MANAGED+="$server $url"$'\n'
    done < <(mcp_servers)
  done
}

json_str() {  # <text>: JSON string literal
  local s="${1//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '"%s"' "$s"
}

# Writes the MCP config for Claude Code (--mcp-config) and pi
# (~/.pi/agent/mcp.json) into <cache>/agentbox. Each file is written anew and renamed, so a
# running session keeps the version it mounted. Tokens stay as ${VAR}: the
# agents expand them from the environment.
mcp_write_configs() {
  local dir="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox" name hdr sep_c="" sep_p=""
  local claude="" pi="" server url auth desc
  mkdir -p "$dir"
  for name in "${MCP_ENABLED[@]}"; do
    mcp_load_again "$name"
    while IFS='|' read -r server url auth desc; do
      hdr=""
      # (mcp_load_manifest sets MCP_CALLER_SECRET for each caller server.)
      if [[ "$auth" == caller ]]; then
        hdr=", \"headers\": { \"Authorization\": \"Bearer \${$(mcp_token_var "$name")}\" }"
      fi
      claude+="$sep_c    $(json_str "$server"): { \"type\": \"http\", \"url\": $(json_str "$url")$hdr }"
      pi+="$sep_p    $(json_str "$server"): { \"url\": $(json_str "$url")$hdr, \"description\": $(json_str "$desc") }"
      sep_c=$',\n'; sep_p=$',\n'
    done < <(mcp_servers)
  done
  MCP_CLAUDE_JSON="$dir/mcp-claude.json"
  MCP_PI_JSON="$dir/mcp-pi.json"
  write_file "$MCP_CLAUDE_JSON" "{"$'\n'"  \"mcpServers\": {"$'\n'"$claude"$'\n'"  }"$'\n'"}"$'\n'
  write_file "$MCP_PI_JSON" "{"$'\n'"  \"mcpServers\": {"$'\n'"$pi"$'\n'"  }"$'\n'"}"$'\n'
}

write_file() {  # <path> <content>: replace atomically (new inode)
  local tmp
  tmp="$(mktemp "$1.XXXXXX")"
  printf '%s' "$2" > "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$1"
}

# 0 if module <name> has the git rules: a module of the kind git, or a
# module of yours with rules = "git" in its manifest. It reads only the
# manifest (toml_load, with its cache), so it does not change the MCP_*
# variables of mcp_load. It keeps TOML_SHA too. mcp_load_manifest makes the
# same decision from its own read (bad-rules, rules-in-shared). A module
# from git with only a pending version has the git rules too: agentbox
# setup reads it (lib/setup.sh).
mcp_has_git_rules() {  # <name>
  local d sha="$TOML_SHA" rc=0
  local -A manifest=()
  if ! d="$(mcp_find "$1")"; then
    mcp_find_in "$USER_MCP_GIT_DATA/pending" "$1" >/dev/null
    return
  fi
  [[ "$(mcp_kind "$d")" != git ]] || return 0
  [[ -f "$d/module.toml" && "$(mcp_kind "$d")" == local ]] || return 1
  toml_load manifest "$d/module.toml" manifest 2>/dev/null || rc=1
  TOML_SHA="$sha"
  (( ! rc )) && [[ "${manifest[rules]:-}" == git ]]
}

# MCP_ENABLED in the order of the starts: first the modules without git
# rules, then the modules with git rules, each in the order of AB_MCP. Thus
# a shared or local module always gets its sidecar and host service names
# (owner_refuses, lib/sidecars.sh) and its server names (mcp_check_secrets)
# before a module from git.
mcp_start_order() {
  local name
  for name in ${MCP_ENABLED[@]+"${MCP_ENABLED[@]}"}; do
    if ! mcp_has_git_rules "$name"; then printf '%s\n' "$name"; fi
  done
  for name in ${MCP_ENABLED[@]+"${MCP_ENABLED[@]}"}; do
    if mcp_has_git_rules "$name"; then printf '%s\n' "$name"; fi
  done
}

# Each module's mcp_start runs in a subshell, so that its exit (a bad
# setting, a sidecar that fails) stops that module alone: it is skipped
# (mcp_skip). What a module that succeeded asked for comes back on fd 3.
# Then the lists of mcp_collect are made again, without the skipped.
mcp_start_all() {
  local name rc res kind item skipped="" why d c u order=()
  local errf="${AB_WARNINGS_FILE:+$AB_WARNINGS_FILE.err}"
  [[ -n "$errf" ]] || errf="$(mktemp)"
  mapfile -t order < <(mcp_start_order)
  for name in ${order[@]+"${order[@]}"}; do
    mcp_load_again "$name"
    [[ -f "$MCP_DIR/mcp.sh" ]] || continue
    # The lists come back on the subshell's fd 3, its output goes to stderr:
    # no file, so starts at the same time cannot mix them up.
    : > "$errf"
    set +e
    res="$(
      (
        set -e
        SIDECARS_WANTED=(); HOST_UNITS_WANTED=()
        AB_MODULE_ERRORS="$errf"
        AB_CURRENT_MODULE="$(mcp_owner_key "$name")"
        # The code of a manifest module; its check ran in mcp_check_secrets.
        # Its reason, if any, goes where ab_error writes. Without fd 3, as
        # for mcp_start below: its top level can start a program.
        mcp_bind "$name" >> "$errf" 3>&-
        declare -F mcp_start >/dev/null || exit 0
        # Without fd 3: a program it starts that stays (conmon, podman's
        # pause process) would hold the capture open and the start with it.
        mcp_start 3>&-
        printf 's %s\n' ${SIDECARS_WANTED[@]+"${SIDECARS_WANTED[@]}"} >&3
        printf 'h %s\n' ${HOST_UNITS_WANTED[@]+"${HOST_UNITS_WANTED[@]}"} >&3
      ) 3>&1 >&2
    )"
    rc=$?
    set -e
    # The reason: what the module reported with ab_error (its output went to
    # the terminal as it came). A command that failed on its own (podman,
    # under set -e) reported nothing here: the output above says.
    # Each line once: sidecar_copy and start_sidecar give the same refusal.
    why="$(awk '!seen[$0]++ && ++n <= 3' "$errf" | paste -sd ';' -)" || why=""
    why="${why:-its start failed, see the output above}"
    if (( rc == MCP_TAKE_AWAY )); then
      mcp_skip "$name" "$why; what it ran is removed"
      skipped=1; continue
    elif (( rc != 0 )); then
      mcp_skip "$name" "$why; open sessions keep what it already runs" keep
      skipped=1; continue
    fi
    while read -r kind item; do
      [[ -n "$item" ]] || continue
      if [[ "$kind" == s ]]; then SIDECARS_WANTED+=("$item"); else HOST_UNITS_WANTED+=("$item"); fi
    done <<<"$res"
  done
  rm -f -- "$errf"
  [[ -z "$skipped" ]] || mcp_collect
}
