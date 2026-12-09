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
# (mcp_git_consent_ok). The start calls mcp_git_sync. The sync removes
# what a stop left (mcp_git_cleanup), and each module whose source file
# is gone (mcp_git_remove). It installs again a version whose
# files are gone. It fetches a module that is not installed, whose source
# changed, or that has a new version (the update check, mcp_git_check_due),
# into its pending directory. At a terminal it shows the
# consent screen or the update screen (mcp_git_consent). A yes installs
# the version that the screen showed (mcp_git_install). Then the start
# holds the use lock (mcp_git_use_hold) until mcp_write_configs ends.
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
# MCP_GIT_REASON gives the reason, with the file and the line. 3: no
# Python 3.11 (MCP_GIT_REASON names the file).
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

# --- The item "Add a module from git" and the skip ---------------------------

# 0 if the item "Add a module from git" of agentbox setup can add a source
# file for module <name>. Status 2: a rule refuses the name, and
# MCP_GIT_REASON gives the reason. These rules refuse a name:
#   - the name rule of a module from git (mcp_git_name_ok), and "git";
#   - a source file of that name;
#   - a shared module (also context7) or a module in mcp.local/;
#   - data of an earlier module from git with that name (the state
#     "removed", mcp_git_old_data). Its records could install the earlier
#     version again. The next start removes the data (mcp_git_remove). A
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
    if (( rc == 3 )); then
      echo "agentbox needs Python 3.11 or newer to read a source file"
      exit 2
    elif (( rc )); then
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

# In a manual run of check-updates.sh (MCP_GIT_NOW), one line for the
# skipped version of module <name>: you look for updates there. A start
# says nothing.
mcp_git_skip_note() {  # <name>
  local c
  local -A r=()
  [[ -n "${MCP_GIT_NOW:-}" ]] || return 0
  mcp_git_record "$USER_MCP_GIT_DATA/records/$1.pending" r || return 0
  c="${r[COMMIT]-}"
  [[ "$c" =~ ^[0-9a-f]{40}$ ]] || c=""
  if mcp_git_link_tree "$1" && [[ -n "$MCP_GIT_LINK_TREE" ]] && mcp_git_pair_ok "$1" "$MCP_GIT_LINK_TREE"; then
    echo "agentbox: MCP module '$1': you skipped its update${c:+ to commit ${c:0:7}}. Run agentbox setup to allow it." >&2
  else
    echo "agentbox: MCP module '$1': you skipped its version${c:+ at commit ${c:0:7}}. Run agentbox setup to allow it." >&2
  fi
}

# Writes the skip record of module <name> (mcp_git_skipped): the answer
# "s" at the consent prompt or the update prompt. <tree>, <commit>, <url>
# and <subdir> are the values that the screen showed. The caller holds the
# write lock. The record goes when its tree is no longer the pending
# version (mcp_git_cleanup), and at the install. Status 1: the pending version
# changed, or the record cannot be written, with a warning.
mcp_git_skip() {  # <name> <tree> <commit> <url> <subdir>
  local d="$USER_MCP_GIT_DATA" tmp=""
  local -A r=()
  if ! mcp_git_has_pending "$1" || ! mcp_git_record "$d/records/$1.pending" r \
     || [[ "${r[TREE]-}" != "$2" || "${r[COMMIT]-}" != "$3" || "${r[URL]-}" != "$4" || "${r[SUBDIR]-}" != "$5" ]]; then
    ab_warn "the pending version of module '$1' changed; look at it again"
    return 1
  fi
  if ! { mkdir -p -- "$d/tmp" && tmp="$(mktemp "$d/tmp/skip.XXXXXX")" \
         && printf '%s=%s\n' MODULE "$1" URL "${r[URL]-}" SUBDIR "${r[SUBDIR]-}" TREE "$2" COMMIT "$3" > "$tmp" \
         && mv -f -T -- "$tmp" "$d/records/$1.skip"; } 2>/dev/null; then
    [[ -z "$tmp" ]] || rm -f -- "$tmp"
    ab_warn "cannot write $d/records/$1.skip: the next start asks again for module '$1'"
    return 1
  fi
}

# --- The fetch into the pending directory ----------------------------------

# The longest time of one git call, in seconds. A clone that takes longer
# is a network failure.
MCP_GIT_TIMEOUT=120
# The file descriptor of the write lock while mcp_git_sync holds it.
MCP_GIT_LOCK_FD=""
# The file descriptor of the screen lock while mcp_git_consent holds it.
MCP_GIT_SCREEN_FD=""
# The status of a signal that the sync got (130 SIGINT, 143 SIGTERM, 129
# SIGHUP), else empty. The traps of the sync set it (mcp_git_traps). The
# consent prompt and the install look at it, and stop where they can.
MCP_GIT_SIGNAL=""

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
    [[ -z "$MCP_GIT_SCREEN_FD" ]] || exec {MCP_GIT_SCREEN_FD}>&-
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
# the caller removes. With <commit>, it fetches that commit in place of
# MCP_GIT_REF, and the record keeps MCP_GIT_REF. With "update", the module
# has an installed version with a valid consent (mcp_git_same_tree).
# "check" is the update check: "update", and first a clone of the head
# only, with no file contents (--depth=1 --filter=blob:none). It reads
# only the commit and the tree of the subdir. The same tree changes only
# the records. Another tree comes with a full clone of that commit,
# through the tree check.
mcp_git_fetch_in() {  # <name> <tmp> [commit] [update|check]
  local name="$1" tmp="$2" repo="$2/repo" ref="${3:-$MCP_GIT_REF}" sub="$MCP_GIT_SUBDIR" url err rc=0
  local commit="" tree path="" part entry at why line meta mode id pend rec format
  local -a parts=() filter=()
  mcp_shown_into url "$MCP_GIT_URL"
  if [[ "${4:-}" == check ]]; then
    filter=(--depth=1 --filter=blob:none)
    echo "agentbox: MCP module '$name': agentbox looks for a new version at $url" >&2
  else
    echo "agentbox: MCP module '$name': git clone $url" >&2
  fi
  mcp_git_cmd "" clone --bare --quiet --template= ${filter[@]+"${filter[@]}"} -- "$MCP_GIT_URL" "$repo" 2> "$tmp/err" || rc=$?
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
  if [[ "${4:-}" == check ]] && mcp_git_tree_ok "$tree"; then
    # The tree of a version on disk had the tree check already.
    if ! mcp_git_same_tree "$name" "$tmp" "$commit" "$tree" update; then
      ab_warn "cannot write the records of module '$name' in $USER_MCP_GIT_DATA: it stays as it is"
      return 1
    fi
    [[ -z "$MCP_GIT_SAME" ]] || return 0
    echo "agentbox: MCP module '$name': commit ${commit:0:7} is a new version" >&2
    rm -rf -- "$repo" "$tmp/err"
    mcp_git_fetch_in "$name" "$tmp" "$commit" update
    return
  fi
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
  if ! mcp_git_same_tree "$name" "$tmp" "$commit" "$tree" "${4:-}"; then
    ab_warn "cannot write the records of module '$name' in $USER_MCP_GIT_DATA: it stays as it is"
    return 1
  fi
  [[ -z "$MCP_GIT_SAME" ]] || return 0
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
  if ! { printf '%s=%s\n' URL "$MCP_GIT_URL" REF "$MCP_GIT_REF" SUBDIR "$sub" COMMIT "$commit" TREE "$tree" > "$tmp/record" \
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

# The same tree (spec "The same tree"): the fetch of module <name> gave
# <commit> with the tree <tree>. The source is in MCP_GIT_URL, MCP_GIT_REF
# and MCP_GIT_SUBDIR. A version can have that tree and the same URL and
# SUBDIR, with a consent or as a pending version. Then the files are on
# disk already, and
# MCP_GIT_SAME is 1, and only the records change:
#   - With "update": the tree of the installed version. The new COMMIT and
#     REF go into its install record, and the new COMMIT into its consent
#     record. agentbox asks nothing. A pending version goes: the source
#     names the installed version.
#   - The tree of the waiting pending version: the new COMMIT and REF go
#     into the pending record. The pending directory stays.
# Else MCP_GIT_SAME is empty, and nothing changes. The records are written
# in <tmp> first. Status 1: a record cannot be written.
mcp_git_same_tree() {  # <name> <tmp> <commit> <tree> [update]
  local name="$1" tmp="$2" commit="$3" tree="$4" d="$USER_MCP_GIT_DATA" inst quiet=1
  local -A o=()
  MCP_GIT_SAME=""
  inst="$d/records/$name.$tree.install"
  if [[ -n "${5:-}" ]] && mcp_git_link_tree "$name" && [[ "$MCP_GIT_LINK_TREE" == "$tree" ]] \
     && mcp_git_pair_ok "$name" "$tree" && mcp_git_record "$inst" o \
     && [[ "${o[URL]-}" == "$MCP_GIT_URL" && "${o[SUBDIR]-}" == "$MCP_GIT_SUBDIR" ]]; then
    MCP_GIT_SAME=1
    # No message when nothing changes: the update check finds the
    # installed commit again, and no pending version waits.
    [[ "${o[COMMIT]-}" == "$commit" && "${o[REF]-}" == "$MCP_GIT_REF" ]] \
      && [[ ! -e "$d/records/$name.pending" && ! -e "$d/pending/$name" ]] || quiet=""
    printf '%s=%s\n' URL "$MCP_GIT_URL" REF "$MCP_GIT_REF" SUBDIR "$MCP_GIT_SUBDIR" COMMIT "$commit" TREE "$tree" \
      > "$tmp/install" || return 1
    printf '%s=%s\n' MODULE "$name" URL "$MCP_GIT_URL" SUBDIR "$MCP_GIT_SUBDIR" TREE "$tree" COMMIT "$commit" \
      > "$tmp/consent" || return 1
    mv -f -- "$tmp/install" "$inst" && mv -f -- "$tmp/consent" "$d/records/$name.$tree.consent" \
      && rm -f -- "$d/records/$name.pending" && rm -rf -- "${d:?}/pending/$name" || return 1
    [[ -n "$quiet" ]] \
      || echo "agentbox: MCP module '$name': commit ${commit:0:7} has the files of the installed version; agentbox records it and asks nothing" >&2
  elif mcp_git_has_pending "$name" && [[ ! -L "$d/pending/$name" ]] && mcp_git_record "$d/records/$name.pending" o \
       && [[ "${o[TREE]-}" == "$tree" && "${o[URL]-}" == "$MCP_GIT_URL" && "${o[SUBDIR]-}" == "$MCP_GIT_SUBDIR" ]]; then
    MCP_GIT_SAME=1
    printf '%s=%s\n' URL "$MCP_GIT_URL" REF "$MCP_GIT_REF" SUBDIR "$MCP_GIT_SUBDIR" COMMIT "$commit" TREE "$tree" \
      > "$tmp/record" && mv -f -- "$tmp/record" "$d/records/$name.pending" || return 1
  fi
  return 0
}

# Fetches module <name> from its source into its pending directory
# mcp.git.d/pending/<name>/, and writes the pending record. The source is
# in MCP_GIT_URL, MCP_GIT_REF and MCP_GIT_SUBDIR (mcp_git_state). With
# <commit>, it fetches that commit (the install again). Nothing
# runs from the files. The caller holds the write lock. The work is in a
# temporary directory in mcp.git.d/tmp/, which a trap removes at the end,
# also after a failure or a signal. Its path is absolute: git runs in /.
# With "update", the same tree as the installed version changes only the
# records (mcp_git_same_tree). "check" is the update check
# (mcp_git_fetch_in). Status 1: a failure, with a warning (no network, a
# refused tree, SHA-256). Status 129, 130 or 143: a signal stopped the
# fetch (mcp_git_signal_status).
mcp_git_fetch() {  # <name> [commit] [update|check]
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
    mcp_git_fetch_in "$1" "$tmp" "${2:-}" "${3:-}"
  )
}

# --- The consent screen and the install --------------------------------------

# Loads the declared view of the pending version of module <name>:
# mcp_load --declared, with MCP_DIRS of the pending directory only. No code
# of the module runs. Status 0: the view is complete. Status 1: no view,
# with a warning. Status 2 of mcp_load means that the manifest fails a
# check, for example a literal one-label .domain. Then agentbox refuses the
# module: the pending version goes, and the next start fetches again. For
# each other failure (no Python, no module.toml), the pending version
# stays. After a signal (MCP_GIT_SIGNAL), the load can fail with status 2
# too: then there is no warning, and the pending version stays. The caller
# holds the write lock.
mcp_git_pending_load() {  # <name>
  local rc=0 url why
  local -a MCP_DIRS=("$USER_MCP_GIT_DATA/pending")
  local -A r=()
  mcp_load "$1" --declared || rc=$?
  (( rc )) || return 0
  [[ -z "${MCP_GIT_SIGNAL:-}" ]] || return 1
  MCP_GIT_ASKED=1
  mcp_git_record "$USER_MCP_GIT_DATA/records/$1.pending" r || true
  mcp_shown_into url "${r[URL]-}" 200 || url+="..."
  mcp_shown_into why "$MCP_PROBLEM" 400 || why+="..."
  if (( rc != 2 )); then
    ab_warn "cannot read the pending version of module '$1' ($why): it waits"
    return 1
  fi
  ab_warn "$url: the manifest of module '$1' fails a check ($why); agentbox does not install module '$1'"
  rm -f -- "$USER_MCP_GIT_DATA/records/$1.pending"
  rm -rf -- "${USER_MCP_GIT_DATA:?}/pending/$1"
  return 1
}

# The visible form of each <text> (mcp_shown_into, at most <max>
# characters, and "..." after a cut), joined with a space, into the
# variable t of the caller. "none" if there is no <text>.
mcp_git_shown_list() {  # <max> <text>...
  local u max="$1"
  local -a list=()
  shift
  for u in "$@"; do
    mcp_shown_into u "$u" "$max" || u+="..."
    list+=("$u")
  done
  t="${list[*]:-none}"
}

# The egress host <i> of the declared view, with its warnings, as the
# screens show it, into the variable t of the caller. The variable n of the
# caller gets the warnings only, or nothing.
mcp_git_egress_line() {  # <i>
  local h w u
  local -a marks=()
  mcp_shown_into h "${MCP_DECL_EGRESS[$1]}" 200 || h+="..."
  if [[ -n "${MCP_DECL_EGRESS_FROM[$1]}" ]]; then
    marks+=("from setting ${MCP_DECL_EGRESS_FROM[$1]// /, }: the value of the setting gives the host and the port")
  fi
  for w in ${MCP_DECL_EGRESS_WARN[$1]}; do
    case "$w" in
      domain) u="${h#.}"; marks+=("allows each host under ${u%%:*}") ;;
      ip) marks+=("an IP address") ;;
      port) marks+=("port ${h##*:}, not 443") ;;
    esac
  done
  t="$h"
  n=""
  if (( ${#marks[@]} )); then
    printf -v u '%s; ' "${marks[@]}"
    n="${u%; }"
    t+=": $n"
  fi
}

# The declared view (mcp_load --declared) as items for the summary of the
# update screen, into the array <items>. The items are "server <name>:
# <url>", "egress host <host>", "secret <name>" and "image <name>". The
# text is raw: the screen makes it visible. <notes> gets the warnings of
# each egress host (mcp_git_egress_line), by the item.
mcp_git_view_items() {  # <items> <notes>
  local -n _mvi_out="$1" _mvi_notes="$2"
  local i x t n
  _mvi_out=()
  _mvi_notes=()
  for i in "${!MCP_DECL_SERVER_NAME[@]}"; do
    x="server ${MCP_DECL_SERVER_NAME[i]}: ${MCP_DECL_SERVER_URL[i]}"
    [[ -z "${MCP_DECL_SERVER_FOR_EACH[i]}" ]] || x+=" (one server for each item of ${MCP_DECL_SERVER_FOR_EACH[i]})"
    [[ -z "${MCP_DECL_SERVER_CALLER[i]}" ]] || x+=" (with a caller token)"
    _mvi_out+=("$x")
  done
  for i in "${!MCP_DECL_EGRESS[@]}"; do
    x="egress host ${MCP_DECL_EGRESS[i]}"
    _mvi_out+=("$x")
    mcp_git_egress_line "$i"
    _mvi_notes[$x]="$n"
  done
  for x in ${MCP_DECL_SECRETS[@]+"${MCP_DECL_SECRETS[@]}"} ${MCP_OWN_SECRETS[@]+"${MCP_OWN_SECRETS[@]}"}; do
    _mvi_out+=("secret $x")
  done
  for x in ${MCP_IMAGES[@]+"${MCP_IMAGES[@]}"}; do
    _mvi_out+=("image $x")
  done
}

# The origin of a record (the associative array <record>) as the screens
# show it, into the variable t of the caller. The origin has the URL, the
# short commit and the directory.
mcp_git_record_origin() {  # <record>
  local -n _mro_r="$1"
  local sub commit="${_mro_r[COMMIT]-}"
  mcp_shown_into t "${_mro_r[URL]-}" 200 || t+="..."
  mcp_shown_into sub "${_mro_r[SUBDIR]-}" 200 || sub+="..."
  [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]] || t+=", commit ${commit:0:7}"
  t+="${sub:+, directory $sub}"
}

# Prints <line>... to stderr. The lines are in their visible form
# already. If they need more rows of the terminal than it has, a pager
# shows them. A long line needs more than one row: the terminal wraps it.
# The pager is less with these options:
#   - -X: the text stays on the terminal after the pager ends.
#   - -K: Ctrl-C ends the pager. The trap of the sync also gets Ctrl-C, so
#     the start stops (status 130).
#   - -P: the prompt of less says how to end it (q).
# The pager gets no -R. Each LESS* variable of the environment goes, and
# the code sets only LESSSECURE, the lesskey files (/dev/null) and
# LESSHISTFILE. LESSSECURE stops the commands of less that run a program.
# The pager runs in the background, and the start waits for it. Thus a
# signal (MCP_GIT_SIGNAL) ends it at once.
mcp_git_pager() {  # <line>...
  local rows="" cols="" pid x need=2
  read -r rows cols < <(stty size 2>/dev/null) || rows=""
  if [[ "$rows" =~ ^[1-9][0-9]*$ && "$cols" =~ ^[1-9][0-9]*$ ]]; then
    for x in "$@"; do
      (( need += ${#x} > cols ? (${#x} + cols - 1) / cols : 1 ))
    done
  fi
  if [[ ! "$rows" =~ ^[1-9][0-9]*$ ]] || (( need <= rows )) || ! command -v less >/dev/null; then
    (( ! $# )) || printf '%s\n' "$@" >&2
    return 0
  fi
  (
    for x in $(compgen -A export -X '!LESS*'); do unset "$x"; done
    export LESSSECURE=1 LESSKEY=/dev/null LESSKEY_SYSTEM=/dev/null LESSKEYIN=/dev/null \
           LESSKEYIN_SYSTEM=/dev/null LESSHISTFILE=-
    exec less -K -X '-Psagentbox -- press q to end this screen, then answer the question'
  ) < <(printf '%s\n' "$@") >&2 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    wait "$pid" 2>/dev/null || true
    [[ -z "${MCP_GIT_SIGNAL:-}" ]] || kill -TERM "$pid" 2>/dev/null || true
  done
}

# Prints the update screen of module <name> to stderr (design 7). These
# are the arguments:
#   - <old>: the directory of the installed version;
#   - <installed>: its install record;
#   - <record>: the record of the pending version;
#   - <old items>: the declared view of the installed version
#     (mcp_git_view_items).
# The view of the pending version comes from mcp_git_pending_load. The
# screen shows:
#   - the full change of module.toml (diff -u), with no colors, each line
#     whole and in its visible form;
#   - the two origins;
#   - the summary: the servers, egress hosts, secrets and images that the
#     update adds (+) or removes (-);
#   - the code, the pending directory and a command to read the change of
#     the files;
#   - the warning that a session that runs loses the servers of the module.
# If the screen needs more rows than the terminal has, a pager shows it
# (mcp_git_pager).
mcp_git_update_screen() {  # <name> <old> <installed> <record> <old items>
  local name="$1" old="$2" t x rc=0 out pend a b code
  local -n _mus_i="$3" _mus_r="$4" _mus_old="$5"
  local -a new=() scr=() changes=()
  local -A notes=() seen=()
  pend="$USER_MCP_GIT_DATA/pending/$name"
  mcp_git_view_items new notes
  scr+=("agentbox: an update of MCP module '$name' from git asks for your consent.")
  out="$(LC_ALL=C diff -u --label installed/module.toml --label update/module.toml \
           -- "$old/module.toml" "$pend/module.toml" 2>/dev/null)" || rc=$?
  if (( rc == 0 )); then
    scr+=("  module.toml:  no change")
  elif (( rc == 1 )); then
    scr+=("  the full change of module.toml:")
    while IFS= read -r x; do
      mcp_shown_into t "$x"
      scr+=("    $t")
    done <<<"$out"
  else
    scr+=("  module.toml:  diff cannot compare the two files")
  fi
  mcp_git_record_origin _mus_i
  scr+=("  installed:    $t")
  mcp_git_record_origin _mus_r
  scr+=("  update:       $t")
  for x in ${_mus_old[@]+"${_mus_old[@]}"}; do seen[$x]=old; done
  for x in ${new[@]+"${new[@]}"}; do
    if [[ -n "${seen[$x]+x}" ]]; then
      seen[$x]=both
    else
      mcp_shown_into t "$x" 300 || t+="..."
      changes+=("    + $t${notes[$x]:+: ${notes[$x]}}")
    fi
  done
  for x in ${_mus_old[@]+"${_mus_old[@]}"}; do
    [[ "${seen[$x]}" == old ]] || continue
    mcp_shown_into t "$x" 300 || t+="..."
    changes+=("    - $t")
  done
  if (( ${#changes[@]} )); then
    scr+=("  what the update adds (+) and removes (-):" "${changes[@]}")
  else
    scr+=("  what the update adds and removes: no server, egress host, secret or image")
  fi
  if [[ -n "$MCP_HAS_CODE" ]]; then
    code="runs code on the host (mcp.sh), with your rights"
    [[ -f "$old/mcp.sh" ]] || code+=" (new)"
    scr+=("  code:         $code")
  else
    scr+=("  code:         none (no mcp.sh)")
  fi
  printf -v a '%q' "$old"
  printf -v b '%q' "$pend"
  scr+=("  files:        $b"
        "  read the change of the files first: diff -ru $a $b | cat -v"
        "agentbox: a yes replaces the installed version now. A session that runs now loses the servers of module '$name' until you start that session again.")
  echo >&2
  mcp_git_pager "${scr[@]}"
}

# Prints the consent screen of module <name> to stderr: the origin text, the
# servers, the egress hosts with their warnings, the secrets, the images,
# and for a module with code, "runs code on the host" and a command to read
# the code. If another version of the module is installed (a link), the
# warning that a session that runs loses the servers of the module. The
# view comes from mcp_git_pending_load, the origin from the pending record
# in the associative array <record>. Each text from the module goes
# through the rule of terminal text (mcp_shown_into). The names of the
# settings come from the manifest unit, which checked them.
mcp_git_consent_screen() {  # <name> <record>
  local -n _mcs_r="$2"
  local name="$1" dir t u n i line sub commit
  dir="$USER_MCP_GIT_DATA/pending/$name"
  mcp_shown_into t "${_mcs_r[URL]-}" 200 || t+="..."
  commit="${_mcs_r[COMMIT]-}"
  mcp_shown_into sub "${_mcs_r[SUBDIR]-}" 200 || sub+="..."
  {
    echo
    echo "agentbox: MCP module '$name' from git asks for your consent:"
    echo "  origin:       $t, commit ${commit:0:7}${sub:+, directory $sub}"
    if [[ -n "$MCP_DESCRIPTION" ]]; then
      mcp_shown_into t "$MCP_DESCRIPTION" 200 || t+="..."
      echo "  description:  $t"
    fi
    echo "  servers:"
    for i in "${!MCP_DECL_SERVER_NAME[@]}"; do
      mcp_shown_into t "${MCP_DECL_SERVER_NAME[i]}" 100 || t+="..."
      mcp_shown_into u "${MCP_DECL_SERVER_URL[i]}" 200 || u+="..."
      line="    $t: $u"
      [[ -z "${MCP_DECL_SERVER_FOR_EACH[i]}" ]] || line+=" (one server for each item of ${MCP_DECL_SERVER_FOR_EACH[i]})"
      [[ -z "${MCP_DECL_SERVER_CALLER[i]}" ]] || line+=" (with a caller token)"
      echo "$line"
    done
    if (( ${#MCP_DECL_EGRESS[@]} )); then
      echo "  egress hosts:"
    else
      echo "  egress hosts: none"
    fi
    for i in "${!MCP_DECL_EGRESS[@]}"; do
      mcp_git_egress_line "$i"
      echo "    $t"
    done
    mcp_git_shown_list 100 ${MCP_DECL_SECRETS[@]+"${MCP_DECL_SECRETS[@]}"}
    echo "  secrets:      $t"
    if (( ${#MCP_OWN_SECRETS[@]} )); then
      mcp_git_shown_list 100 "${MCP_OWN_SECRETS[@]}"
      echo "  own secrets:  $t (the code of the module makes them)"
    fi
    mcp_git_shown_list 200 ${MCP_IMAGES[@]+"${MCP_IMAGES[@]}"}
    echo "  images:       $t"
    printf -v t '%q' "$dir"
    if [[ -n "$MCP_HAS_CODE" ]]; then
      echo "  code:         runs code on the host (mcp.sh), with your rights. Read it first: cat -v $t/mcp.sh"
    else
      echo "  code:         none (no mcp.sh)"
    fi
    echo "  files:        $t"
    if [[ -L "$USER_MCP_GIT_DIR/$name" ]]; then
      echo "agentbox: a yes replaces the installed version now. A session that runs now loses the servers of module '$name' until you start that session again."
    fi
  } >&2
}

# Removes what the terminal has in its input now, so that a line that you
# typed before a question cannot answer it. Nothing to do when the input is
# not a terminal: piped input to agentbox setup holds the answer already.
mcp_git_flush_input() {
  local _x
  [[ -t 0 ]] || return 0
  while IFS= read -r -s -t 0.05 -n 4096 _x; do :; done
  return 0
}

# The consent screen of the pending version of module <name>
# (mcp_git_consent_screen), and the prompt "allow module '<name>'?
# [y/N/s]".
# A yes installs the version that the screen showed (mcp_git_install). A
# no, Enter, the end of the input or a signal (MCP_GIT_SIGNAL) leave the
# pending version. The traps of the sync only set MCP_GIT_SIGNAL, and
# bash then goes on with the read. Thus the read waits at most one second
# at a time, and then it looks at MCP_GIT_SIGNAL. The caller holds the
# write lock and can ask (mcp_git_can_ask). The lock is free during the
# screen and the prompt (spec M3), so that other starts do not wait for
# the answer.
# Only one start shows the screen of a module: the screen lock
# mcp.git.d/screen/<name>.lock, with no wait. If another start holds it,
# this start shows no screen, and the module waits.
# The tree and the commit of the screen stay in memory. After the yes, the
# install takes the lock again and compares them with the pending record.
# The answer "s" skips this version (mcp_git_skip): the quiet no. Then
# no start shows the screen of this version again, and a start gives no
# "update waits" warning for it. The start warning of a module that is
# left out ("it is not allowed yet") stays. A new version asks again. The
# items of agentbox setup show the screen also after a skip. In the state
# "no consent", no start shows a screen, so the prompt has no "s".
# Status 0: the module is installed. Status 1: no install. With each
# status, the write lock can be free (mcp_git_lock takes it again).
mcp_git_consent() {  # <name>
  local rc=0
  # The quiet no: you skipped this version. Only the items of agentbox
  # setup show its screen.
  if [[ -z "${MCP_GIT_MENU:-}" ]] && mcp_git_skipped "$1"; then
    mcp_git_skip_note "$1"
    return 1
  fi
  mkdir -p -- "$USER_MCP_GIT_DATA/screen" 2>/dev/null
  if ! { exec {MCP_GIT_SCREEN_FD}>> "$USER_MCP_GIT_DATA/screen/$1.lock"; } 2>/dev/null; then
    MCP_GIT_SCREEN_FD=""
    MCP_GIT_ASKED=1
    ab_warn "cannot open $USER_MCP_GIT_DATA/screen/$1.lock: module '$1' waits for your consent"
    return 1
  fi
  if flock -n "$MCP_GIT_SCREEN_FD"; then
    mcp_git_consent_ask "$1" || rc=$?
  else
    MCP_GIT_ASKED=1
    echo "agentbox: MCP module '$1': another start shows its consent screen now; the module waits" >&2
    rc=1
  fi
  exec {MCP_GIT_SCREEN_FD}>&-
  MCP_GIT_SCREEN_FD=""
  return "$rc"
}

# The declared view of the installed version of module <name> (the link
# in mcp.git/) as items (mcp_git_view_items). Status 1: mcp_load fails.
mcp_git_installed_items() {  # <name> <items> <notes>
  local -a MCP_DIRS=("$USER_MCP_GIT_DIR")
  mcp_load "$1" --declared >/dev/null 2>&1 || return 1
  mcp_git_view_items "$2" "$3"
}

# The work of mcp_git_consent, under the screen lock. A module with an
# installed version with a valid consent is in the state "update waits".
# It gets the update screen (mcp_git_update_screen) and the prompt "allow
# the update of module '<name>'? [y/N/s]". Else the consent screen.
mcp_git_consent_ask() {  # <name>
  local name="$1" reply="" part rc tree commit old="" why prompt hint="" choices="y/N/s"
  local -a items=()
  local -A r=() inst=() notes=()
  mcp_git_record "$USER_MCP_GIT_DATA/records/$name.pending" r || return 1
  tree="${r[TREE]-}"
  commit="${r[COMMIT]-}"
  mcp_git_tree_ok "$tree" && [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || return 1
  # The link on disk, not the links of this start (mcp_git_links_fix).
  if mcp_git_link_tree "$name" && [[ -n "$MCP_GIT_LINK_TREE" ]] \
     && [[ -d "$USER_MCP_GIT_DATA/versions/$name.$MCP_GIT_LINK_TREE" && ! -L "$USER_MCP_GIT_DATA/versions/$name.$MCP_GIT_LINK_TREE" ]] \
     && mcp_git_pair_ok "$name" "$MCP_GIT_LINK_TREE" \
     && mcp_git_record "$USER_MCP_GIT_DATA/records/$name.$MCP_GIT_LINK_TREE.install" inst; then
    old="$USER_MCP_GIT_DATA/versions/$name.$MCP_GIT_LINK_TREE"
    # The declared view of the installed version, for the summary. If it
    # fails (a later agentbox can have stricter rules), the summary
    # shows each item of the update as added.
    mcp_git_installed_items "$name" items notes || why="agentbox cannot read the manifest of the installed version"
    [[ -z "${MCP_GIT_SIGNAL:-}" ]] || return 1
  elif [[ -L "$USER_MCP_GIT_DIR/$name" || -e "$USER_MCP_GIT_DIR/$name" ]]; then
    # The state "no consent": no start shows its screen, so a skip would
    # have no effect.
    choices="y/N"
  fi
  mcp_git_pending_load "$name" || return 1
  mcp_git_unlock
  MCP_GIT_ASKED=1
  if [[ -n "$old" ]]; then
    mcp_git_update_screen "$name" "$old" inst r items
    [[ -z "${why:-}" ]] || echo "agentbox: $why: the summary shows each item of the update as added" >&2
    prompt="agentbox: allow the update of module '$name'? [$choices] "
  else
    mcp_git_consent_screen "$name" r
    prompt="agentbox: allow module '$name'? [$choices] "
  fi
  [[ "$choices" != y/N/s ]] \
    || echo "agentbox: s skips this version: no start asks again until a new version comes." >&2
  mcp_git_flush_input
  # Not read -p: it shows the prompt only when the input is a terminal.
  printf '%s' "$prompt" >&2
  while [[ -z "${MCP_GIT_SIGNAL:-}" ]]; do
    part=""
    rc=0
    IFS= read -r -t 1 part || rc=$?
    reply+="$part"
    # Status above 128: the time ran out, read again. Else a line, or the
    # end of the input.
    (( rc > 128 )) || break
  done
  if [[ -n "${MCP_GIT_SIGNAL:-}" ]]; then
    echo >&2
    return 1
  fi
  # In agentbox setup, the item of the module stays in the menu.
  [[ -n "${MCP_GIT_MENU:-}" ]] || hint=": run agentbox setup to allow it"
  if [[ "$reply" == [sS] && "$choices" == y/N/s ]]; then
    # The quiet no. Only the exact answer: "sure" is a no. The pending
    # version stays, and the skip record names its tree.
    mcp_git_lock && mcp_git_skip "$name" "$tree" "$commit" "${r[URL]-}" "${r[SUBDIR]-}" || return 1
    if [[ -n "${MCP_GIT_MENU:-}" ]]; then
      hint="Its item stays in the menu."
    else
      hint="Run agentbox setup to allow it."
    fi
    if [[ -n "$old" ]]; then
      echo "agentbox: you skipped the update of MCP module '$name' to commit ${commit:0:7}. No start asks again until a new version comes. $hint The installed version stays in use." >&2
    else
      echo "agentbox: you skipped MCP module '$name' at commit ${commit:0:7}. No start asks again until a new version comes. $hint" >&2
    fi
    return 1
  elif [[ "$reply" != [yY]* && -n "$old" ]]; then
    echo "agentbox: the update of MCP module '$name' waits for your consent$hint; the installed version stays in use" >&2
    return 1
  elif [[ "$reply" != [yY]* ]]; then
    echo "agentbox: MCP module '$name' waits for your consent$hint" >&2
    return 1
  fi
  mcp_git_lock || return 1
  mcp_git_install "$name" "$tree" "$commit" "${r[URL]-}" "${r[SUBDIR]-}"
}

# Prints the git tree id of the directory <dir>, as git would make it from
# the files: each file with its id (git hash-object -w --no-filters), mode
# 100755 if the owner can run it (the rule of git), else 100644, and each
# directory as a tree. The objects go into the bare repository <repo>.
# Status 2: <dir> has an entry that is not a file or a directory (a
# symbolic link). Status 129, 130 or 143: a signal stopped git
# (mcp_git_signal_status). Status 1: each other failure (find, git, a
# timeout).
mcp_git_dir_tree() {  # <repo> <dir>
  local e f id mode type rc
  local -a found=() entries=()
  mapfile -d '' found < <(find "$2" -mindepth 1 -maxdepth 1 -printf '%m %y %p\0' 2>/dev/null)
  wait "$!" || return 1
  for e in ${found[@]+"${found[@]}"}; do
    mode="${e%% *}"
    e="${e#* }"
    type="${e%% *}"
    f="${e#* }"
    case "$type" in
      d)
        rc=0; id="$(mcp_git_dir_tree "$1" "$f")" || rc=$?
        (( ! rc )) || return "$rc"
        mode=040000 type=tree ;;
      f)
        rc=0; id="$(mcp_git_cmd "$1" hash-object -w --no-filters -- "$f" 2>/dev/null)" || rc=$?
        if (( rc )); then
          mcp_git_signal_status "$rc" || rc=1
          return "$rc"
        fi
        if (( 8#$mode & 8#100 )); then mode=100755; else mode=100644; fi
        type=blob ;;
      *) return 2 ;;
    esac
    entries+=("$mode $type $id"$'\t'"${f##*/}")
  done
  rc=0
  { (( ! ${#entries[@]} )) || printf '%s\0' "${entries[@]}"; } | mcp_git_cmd -i "$1" mktree -z 2>/dev/null || rc=$?
  (( rc )) || return 0
  mcp_git_signal_status "$rc" || rc=1
  return "$rc"
}

# Installs the pending version of module <name> after the yes (spec "The
# install"). <tree>, <commit>, <url> and <subdir> are the values that the
# screen showed.
# With "again", the install again of a version whose files are gone, with
# no screen. The caller holds the write lock. The steps:
#   1. The pending record still has <tree>, <commit>, <url> and <subdir>.
#   2. The files of the pending directory, with their executable bits, give
#      <tree> (mcp_git_dir_tree). Else the pending version goes.
#   A version directory of <tree> that the link does not use is left from
#   an earlier install, and the pending version replaces it. This is also
#   true when the link uses it with no consent. A start can still use it:
#   it goes only under the use lock (mcp_git_use_excl). If a start holds
#   that lock, the pending version waits.
#   3. module_remove with the owner key: what the old version runs stops.
#   4. The pending directory becomes versions/<name>.<tree>/.
#   5. The install record and the consent record of <tree>.
#   6. A new link in tmp/, renamed over mcp.git/<name>: the one commit
#      point. Before it, the old version is valid; after it, the new one.
#   7. The pending record and the skip record go. The cache index of the
#      new version.
# After a signal (MCP_GIT_SIGNAL), the install starts no new step up to
# step 4, and the pending version stays. From step 4 on, it does not look
# at the signal. But Ctrl-C goes to the whole foreground process group, so
# it can stop a command of a step (mv, ln, the Python of mcp_load). Then
# the step fails. A failure before step 4 keeps the old version, and the
# pending version stays. A failure after step 4 and before step 6 keeps
# the old version, but loses the pending version: the pending record has
# no pending directory now. The next cleanup removes the pending record
# and the new version directory, and the next start fetches the module
# again and asks again. A failure after step 6 keeps the new version.
# Status 1: no install, with a warning. After a signal, no warning.
mcp_git_install() {  # <name> <tree> <commit> <url> <subdir> [again]
  local name="$1" tree="$2" commit="$3" url="$4" sub="$5" again="${6:-}" d="$USER_MCP_GIT_DATA" pend rec vdir tmp got rc=0
  local -A r=()
  pend="$d/pending/$name"
  rec="$d/records/$name.pending"
  vdir="$d/versions/$name.$tree"
  MCP_GIT_ASKED=1
  [[ -z "${MCP_GIT_SIGNAL:-}" ]] || return 1
  if ! mcp_git_record "$rec" r || [[ "${r[TREE]-}" != "$tree" || "${r[COMMIT]-}" != "$commit" \
     || "${r[URL]-}" != "$url" || "${r[SUBDIR]-}" != "$sub" || ! -d "$pend" || -L "$pend" ]]; then
    ab_warn "the pending version of module '$name' changed; look at it again"
    return 1
  fi
  if ! { mkdir -p -- "$d/tmp" "$d/versions" "$USER_MCP_GIT_DIR" \
         && tmp="$(mktemp -d "$d/tmp/install.XXXXXX")" && tmp="$(realpath -- "$tmp")"; } 2>/dev/null; then
    ab_warn "cannot write in $d: module '$name' stays as it is"
    return 1
  fi
  # The object format of the consent: SHA-1, also when the git config of
  # the user gives another default.
  if ! mcp_git_cmd "" init --quiet --bare --template= --object-format=sha1 "$tmp/repo" >/dev/null 2>&1; then
    rm -rf -- "$tmp"
    [[ -n "${MCP_GIT_SIGNAL:-}" ]] || ab_warn "cannot make a git repository in $tmp: module '$name' stays as it is"
    return 1
  fi
  got="$(mcp_git_dir_tree "$tmp/repo" "$(realpath -- "$pend")")" || rc=$?
  # The same temporary directory holds the records and the link of steps
  # 5 and 6: after module_remove, no step makes a new one.
  rm -rf -- "$tmp/repo"
  if [[ -n "${MCP_GIT_SIGNAL:-}" ]] || mcp_git_signal_status "$rc"; then
    rm -rf -- "$tmp"
    return 1
  elif (( rc == 1 )); then
    rm -rf -- "$tmp"
    ab_warn "git cannot read the files of module '$name' in $pend: the pending version waits"
    return 1
  elif (( rc == 2 )) || [[ "$got" != "$tree" ]]; then
    rm -rf -- "$tmp"
    ab_warn "the files of module '$name' changed after you saw them; agentbox does not install them"
    rm -f -- "$rec"
    rm -rf -- "$pend"
    return 1
  fi
  mcp_git_link_read "$name" || true
  # The link uses the directory of this tree, but with no consent (the
  # state "no consent"): its files had no check. The checked files of the
  # pending version replace it.
  [[ "$MCP_GIT_LINK_DIR" != "$vdir" ]] || mcp_git_pair_ok "$name" "$tree" || MCP_GIT_LINK_DIR=""
  if [[ "$MCP_GIT_LINK_DIR" != "$vdir" && ( -e "$vdir" || -L "$vdir" ) ]]; then
    rc=0
    mcp_git_use_excl rm -rf -- "$vdir" 2>/dev/null || rc=$?
    if [[ -n "${MCP_GIT_SIGNAL:-}" ]] || (( rc )); then
      rm -rf -- "$tmp"
      if [[ -n "${MCP_GIT_SIGNAL:-}" ]]; then
        :
      elif (( rc == 75 )); then
        ab_warn "a start that runs uses an earlier copy of this version of module '$name' in $vdir: the pending version waits"
      elif (( rc == 73 )); then
        ab_warn "cannot open $d/use.lock: the pending version of module '$name' waits"
      else
        ab_warn "cannot remove $vdir: the pending version of module '$name' waits"
      fi
      return 1
    fi
  fi
  module_remove "$(mcp_owner_key "$name" git)"
  if [[ -n "${MCP_GIT_SIGNAL:-}" ]]; then
    rm -rf -- "$tmp"
    return 1
  fi
  # If the link uses the directory of this tree, the pending directory is
  # not needed.
  [[ "$MCP_GIT_LINK_DIR" != "$vdir" ]] || rm -rf -- "$pend"
  if ! { [[ ! -d "$pend" ]] || mv -T -- "$pend" "$vdir"; } \
     || ! printf '%s=%s\n' URL "${r[URL]-}" REF "${r[REF]-}" SUBDIR "${r[SUBDIR]-}" COMMIT "$commit" TREE "$tree" > "$tmp/install" \
     || ! printf '%s=%s\n' MODULE "$name" URL "${r[URL]-}" SUBDIR "${r[SUBDIR]-}" TREE "$tree" COMMIT "$commit" > "$tmp/consent" \
     || ! mv -f -- "$tmp/install" "$d/records/$name.$tree.install" \
     || ! mv -f -- "$tmp/consent" "$d/records/$name.$tree.consent" \
     || ! ln -s -- "../mcp.git.d/versions/$name.$tree" "$tmp/link" \
     || ! mv -T -f -- "$tmp/link" "$USER_MCP_GIT_DIR/$name"; then
    [[ -n "${MCP_GIT_SIGNAL:-}" ]] || ab_warn "cannot install module '$name' in $AB_HOME_DIR: the version before stays"
    rm -rf -- "$tmp"
    return 1
  fi
  rm -f -- "$rec" "$d/records/$name.skip"
  rm -rf -- "$tmp"
  local -a MCP_DIRS=("$USER_MCP_GIT_DIR")
  if { ! mcp_load "$name" --declared || ! mcp_index_save "$name"; } && [[ -z "${MCP_GIT_SIGNAL:-}" ]]; then
    ab_warn "cannot write the index of MCP module '$name': agentbox uninstall can leave its secrets"
  fi
  mcp_git_link_read "$name" || true
  mcp_git_origin "$name"
  if [[ " ${AB_MCP:-} " == *[\ ,]"$name"[\ ,]* ]]; then
    echo "agentbox: MCP module '$name' (from git, $MCP_GIT_ORIGIN) is installed${again:+ again}" >&2
  else
    echo "agentbox: MCP module '$name' (from git, $MCP_GIT_ORIGIN) is installed${again:+ again}; add it to AB_MCP to use it" >&2
  fi
}

# --- The locks, the cleanup and the install again ----------------------------

# Takes the write lock mcp.git.d/lock (MCP_GIT_LOCK_FD), and waits while
# another process holds it. While it waits, it looks at MCP_GIT_SIGNAL
# each second. Nothing to do when this process holds it already. Status 1:
# no lock, after a signal or with a warning.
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
  while (( rc )) && [[ -z "${MCP_GIT_SIGNAL:-}" ]] && (( rc == 75 || tries++ < 1 )); do
    rc=0
    flock -w 1 -E 75 "$MCP_GIT_LOCK_FD" || rc=$?
  done
  (( rc )) || return 0
  mcp_git_unlock
  [[ -n "${MCP_GIT_SIGNAL:-}" ]] || ab_warn "cannot lock $USER_MCP_GIT_DATA/lock: the modules from git stay as they are"
  return 1
}

# Releases the write lock: closes MCP_GIT_LOCK_FD.
mcp_git_unlock() {
  [[ -z "$MCP_GIT_LOCK_FD" ]] || exec {MCP_GIT_LOCK_FD}>&-
  MCP_GIT_LOCK_FD=""
}

# The use lock mcp.git.d/use.lock (spec M2). A start holds it shared from
# the read of the links (mcp_git_links_fix) until mcp_write_configs ends.
# That is the last read of a manifest before the session. A
# version directory goes only under the use lock exclusive, with no wait
# (mcp_git_use_excl). A helper process holds the shared lock, not the main
# process. A program that the start starts and that stays (conmon) gets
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
    exec {lock}>> "$USER_MCP_GIT_DATA/use.lock" && flock -s "$lock" || exit 1
    echo held
    exec > /dev/null
    # sleep does not get the lock, so the lock goes with this process.
    while kill -0 "$$"; do sleep 1 {lock}>&-; done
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

# Runs <command...> with the use lock exclusive, if no start holds the
# lock now. Status 75: a start holds it, and <command> does not run.
# Status 73: the lock file does not open, and <command> does not run. Else
# the status of <command>.
mcp_git_use_excl() {  # <command...>
  local fd rc=0
  { exec {fd}>> "$USER_MCP_GIT_DATA/use.lock"; } 2>/dev/null || return 73
  if flock -n "$fd"; then
    "$@" || rc=$?
  else
    rc=75
  fi
  exec {fd}>&-
  return "$rc"
}

# The cleanup of module <name> (spec "The install"), in the sync, under the
# write lock. A stop at each step of an install leaves one valid version.
# The cleanup removes the rest:
#   - a pending directory with no pending record, and a pending record with
#     no pending directory;
#   - a skip record whose version is no longer the pending version
#     (mcp_git_skipped);
#   - with a link of the exact form (mcp_git_link_tree): the version
#     directories and the records of each other tree;
#   - with no link: each version directory, and the records of each tree
#     that has no consent (mcp_git_pair_ok). The install again needs the
#     records with a consent.
# With a link of another form, no version directory and no record goes.
# The trees go only under the use lock exclusive, with no wait. If a start
# holds the use lock, they stay for a later start. Their records stay too:
# that start reads them again (mcp_load_again).
mcp_git_cleanup() {  # <name>
  local name="$1" d="$USER_MCP_GIT_DATA" keep="" f t
  local -a gone=()
  if [[ -d "$d/pending/$name" && ! -e "$d/records/$name.pending" ]]; then
    rm -rf -- "$d/pending/$name"
  elif [[ -f "$d/records/$name.pending" && ! -d "$d/pending/$name" ]]; then
    rm -f -- "$d/records/$name.pending"
  fi
  if [[ -e "$d/records/$name.skip" || -L "$d/records/$name.skip" ]] && ! mcp_git_skipped "$name"; then
    rm -f -- "$d/records/$name.skip"
  fi
  if mcp_git_link_tree "$name"; then
    [[ -n "$MCP_GIT_LINK_TREE" ]] || return 0
    keep="$MCP_GIT_LINK_TREE"
  fi
  for f in "$d/versions/$name".*; do
    t="${f##*/"$name".}"
    mcp_git_tree_ok "$t" && [[ "$t" != "$keep" ]] || continue
    gone+=("$f")
  done
  for f in "$d/records/$name".*.install "$d/records/$name".*.consent; do
    [[ -e "$f" || -L "$f" ]] || continue
    t="${f##*/"$name".}"
    t="${t%.*}"
    mcp_git_tree_ok "$t" && [[ "$t" != "$keep" ]] || continue
    [[ -n "$keep" ]] || ! mcp_git_pair_ok "$name" "$t" || continue
    gone+=("$f")
  done
  (( ${#gone[@]} )) || return 0
  mcp_git_use_excl rm -rf -- "${gone[@]}" 2>/dev/null || true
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

# The names that the sync removes (mcp_git_remove), one on each line. Such
# a name has data of a module from git on disk: a link in mcp.git/, a
# pending directory, a version directory or a record. Its source file is
# surely gone (mcp_git_source_gone).
mcp_git_removal_names() {
  local f n d="$USER_MCP_GIT_DATA"
  local -A seen=()
  for f in "$USER_MCP_GIT_DIR"/* "$d"/pending/* "$d"/versions/* "$d"/records/*; do
    [[ -e "$f" || -L "$f" ]] || continue
    n="${f##*/}"
    n="${n%%.*}"
    [[ -z "${seen[$n]+x}" ]] || continue
    seen[$n]=1
    mcp_git_name_ok "$n" && mcp_git_source_gone "$n" || continue
    printf '%s\n' "$n"
  done
}

# The Podman secrets of module <name> that are on this host go into
# MCP_GIT_SECRETS. The names come from its cache index (modules/git/<name>,
# also the for_each names) and from the manifest of its link. Without
# Python, only the index gives names. If podman cannot list the secrets,
# each name stays in the list.
mcp_git_removal_secrets() {  # <name>
  local f k i out listed=""
  local -a pairs=() w=() names=() MCP_DIRS=("$USER_MCP_GIT_DIR")
  MCP_GIT_SECRETS=()
  f="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/modules/git/$1"
  if [[ -f "$f" ]]; then
    # A damaged file (status 1) gives the pairs that it has.
    mcp_index_read "$f" pairs || true
    for (( i = 0; i < ${#pairs[@]}; i += 2 )); do
      k="${pairs[i]}"
      [[ " secrets own_secrets caller_secret secrets.for_each " == *" $k "* ]] || continue
      mcp_index_list w "${pairs[i+1]}"
      names+=(${w[@]+"${w[@]}"})
    done
  fi
  if mcp_load "$1" --declared; then
    names+=(${MCP_SECRETS[@]+"${MCP_SECRETS[@]}"} ${MCP_OWN_SECRETS[@]+"${MCP_OWN_SECRETS[@]}"} "$MCP_CALLER_SECRET")
  fi
  (( ${#names[@]} )) || return 0
  # An empty list from podman is a list: no secrets on the host.
  if out="$(podman secret ls --format '{{.Name}}' 2>/dev/null)"; then listed=1; fi
  while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    # A name from a file is data: the name filter of uninstall.
    [[ "$k" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || continue
    [[ -z "$listed" ]] || grep -qxF -- "$k" <<<"$out" || continue
    MCP_GIT_SECRETS+=("$k")
  done < <(printf '%s\n' "${names[@]}" | LC_ALL=C sort -u)
}

# The names of the removal that gave their warning at this start (see
# mcp_init_git, lib/mcp.sh).
declare -gA MCP_GIT_REMOVED=()

# The removal of module <name> (design 9), in the sync, under the write
# lock. The caller checks that the source file of <name> is gone
# (mcp_git_removal_names). The steps:
#   1. module_remove with the owner key git:<name>: what the module runs
#      stops. A module in mcp.local/ with that name has another key, so
#      its containers and host services stay. After a signal, no file
#      goes, and the next start does the removal again.
#   2. the pending directory, the pending record, the skip record and the
#      stamp of the update check go.
#   3. the link, the version directories and the other records go, under
#      the use lock exclusive, with no wait. If a start holds the use lock,
#      they stay, and a later start removes them.
# The secrets, the images and the cache index stay: uninstall needs the
# index. In the state "removed" (mcp_git_state), a warning names the
# secrets and the settings that stay. Without the state (only a version
# directory is left), the removal gives no warning.
mcp_git_remove() {  # <name>
  local name="$1" d="$USER_MCP_GIT_DATA" f rc=0 warn="" from more="" prefix
  local -a gone=()
  if mcp_git_state "$name" && [[ "$MCP_GIT_STATE" == removed ]]; then
    warn=1
    from="from git${MCP_GIT_ORIGIN:+, $MCP_GIT_ORIGIN}"
    # Before the files go: the manifest gives names too.
    mcp_git_removal_secrets "$name"
  fi
  module_remove "$(mcp_owner_key "$name" git)"
  # A signal: no file goes, so that the next start removes all again.
  [[ -z "${MCP_GIT_SIGNAL:-}" ]] || return 0
  rm -rf -- "$d/pending/$name" "$d/records/$name.pending" "$d/records/$name.skip" \
    "$(mcp_git_stamp "$name")" 2>/dev/null || rc=1
  for f in "$USER_MCP_GIT_DIR/$name" "$d/versions/$name".* "$d/records/$name".*; do
    [[ -e "$f" || -L "$f" ]] && gone+=("$f")
  done
  if (( ${#gone[@]} )); then
    mcp_git_use_excl rm -rf -- "${gone[@]}" 2>/dev/null || rc=$?
  fi
  [[ -n "$warn" ]] || return 0
  MCP_GIT_REMOVED[$name]=1
  if (( rc == 75 )); then
    more=" Another start uses its files now: a later start removes them."
  elif (( rc )); then
    more=" agentbox cannot remove all its files in $d: a later start tries again."
  fi
  # With a module of yours or a shared module of that name, the name stays
  # in AB_MCP for that module.
  if [[ -z "$MCP_GIT_CLASH" && ",${AB_MCP:-}," =~ [,[:space:]]"$name"[,[:space:]] ]]; then
    more+=" Remove it from AB_MCP."
  fi
  (( ! ${#MCP_GIT_SECRETS[@]} )) || more+=" Its secrets stay: podman secret rm ${MCP_GIT_SECRETS[*]}."
  prefix="$(setting_git_prefix "$name")"
  ab_warn "MCP module '$name' ($from) is removed: its source file $USER_MCP_SOURCES_DIR/$name.toml is gone.$more" \
          "Its settings stay in config.toml: ${prefix}*"
}

# The install again (spec "The install"). These must be true:
#   - the link or its version directory is gone;
#   - no pending version waits;
#   - the records of one tree give a consent. With a link, that tree is the
#     tree of the link. With no link, only one tree can have such records.
# Status 0 sets MCP_GIT_AGAIN to that tree, and the values of its install
# record (mcp_git_install_values). Status 1: no install again, or a value
# of the install record fails a rule of the source file.
mcp_git_again_tree() {  # <name>
  local f t tree=""
  ! mcp_git_has_pending "$1" || return 1
  if mcp_git_link_tree "$1"; then
    tree="$MCP_GIT_LINK_TREE"
    t="$USER_MCP_GIT_DATA/versions/$1.$tree"
    [[ -n "$tree" && ! -e "$t" && ! -L "$t" ]] && mcp_git_pair_ok "$1" "$tree" || return 1
  else
    for f in "$USER_MCP_GIT_DATA/records/$1".*.install; do
      t="${f##*/"$1".}"
      t="${t%.install}"
      mcp_git_tree_ok "$t" && mcp_git_pair_ok "$1" "$t" || continue
      [[ -z "$tree" ]] || return 1
      tree="$t"
    done
    [[ -n "$tree" ]] || return 1
  fi
  mcp_git_install_values "$1" "$tree" || return 1
  MCP_GIT_AGAIN="$tree"
}

# The values of the install record of tree <tree> of module <name>:
# MCP_GIT_AGAIN_COMMIT, MCP_GIT_AGAIN_URL, MCP_GIT_AGAIN_REF and
# MCP_GIT_AGAIN_SUBDIR. The values of the source file stay. Status 1: no
# record, or a value fails a rule of the source file.
mcp_git_install_values() {  # <name> <tree>
  local sub
  local -A r=()
  mcp_git_record "$USER_MCP_GIT_DATA/records/$1.$2.install" r || return 1
  sub="$(git_source_subdir "${r[SUBDIR]-}" 2>/dev/null)" || return 1
  [[ "${r[COMMIT]-}" =~ ^[0-9a-f]{40}$ && "${r[TREE]-}" == "$2" && "${r[REF]-}" != -* \
     && "$sub" == "${r[SUBDIR]-}" ]] && mcp_git_url_ok "${r[URL]-}" || return 1
  MCP_GIT_AGAIN_COMMIT="${r[COMMIT]}"
  MCP_GIT_AGAIN_URL="${r[URL]}"
  MCP_GIT_AGAIN_REF="${r[REF]-}"
  MCP_GIT_AGAIN_SUBDIR="$sub"
}

# 0 if the pending version of module <name> has a tree that you allowed:
# the records of that tree give a consent (mcp_git_pair_ok). The URL and the
# SUBDIR of the pending record must be the ones of the consent record. This
# occurs when an install stopped at a busy use lock, for example the
# install again. MCP_GIT_PEND_TREE, MCP_GIT_PEND_COMMIT, MCP_GIT_PEND_URL
# and MCP_GIT_PEND_SUBDIR get these values of the pending record.
mcp_git_pending_allowed() {  # <name>
  local -A p=() c=()
  mcp_git_has_pending "$1" && mcp_git_record "$USER_MCP_GIT_DATA/records/$1.pending" p || return 1
  mcp_git_tree_ok "${p[TREE]-}" && [[ "${p[COMMIT]-}" =~ ^[0-9a-f]{40}$ ]] || return 1
  mcp_git_pair_ok "$1" "${p[TREE]}" \
    && mcp_git_record "$USER_MCP_GIT_DATA/records/$1.${p[TREE]}.consent" c || return 1
  [[ "${c[URL]-}" == "${p[URL]-}" && "${c[SUBDIR]-}" == "${p[SUBDIR]-}" ]] || return 1
  MCP_GIT_PEND_TREE="${p[TREE]}"
  MCP_GIT_PEND_COMMIT="${p[COMMIT]}"
  MCP_GIT_PEND_URL="${p[URL]-}"
  MCP_GIT_PEND_SUBDIR="${p[SUBDIR]-}"
}

# 0 if the record <file> names the source of the module: its URL, REF and
# SUBDIR are MCP_GIT_URL, MCP_GIT_REF and MCP_GIT_SUBDIR (mcp_git_state).
mcp_git_record_is_source() {  # <file>
  local -A r=()
  mcp_git_record "$1" r || return 1
  [[ "${r[URL]-}" == "$MCP_GIT_URL" && "${r[REF]-}" == "$MCP_GIT_REF" && "${r[SUBDIR]-}" == "$MCP_GIT_SUBDIR" ]]
}

# The check of the source of module <name> in the sync (spec "The start"),
# after mcp_git_state. MCP_GIT_FETCH gets:
#   update  the installed version (a valid consent) differs from the source,
#           and no pending version of the source waits: fetch one. The
#           installed version stays in use until the yes.
#   new     the pending version of the state "not allowed yet" comes from
#           an older source: fetch again. The new version replaces it.
#   (empty) no fetch for the source.
# A pending version that matches the source stays, with no new clone. A
# pending version of an older source goes, when the source names the
# installed version again. Then the status is 1, and the module is
# "installed".
mcp_git_source_check() {  # <name>
  local name="$1" rec="$USER_MCP_GIT_DATA/records/$1.pending"
  MCP_GIT_FETCH=""
  case "$MCP_GIT_STATE" in
    installed|"update waits")
      if ! mcp_git_record_is_source "$USER_MCP_GIT_DATA/records/$name.${MCP_GIT_LINK_DIR##*/"$name".}.install"; then
        if [[ "$MCP_GIT_STATE" == installed ]] || ! mcp_git_record_is_source "$rec"; then
          MCP_GIT_FETCH=update
          echo "agentbox: MCP module '$name': its source file changed; agentbox fetches the version that it names" >&2
        fi
      elif [[ "$MCP_GIT_STATE" == "update waits" ]] && ! mcp_git_record_is_source "$rec"; then
        echo "agentbox: MCP module '$name': its source file names the installed version again; its pending version goes" >&2
        rm -f -- "$rec"
        rm -rf -- "${USER_MCP_GIT_DATA:?}/pending/$name"
        return 1
      fi ;;
    "not allowed yet")
      if ! mcp_git_record_is_source "$rec"; then
        MCP_GIT_FETCH=new
        echo "agentbox: MCP module '$name': its source file changed; agentbox fetches the version that it names" >&2
      fi ;;
  esac
  return 0
}

# The state "update waits" of module <name> in the sync. At a terminal, or
# in agentbox setup (mcp_git_can_ask): the update screen (mcp_git_consent).
# Else the manifest check runs (mcp_git_pending_load). This is also true
# at a start for a version that you skipped (mcp_git_skipped). A refused
# manifest removes the pending version. Then a warning: the installed
# version stays in use, and the update waits for agentbox setup. A
# skipped version gets no warning.
mcp_git_update_waits() {  # <name>
  if mcp_git_can_ask && { [[ -n "${MCP_GIT_MENU:-}" ]] || ! mcp_git_skipped "$1"; }; then
    mcp_git_consent "$1" || true
    return 0
  fi
  mcp_git_pending_load "$1" || return 0
  # The quiet no (mcp_git_skip): no warning for a version that you skipped.
  if mcp_git_skipped "$1"; then
    mcp_git_skip_note "$1"
    return 0
  fi
  ab_warn "an update of MCP module '$1' waits for your consent: run agentbox setup to read it and allow it; this session uses the installed version"
}

# The stamp of the update check of module <name>: its time is the time of
# the last check.
mcp_git_stamp() {  # <name>
  printf '%s\n' "${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/modules-git-checked/$1"
}

# 0 if the update check of module <name> runs now (spec "Updates"), after
# mcp_git_state and mcp_git_source_check. The check is only for a module
# with an installed version (the states "installed" and "update waits"),
# with an https:// URL and no ref. With <now> (a manual run of
# check-updates.sh), it runs each time. Else AB_CHECK_UPDATES=0 stops it.
# AB_UPGRADE=1 runs it with no test of the stamp. Else it runs when the
# stamp is older than AB_UPDATE_EVERY seconds (default 6 hours), when its
# time is in the future, or when there is no stamp.
mcp_git_check_due() {  # <name> [now]
  local stamp every="${AB_UPDATE_EVERY:-21600}" t now
  [[ "$MCP_GIT_STATE" == installed || "$MCP_GIT_STATE" == "update waits" ]] \
    && [[ "$MCP_GIT_URL" == https://* && -z "$MCP_GIT_REF" ]] || return 1
  [[ -z "${2:-}" ]] || return 0
  [[ "${AB_CHECK_UPDATES:-1}" != 0 ]] || return 1
  [[ "${AB_UPGRADE:-}" != 1 ]] || return 0
  # A number only: bash would run a command in another value.
  [[ "$every" =~ ^[0-9]+$ ]] || every=21600
  stamp="$(mcp_git_stamp "$1")"
  t="$(stat -c %Y -- "$stamp" 2>/dev/null)" || return 0
  [[ "$t" =~ ^[0-9]+$ ]] || return 0
  now="$(date +%s)"
  # A stamp in the future (a clock that was wrong, a backup) is due too.
  (( t > now || now - t >= 10#$every ))
}

# --- The sync ----------------------------------------------------------------

# The process group of the fetch job of the sync (mcp_git_fetch_job), else
# empty. The traps of the sync (mcp_git_traps) send a signal to it.
MCP_GIT_JOB=""
# 1 in the items of agentbox setup, else empty. Only mcp_git_allow sets it,
# as a local. The value here clears a value from the environment: a start
# and check-updates.sh never run in the mode of the menu.
MCP_GIT_MENU=""
# 1 in a manual run of check-updates.sh (mcp_git_sync now), else empty.
# Only mcp_git_sync sets it, as a local. The value here clears a value from
# the environment.
MCP_GIT_NOW=""
# 1 when the item of agentbox setup showed a screen or started an install
# (mcp_git_consent_ask, mcp_git_install), else empty. It is 1 also when a
# step gave its reason for no screen. Such steps are a failed fetch, a busy
# screen lock and a manifest that fails a check. mcp_git_allow reads it.
MCP_GIT_ASKED=""

# 0 if the sync can show a consent screen and ask. The screen goes to the
# standard error, so it must be a terminal. At a start, the standard input
# must be a terminal too. In agentbox setup (MCP_GIT_MENU, mcp_git_allow),
# piped input is enough.
mcp_git_can_ask() {
  [[ -t 2 ]] && { [[ -n "${MCP_GIT_MENU:-}" ]] || [[ -t 0 ]]; }
}

# The traps of the sync: a signal sets MCP_GIT_SIGNAL (130 SIGINT, 143
# SIGTERM, 129 SIGHUP), and goes to the fetch job (MCP_GIT_JOB).
mcp_git_traps() {
  MCP_GIT_SIGNAL=""
  trap 'MCP_GIT_SIGNAL=130; [[ -z "$MCP_GIT_JOB" ]] || kill -INT -- "-$MCP_GIT_JOB" 2>/dev/null' INT
  trap 'MCP_GIT_SIGNAL=143; [[ -z "$MCP_GIT_JOB" ]] || kill -TERM -- "-$MCP_GIT_JOB" 2>/dev/null' TERM
  trap 'MCP_GIT_SIGNAL=129; [[ -z "$MCP_GIT_JOB" ]] || kill -HUP -- "-$MCP_GIT_JOB" 2>/dev/null' HUP
}

# Runs mcp_git_fetch <name> <commit> <mode> as a job, and waits for it.
# With <values>, the fetch uses the values of the install record
# (MCP_GIT_AGAIN_URL, MCP_GIT_AGAIN_REF, MCP_GIT_AGAIN_SUBDIR). The job
# sets them only for itself. The status is the status of the fetch. A
# signal sets MCP_GIT_SIGNAL.
#
# The job runs in the background in its own process group (set -m). Thus
# the trap of the sync runs at once, also when only the main process gets
# the signal. Then it sends the signal to the whole fetch. The sync waits
# until the fetch removed its temporary directory. No fetch goes on after
# the start. The job is a background process group of the terminal. Thus
# it ignores SIGTTOU: with "stty tostop", its first message would stop it.
# Its standard input is /dev/null: a read would stop it with SIGTTIN. Its
# own traps make it wait for the subshell of mcp_git_fetch, which removes
# the temporary directory.
mcp_git_fetch_job() {  # <name> <commit> <mode> [values]
  local rc=0
  set -m
  { trap '' TTOU; trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    if [[ -n "${4:-}" ]]; then
      MCP_GIT_URL="$MCP_GIT_AGAIN_URL" MCP_GIT_REF="$MCP_GIT_AGAIN_REF" MCP_GIT_SUBDIR="$MCP_GIT_AGAIN_SUBDIR"
    fi
    mcp_git_fetch "$1" "$2" "$3"; } < /dev/null &
  MCP_GIT_JOB=$!
  set +m
  # A signal before MCP_GIT_JOB=$! did not reach the fetch.
  [[ -z "$MCP_GIT_SIGNAL" ]] || kill -TERM -- "-$MCP_GIT_JOB" 2>/dev/null
  wait "$MCP_GIT_JOB" || rc=$?
  # A trap ends the wait at once: wait again, until the fetch ends.
  while kill -0 "$MCP_GIT_JOB" 2>/dev/null; do
    rc=0
    wait "$MCP_GIT_JOB" || rc=$?
  done
  MCP_GIT_JOB=""
  ! mcp_git_signal_status "$rc" || MCP_GIT_SIGNAL="${MCP_GIT_SIGNAL:-$rc}"
  return "$rc"
}

# The sync of the modules from git at a start (spec "The start"). run.sh
# calls it after config_first_pass, before mcp_git_use_hold,
# mcp_git_links_fix and mcp_init. Under the write lock mcp.git.d/lock, it
# removes what a stop left in tmp/ and the temporary files .add-* of
# mcp_git_add. It runs the cleanup of each source file (mcp_git_cleanup).
# It removes each module from git whose source file is gone
# (mcp_git_remove). Then it does the work of mcp_git_sync_one for each
# source file. With "now" (a manual run of check-updates.sh), the update
# check runs for each module with an https:// URL and no ref. The sync
# does nothing at agentbox login (AB_LOGIN=1). A failure gives a warning,
# and the start goes on: the status is 0.
#
# A signal during a fetch stops the start: SIGINT (Ctrl-C) with status
# 130, SIGTERM with 143, SIGHUP with 129 (mcp_git_fetch_job). The sync
# waits until the fetch removed its temporary directory, then it closes
# the lock and exits.
mcp_git_sync() {  # [now]
  local f name now="${1:-}" MCP_GIT_NOW="${1:-}"
  local -a names=() gone=()
  [[ "${AB_LOGIN:-}" != 1 ]] || return 0
  for f in "$USER_MCP_SOURCES_DIR"/*.toml; do
    [[ -f "$f" ]] || continue
    name="${f##*/}"
    names+=("${name%.toml}")
  done
  mapfile -t gone < <(mcp_git_removal_names)
  if (( ! ${#names[@]} && ! ${#gone[@]} )) && ! compgen -G "$USER_MCP_SOURCES_DIR/.add-*" >/dev/null; then
    return 0
  fi
  mcp_git_traps
  if mcp_git_lock; then
    # Each user of tmp/ holds the write lock. Thus what is in tmp/ now is
    # left from a stop.
    find "$USER_MCP_GIT_DATA/tmp" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
    # The item "Add a module from git" writes its temporary files .add-*
    # under the write lock too (mcp_git_add).
    for f in "$USER_MCP_SOURCES_DIR"/.add-*; do
      [[ -f "$f" && ! -L "$f" ]] && rm -f -- "$f" 2>/dev/null
    done
    # No "${names[@]}": an empty array fails under set -u before bash 4.4.
    for name in ${names[@]+"${names[@]}"}; do
      ! mcp_git_name_ok "$name" || mcp_git_cleanup "$name"
    done
    # The removal: again under the lock, because the item "Add a module
    # from git" writes source files under the lock too.
    mapfile -t gone < <(mcp_git_removal_names)
    for name in ${gone[@]+"${gone[@]}"}; do
      [[ -z "$MCP_GIT_SIGNAL" ]] || break
      mcp_git_remove "$name"
    done
  else
    names=()
  fi
  for name in ${names[@]+"${names[@]}"}; do
    [[ -z "$MCP_GIT_SIGNAL" ]] || break
    # The consent prompt releases the lock.
    mcp_git_lock || break
    mcp_git_sync_one "$name" "$now"
  done
  trap - INT TERM HUP
  mcp_git_unlock
  if [[ -n "$MCP_GIT_SIGNAL" ]]; then
    echo "agentbox: stopped" >&2
    exit "$MCP_GIT_SIGNAL"
  fi
  return 0
}

# The work of the sync on module <name>, under the write lock (the lock
# can be free at the end):
#   - a changed source (url, ref, subdir) gives a pending version, and the
#     installed version stays in use (mcp_git_source_check). The same tree
#     as the installed version changes only the records
#     (mcp_git_same_tree).
#   - a pending version with a tree that you allowed (an install that a
#     busy use lock stopped) installs with no question
#     (mcp_git_pending_allowed);
#   - the update check, when it is due (mcp_git_check_due): a new version
#     of the default branch gives a pending version, and the update
#     screen. Its stamp gets the time of the check. With <now>, the check
#     runs each time.
#   - the install again from the recorded commit (mcp_git_again_tree), with
#     no question when the tree and the ids of the files agree;
#   - a module in the state "not installed" goes into its pending directory
#     (mcp_git_fetch).
# The consent screen follows for a pending version that this sync fetched,
# and for one that waits from an earlier start (mcp_git_consent). For a
# module with an installed version, it is the update screen. A yes
# installs it. The write lock is free during the screen and the prompt.
# The screen shows only when mcp_git_can_ask allows it. Else the pending
# version waits for agentbox setup. A manifest that fails a check removes
# the pending version (mcp_git_pending_load).
#
# With MCP_GIT_MENU (the items of agentbox setup, mcp_git_allow), no
# update check runs. In the state "no consent", the recorded commit of
# the link comes into the pending directory, and then the consent screen
# shows. With no install record of the link, the version of the source
# comes.
mcp_git_sync_one() {  # <name> [now]
  local name="$1" now="${2:-}" rc again="" commit="" mode="" values="" f
  local -A r=()
  mcp_git_state "$name" || return 0
  # A changed source (url, ref, subdir) gives a pending version, also
  # with AB_CHECK_UPDATES=0. A pending version of an older source goes.
  if ! mcp_git_source_check "$name"; then
    return 0
  elif [[ -n "$MCP_GIT_FETCH" ]]; then
    mode="$MCP_GIT_FETCH"
  elif [[ "$MCP_GIT_STATE" =~ ^(not\ allowed\ yet|no\ consent|update\ waits)$ ]] \
     && mcp_git_pending_allowed "$name"; then
    # An install that a busy use lock stopped: no question again.
    echo "agentbox: MCP module '$name': you allowed the tree of its pending version before; agentbox installs it" >&2
    # The manifest check of the screen path (a later agentbox can have
    # stricter rules).
    ! mcp_git_pending_load "$name" || mcp_git_install "$name" "$MCP_GIT_PEND_TREE" "$MCP_GIT_PEND_COMMIT" \
      "$MCP_GIT_PEND_URL" "$MCP_GIT_PEND_SUBDIR" || true
    return 0
  elif [[ -z "${MCP_GIT_MENU:-}" ]] && mcp_git_check_due "$name" "$now"; then
    # The update check: a new version of the default branch.
    mode=check
  elif [[ "$MCP_GIT_STATE" == "not allowed yet" ]]; then
    # A pending version from an earlier start (a no, no terminal, or a
    # busy use lock after a yes): the screen again, at a terminal.
    if mcp_git_can_ask; then
      mcp_git_consent "$name" || true
    fi
    return 0
  elif [[ "$MCP_GIT_STATE" == "update waits" ]]; then
    # The update screen again, at a terminal. Else the installed version
    # stays in use, and the update waits.
    mcp_git_update_waits "$name"
    return 0
  elif [[ "$MCP_GIT_STATE" == "not installed" || "$MCP_GIT_STATE" == "no consent" ]] \
     && mcp_git_again_tree "$name"; then
    again="$MCP_GIT_AGAIN"
    commit="$MCP_GIT_AGAIN_COMMIT"
    values=1
    echo "agentbox: MCP module '$name': the files of its version are gone; agentbox installs commit ${commit:0:7} again" >&2
  elif [[ -n "${MCP_GIT_MENU:-}" && "$MCP_GIT_STATE" == "no consent" ]]; then
    # The item "Allow this module": the recorded commit of the link.
    if mcp_git_link_tree "$name" && [[ -n "$MCP_GIT_LINK_TREE" ]] \
       && mcp_git_install_values "$name" "$MCP_GIT_LINK_TREE"; then
      commit="$MCP_GIT_AGAIN_COMMIT"
      values=1
      echo "agentbox: MCP module '$name': agentbox fetches its recorded commit ${commit:0:7} for your consent" >&2
    fi
  elif [[ "$MCP_GIT_STATE" != "not installed" ]]; then
    return 0
  fi
  rc=0
  mcp_git_fetch_job "$name" "$commit" "${mode#new}" "$values" || rc=$?
  [[ -z "$MCP_GIT_SIGNAL" ]] || return 0
  # A failed fetch gave its warning.
  (( rc == 0 )) || MCP_GIT_ASKED=1
  if [[ "$mode" == check ]]; then
    # The stamp, also after a failure: with no network, the next starts
    # do not wait for git again. This is also true when the check found
    # a new tree and the full clone of it failed. Then the new version
    # comes with the next check, after AB_UPDATE_EVERY.
    f="$(mcp_git_stamp "$name")"
    { mkdir -p -- "${f%/*}" && touch -- "$f"; } 2>/dev/null || true
    # After a failure, an update of an earlier start still waits.
    if (( rc )) && [[ "$MCP_GIT_STATE" == "update waits" ]]; then
      mcp_git_update_waits "$name"
      return 0
    fi
  fi
  (( rc == 0 )) || return 0
  if [[ -n "$again" ]]; then
    # The consent of the records covers the tree, not the commit.
    mcp_git_record "$USER_MCP_GIT_DATA/records/$name.pending" r || true
    if [[ "${r[TREE]-}" == "$again" ]]; then
      ! mcp_git_pending_load "$name" || mcp_git_install "$name" "$again" "${r[COMMIT]-}" "${r[URL]-}" "${r[SUBDIR]-}" again || true
      return 0
    fi
    ab_warn "the recorded commit ${commit:0:7} of module '$name' gives another tree than the one that you allowed: it needs your consent again"
  fi
  # The same tree as the installed version: no pending version.
  mcp_git_has_pending "$name" || return 0
  if [[ "$mode" == update || "$mode" == check ]]; then
    mcp_git_update_waits "$name"
    return 0
  fi
  # A pending version that this sync made. In the main process, not in
  # a job: only the foreground process group can read the terminal.
  if mcp_git_can_ask; then
    mcp_git_consent "$name" || true
  else
    mcp_git_pending_load "$name" || true
  fi
}

# The items "Install and allow", "Allow this module" and "Allow the update"
# of agentbox setup (lib/setup.sh) for module <name>. It does the work of
# the sync on this module (mcp_git_sync_one) with MCP_GIT_MENU, under the
# write lock, with the traps of the sync. The consent screen shows also
# when the input is not a terminal: you run agentbox setup yourself, and
# piped input is for your own scripts. The standard error must be a
# terminal: the screen goes there. agentbox setup holds no use lock:
# it is not a start, and the install handles a busy use lock (the pending
# version waits). A signal stops agentbox setup with the status 130, 143
# or 129, as at a start.
mcp_git_allow() {  # <name>
  local MCP_GIT_MENU=1
  MCP_GIT_ASKED=""
  # The screen goes to the standard error. If you cannot see it, the item
  # asks nothing. The message goes to the standard output of the menu.
  if [[ ! -t 2 ]]; then
    echo "agentbox: MCP module '$1' waits: the consent screen needs a terminal on the standard error of agentbox setup, and it is not one"
    return 0
  fi
  mcp_git_traps
  if ! mcp_git_name_ok "$1"; then
    :
  elif mcp_git_lock; then
    mcp_git_cleanup "$1"
    mcp_git_sync_one "$1"
  else
    # mcp_git_lock gave the reason.
    MCP_GIT_ASKED=1
  fi
  trap - INT TERM HUP
  mcp_git_unlock
  if [[ -n "$MCP_GIT_SIGNAL" ]]; then
    echo "agentbox: stopped" >&2
    exit "$MCP_GIT_SIGNAL"
  fi
  # No screen and no install: the state changed, or the fetch failed or
  # gave the same tree. The item still ends with a message.
  if [[ -z "$MCP_GIT_ASKED" ]]; then
    MCP_GIT_STATE=""
    mcp_git_state "$1" || true
    echo "agentbox: MCP module '$1': nothing to install or allow now${MCP_GIT_STATE:+ (state: $MCP_GIT_STATE)}" >&2
  fi
  return 0
}
