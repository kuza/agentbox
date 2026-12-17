# Personal skills: one subdirectory per skill, each with a SKILL.md.
# Mounted read-only over the agent's skills directory so the agent cannot
# rewrite its own skills (they would otherwise persist in its home volume
# across sessions and repos). Project skills in <repo>/.claude/skills need
# nothing: the repo is mounted.
#
# Skill sources: skills.d/<name>.toml (shared, in git) or
# <AB_HOME>/skills.local.d/<name>.toml (yours; wins over skills.d/).
# AB_SKILLS in config.toml lists the enabled ones. A source is a git
# repository of skills, installed into the skills directory by agentbox
# sync-skills (internal/skills). Its file is TOML data, never run, read by
# the Go binary (kind skill-source):
#   url      git URL of the repository (required)
#   only     the skills to install, as named there, a list (default: all)
#   subdir   directory in the repository to look for skills in (default:
#            all of it)
#   prefix   prefix for the installed names (default: the repository owner;
#            "": none)
#   ref      branch, tag or commit to pin to (default: the default branch,
#            with updates offered by check-updates.sh)
#
# skills_sources installs an enabled source that is missing, re-syncs one
# whose file changed (at the installed commit, so a changed "only" does not
# also upgrade it), and removes the skills of a source that was disabled.
# It compares with <skills>/.sources/<owner>__<repo>, the record that
# agentbox sync-skills keeps; skills synced by hand, without a source, are
# left alone.
#
# Needs lib/paths.sh, lib/config.sh (ab_warn, AB_WARNINGS_FILE) and
# lib/internal.sh. check-updates.sh uses source_value.

SKILLS_SOURCE_DIRS=("$USER_SKILLS_SOURCES_DIR" "$SCRIPT_DIR/skills.d")

# Sets SKILLS_DIR and GRAPHIFY_PI, and moves state from where older versions
# kept it. Runs before check-updates.sh, which reads the records.
skills_init() {
  SKILLS_DIR="${AB_SKILLS_DIR:-$USER_SKILLS_DIR}"
  GRAPHIFY_PI="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/graphify-pi"
  skills_migrate_state
}

# Older versions kept a record per repository in vendor/<owner>__<repo>.sync
# and the installed names in <skills>/.vendored-<owner>__<repo>; now both are
# one file, <skills>/.sources/<owner>__<repo>. pi's graphify variant moved
# from vendor/graphify to the cache. No network, nothing is re-synced.
skills_migrate_state() {
  local f slug dir manifest state
  for f in "$SCRIPT_DIR"/vendor/*.sync "$SKILLS_DIR"/.vendored-*; do
    [[ -f "$f" ]] || continue
    if [[ "$f" == *.sync ]]; then
      slug="$(basename "$f" .sync)"
      dir="$(source_value "$f" AB_SKILLS_DIR)"
      dir="${dir:-$SKILLS_DIR}"
    else
      slug="$(basename "$f")"; slug="${slug#.vendored-}"
      dir="$SKILLS_DIR"
    fi
    manifest="$dir/.vendored-$slug"
    state="$dir/.sources/$slug"
    mkdir -p "$dir/.sources"
    {
      if [[ "$f" == *.sync ]]; then
        grep -E '^(URL|COMMIT|SKILLS_ONLY|SKILLS_PREFIX|SOURCE|REF)=' "$f" || true
      fi
      if [[ -f "$manifest" ]]; then sed '/^$/d; s/^/SKILL=/' "$manifest"; fi
    } > "$state.tmp"
    mv -f "$state.tmp" "$state"
    rm -f -- "$manifest"
    if [[ "$f" == *.sync ]]; then rm -f -- "$f"; fi
    echo "agentbox: moved the record of $slug to $state" >&2
  done
  if [[ -d "$SCRIPT_DIR/vendor/graphify" ]]; then
    rm -rf -- "${SCRIPT_DIR:?}/vendor/graphify"
  fi
  rmdir "$SCRIPT_DIR/vendor" 2>/dev/null || true
}

source_value() {  # <file> <key>: value of KEY=VALUE, empty if missing
  sed -n "s/^$2=//p" "$1" | tail -n1
}

# The Go binary reads the enabled sources, compares them with the
# records, and runs each sync and removal in place of sync-skills.sh
# (agentbox internal skills-sources, internal/skills). A bad source stops
# the start; a failed sync gives a warning.
skills_sources() {
  internal_run skills-sources "$SCRIPT_DIR/lib/toml-schema" "$AB_HOME_DIR" "${SKILLS_SOURCE_DIRS[@]}" \
    "$SKILLS_DIR" "$AB_WARNINGS_FILE" "${AB_SKILLS:-}" || exit 2
}

skills_prepare() {
  local image_id graphify_tmp
  skills_sources

  # graphify skill, taken from the image so it always matches the graphify CLI
  # there: `graphify install` into a scratch home, then
  #   <skills>/graphify               Claude Code's variant (shared skills dir)
  #   <cache>/agentbox/graphify-pi/graphify  pi's variant, mounted over the shared one
  # Refreshed when the image changes (its ID is recorded next to the skill), so a
  # rebuild with a new GRAPHIFY_VERSION brings the matching skill. A
  # <skills>/graphify that agentbox did not install is left alone.
  GRAPHIFY_STAMP="$SKILLS_DIR/graphify/.agentbox-image"
  agentbox_image_id; image_id="$AGENTBOX_IMAGE_ID"
  if [[ -e "$SKILLS_DIR/graphify" && ! -f "$GRAPHIFY_STAMP" ]]; then
    ab_warn "$SKILLS_DIR/graphify was not installed by agentbox; not updating it"
  elif [[ "$(cat "$GRAPHIFY_STAMP" 2>/dev/null)" != "$image_id" || ! -d "$GRAPHIFY_PI/graphify" ]]; then
    graphify_tmp="$(mktemp -d)"
    if podman run --rm --network none --userns="$USERNS" -e HOME=/out \
         -v "$graphify_tmp:/out:z" --entrypoint sh "$IMAGE" -c \
         'cd / && graphify install --platform claude && graphify install --platform pi' >/dev/null 2>&1 \
       && [[ -f "$graphify_tmp/.claude/skills/graphify/SKILL.md" \
             && -f "$graphify_tmp/.pi/agent/skills/graphify/SKILL.md" ]]; then
      mkdir -p "$SKILLS_DIR" "$GRAPHIFY_PI"
      rm -rf -- "$SKILLS_DIR/graphify" "$GRAPHIFY_PI/graphify"
      cp -R -- "$graphify_tmp/.claude/skills/graphify" "$SKILLS_DIR/graphify"
      cp -R -- "$graphify_tmp/.pi/agent/skills/graphify" "$GRAPHIFY_PI/graphify"
      echo "$image_id" > "$GRAPHIFY_STAMP"
      echo "agentbox: installed the graphify skill $(cat "$SKILLS_DIR/graphify/.graphify_version" 2>/dev/null) from the image" >&2
    else
      ab_warn "could not extract the graphify skill from the image"
    fi
    rm -rf -- "$graphify_tmp"
  fi

  SKILLS_SRC=""
  if [[ -d "$SKILLS_DIR" ]]; then
    SKILLS_SRC="$(realpath -e -- "$SKILLS_DIR")"
  fi
}
