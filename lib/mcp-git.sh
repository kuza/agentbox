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
# (mcp_git_consent_ok). Nothing installs a module from git yet.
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
# space fails too.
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
