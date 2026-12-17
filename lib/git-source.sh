# The subdir of a git source, for lib/mcp-git.sh. The Go binary has the
# same rule for the skill sources (internal/sources, Subdir), and clones
# the repositories of skills and pi extensions (agentbox sync-skills and
# agentbox sync-pi-extension).

# A SUBDIR of a git source as one form: with no "/" at the start or at
# the end, no empty part and no "." part, and empty for the whole
# repository ("" or "."). Thus "/mcp//jira/" and "mcp/./jira" give
# "mcp/jira", and the result is the same when it runs on it again. 1 for a
# value that is not a plain path, that names nothing ("/"), or that has a
# ".." part.
git_source_subdir() {  # <value> [its name, for messages]: prints the normal form
  local d="$1" label="${2:-SUBDIR}" part out="" IFS=/
  [[ -z "$d" ]] && return 0
  if [[ ! "$d" =~ ^[A-Za-z0-9._/-]+$ || "$d" =~ ^/+$ ]]; then
    echo "error: $label '$d' must be a plain path in the repository" >&2
    return 1
  fi
  if [[ "/$d/" == */../* ]]; then
    echo "error: $label '$d' must not have a '..' part" >&2
    return 1
  fi
  # The value has no "*", "?" or "[" (the check above): no glob.
  for part in $d; do
    [[ -z "$part" || "$part" == . ]] || out+="${out:+/}$part"
  done
  [[ -z "$out" ]] || printf '%s\n' "$out"
}
