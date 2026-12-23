---
status: accepted
---

# TOML for descriptions and settings; flat TOML for settings

All files that describe something to agentbox use TOML: the module
manifests (`module.toml`), the skill sources, the pi extension sources
and the egress groups. Your settings move from `config.env` to a flat
`config.toml`, and the settings of one repository from `env/<repo>.conf`
to `env/<repo>.toml`: top-level `KEY = value` lines only, with arrays for
lists and no tables. Python 3.11 or newer on the host reads all of them with
`tomllib`. Bash only edits the lines of `config.toml` in `agentbox setup`.

The goals:

- one format for all files;
- files that a later Go core reads with no second migration;
- no more parsing of module code as text.

## Considered Options

- **JSON.** Each Python version has a JSON parser, so it would not need
  Python 3.11. But JSON has no comments, and you edit these files by hand.
- **YAML.** Python has no YAML parser in its standard library, so the
  host would need PyYAML. Implicit types (`no` as false, `1.10` as 1.1)
  and the meaning of indents are traps in files with ports, versions and
  names.
- **Full TOML for settings (tables such as `[github]`).** Bash cannot edit
  it and keep your comments and the order of the lines, and Go TOML
  libraries mostly lose comments when they write. A flat file is a set of
  lines that both can edit.
- **Keep `config.env` as `KEY=VALUE` until the move to Go.** That means two
  migrations of your file instead of one.
- **A TOML parser in bash, or `tomli` for Python 3.9 and 3.10.** An own
  parser gives a second behaviour next to `tomllib`. `tomli` is an install
  on the host too, and less visible than `python3.11`.

## Consequences

- The host needs Python 3.11 or newer, for a start and for
  `agentbox setup`. Both read the files, and both convert your old files
  one time. Ubuntu 22.04 and
  RHEL 9 need an extra package (`python3.11`). Without it, `update`,
  `rollback` and `uninstall` still work; a start or setup stops with the
  reason.
- The flat file has limits: `agentbox setup` does not change a key whose
  value has more than one line; an item of an array cannot hold a space or
  a comma; `false` is `0`. The files refuse floats, dates, tables, quoted
  keys, keys with a dot, multi-line strings and control characters in
  values.
- Bash gets `true` as `1`. For a list setting of agentbox (such as
  `AB_MCP`), bash gets the items joined with a space. For a module setting
  (such as `GH_TOOLSETS`), bash gets the items joined with a comma. Later,
  the module manifests (v0.2.x) will set the separator of each module
  setting.
- Keys of settings stay in uppercase, because environment variables of the
  same name override them. Keys of descriptions are in lowercase.
- The old module format (only `mcp.sh`) goes in v0.3.0. A module of yours
  in `mcp.local/` then needs a `module.toml`, written by hand with the
  README section "Converting a module". There is no conversion command:
  to read module code as text is the fragile part that this change
  removes. The old format goes, because two loaders need each fix twice.
- The old settings files stay until v0.3.0, so a rollback to v0.1.x
  works.
- The change comes in steps: settings and simple descriptions in v0.2.0;
  module manifests in v0.2.x; removal of the old formats in v0.3.0;
  modules from git sources after v0.3.0. The Go core comes after these
  steps.

## Changed in v0.3.0

- v0.3.0 keeps the conversion of the old files. A user of v0.1.x can
  update to v0.3.0 directly, and the first start converts the files.
  Reason: a step through v0.2.3 had problems with `agentbox rollback` and
  with a start that has no terminal.
- v0.3.0 removes no old file by itself. An item of `agentbox setup`
  removes the converted old files after a yes.
- v0.3.0 does not load an old-format module. Two places still read its
  `mcp.sh` as text, until the Go core. `agentbox uninstall` reads it to
  find the secrets and images of the module. The start reads it to find
  the setting names of the module, so that these settings give no
  warning. This is a known exception to the goal "no more parsing of
  module code as text".

## Changed in step 1 of the Go core

- ADR 0003 replaces the Python part of this record, from the release of
  step 1. The Go binary reads all the files, edits the lines of
  `config.toml` for `agentbox setup`, and converts your old files. The
  host needs no Python.
- The Go reader gives the same records as `tomllib` did. The goldens of
  `tests/toml` show them. The conversion and the line edit give the same
  files and messages as the Python writer and the bash edit.
- A rollback to v0.5.0 or older needs Python 3.11 or newer on the host
  again, for each start and for `agentbox setup`.
- The other decisions of this record stay: TOML for all files, the flat
  settings files and their limits.

## Changed in step 4a of the Go core

- `agentbox uninstall` runs in Go and does not read an `mcp.sh` as text
  any more. It keeps the secrets and images of an old-format module, and
  says so. Only the start still reads the setting names of such a module
  as text.
