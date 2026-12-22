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
# This file holds the read side of the sources and the versions. The other
# code asks it the state of a name (mcp_git_state), the version directory
# of a name (mcp_git_link), and if a version has a valid consent
# (mcp_git_consent_ok). The start calls mcp_git_sync. The sync runs in Go
# (internal/gitsource, agentbox internal git-sync). It removes what a stop
# left, and each module whose source file is gone. It installs again a
# version whose files are gone. It fetches a module that is not installed,
# whose source changed, or that has a new version (the update check), into
# its pending directory. At a terminal it shows the consent screen or the
# update screen (internal/gitsource/screen.go). A yes installs the version
# that the screen showed. Then the start holds the use lock
# (mcp_git_use_hold) until mcp_write_configs ends.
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
#   mcp.git.d/records/<name>.skip             MODULE, URL, SUBDIR, TREE, COMMIT:
#                                         you skipped this pending version
#   mcp.git.d/tmp/                        the temporary directories
#   mcp.git.d/lock                        the write lock (flock, exclusive)
#   mcp.git.d/use.lock                    the use lock (flock): a start holds
#                                         it shared while it uses a version
#   mcp.git.d/screen/<name>.lock          the screen lock (flock): one start
#                                         shows the consent screen of <name>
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
# space fails too. mcp_git_values_check refuses a user part of an https://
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
# MCP_GIT_REASON gives the reason, with the file and the line.
mcp_git_source_read() {  # <name>
  local f="$USER_MCP_SOURCES_DIR/$1.toml" rc=0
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
  if (( rc )); then
    # Read again for the message, the first error only (as
    # mcp_load_manifest does).
    MCP_GIT_REASON="$(toml_load mcp-module-source "$f" v 2>&1 >/dev/null | head -1)" || true
    MCP_GIT_REASON="${MCP_GIT_REASON#error: }"
    return 2
  fi
  local u="${l[url]:-0}" r="${l[ref]:-0}" at="${l[subdir]:-0}"
  mcp_git_values_check "${v[url]}" "${v[ref]:-}" "${v[subdir]:-}" "$f:${u%% *}: url" \
    "$f:${r%% *}: ref" "$f:${at%% *}: subdir"
}

# Checks the values <url>, <ref> and <subdir> of a source (spec "The
# source file"). <at url>, <at ref> and <at subdir> start the messages.
# Status 0 sets MCP_GIT_URL, MCP_GIT_REF and MCP_GIT_SUBDIR (the normal
# form of git_source_subdir). Status 2: a value fails a rule, and
# MCP_GIT_REASON gives the reason. The message does not show a user part
# or a password of the URL.
mcp_git_values_check() {  # <url> <ref> <subdir> <at url> <at ref> <at subdir>
  MCP_GIT_URL="$1"
  MCP_GIT_REF="$2"
  MCP_GIT_SUBDIR=""
  MCP_GIT_REASON=""
  # A user part in an https:// or http:// URL: GitHub and others take a
  # token as the user name, so agentbox refuses each user part there (a
  # credential helper gives the user name). The message does not show it.
  if [[ "$MCP_GIT_URL" =~ ^[Hh][Tt][Tt][Pp][Ss]?://[^/@]*@ ]]; then
    MCP_GIT_REASON="$4: the URL has a user name, a password or a token before '@': agentbox does not keep secrets in a source file; remove the part before '@', and use a git credential helper"
    MCP_GIT_URL=""
    return 2
  fi
  # A password or a token in the URL, in each other form (also
  # user:password@host:path, which the URL rule refuses): the message does
  # not show it. A ":" before the "@" of the part before the path.
  if [[ "$MCP_GIT_URL" =~ ^[A-Za-z][A-Za-z0-9+.-]*://[^/@]*:[^/@]*@ || "$MCP_GIT_URL" =~ ^[^/@:]*:[^/@]*@ ]]; then
    MCP_GIT_REASON="$4: the URL has a password or a token (user:password@): agentbox does not keep secrets in a source file; use a git credential helper or an ssh key"
    MCP_GIT_URL=""
    return 2
  fi
  # The TOML reader refuses each control character in a source file, also
  # as an escape (\t, \u0001). This check is a second guard.
  if [[ "$MCP_GIT_URL" == *[[:cntrl:]]* ]] || ! mcp_git_url_ok "$MCP_GIT_URL"; then
    MCP_GIT_REASON="$4: '$MCP_GIT_URL' is not a URL that agentbox accepts: use https://, ssh:// or user@host:path"
    return 2
  fi
  if [[ "$MCP_GIT_REF" == -* ]]; then
    MCP_GIT_REASON="$5: '$MCP_GIT_REF' must not start with '-'"
    return 2
  fi
  if ! MCP_GIT_SUBDIR="$(git_source_subdir "$3" "$6" 2>&1)"; then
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
# when the link changes. Before it (agentbox uninstall), mcp_git_link
# reads the link each time.
MCP_GIT_FIXED=""
declare -gA MCP_GIT_AT=()

# Reads the link mcp.git/<name> from disk. Status 1: there is no link.
# Status 0: MCP_GIT_LINK_TREE is the tree of the link, or empty when the
# link does not have the exact form ../mcp.git.d/versions/<name>.<tree>.
mcp_git_link_tree() {  # <name>
  local link="$USER_MCP_GIT_DIR/$1" t
  MCP_GIT_LINK_TREE=""
  [[ -L "$link" || -e "$link" ]] || return 1
  t="$(readlink -- "$link" 2>/dev/null)" || return 0
  [[ "$t" == "../mcp.git.d/versions/$1".* ]] || return 0
  t="${t#"../mcp.git.d/versions/$1".}"
  ! mcp_git_tree_ok "$t" || MCP_GIT_LINK_TREE="$t"
}

# Reads the link of module <name> from disk into MCP_GIT_LINK_DIR (see
# mcp_git_link).
mcp_git_link_read() {  # <name>
  local t
  MCP_GIT_LINK_DIR=""
  mcp_git_link_tree "$1" || return 1
  [[ -n "$MCP_GIT_LINK_TREE" ]] || return 0
  t="$USER_MCP_GIT_DATA/versions/$1.$MCP_GIT_LINK_TREE"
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
  mcp_git_link "$1" && [[ -n "$MCP_GIT_LINK_DIR" && "$MCP_GIT_LINK_DIR" == "$2" ]] || return 1
  mcp_git_pair_ok "$1" "${2##*/"$1".}"
}

# 0 if the records of tree <tree> of module <name> give a consent:
#   - the install record and the consent record exist;
#   - the consent record has the name and the tree;
#   - its URL and SUBDIR are the ones of the install record.
mcp_git_pair_ok() {  # <name> <tree>
  local -A c=() i=()
  mcp_git_record "$USER_MCP_GIT_DATA/records/$1.$2.consent" c \
    && mcp_git_record "$USER_MCP_GIT_DATA/records/$1.$2.install" i || return 1
  [[ "${c[MODULE]-}" == "$1" && "${c[TREE]-}" == "$2" \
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
# the pending directory. A skip record alone is not data of a module, as
# in Sync.oldData (internal/gitsource/menu.go).
mcp_git_has_data() {  # <name>
  local f
  [[ -L "$USER_MCP_GIT_DIR/$1" || -e "$USER_MCP_GIT_DIR/$1" || -e "$USER_MCP_GIT_DATA/pending/$1" ]] && return 0
  for f in "$USER_MCP_GIT_DATA/records/$1".*; do
    [[ -e "$f" && "$f" != "$USER_MCP_GIT_DATA/records/$1.skip" ]] && return 0
  done
  return 1
}

# The state of name <name> as a module from git (the state table of the
# spec). Status 1: <name> is not a module from git: it has no source file
# and no data on disk. Status 0 sets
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
  if (( rc )); then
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

# --- The locks ---------------------------------------------------------------

# The use lock mcp.git.d/use.lock (spec M2). A start holds it shared from
# the read of the links (mcp_git_links_fix) until mcp_write_configs ends.
# That is the last read of a manifest before the session. A version
# directory goes only under the use lock exclusive, with no wait (the sync
# in Go, internal/gitsource). A helper process holds the shared lock, not
# the main process. A program that the start starts and that stays (conmon) gets
# the open files of the main process. With the lock, it would keep the
# lock with no end. (The pause process of rootless podman closes each
# file from fd 3 up, so it keeps no lock.) The pid of the helper:
MCP_GIT_USE_PID=""

# Takes the use lock shared, for this start. The helper process keeps it
# until mcp_git_use_release, or until the main process ends. It ignores
# Ctrl-C: the start can go on after Ctrl-C. Nothing to do when there is no
# mcp.git.d/: then no module from git is installed. Nothing to do at
# agentbox login (AB_LOGIN=1): the login reads no version directory.
mcp_git_use_hold() {
  local fd line=""
  [[ -z "$MCP_GIT_USE_PID" && -d "$USER_MCP_GIT_DATA" && "${AB_LOGIN:-}" != 1 ]] || return 0
  exec {fd}< <(
    exec 2>/dev/null < /dev/null
    trap '' INT HUP
    # The loop waits with read on an empty pipe and not with sleep. A child
    # that forks while the lock is open can keep the lock after this
    # process ends.
    exec {pipe}<> <(:)
    exec {lock}>> "$USER_MCP_GIT_DATA/use.lock" && flock -s "$lock" || exit 1
    echo held
    exec > /dev/null
    while kill -0 "$$"; do read -r -t 1 -u "$pipe" _ || :; done
  )
  MCP_GIT_USE_PID=$!
  read -r line <&"$fd" || line=""
  exec {fd}<&-
  if [[ "$line" != held ]]; then
    MCP_GIT_USE_PID=""
    ab_warn "cannot lock $USER_MCP_GIT_DATA/use.lock: another start can remove a version of a module from git that this start uses"
  fi
  return 0
}

# Releases the use lock of this start (mcp_git_use_hold).
mcp_git_use_release() {
  [[ -n "$MCP_GIT_USE_PID" ]] || return 0
  kill -TERM "$MCP_GIT_USE_PID" 2>/dev/null || true
  wait "$MCP_GIT_USE_PID" 2>/dev/null || true
  MCP_GIT_USE_PID=""
}

# --- The removal (design 9) --------------------------------------------------

# 0 if the source file of module <name> is surely gone. Then agentbox can
# read the directory of the source files, or the directory does not exist.
# Also, the path does not exist in any form. A dangling link gives 1, and
# so does a directory that agentbox cannot read. Then no removal runs.
mcp_git_source_gone() {  # <name>
  local dir="$USER_MCP_SOURCES_DIR" src="$USER_MCP_SOURCES_DIR/$1.toml"
  if [[ -e "$dir" || -L "$dir" ]]; then
    [[ -d "$dir" && -r "$dir" && -x "$dir" ]] || return 1
  fi
  [[ ! -e "$src" && ! -L "$src" ]]
}

# The names of the removal that gave their warning at this start (see
# mcp_init_git, lib/mcp.sh).
declare -gA MCP_GIT_REMOVED=()

# --- The sync ----------------------------------------------------------------

# The sync of the modules from git at a start (spec "The start"). run.sh
# calls it after config_first_pass, before mcp_git_use_hold,
# mcp_git_links_fix and mcp_init. With "now" (a manual run of
# check-updates.sh), the update check runs for each module with an
# https:// URL and no ref. The sync does nothing at agentbox login
# (AB_LOGIN=1). The work runs in Go (mcp_git_go): the fetch, the pending
# versions, the skip records, the cleanup, the removal and the install. A
# failure gives a warning, and the start goes on: the status is 0. A signal
# stops the start: SIGINT (Ctrl-C) with status 130, SIGTERM with 143,
# SIGHUP with 129.
mcp_git_sync() {  # [now]
  [[ "${AB_LOGIN:-}" != 1 ]] || return 0
  # No source file, no temporary file of the item "g" of agentbox setup
  # (internal/gitsource, Sync.Add) and no data: nothing to do, and no
  # process. The directory part of the glob is quoted: "[" and "*" in
  # AB_HOME are no pattern.
  local f found=""
  for f in "$USER_MCP_SOURCES_DIR"/*.toml "$USER_MCP_SOURCES_DIR"/.add-*; do
    if [[ -e "$f" || -L "$f" ]]; then found=1; break; fi
  done
  [[ -n "$found" || -e "$USER_MCP_GIT_DIR" || -L "$USER_MCP_GIT_DIR" || -e "$USER_MCP_GIT_DATA" ]] || return 0
  mcp_git_go "${1:-sync}"
}

# Runs "agentbox internal git-sync <mode>" (internal/gitsource),
# and waits for it. Its arguments are the paths of this agentbox, and the
# environment gives the settings of the start: AB_MCP, AB_CHECK_UPDATES,
# AB_UPDATE_EVERY, AB_UPGRADE and AB_WARNINGS_FILE. The names of the
# modules that the sync removed go into MCP_GIT_REMOVED.
#
# The command runs in the background, so that the traps here run at once.
# Thus a SIGTERM or a SIGHUP to this process only goes to the command too. The
# command gets the standard input of the caller for the consent screen.
# A command in the background starts with SIGINT ignored, and it takes
# the signals only after its start. Thus a trap sends the signal again
# each 0.2 seconds, until the command ends. After a signal, this function
# writes "agentbox: stopped" and exits with the status of the signal.
mcp_git_go() {  # <mode>
  local rc=0 pid="" in="" removed name sig="" signame=""
  local -a cmd=()
  internal_binary || return 0
  if ! removed="$(mktemp 2>/dev/null)"; then
    ab_warn "cannot make a temporary file: the modules from git stay as they are"
    return 0
  fi
  # With no standard input (<&-), the command gets /dev/null.
  { exec {in}<&0; } 2>/dev/null || in=""
  cmd=(env AB_MCP="${AB_MCP:-}" AB_CHECK_UPDATES="${AB_CHECK_UPDATES:-}" AB_UPDATE_EVERY="${AB_UPDATE_EVERY:-}"
       AB_UPGRADE="${AB_UPGRADE:-}" AB_WARNINGS_FILE="${AB_WARNINGS_FILE:-}"
       "$AGENTBOX_BINARY" internal git-sync "$SCRIPT_DIR" "$AB_HOME_DIR" "$removed" "$@")
  # The first signal counts. The traps are set before the start.
  trap '[[ -n "$sig" ]] || { sig=130; signame=INT; }; [[ -z "$pid" ]] || kill -INT "$pid" 2>/dev/null' INT
  trap '[[ -n "$sig" ]] || { sig=143; signame=TERM; }; [[ -z "$pid" ]] || kill -TERM "$pid" 2>/dev/null' TERM
  trap '[[ -n "$sig" ]] || { sig=129; signame=HUP; }; [[ -z "$pid" ]] || kill -HUP "$pid" 2>/dev/null' HUP
  if [[ -n "$in" ]]; then
    "${cmd[@]}" <&"$in" &
  else
    "${cmd[@]}" < /dev/null &
  fi
  pid=$!
  [[ -z "$in" ]] || exec {in}<&-
  # A trap ends the wait at once: wait again, until the command ends. The
  # last wait gives its status. After a signal, send it again: the command
  # can be still at its start. A second signal has no effect in it.
  while kill -0 "$pid" 2>/dev/null; do
    if [[ -n "$signame" ]]; then
      kill -"$signame" "$pid" 2>/dev/null || true
      sleep 0.2
    else
      wait "$pid" 2>/dev/null || true
    fi
  done
  wait "$pid" 2>/dev/null || rc=$?
  trap - INT TERM HUP
  while IFS= read -r name; do
    [[ ! "$name" =~ $AB_NAME_RE ]] || MCP_GIT_REMOVED[$name]=1
  done < "$removed"
  rm -f -- "$removed"
  # The status of the command, or of the first signal here.
  if (( rc == 129 || rc == 130 || rc == 143 )); then
    sig="$rc"
  fi
  if [[ -n "$sig" ]]; then
    echo "agentbox: stopped" >&2
    exit "$sig"
  fi
  return 0
}
