# pi extensions from git repositories: pi-extensions.d/<name>.toml (shared,
# in git) or <AB_HOME>/pi-extensions.local.d/<name>.toml (yours; wins over
# pi-extensions.d/). AB_PI_EXTENSIONS in config.toml lists the enabled ones.
# agentbox sync-pi-extension (internal/piext) installs a source into
# <AB_HOME>/pi-extensions/<name>, which sessions of pi mount read-only as
# ~/.pi/agent/extensions. Its file is TOML data, never run, read by the Go
# binary (kind pi-extension-source):
#   url           git URL of the repository (required)
#   ref           branch, tag or commit to pin to (default: the default
#                 branch, with updates offered by check-updates.sh)
#   needs_skills  the skill sources that the extension uses, a list
#
# pi_extensions_sources installs an enabled source that is missing, installs
# again one whose url or ref changed, and removes one that was disabled. It
# compares with the record in <AB_HOME>/pi-extensions.sources/<name>
# (KEY=VALUE, written by agentbox sync-pi-extension). It removes only
# extensions that it installed itself (SOURCE=1 in the record). An
# extension that you copied into pi-extensions/ or installed with agentbox
# sync-pi-extension yourself stays.
#
# Sourced by run.sh and agentbox setup. Needs lib/paths.sh, lib/config.sh
# (AB_WARNINGS_FILE), lib/internal.sh and lib/skills.sh
# (SKILLS_SOURCE_DIRS).

PI_EXTENSION_SOURCE_DIRS=("$USER_PI_EXTENSIONS_CONF_DIR" "$SCRIPT_DIR/pi-extensions.d")

# The Go binary reads the enabled sources, compares them with the records,
# and runs each install and removal in place of sync-pi-extension.sh
# (agentbox internal pi-extensions-sources, internal/piext). A bad source
# stops the start; a failed install gives a warning.
pi_extensions_sources() {
  internal_run pi-extensions-sources "$SCRIPT_DIR/lib/toml-schema" "$AB_HOME_DIR" "${PI_EXTENSION_SOURCE_DIRS[@]}" \
    "${SKILLS_SOURCE_DIRS[@]}" "$AB_WARNINGS_FILE" "${AB_PI_EXTENSIONS:-}" "${AB_SKILLS:-}" || exit 2
}
