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
  # A control character from the keyboard, in the item of agentbox setup.
  # The TOML reader refuses each control character in a source file, also
  # as an escape (\t, \u0001).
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
# when the link changes. Before it (agentbox setup, uninstall), mcp_git_link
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
# in mcp_git_old_data.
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

# --- The item "Add a module from git" and the skip ---------------------------

# 0 if the item "Add a module from git" of agentbox setup can add a source
# file for module <name>. Status 2: a rule refuses the name, and
# MCP_GIT_REASON gives the reason. These rules refuse a name:
#   - the name rule of a module from git (mcp_git_name_ok), and "git";
#   - a source file of that name;
#   - a shared module (also context7) or a module in mcp.local/;
#   - data of an earlier module from git with that name (the state
#     "removed", mcp_git_old_data). Its records could install the earlier
#     version again. The next start removes the data (the sync). A
#     skip record alone does not refuse the name: mcp_git_add removes it.
mcp_git_add_name_ok() {  # <name>
  local src="$USER_MCP_SOURCES_DIR/$1.toml" more=""
  MCP_GIT_REASON=""
  if [[ "$1" == git ]]; then
    MCP_GIT_REASON="the name 'git' is not allowed for a module"
  elif ! mcp_git_name_ok "$1"; then
    MCP_GIT_REASON="the name '$1' must have only a-z, 0-9 and single '-' characters, with no '-' at the end"
  elif [[ -e "$src" || -L "$src" ]]; then
    MCP_GIT_REASON="the source file $src exists already"
  elif [[ "$1" == context7 || -e "$SCRIPT_DIR/mcp/$1" || -L "$SCRIPT_DIR/mcp/$1" ]]; then
    MCP_GIT_REASON="'$1' is the name of a shared module of agentbox"
  elif [[ -e "$USER_MCP_DIR/$1" || -L "$USER_MCP_DIR/$1" ]]; then
    MCP_GIT_REASON="'$1' is the name of your module in $USER_MCP_DIR"
  elif mcp_git_old_data "$1"; then
    (( ${#MCP_GIT_OLD[@]} <= 2 )) || more=" and $(( ${#MCP_GIT_OLD[@]} - 2 )) more"
    MCP_GIT_REASON="the data of an earlier module from git '$1' is still in $AB_HOME_DIR: ${MCP_GIT_OLD[*]:0:2}$more."
    if mcp_git_source_gone "$1"; then
      MCP_GIT_REASON+=" The next start of agentbox removes it. Then you can use the name, or use another name now."
    else
      MCP_GIT_REASON+=" agentbox cannot read $USER_MCP_SOURCES_DIR, so no start removes it. Use another name."
    fi
  fi
  [[ -z "$MCP_GIT_REASON" ]] || return 2
}

# 0 if data of an earlier module from git <name> is on disk: the link, the
# pending directory, a version directory, or a record other than the skip
# record. MCP_GIT_OLD gets their paths in AB_HOME.
mcp_git_old_data() {  # <name>
  local f d="$USER_MCP_GIT_DATA"
  MCP_GIT_OLD=()
  for f in "$USER_MCP_GIT_DIR/$1" "$d/pending/$1" "$d/versions/$1".* "$d/records/$1".*; do
    [[ ( -e "$f" || -L "$f" ) && "$f" != "$d/records/$1.skip" ]] && MCP_GIT_OLD+=("${f#"$AB_HOME_DIR/"}")
  done
  (( ${#MCP_GIT_OLD[@]} ))
}

# Writes the source file of module <name> with <url> and <subdir>, for
# the item "Add a module from git" of agentbox setup. The item has no ref.
# The checks come first: the name (mcp_git_add_name_ok) and the values
# (mcp_git_values_check). The work runs under the write lock: the sync
# removes the temporary files .add-* that a stop left. A skip record of an
# earlier module of that name goes. The file comes in one step (ln), and
# never replaces a file. The TOML reader of the start reads it before that
# step. Status 0: the file is there. Status 2: a rule refuses a value.
# Status 1: agentbox cannot write the file. With status 1 and 2, nothing is
# written, and MCP_GIT_REASON gives the reason.
mcp_git_add() {  # <name> <url> <subdir>
  local name="$1" dir="$USER_MCP_SOURCES_DIR" url rc=0
  mcp_git_add_name_ok "$name" || return 2
  mcp_git_values_check "$2" "" "$3" url ref subdir || return 2
  if ! mcp_git_lock; then
    MCP_GIT_REASON="cannot lock $USER_MCP_GIT_DATA/lock"
    return 1
  fi
  # Again under the lock: a start can write data of the name.
  if ! mcp_git_add_name_ok "$name"; then
    mcp_git_unlock
    return 2
  fi
  if ! rm -f -- "$USER_MCP_GIT_DATA/records/$name.skip" 2>/dev/null; then
    mcp_git_unlock
    MCP_GIT_REASON="cannot remove $USER_MCP_GIT_DATA/records/$name.skip"
    return 1
  fi
  # A TOML basic string. The normal form of the subdir has only
  # A-Z, a-z, 0-9, ".", "_", "/" and "-".
  url="${MCP_GIT_URL//\\/\\\\}"
  url="${url//\"/\\\"}"
  MCP_GIT_REASON="$(
    tmp=""
    trap 'rm -f -- "$tmp"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if ! { mkdir -p -- "$dir" && tmp="$(mktemp "$dir/.add-$name.XXXXXX")" \
           && printf '%s\n' "# The source of MCP module $name, from agentbox setup." "url = \"$url\"" \
                ${MCP_GIT_SUBDIR:+"subdir = \"$MCP_GIT_SUBDIR\""} > "$tmp"; } 2>/dev/null; then
      echo "cannot write in $dir"
      exit 1
    fi
    rc=0
    declare -A v=()
    toml_load mcp-module-source "$tmp" v >/dev/null 2>&1 || rc=$?
    if (( rc )); then
      # The reason of the reader, with no path: for example a format
      # character (U+202E), or a byte that is not UTF-8.
      err="$(toml_load mcp-module-source "$tmp" v 2>&1 >/dev/null | head -1)" || true
      err="${err#error: }"
      err="${err#"$tmp":}"
      err="${err#*: }"
      err="${err#\'url\': }"
      echo "url: the TOML reader refuses the value: ${err:-it must be UTF-8 text with no control character}"
      exit 2
    fi
    if ! ln -- "$tmp" "$dir/$name.toml" 2>/dev/null; then
      if [[ -e "$dir/$name.toml" || -L "$dir/$name.toml" ]]; then
        echo "the source file $dir/$name.toml exists already"
        exit 2
      fi
      echo "cannot write $dir/$name.toml"
      exit 1
    fi
  )" || rc=$?
  mcp_git_unlock
  (( ! rc )) || MCP_GIT_REASON="${MCP_GIT_REASON:-cannot write $dir/$name.toml}"
  return "$rc"
}

# 0 if you skipped the pending version of module <name> (the quiet no).
# The skip record records/<name>.skip has the TREE, the URL and the
# SUBDIR of the pending record. Then no start shows the screen of that
# version. The items of agentbox setup still show it.
mcp_git_skipped() {  # <name>
  local -A skip=() pend=()
  mcp_git_has_pending "$1" \
    && mcp_git_record "$USER_MCP_GIT_DATA/records/$1.skip" skip \
    && mcp_git_record "$USER_MCP_GIT_DATA/records/$1.pending" pend || return 1
  mcp_git_tree_ok "${skip[TREE]-}" && [[ "${skip[TREE]}" == "${pend[TREE]-}" \
    && "${skip[URL]-}" == "${pend[URL]-}" && "${skip[SUBDIR]-}" == "${pend[SUBDIR]-}" ]]
}

# --- The locks ---------------------------------------------------------------

# The file descriptor of the write lock while mcp_git_add holds it.
MCP_GIT_LOCK_FD=""

# Takes the write lock mcp.git.d/lock (MCP_GIT_LOCK_FD), and waits while
# another process holds it. Nothing to do when this process holds it
# already. Status 1: no lock, with a warning. mcp_git_add uses it. The sync
# in Go takes the same lock with flock(2) (internal/gitsource).
mcp_git_lock() {
  local rc=0 tries=0
  [[ -z "$MCP_GIT_LOCK_FD" ]] || return 0
  if ! { mkdir -p -- "$USER_MCP_GIT_DATA" && exec {MCP_GIT_LOCK_FD}>> "$USER_MCP_GIT_DATA/lock"; } 2>/dev/null; then
    MCP_GIT_LOCK_FD=""
    ab_warn "cannot open $USER_MCP_GIT_DATA/lock: the modules from git stay as they are"
    return 1
  fi
  flock -n -E 75 "$MCP_GIT_LOCK_FD" || rc=$?
  (( rc != 75 )) || echo "agentbox: another agentbox process holds the lock $USER_MCP_GIT_DATA/lock: agentbox waits for it" >&2
  # 75: another process holds the lock. Else flock failed: try one more
  # time with no message, and then give the warning.
  while (( rc )) && (( rc == 75 || tries++ < 1 )); do
    rc=0
    flock -w 1 -E 75 "$MCP_GIT_LOCK_FD" || rc=$?
  done
  (( rc )) || return 0
  mcp_git_unlock
  ab_warn "cannot lock $USER_MCP_GIT_DATA/lock: the modules from git stay as they are"
  return 1
}

# Releases the write lock: closes MCP_GIT_LOCK_FD.
mcp_git_unlock() {
  [[ -z "$MCP_GIT_LOCK_FD" ]] || exec {MCP_GIT_LOCK_FD}>&-
  MCP_GIT_LOCK_FD=""
}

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
  # No source file, no temporary file of mcp_git_add and no data: nothing
  # to do, and no process. The directory part of the glob is quoted: "["
  # and "*" in AB_HOME are no pattern.
  local f found=""
  for f in "$USER_MCP_SOURCES_DIR"/*.toml "$USER_MCP_SOURCES_DIR"/.add-*; do
    if [[ -e "$f" || -L "$f" ]]; then found=1; break; fi
  done
  [[ -n "$found" || -e "$USER_MCP_GIT_DIR" || -L "$USER_MCP_GIT_DIR" || -e "$USER_MCP_GIT_DATA" ]] || return 0
  mcp_git_go "${1:-sync}"
}

# The items "Install and allow", "Allow this module" and "Allow the update"
# of agentbox setup (lib/setup.sh) for module <name>. They run the sync of
# this module in Go, in the mode of the menu. The consent screen shows also
# when the input is not a terminal: you run agentbox setup yourself, and
# piped input is for your own scripts. The standard error must be a
# terminal: the screen goes there. agentbox setup holds no use lock. A
# signal stops agentbox setup with the status 130, 143 or 129, as at a
# start.
mcp_git_allow() {  # <name>
  mcp_git_go allow "$1"
}

# Runs "agentbox internal git-sync <mode> [name]" (internal/gitsource),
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
mcp_git_go() {  # <mode> [name]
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
