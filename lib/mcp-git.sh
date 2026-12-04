# Modules from git (GLOSSARY.md, docs/adr/0002-modules-from-git.md): a
# module that agentbox installs from a source file
# <AB_HOME>/mcp-modules.local.d/<name>.toml. Only you write such files. The
# name of the module is the name of the file. The file is TOML data, never
# run, read by toml_load (lib/toml.sh, kind mcp-module-source):
#
#   url     the git URL: https://, ssh:// or user@host:path (required).
#           agentbox refuses a local path and file://: the agent can write
#           to such a repository.
#   ref     a branch, a tag or a commit (default: the default branch)
#   subdir  the directory of the module in the repository (default: the
#           root)
#
# This file holds the work on the sources and the versions. The other code
# asks it the state of a name (mcp_git_state), the version directory of a
# name (mcp_git_link), and if a version has a valid consent
# (mcp_git_consent_ok). The start calls mcp_git_sync: it fetches a module
# that is not installed into its pending directory.
#
# The data on disk, in AB_HOME (USER_MCP_GIT_DIR, USER_MCP_GIT_DATA):
#
#   mcp.git/<name>                        a relative link with the exact
#                                         text ../mcp.git.d/versions/<name>.<tree>
#   mcp.git.d/versions/<name>.<tree>/     the files of an installed version
#   mcp.git.d/pending/<name>/             the pending version
#   mcp.git.d/records/<name>.<tree>.install   URL, REF, SUBDIR, COMMIT, TREE
#   mcp.git.d/records/<name>.<tree>.consent   MODULE, URL, SUBDIR, TREE, COMMIT
#   mcp.git.d/records/<name>.pending          URL, REF, SUBDIR, COMMIT, TREE
#   mcp.git.d/tmp/                        the temporary directories
#   mcp.git.d/lock                        the write lock (flock, exclusive)
#
# <tree> is the git tree id of the subdir: 40 hex digits (SHA-1). A record
# has lines KEY=value. agentbox reads a record as data and never sources it.
#
# Needs lib/paths.sh, lib/toml.sh, lib/git-source.sh (git_source_subdir)
# and lib/mcp.sh (mcp_git_name_ok, mcp_shown_text).

# 0 if <url> has a form that agentbox accepts: https://[<user>@]<host>
# [:<port>][/<path>], the same with ssh://, or <user>@<host>:<path>. The
# user and the host start with a letter or a digit, so a URL, a user or a
# host that starts with "-" (an option for git or ssh) fails. A URL with a
# space fails too. mcp_git_source_read refuses a user part of an https://
# URL before this check.
mcp_git_url_ok() {  # <url>
  local user='[A-Za-z0-9][A-Za-z0-9._~+-]*' host='[A-Za-z0-9][A-Za-z0-9.-]*'
  [[ "$1" != *[[:space:]]* ]] || return 1
  [[ "$1" =~ ^(https|ssh)://($user@)?$host(:[0-9]+)?(/.*)?$ \
    || "$1" =~ ^$user@$host:[^:].*$ ]]
}

# Reads the source file of module <name> and checks it. Sets MCP_GIT_URL,
# MCP_GIT_REF and MCP_GIT_SUBDIR (the normal form of git_source_subdir).
# Status 0: the source is good. 2: the source fails a rule, and
# MCP_GIT_REASON gives the reason, with the file and the line. 3: no
# Python 3.11 (MCP_GIT_REASON names the file).
mcp_git_source_read() {  # <name>
  local f="$USER_MCP_SOURCES_DIR/$1.toml" rc=0 at
  local -A v=() l=()
  MCP_GIT_URL=""; MCP_GIT_REF=""; MCP_GIT_SUBDIR=""; MCP_GIT_REASON=""
  if [[ "$1" == git ]]; then
    MCP_GIT_REASON="$f: the name 'git' is not allowed for a module: rename the source file"
    return 2
  fi
  if ! mcp_git_name_ok "$1"; then
    MCP_GIT_REASON="$f: the name '$1' must have only a-z, 0-9 and single '-' characters, with no '-' at the end: rename the source file"
    return 2
  fi
  toml_load mcp-module-source "$f" v l 2>/dev/null || rc=$?
  if (( rc == 3 )); then
    MCP_GIT_REASON="agentbox needs Python 3.11 or newer to read $f"
    return 3
  elif (( rc )); then
    # Read again for the message, the first error only (as
    # mcp_load_manifest does).
    MCP_GIT_REASON="$(toml_load mcp-module-source "$f" v 2>&1 >/dev/null | head -1)" || true
    MCP_GIT_REASON="${MCP_GIT_REASON#error: }"
    return 2
  fi
  MCP_GIT_URL="${v[url]}"
  MCP_GIT_REF="${v[ref]:-}"
  # A user part in an https:// or http:// URL: GitHub and others take a
  # token as the user name, so agentbox refuses each user part there (a
  # credential helper gives the user name). The message does not show it.
  if [[ "$MCP_GIT_URL" =~ ^[Hh][Tt][Tt][Pp][Ss]?://[^/@]*@ ]]; then
    MCP_GIT_REASON="$f:${l[url]%% *}: url: the URL has a user name, a password or a token before '@': agentbox does not keep secrets in a source file; remove the part before '@', and use a git credential helper"
    MCP_GIT_URL=""
    return 2
  fi
  # A password or a token in the URL, in each other form (also
  # user:password@host:path, which the URL rule refuses): the message does
  # not show it. A ":" before the "@" of the part before the path.
  if [[ "$MCP_GIT_URL" =~ ^[A-Za-z][A-Za-z0-9+.-]*://[^/@]*:[^/@]*@ || "$MCP_GIT_URL" =~ ^[^/@:]*:[^/@]*@ ]]; then
    MCP_GIT_REASON="$f:${l[url]%% *}: url: the URL has a password or a token (user:password@): agentbox does not keep secrets in a source file; use a git credential helper or an ssh key"
    MCP_GIT_URL=""
    return 2
  fi
  if ! mcp_git_url_ok "$MCP_GIT_URL"; then
    MCP_GIT_REASON="$f:${l[url]%% *}: url: '$MCP_GIT_URL' is not a URL that agentbox accepts: use https://, ssh:// or user@host:path"
    return 2
  fi
  if [[ "$MCP_GIT_REF" == -* ]]; then
    MCP_GIT_REASON="$f:${l[ref]%% *}: ref: '$MCP_GIT_REF' must not start with '-'"
    return 2
  fi
  at="${l[subdir]:-0}"
  at="$f:${at%% *}: subdir"
  if ! MCP_GIT_SUBDIR="$(git_source_subdir "${v[subdir]:-}" "$at" 2>&1)"; then
    MCP_GIT_REASON="${MCP_GIT_SUBDIR#error: }"
    MCP_GIT_SUBDIR=""
    return 2
  fi
}

# 0 if <tree> has the form of a tree id: 40 hex digits, lowercase.
mcp_git_tree_ok() {  # <tree>
  [[ "$1" =~ ^[0-9a-f]{40}$ ]]
}

# Reads the record <file> into the associative array <array>: one item for
# each line KEY=value. A key that is there two times gets the last value.
# Status 1 if <file> is not a file that agentbox can read.
mcp_git_record() {  # <file> <array>
  local -n _mgr_out="$2"
  local _mgr_line
  _mgr_out=()
  [[ -f "$1" && ! -L "$1" && -r "$1" ]] || return 1
  while IFS= read -r _mgr_line || [[ -n "$_mgr_line" ]]; do
    [[ "$_mgr_line" =~ ^([A-Z]+)= ]] || continue
    _mgr_out[${BASH_REMATCH[1]}]="${_mgr_line#*=}"
  done < "$1"
}

# The links of this start. mcp_git_links_fix reads the link of each name
# in mcp.git/ one time. After it, mcp_git_link gives these directories, so
# that the start uses one version of each module from start to end, also
# when the link changes. Before it (agentbox setup, uninstall), mcp_git_link
# reads the link each time.
MCP_GIT_FIXED=""
declare -gA MCP_GIT_AT=()

# Reads the link of module <name> from disk into MCP_GIT_LINK_DIR (see
# mcp_git_link).
mcp_git_link_read() {  # <name>
  local link="$USER_MCP_GIT_DIR/$1" t tree
  MCP_GIT_LINK_DIR=""
  [[ -L "$link" || -e "$link" ]] || return 1
  t="$(readlink -- "$link" 2>/dev/null)" || return 0
  [[ "$t" == "../mcp.git.d/versions/$1".* ]] || return 0
  tree="${t#"../mcp.git.d/versions/$1".}"
  mcp_git_tree_ok "$tree" || return 0
  t="$USER_MCP_GIT_DATA/versions/$1.$tree"
  [[ -d "$t" && ! -L "$t" ]] || return 0
  MCP_GIT_LINK_DIR="$t"
}

# Reads the link of each module from git one time (see MCP_GIT_FIXED).
mcp_git_links_fix() {
  local f name
  MCP_GIT_AT=()
  for f in "$USER_MCP_GIT_DIR"/*; do
    name="${f##*/}"
    [[ "$name" =~ $AB_NAME_RE ]] || continue
    mcp_git_link_read "$name" || continue
    MCP_GIT_AT[$name]="$MCP_GIT_LINK_DIR"
  done
  MCP_GIT_FIXED=1
}

# The link mcp.git/<name>. Status 1: there is no link. Status 0: there is
# a link, and MCP_GIT_LINK_DIR is its version directory. MCP_GIT_LINK_DIR
# is empty when the link does not have the exact form
# ../mcp.git.d/versions/<name>.<tree>, or when that directory does not
# exist. Such a link gives no valid consent.
mcp_git_link() {  # <name>
  MCP_GIT_LINK_DIR=""
  if [[ -z "$MCP_GIT_FIXED" ]]; then
    mcp_git_link_read "$1"
    return
  fi
  [[ -n "${MCP_GIT_AT[$1]+x}" ]] || return 1
  MCP_GIT_LINK_DIR="${MCP_GIT_AT[$1]}"
}

# 0 if the version directory <dir> of module <name> has a valid consent.
# These conditions must all be true:
#   - <dir> is the version directory of the link (mcp_git_link).
#   - The install record and the consent record of its tree exist.
#   - The consent record has the name and the tree.
#   - Its URL and SUBDIR are the ones of the install record.
# The source file is not part of the test. A pending version never has a
# consent.
mcp_git_consent_ok() {  # <name> <dir>
  local tree
  local -A c=() i=()
  mcp_git_link "$1" && [[ -n "$MCP_GIT_LINK_DIR" && "$MCP_GIT_LINK_DIR" == "$2" ]] || return 1
  tree="${2##*/"$1".}"
  mcp_git_record "$USER_MCP_GIT_DATA/records/$1.$tree.consent" c \
    && mcp_git_record "$USER_MCP_GIT_DATA/records/$1.$tree.install" i || return 1
  [[ "${c[MODULE]-}" == "$1" && "${c[TREE]-}" == "$tree" \
    && "${c[URL]-}" == "${i[URL]-}" && "${c[SUBDIR]-}" == "${i[SUBDIR]-}" ]]
}

# The origin text of module <name> into MCP_GIT_ORIGIN: the URL and the
# short commit of the installed version, from its install record. Without
# a record, the URL of the source file (MCP_GIT_URL), or nothing. The text
# goes through the rule of terminal text (mcp_shown_text).
mcp_git_origin() {  # <name>
  local url="" commit="" tree
  local -A r=()
  MCP_GIT_ORIGIN=""
  if [[ -n "$MCP_GIT_LINK_DIR" ]]; then
    tree="${MCP_GIT_LINK_DIR##*/"$1".}"
    if mcp_git_record "$USER_MCP_GIT_DATA/records/$1.$tree.install" r; then
      url="${r[URL]-}"
      [[ ! "${r[COMMIT]-}" =~ ^[0-9a-f]{40}$ ]] || commit="${r[COMMIT]:0:7}"
    fi
  fi
  url="${url:-$MCP_GIT_URL}"
  [[ -n "$url" ]] || return 0
  MCP_GIT_ORIGIN="$(mcp_shown_text "$url")${commit:+, commit $commit}"
}

# 0 if module <name> has a pending version: the pending directory and its
# record.
mcp_git_has_pending() {  # <name>
  [[ -d "$USER_MCP_GIT_DATA/pending/$1" && -f "$USER_MCP_GIT_DATA/records/$1.pending" ]]
}

# 0 if agentbox has data of module <name> on disk: the link, a record or
# the pending directory.
mcp_git_has_data() {  # <name>
  local f
  [[ -L "$USER_MCP_GIT_DIR/$1" || -e "$USER_MCP_GIT_DIR/$1" || -e "$USER_MCP_GIT_DATA/pending/$1" ]] && return 0
  for f in "$USER_MCP_GIT_DATA/records/$1".*; do
    [[ -e "$f" ]] && return 0
  done
  return 1
}

# The state of name <name> as a module from git (the state table of the
# spec). Status 1: <name> is not a module from git: it has no source file
# and no data on disk. Status 3: no Python (MCP_GIT_REASON). Status 0 sets
# MCP_GIT_STATE:
#
#   bad source       the source fails a rule; MCP_GIT_REASON gives the
#                    reason
#   name clash       a shared module or a module in mcp.local/ has the name
#   not installed    no link and no pending version. MCP_GIT_REASON can
#                    give the reason, or is empty.
#   not allowed yet  no link, and a pending version
#   no consent       a link with no valid consent
#   installed        a link with a valid consent, and no pending version
#   update waits     a link with a valid consent, and a pending version
#   removed          no source file, and data on disk (mcp_git_has_data)
#
# MCP_GIT_CLASH is "shared" or "yours" when another module has the name,
# also in the states "bad source" and "removed": the two modules then
# share the name (G23). Else it is empty. The values of the source file are in
# MCP_GIT_URL, MCP_GIT_REF and MCP_GIT_SUBDIR (mcp_git_source_read).
# MCP_GIT_HAS_LINK is 1 when the link exists, MCP_GIT_LINK_DIR is its
# version directory (mcp_git_link), and MCP_GIT_CONSENT is 1 for a valid
# consent, in each state. MCP_GIT_ORIGIN is the origin text
# (mcp_git_origin).
mcp_git_state() {  # <name>
  local rc=0
  MCP_GIT_STATE=""; MCP_GIT_CLASH=""; MCP_GIT_REASON=""; MCP_GIT_URL=""; MCP_GIT_REF=""; MCP_GIT_SUBDIR=""
  MCP_GIT_HAS_LINK=""; MCP_GIT_LINK_DIR=""; MCP_GIT_CONSENT=""; MCP_GIT_ORIGIN=""
  if mcp_git_link "$1"; then
    MCP_GIT_HAS_LINK=1
    ! mcp_git_consent_ok "$1" "$MCP_GIT_LINK_DIR" || MCP_GIT_CONSENT=1
  fi
  if [[ ! -f "$USER_MCP_SOURCES_DIR/$1.toml" ]]; then
    mcp_git_has_data "$1" || return 1
    MCP_GIT_STATE=removed
  fi
  # The two places of the other modules, and not MCP_DIRS: the name clash
  # is about these two places only.
  if [[ -f "$USER_MCP_DIR/$1/module.toml" || -f "$USER_MCP_DIR/$1/mcp.sh" ]]; then
    MCP_GIT_CLASH=yours
  elif [[ -f "$SCRIPT_DIR/mcp/$1/module.toml" || -f "$SCRIPT_DIR/mcp/$1/mcp.sh" ]]; then
    MCP_GIT_CLASH=shared
  fi
  if [[ "$MCP_GIT_STATE" == removed ]]; then
    mcp_git_origin "$1"
    return 0
  fi
  mcp_git_source_read "$1" || rc=$?
  if (( rc == 3 )); then
    return 3
  elif (( rc )); then
    MCP_GIT_STATE="bad source"
  elif [[ -n "$MCP_GIT_CLASH" ]]; then
    MCP_GIT_STATE="name clash"
  elif [[ -n "$MCP_GIT_CONSENT" ]]; then
    if mcp_git_has_pending "$1"; then MCP_GIT_STATE="update waits"; else MCP_GIT_STATE=installed; fi
  elif [[ -n "$MCP_GIT_HAS_LINK" ]]; then
    MCP_GIT_STATE="no consent"
  elif mcp_git_has_pending "$1"; then
    MCP_GIT_STATE="not allowed yet"
  else
    MCP_GIT_STATE="not installed"
  fi
  mcp_git_origin "$1"
}

# --- The fetch into the pending directory ----------------------------------

# The longest time of one git call, in seconds. A clone that takes longer
# is a network failure.
MCP_GIT_TIMEOUT=120
# The file descriptor of the write lock while mcp_git_sync holds it.
MCP_GIT_LOCK_FD=""

# Runs git <args...> for the modules from git, in this way:
#   - in /, with --git-dir=<git dir> (a bare repository of agentbox in
#     tmp/) or with no repository, and with no variable that names a
#     repository (GIT_DIR and the others). Thus the .git/config and the
#     hooks of the repository of the user do not apply (core.sshCommand,
#     url.*.insteadOf, core.fsmonitor). --git-dir, not -C: git then does
#     not look for a repository in the parent directories, and
#     safe.bareRepository=explicit of the user does not refuse it.
#   - with no hooks, no fsmonitor, no submodules, no LFS and no replace
#     objects.
#   - with the check of the objects: transfer.fsckObjects and
#     fetch.fsckObjects.
#   - in a new session (setsid), with no controlling terminal, and with
#     the standard input from /dev/null (with -i: the standard input of
#     the caller, for git mktree). With no askpass program
#     (SSH_ASKPASS_REQUIRE=never, no GIT_ASKPASS, an empty core.askPass).
#     Thus ssh and git cannot ask for a passphrase, a password or a new
#     host key: they fail at once. A prompt on the terminal would stop
#     (SIGTTIN), and the terminal would keep what the user typed for the
#     next reader. A credential helper of the user still works.
#   - with a timeout (status 124). timeout stops the whole process group
#     of git, also ssh.
#   - with the write lock closed, so that a process that git leaves (an ssh
#     master connection) does not keep the lock.
# A signal stops the process group of git at once, and waits for it. Then
# the status is 130 (SIGINT), 143 (SIGTERM) or 129 (SIGHUP).
# git reads the global config of the user (ssh keys, insteadOf). agentbox
# does not set GIT_ALLOW_PROTOCOL. agentbox makes no work tree, so no
# filter of the git config runs: the files come from git cat-file blob.
mcp_git_cmd() {  # [-i] <git dir or ""> <git args...>
  local input=/dev/null
  local -a at=()
  if [[ "$1" == -i ]]; then
    input=/dev/stdin
    shift
  fi
  [[ -z "$1" ]] || at=("--git-dir=$1")
  shift
  (
    cd / || exit 1
    [[ -z "$MCP_GIT_LOCK_FD" ]] || exec {MCP_GIT_LOCK_FD}>&-
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
          GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_SHALLOW_FILE GIT_GRAFT_FILE \
          GIT_REPLACE_REF_BASE GIT_QUARANTINE_PATH GIT_PREFIX GIT_ASKPASS SSH_ASKPASS
    export GIT_TERMINAL_PROMPT=0 GIT_LFS_SKIP_SMUDGE=1 GIT_NO_REPLACE_OBJECTS=1 SSH_ASKPASS_REQUIRE=never
    pid=""
    before="${!:-}"
    # Stops the process group of git (setsid makes it: its id is the pid),
    # waits for it, and exits with <status>. A signal can come after the
    # start of git and before pid=$!: then $! has the pid.
    mcp_git_cmd_stop() {  # <status>
      local p="$pid"
      [[ -n "$p" || "${!:-}" == "$before" ]] || p="$!"
      if [[ -n "$p" ]]; then
        kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null
        wait "$p" 2>/dev/null
      fi
      exit "$1"
    }
    trap 'mcp_git_cmd_stop 130' INT
    trap 'mcp_git_cmd_stop 143' TERM
    trap 'mcp_git_cmd_stop 129' HUP
    # In the background, so that the trap runs at once: bash runs a trap
    # in "wait", but only after a command in the foreground ends.
    setsid -w timeout -k 5 "$MCP_GIT_TIMEOUT" git ${at[@]+"${at[@]}"} \
      -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.askPass= \
      -c transfer.fsckObjects=true -c fetch.fsckObjects=true \
      -c submodule.recurse=false -c fetch.recurseSubmodules=false "$@" <&3 3<&- &
    pid=$!
    rc=0
    wait "$pid" || rc=$?
    # Only the traps above give 129, 130 or 143. The same status from git
    # itself (129: a usage error) is a normal failure.
    ! mcp_git_signal_status "$rc" || rc=128
    exit "$rc"
  ) 3< "$input"
}

# The entry <name> of the git tree <tree> in the repository <repo>: prints
# "<mode> <type> <id>". Status 1: <tree> has no such entry.
mcp_git_entry() {  # <repo> <tree> <name>
  local line
  while IFS= read -r -d '' line; do
    if [[ "${line#*$'\t'}" == "$3" ]]; then
      printf '%s\n' "${line%%$'\t'*}"
      return 0
    fi
  done < <(mcp_git_cmd "$1" ls-tree -z "$2")
  return 1
}

# The check of the tree (spec "The check of the tree"). <list> is the
# output of "git ls-tree -r -t -z <tree>". Status 1 refuses the tree:
# MCP_GIT_WHY is the reason, and MCP_GIT_BAD_PATH is the path of the entry in
# <tree>. It refuses:
#   - a name ".", ".." or "", in each part of a path;
#   - the names ".git", "HEAD", "commondir" and "gitdir", in each letter
#     case;
#   - two entries with one path;
#   - a symbolic link, a submodule, and each mode other than 100644,
#     100755 and 040000.
# ls-tree shows an odd file mode (100664) as 100644. Thus the check also
# makes each tree again from its entries (git mktree), and refuses a tree
# that does not get its own id. Then MCP_GIT_BAD_PATH is the path of that
# tree, and MCP_GIT_WHY starts with "in": the entry is not known.
# MCP_GIT_HAS_TOML is 1 when <tree> has the file module.toml.
mcp_git_tree_check() {  # <repo> <tree> <list>
  # The letter case of ASCII only, the same in each locale.
  local LC_ALL=C
  local line meta mode id path part rest t i
  local -A seen=()
  local -a trees=("$2") tree_paths=("")
  MCP_GIT_WHY=""; MCP_GIT_BAD_PATH=""; MCP_GIT_HAS_TOML=""
  while IFS= read -r -d '' line; do
    path="${line#*$'\t'}"
    meta="${line%%$'\t'*}"
    mode="${meta%% *}"
    id="${meta##* }"
    MCP_GIT_BAD_PATH="$path"
    rest="$path/"
    while [[ -n "$rest" ]]; do
      part="${rest%%/*}"
      rest="${rest#*/}"
      case "$part" in
        "") MCP_GIT_WHY="an empty name"; return 1 ;;
        .|..) MCP_GIT_WHY="the name '$part'"; return 1 ;;
      esac
      case "${part,,}" in
        .git|head|commondir|gitdir) MCP_GIT_WHY="the name '$part', which git uses"; return 1 ;;
      esac
    done
    if [[ -n "${seen[$path]+x}" ]]; then
      MCP_GIT_WHY="two entries with one path"
      return 1
    fi
    seen[$path]=1
    case "$mode" in
      100644|100755) [[ "$path" != module.toml ]] || MCP_GIT_HAS_TOML=1 ;;
      040000) trees+=("$id"); tree_paths+=("$path") ;;
      120000) MCP_GIT_WHY="a symbolic link"; return 1 ;;
      160000) MCP_GIT_WHY="a submodule"; return 1 ;;
      *) MCP_GIT_WHY="the file mode $mode"; return 1 ;;
    esac
  done < "$3"
  for i in "${!trees[@]}"; do
    t="$(mcp_git_cmd "$1" ls-tree -z "${trees[i]}" | mcp_git_cmd -i "$1" mktree -z 2>/dev/null)" || t=""
    if [[ "$t" != "${trees[i]}" ]]; then
      MCP_GIT_WHY="in the directory: an entry with an odd file mode or order"
      MCP_GIT_BAD_PATH="${tree_paths[i]}"
      return 1
    fi
  done
  MCP_GIT_BAD_PATH=""
}

# Fetches module <name> into its pending directory, and writes the
# pending record (mcp_git_fetch). It works in the directory <tmp>, which
# the caller removes.
mcp_git_fetch_in() {  # <name> <tmp>
  local name="$1" tmp="$2" repo="$2/repo" ref="$MCP_GIT_REF" sub="$MCP_GIT_SUBDIR" url err rc=0
  local commit="" tree path="" part entry at why line meta mode id pend rec format
  local -a parts=()
  mcp_shown_into url "$MCP_GIT_URL"
  echo "agentbox: MCP module '$name': git clone $url" >&2
  mcp_git_cmd "" clone --bare --quiet --template= -- "$MCP_GIT_URL" "$repo" 2> "$tmp/err" || rc=$?
  # A signal stops the fetch, and the caller stops the start.
  ! mcp_git_signal_status "$rc" || exit "$rc"
  if (( rc )); then
    err="$(grep -m1 '^error: ' "$tmp/err")" || err="$(grep -v '^ *$' "$tmp/err" | tail -n1)" || err=""
    mcp_shown_into err "$err" 200 || err+="..."
    if grep -q 'fsck error' "$tmp/err"; then
      ab_warn "$url: the check of the git objects refused the repository ($err); agentbox does not install module '$name'"
    elif (( rc == 124 || rc == 137 )); then
      ab_warn "the clone of $url took longer than $MCP_GIT_TIMEOUT seconds: module '$name' stays as it is"
    else
      # No network, no access, or a URL with no repository: the git error
      # tells which.
      ab_warn "git cannot clone $url${err:+ ($err)}: module '$name' stays as it is"
      if [[ "$MCP_GIT_URL" != https://* ]]; then
        ab_warn "agentbox runs git with no terminal: an ssh key with a passphrase must be in an ssh agent (ssh-add)," \
                "and a new host must be in ~/.ssh/known_hosts (ssh to it one time)"
      fi
    fi
    return 1
  fi
  # A SHA-256 repository clones with no error.
  format="$(mcp_git_cmd "$repo" rev-parse --show-object-format 2>/dev/null)" || format=""
  if [[ "$format" != sha1 ]]; then
    if [[ "$format" == sha256 ]]; then
      ab_warn "$url: the repository uses SHA-256 object ids; agentbox supports only SHA-1 repositories (module '$name')"
    else
      ab_warn "$url: cannot read the object format of the repository: module '$name' stays as it is"
    fi
    return 1
  fi
  # The commit: the default branch, or the ref as a branch, a tag or a
  # commit. A full commit id is the commit itself, not a branch with that
  # name. A commit that no branch or tag has comes with a second fetch, if
  # the remote gives it.
  if [[ -z "$ref" ]]; then
    commit="$(mcp_git_cmd "$repo" rev-parse --verify --quiet 'HEAD^{commit}')" || commit=""
  elif [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    commit="$(mcp_git_cmd "$repo" rev-parse --verify --quiet "$ref^{commit}")" \
      || { mcp_git_cmd "$repo" fetch --quiet origin "$ref" 2>/dev/null \
             && commit="$(mcp_git_cmd "$repo" rev-parse --verify --quiet "$ref^{commit}")"; } \
      || { rc=$?; ! mcp_git_signal_status "$rc" || exit "$rc"; commit=""; }
  elif mcp_git_cmd "" check-ref-format "refs/heads/$ref"; then
    commit="$(mcp_git_cmd "$repo" rev-parse --verify --quiet "refs/heads/$ref^{commit}")" \
      || commit="$(mcp_git_cmd "$repo" rev-parse --verify --quiet "refs/tags/$ref^{commit}")" \
      || { [[ "$ref" =~ ^[0-9a-f]{4,39}$ ]] && commit="$(mcp_git_cmd "$repo" rev-parse --verify --quiet "$ref^{commit}")"; } \
      || commit=""
  fi
  if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
    if [[ -z "$ref" ]]; then
      ab_warn "$url: the repository has no commit: module '$name' stays as it is"
    else
      mcp_shown_into ref "$ref"
      ab_warn "$url has no branch, tag or commit '$ref': module '$name' stays as it is"
    fi
    return 1
  fi
  tree="$(mcp_git_cmd "$repo" rev-parse --verify --quiet "$commit^{tree}")" || tree=""
  # The subdir: each part is a directory, not a symbolic link.
  [[ -z "$sub" ]] || IFS=/ read -ra parts <<<"$sub"
  for part in ${parts[@]+"${parts[@]}"}; do
    path+="${path:+/}$part"
    entry="$(mcp_git_entry "$repo" "$tree" "$part")" || entry=""
    case "${entry%% *}" in
      040000) tree="${entry##* }" ;;
      120000)
        ab_warn "$url: the module has a symbolic link at $path; agentbox does not install module '$name'"
        return 1 ;;
      *)
        ab_warn "$url: the repository has no directory $path (commit ${commit:0:7}): module '$name' stays as it is"
        return 1 ;;
    esac
  done
  if ! mcp_git_tree_ok "$tree" || ! mcp_git_cmd "$repo" ls-tree -r -t -z "$tree" > "$tmp/list" 2>/dev/null; then
    ab_warn "$url: cannot read the tree of commit ${commit:0:7}: module '$name' stays as it is"
    return 1
  fi
  # The check of the tree, before agentbox shows a path or writes a file.
  if ! mcp_git_tree_check "$repo" "$tree" "$tmp/list"; then
    at="${sub:+$sub/}$MCP_GIT_BAD_PATH"
    mcp_shown_into at "${at:-/}"
    mcp_shown_into why "$MCP_GIT_WHY"
    if [[ "$why" == "in the directory: "* ]]; then
      ab_warn "$url: the module has ${why#in the directory: } in the directory $at; agentbox does not install module '$name'"
    else
      ab_warn "$url: the module has $why at $at; agentbox does not install module '$name'"
    fi
    return 1
  fi
  if [[ -z "$MCP_GIT_HAS_TOML" ]]; then
    ab_warn "$url: the module has no module.toml at ${sub:-/}; agentbox does not install module '$name'"
    return 1
  fi
  # The files from the git objects, with no filter. No .git.
  if ! mkdir -- "$tmp/files"; then
    ab_warn "cannot write in $tmp: module '$name' stays as it is"
    return 1
  fi
  while IFS= read -r -d '' line; do
    path="$tmp/files/${line#*$'\t'}"
    meta="${line%%$'\t'*}"
    mode="${meta%% *}"
    id="${meta##* }"
    case "$mode" in
      040000) mkdir -p -- "$path" ;;
      100644) mcp_git_cmd "$repo" cat-file blob "$id" > "$path" && chmod 0644 -- "$path" ;;
      100755) mcp_git_cmd "$repo" cat-file blob "$id" > "$path" && chmod 0755 -- "$path" ;;
    esac || { ab_warn "cannot write the files of module '$name' in $tmp: it stays as it is"; return 1; }
  done < "$tmp/list"
  # The pending version: the directory, then the record. A directory with
  # no record is not a pending version.
  pend="$USER_MCP_GIT_DATA/pending/$name"
  rec="$USER_MCP_GIT_DATA/records/$name.pending"
  if ! { printf '%s=%s\n' URL "$MCP_GIT_URL" REF "$ref" SUBDIR "$sub" COMMIT "$commit" TREE "$tree" > "$tmp/record" \
         && rm -f -- "$rec" && rm -rf -- "$pend" && mv -- "$tmp/files" "$pend" && mv -- "$tmp/record" "$rec"; }; then
    ab_warn "cannot write the pending version of module '$name' in $USER_MCP_GIT_DATA: it stays as it is"
    return 1
  fi
}

# 0 if <status> is the status after a signal: 129 (SIGHUP), 130 (SIGINT)
# or 143 (SIGTERM). Only the signal traps give these: mcp_git_cmd changes
# the same status from git itself (129 for a usage error) into 128.
mcp_git_signal_status() {  # <status>
  (( $1 == 129 || $1 == 130 || $1 == 143 ))
}

# Fetches module <name> from its source into its pending directory
# mcp.git.d/pending/<name>/, and writes the pending record. The source is
# in MCP_GIT_URL, MCP_GIT_REF and MCP_GIT_SUBDIR (mcp_git_state). Nothing
# runs from the files. The caller holds the write lock. The work is in a
# temporary directory in mcp.git.d/tmp/, which a trap removes at the end,
# also after a failure or a signal. Its path is absolute: git runs in /.
# Status 1: a failure, with a warning (no network, a refused tree,
# SHA-256). Status 129, 130 or 143: a signal stopped the fetch
# (mcp_git_signal_status).
mcp_git_fetch() {  # <name>
  local tmp
  if ! { mkdir -p -- "$USER_MCP_GIT_DATA/tmp" "$USER_MCP_GIT_DATA/pending" "$USER_MCP_GIT_DATA/records" \
         && tmp="$(mktemp -d "$USER_MCP_GIT_DATA/tmp/fetch.XXXXXX")" && tmp="$(realpath -- "$tmp")"; } 2>/dev/null; then
    ab_warn "cannot write in $USER_MCP_GIT_DATA: module '$1' stays as it is"
    return 1
  fi
  (
    trap 'rm -rf -- "$tmp"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    mcp_git_fetch_in "$1" "$tmp"
  )
}

# The sync of the modules from git at a start (spec "The start"). run.sh
# calls it after config_first_pass, before mcp_git_links_fix and mcp_init.
# Under the write lock mcp.git.d/lock, for each source file: a module in
# the state "not installed" goes into its pending directory
# (mcp_git_fetch). It does nothing at agentbox login (AB_LOGIN=1). A
# failure gives a warning, and the start goes on: the status is 0.
#
# A signal during a fetch stops the start: SIGINT (Ctrl-C) with status
# 130, SIGTERM with 143, SIGHUP with 129. Each fetch runs in the background
# in its own process group (set -m), and the sync waits for it. Thus the
# trap of the sync runs at once, also when only the main process gets the
# signal, and it sends the signal to the whole fetch. The sync waits until
# the fetch removed its temporary directory, then it closes the lock and
# exits. No fetch goes on after the start.
# The job is a background process group of the terminal. Thus it ignores
# SIGTTOU (with "stty tostop", its first message would stop it), and its
# standard input is /dev/null (a read would stop it with SIGTTIN). Its
# own traps make it wait for the subshell of mcp_git_fetch, which removes
# the temporary directory.
mcp_git_sync() {
  local f name rc job="" signal=""
  local -a names=()
  [[ "${AB_LOGIN:-}" != 1 ]] || return 0
  for f in "$USER_MCP_SOURCES_DIR"/*.toml; do
    [[ -f "$f" ]] || continue
    name="${f##*/}"
    names+=("${name%.toml}")
  done
  (( ${#names[@]} )) || return 0
  if ! { mkdir -p -- "$USER_MCP_GIT_DATA" && exec {MCP_GIT_LOCK_FD}>> "$USER_MCP_GIT_DATA/lock"; } 2>/dev/null; then
    MCP_GIT_LOCK_FD=""
    ab_warn "cannot open $USER_MCP_GIT_DATA/lock: the modules from git stay as they are"
    return 0
  fi
  rc=0
  flock -n -E 75 "$MCP_GIT_LOCK_FD" || rc=$?
  if (( rc )); then
    # 75: another process holds the lock. Else flock failed: try again
    # with no message, and the second flock gives the warning.
    (( rc != 75 )) || echo "agentbox: another agentbox process holds the lock $USER_MCP_GIT_DATA/lock: agentbox waits for it" >&2
    if ! flock "$MCP_GIT_LOCK_FD"; then
      exec {MCP_GIT_LOCK_FD}>&-
      MCP_GIT_LOCK_FD=""
      ab_warn "cannot lock $USER_MCP_GIT_DATA/lock: the modules from git stay as they are"
      return 0
    fi
  fi
  # Each user of tmp/ holds the write lock. Thus what is in tmp/ now is
  # left from a stop.
  find "$USER_MCP_GIT_DATA/tmp" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
  trap 'signal=130; [[ -z "$job" ]] || kill -INT -- "-$job" 2>/dev/null' INT
  trap 'signal=143; [[ -z "$job" ]] || kill -TERM -- "-$job" 2>/dev/null' TERM
  trap 'signal=129; [[ -z "$job" ]] || kill -HUP -- "-$job" 2>/dev/null' HUP
  for name in "${names[@]}"; do
    [[ -z "$signal" ]] || break
    mcp_git_state "$name" || continue
    [[ "$MCP_GIT_STATE" == "not installed" ]] || continue
    set -m
    { trap '' TTOU; trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP; mcp_git_fetch "$name"; } < /dev/null &
    job=$!
    set +m
    # A signal before job=$! did not reach the fetch.
    [[ -z "$signal" ]] || kill -TERM -- "-$job" 2>/dev/null
    rc=0
    wait "$job" || rc=$?
    # A trap ends the wait at once: wait again, until the fetch ends.
    while kill -0 "$job" 2>/dev/null; do
      rc=0
      wait "$job" || rc=$?
    done
    job=""
    ! mcp_git_signal_status "$rc" || signal="${signal:-$rc}"
  done
  trap - INT TERM HUP
  exec {MCP_GIT_LOCK_FD}>&-
  MCP_GIT_LOCK_FD=""
  if [[ -n "$signal" ]]; then
    echo "agentbox: stopped" >&2
    exit "$signal"
  fi
  return 0
}
