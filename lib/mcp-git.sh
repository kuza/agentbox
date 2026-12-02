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
# This file holds the work on the sources. The other code asks it the state
# of a name (mcp_git_state). Nothing installs a module from git yet: each
# module with a good source is "not installed".
#
# Needs lib/paths.sh, lib/toml.sh, lib/git-source.sh (git_source_subdir)
# and lib/mcp.sh (mcp_git_name_ok).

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

# The state of name <name> as a module from git (the state table of the
# spec). Status 1: <name> has no source file, so it is not a module from
# git. Status 3: no Python (MCP_GIT_REASON). Status 0 sets MCP_GIT_STATE:
#
#   bad source     the source fails a rule; MCP_GIT_REASON gives the reason
#   name clash     a shared module or a module in mcp.local/ has the name
#   not installed  no version of the module is on disk. MCP_GIT_REASON can
#                  give the reason, or is empty.
#
# MCP_GIT_CLASH is "shared" or "yours" when another module has the name,
# also in the state "bad source": the two modules then share the name
# (G23). Else it is empty. The values of the source file are in
# MCP_GIT_URL, MCP_GIT_REF and MCP_GIT_SUBDIR (mcp_git_source_read).
mcp_git_state() {  # <name>
  local rc=0
  MCP_GIT_STATE=""; MCP_GIT_CLASH=""; MCP_GIT_REASON=""; MCP_GIT_URL=""; MCP_GIT_REF=""; MCP_GIT_SUBDIR=""
  [[ -f "$USER_MCP_SOURCES_DIR/$1.toml" ]] || return 1
  # The two places of the other modules, and not MCP_DIRS: the name clash
  # is about these two places only.
  if [[ -f "$USER_MCP_DIR/$1/module.toml" || -f "$USER_MCP_DIR/$1/mcp.sh" ]]; then
    MCP_GIT_CLASH=yours
  elif [[ -f "$SCRIPT_DIR/mcp/$1/module.toml" || -f "$SCRIPT_DIR/mcp/$1/mcp.sh" ]]; then
    MCP_GIT_CLASH=shared
  fi
  mcp_git_source_read "$1" || rc=$?
  if (( rc == 3 )); then
    return 3
  elif (( rc )); then
    MCP_GIT_STATE="bad source"
  elif [[ -n "$MCP_GIT_CLASH" ]]; then
    MCP_GIT_STATE="name clash"
  else
    MCP_GIT_STATE="not installed"
  fi
}
