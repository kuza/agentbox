# Changelog

Each release has a section here; `agentbox update` shows it before you
confirm, and `release.sh` refuses a version without one. Under "Action" go
the steps a release needs from you, such as a rebuild.

## Unreleased

- Changed: agentbox reads the directory of each MCP module in the same
  way: a shared module, a module of yours in `mcp.local/`, and a module
  from git. It computes the git tree id of the directory, as it did
  before only for a module from git. Thus these entries now make a
  module broken, and the module stays out of the start:
  - a symbolic link or another special file, such as a FIFO;
  - a file or a directory that agentbox cannot read;
  - a file name that is not UTF-8.
- Changed: the Go binary reads the manifest (`module.toml`) of each MCP
  module for the start, `agentbox setup`, `agentbox uninstall` and
  `check-updates.sh`. It also writes the index of each module (the cache
  files in `modules/`, and `module.index`). The messages and the files
  stay the same, except for these changes:
  - `lowercase = true` changes only the letters A to Z. Before, in a
    UTF-8 locale, it also changed other letters, such as `Ä`.
  - A manifest with `format = 2` in `mcp.local/` or in a module from git
    gives "format 2 for your Modules and Modules from git comes in a
    later agentbox release; run `agentbox update`".
  - A `module.toml` that agentbox cannot read gives the code
    `unreadable`.
- Changed: the Go binary does the sync of the MCP modules from git at the
  start, in `agentbox setup` and in `check-updates.sh`: the fetch, the
  pending versions, the skip records, the consent screen, the update
  screen, the install and the removal. The files, the screens, the
  questions and the messages stay the same, except for these changes:
  - A pending version of a module from git with a newer manifest format
    (also `format = 2`) gives "has a newer format than this agentbox
    reads; ... run `agentbox update`". As before, agentbox removes such a
    version, and the next start fetches it again.
  - The fetch reads all the files of a module with one git process.
    Before, it ran one git process for each file.
  - If the pager (`less`) of the update screen cannot start, agentbox
    shows the text of the screen directly. Before, the text did not show.
- Changed: the Go binary shows the sections of `agentbox setup` for the
  skill sources, the pi extensions, the egress groups and the other
  settings, and asks their questions. The menu, the questions, the
  answers from a pipe and the saved files stay the same, except for these
  changes:
  - A number that is not an entry, such as `0`, gives only `no entry 0`.
    Before, an error message of `sed` came first.
  - The menu sorts the names of these sections in the order of their
    bytes. Before, it used the sort order of your locale, and the order
    of names with `-` or `.` could change with the locale.
- Changed: the Go binary runs all of `agentbox setup`: the menu, the
  section of the MCP modules, the modules from git, the items `a`, `g`
  and `o`, and the save. The bash menu (`lib/setup.sh`) is gone. The code
  of a module with an `mcp.sh` (its `mcp_check` and its
  `mcp_secret_value`) still runs in bash. The menu, the questions, the
  answers from a pipe and the saved files stay the same, except for these
  changes:
  - The menu sorts the names of the MCP modules in the order of their
    bytes. Before, it used the sort order of your locale, and the order
    of names with `-` or `.` could change with the locale.
  - The save writes the changed keys into `config.toml` in the order of
    their names. Before, the order of the new lines at the end of the
    file could change from one run to the next.
  - The save stores the Podman secrets in the order of their names, and
    its messages come in that order.
  - The item `o` lists the old files that did not convert in the order of
    their bytes. Before, it used the sort order of your locale.
  - A save that cannot make its work copy next to `config.toml` gives only
    "could not write ...; nothing saved". Before, an error message of
    `mktemp` came first.
- Changed: `agentbox uninstall` runs in the Go binary, and removes nothing
  by a pattern of names. The questions, `--yes`, `--all` and the order of
  the steps stay the same, except for these changes:
  - It removes a container only when the container has a label of
    agentbox and a name `ab-*`. It removes the networks and the volumes
    that agentbox makes by their exact names, and each other `ab-*`
    network or volume that such a container uses. Before, it removed each
    container, network and volume with a name `ab-*`, also one of yours.
    Now it keeps the others, and writes a line with the name and the
    command that removes it. It also names a container that has a label of
    agentbox and another name.
    It can also keep a session container of a version before the label
    `agentbox.repo`.
  - It does not read the `mcp.sh` of an old-format module any more. It
    keeps the images and the secrets of such a module, and says so.
  - When it removes the secrets, it lists the Podman secrets that stay,
    because agentbox knows no module that uses them.
  - It removes the four stamp files of agentbox next to the cache by
    their names. Before, it removed each file `agentbox.*` there.
  - When it cannot remove a file or directory, it stops with
    `error: agentbox uninstall stops: ...` and the exit status 1. It
    refuses to run with no `HOME`.
  - It checks the paths of the cache, the installed versions and your
    files (`AB_HOME`) before the first step. If a path is `/`, or ends in
    `.` or `..`, it removes nothing and exits with status 1. Before, `rm`
    refused such a path only after the containers, volumes and images were
    gone.
  - When the cache, the directory of the installed versions or `AB_HOME`
    is a link, it changes nothing in the target of the link, also when
    the path has a slash at its end. It says `removed the link ...; the
    files in ... stay`. Before, it said "removed", and with a slash at
    the end, `rm` could remove the files in the target. If the secrets
    stay and the cache has the index of the modules, the link stays too.
  - An answer at the end of the input with no new line counts as no.
  - For a link in `mcp.git/` that names no installed version of the
    module, it says "the link ... does not name an installed version of
    the module".
  - After Ctrl-C, or another stop signal, it stops the program that runs
    (such as `podman`), waits for it, and then ends.
  - When a list setting gives a name that no secret can have, uninstall
    says that `for_each` secrets of the module can stay. Before, it said
    nothing.
  - It sorts the names in the order of their bytes. Before, it used the
    sort order of your locale.
- New: the setting `GRAFANA_IMAGE` gives the image of the `grafana` module,
  for example to pin a version. `agentbox setup` shows its value, but does
  not ask for it: set it in `config.toml`. Thus a script that gives the
  answers through a pipe works as before. If podman cannot pull the image,
  a sidecar that runs stays for the open sessions. `agentbox uninstall` keeps an
  image that only this setting names, and writes a line with its name.
- Changed: the `grafana` module has a manifest with `format = 2` and no
  `mcp.sh`, and the Go binary starts its sidecar. The arguments of the
  container stay the same. Thus the update does not make the container
  again. The settings, the secrets and the MCP server do not change.
- Changed: a network and an image that the Go binary makes for a module
  have the label `agentbox.module`, as its sidecars do. A module cannot
  take the network or the image of another module in `AB_MCP`.
  `agentbox uninstall` also removes the networks `ab-*` with this label.
- Changed: when podman cannot pull a sidecar image, `AB_UPGRADE=1` gives a
  warning with the name of the image and continues. Before, the start
  stopped. The image that you have stays in use.
- Changed: `UNINSTALL_CONFIG` is not a reserved name for a setting of a
  module any more. agentbox does not use this variable now.
- Fixed: when the reader of a manifest fails (for example, `/tmp` is
  full), agentbox keeps the pending version of a module from git. Before,
  it removed the pending version, and the next start fetched it again.

Action: if a module of yours in `mcp.local/` has a symbolic link, replace
the link with a copy of the file.

Action: if you have an old-format module (an `mcp.sh` with no
`module.toml`), remove its images and secrets yourself after an
uninstall: `podman images`, `podman secret ls`.

## v0.8.0

- Changed: the Go binary reads your settings (`config.toml` and
  `env/<repo>.toml`), the egress groups, the skill sources and the pi
  extension sources. It also converts your files of v0.1.x to TOML, and
  installs the skills and the pi extensions. The messages, the exit
  status and the files stay the same, except for the changes below.
- New: `agentbox sync-skills` and `agentbox sync-pi-extension`. They take
  the same arguments and environment variables as `sync-skills.sh` and
  `sync-pi-extension.sh`, and give the same output and files. The old
  script names run these commands for this release. A usage error now
  gives `usage: agentbox sync-skills ...` or
  `usage: agentbox sync-pi-extension ...`.
- Changed: some lists now come in a fixed order, not in the order of
  your locale or of a hash:
  - The old files in one directory come in byte order, as with
    `LC_ALL=C`. This applies to the messages of the conversion and to
    the new lines of `converted.list`.
  - The names of the skills of one repository come in byte order. This
    applies to the install lines, to the `SKILL=` lines of the record,
    and to the names in the note of each `SKILL.md`.
  - The removal of disabled skill sources and pi extensions uses byte
    order. The "removed" lines of a sync come in the order of the
    record.
  - The warnings about unknown keys in a settings file come in the order
    of the file.
- Changed: if Ctrl-C, SIGTERM or SIGHUP stops a sync of skills or of a pi
  extension, the sync first stops the running `git`, `npm` or `cp` and
  waits for it. Then it removes its temporary files, and stops by the
  same signal. Thus Ctrl-C also stops a script that runs the sync in a
  loop, for example `check-updates.sh`.
- Fixed: if Ctrl-C, SIGTERM or SIGHUP stops `agentbox update`, the
  command now stops by the same signal, after it removes its temporary
  files. Before, it exited with the status 128 plus the number of the
  signal. Thus a script that called `agentbox update` in a loop did not
  stop on Ctrl-C.
- Fixed: when agentbox cannot read back a file that it converted, it
  keeps the file as `<name>.toml.rejected`. That file now has the mode of
  the old file. Before, it had the default mode, and other users could
  read it.
- Fixed: in a UTF-8 locale, agentbox read a file name of a module from
  git wrongly if the name ended with a byte that is not UTF-8. The name
  and the next entry became one name.

Action:

- If a script or an alias of yours runs `sync-skills.sh` or
  `sync-pi-extension.sh`, change it to `agentbox sync-skills` or
  `agentbox sync-pi-extension`. The old names go in a later release.
- If you open a repository directory with the name `sync-skills` or
  `sync-pi-extension`, give it as a path, for example
  `agentbox ./sync-skills`.
- After `agentbox rollback` to v0.7.0 or older, use the old script names.
  These versions do not know the new commands: `agentbox sync-skills`
  starts a session and gives `sync-skills` to the agent.
- A rollback to v0.5.0 or older still needs the steps under "Action" of
  v0.6.0.

## v0.7.0

- Changed: the Go binary runs `agentbox update` and `agentbox rollback`.
  v0.6.0 and older ran them in bash. The files, links and modes in
  `~/.local/share/agentbox` stay the same as before. Thus you can roll
  back to an older version, and that version can update or roll back to
  this version again. On a system other than Linux on x86_64,
  `agentbox rollback` still runs in bash.
- Changed: `agentbox rollback` with no previous version now gives the
  message `error: no previous version to go back to`. v0.6.0 stopped with
  no message.
- Changed: if `agentbox update` cannot unpack the archive, it now gives
  the message `error: cannot unpack the archive of <version>` after the
  messages of `tar`. The exit status is the status of `tar`, as before.
- Changed: if Ctrl-C, SIGTERM or SIGHUP stops `agentbox update`, the
  update first stops the running `curl`, `ssh-keygen` or `tar` and waits
  for it. Then it removes its temporary files, and exits with the status
  128 plus the number of the signal.

Action: none. The update from v0.6.0 or older runs the bash code of that
version, as before. A rollback to v0.5.0 or older still needs the steps
under "Action" of v0.6.0.

## v0.6.0

- Changed, for maintainers: you can publish a release without Go on the
  host. `release.sh` checks the CI workflows `checks.yml`, `box.yml` and
  `archive.yml`. It does not run the tests on your host. Review the links
  and confirm the tag even if you set `AB_RELEASE_YES=1`.

- Changed: in a clone, Go downloads the modules that are not in the Go
  module cache. The first build with an empty Go module cache needs
  network access.
  An installed release needs no Go module downloads.

- Changed: agentbox needs no Python on the host. The Go binary reads each
  TOML file of agentbox: your settings, the sources, the egress groups
  and the manifests of the modules. It also edits the lines of
  `config.toml` for `agentbox setup`, and converts the files of agentbox
  v0.1.x to TOML. Except for the TOML changes below, the results are the
  same as before. `install.sh` no longer checks for Python.
- Changed: `agentbox uninstall` reads a `config.env` that is not
  converted with the Go binary. It needs no Python for this.
- Changed: agentbox reads TOML 1.1. v0.5.0 read only TOML 1.0. These
  forms now load:
  - an inline table on more than one line, and a comma after the last
    pair of an inline table, for example in the `servers` of a
    `module.toml`;
  - `\xHH` in a string, for example `"a\x2eexample"`.

  agentbox still refuses a control character in a value, also as `\e`
  or `\x1b`, with the code `control-character`. A time with no seconds
  (`07:32`) now gives the code `date`, not `syntax`. agentbox still
  refuses each date and time.
- Changed: an integer outside the range of a 64-bit signed integer
  (-9223372036854775808 to 9223372036854775807) is now a syntax error.
  v0.5.0 read it.
- Changed: the text of a TOML syntax error is different, because another
  parser reads the file. The error still names the file and the line.
- Changed: the TOML reader has no cache now. v0.5.0 kept one in
  `agentbox/toml/` of your cache directory (usually `~/.cache`). This
  directory stays on disk, and v0.5.0 uses it again after a rollback. If
  you do not roll back, you can remove it:
  `rm -rf "${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/toml"`.
  `agentbox uninstall` removes it with the rest of the cache.
- Changed: in a clone, these scripts now need the Go binary when you
  start them directly: `./run.sh`, `./pi.sh`, `./check-updates.sh` and
  `./release.sh --index`. Each script gets the binary through the
  launcher `./agentbox` in the same directory. The launcher of a clone
  builds the binary. Thus these scripts of a clone need Go 1.26 or newer
  too.

Action:

- Before `agentbox rollback` to v0.5.0 or older, install Python 3.11 or
  newer. These versions need it for each start and for `agentbox setup`.
  README, "Requirements", gives the package for Fedora, RHEL 9 and
  Ubuntu 22.04.
- Before `agentbox rollback` to v0.5.0 or older, remove the TOML 1.1
  forms above from your files and modules. These versions refuse such a
  file with the code `syntax`.

## v0.5.0

Warning: this version runs only on Linux on x86_64 (amd64). On another
system, for example aarch64, do not install it. If you installed it
there, run `agentbox rollback`. After the rollback, do not update: the
next releases also run only on Linux on x86_64.

- Changed: the `agentbox` command now starts a Go binary. The file
  `agentbox` is a small POSIX shell launcher. It checks the system and
  starts `bin/agentbox-linux-amd64` of the release. The binary gives each
  command to the bash scripts of the same version. Thus the commands,
  their options and your files stay the same.
- Changed: agentbox runs only on Linux on x86_64 (amd64). On another
  system, each command stops with `agentbox: error: no build for this
  system (<system>)`. Only `agentbox rollback` works there: the launcher
  gives it to bash, with no binary. It goes back to the version before,
  for example v0.4.2.
- Changed: in a clone, `./agentbox` builds the Go binary at each start,
  and thus needs Go 1.26 or newer (the `go` line of `go.mod`). The build
  goes into `agentbox/build/` of your cache directory (usually
  `~/.cache`), not into the clone. If there is no `go` command, it stops
  and tells you what to do. A release has its
  binary and needs no Go. `./run.sh` needs no binary.
- Changed: settings with a name that starts with `AGENTBOX_` are
  reserved. A module cannot use them. The start skips a module with such a
  setting, with `<KEY> is a reserved name: rename this setting`. The
  settings of the shared modules do not change.
- Changed: `internal` is a command word now. It is for the scripts of
  agentbox, not for you. To open a directory with the name `internal`,
  give it as a path: `agentbox ./internal`.
- Changed: a start now records its directory in `mounted-repos` before it
  checks the modules. Thus a start that stops before the session also
  records its directory. The write goes under the lock
  `mounted-repos.lock`, so two starts at the same time do not lose a
  line. If the start cannot write the record, it stops. README, "Git on
  the host", tells how to remove the line of a directory that you started
  by mistake.
- For maintainers: `release/build-archive.sh` builds the archive with the
  binary in a pinned Go container. Two builds of one commit give the same
  bytes. `release.sh` needs podman and Go, and makes a tag only after a
  passed `box.yml` run on `main` for the commit.

Action:

- If you use agentbox on a system that is not Linux on x86_64, do not
  install this version. If you installed it, run `agentbox rollback`.
  After the rollback, do not run `agentbox update`: the next releases
  also run only on Linux on x86_64.
- If you run agentbox from a clone, install Go 1.26 or newer.
- If a module of yours has a setting with a name that starts with
  `AGENTBOX_`, rename the setting. The steps are the same as for v0.3.0
  (Action, the reserved name).

## v0.4.2

- Fix: with podman 6, agentbox did not remove the sidecars of disabled
  modules or of modules whose access went. `podman ps` showed a template
  error. In podman 6, `.Labels` of `podman ps` is a string. agentbox now
  reads the labels with `podman container inspect`.
- New: pi can use a model server on your host, for example Strata,
  llama.cpp or LM Studio on `127.0.0.1`. Set `AB_LLM_LOCAL_PORT` to its
  port. Two new sidecars, `ab-llm-local-relay` and `ab-llm-local`, bring
  the server to the session as `http://ab-llm-local:<port>`. The server
  stays on the loopback address of the host. `ab-llm-local` forwards
  only the API under `/v1/`, with `GET` and `POST`. README, "Setup: local
  model server", gives the steps and the risks.
- New: `pi-models.json` in your files. If it is there, pi gets a copy of
  it as `~/.pi/agent/models.json`, in place of the file of agentbox. Use
  it to add a provider, such as the local model server. To keep the
  OpenAI API-key mode, copy the `openai` provider of `pi/models.json`
  into it.

## v0.4.1

- Docs: many Go modules also need the egress group `gcs`. For these
  modules, `proxy.golang.org` sends the `.zip` file from
  `storage.googleapis.com`, and `go mod download` fails with `Forbidden`.
  README, Go, and a new row in Troubleshooting tell what to do. The
  default groups stay the same: `gcs` opens all buckets of Google Cloud
  Storage, also for uploads.
- supergateway 4.4.0 for the Tabularis bridge and the bb4 DevTools image
  (before: 4.2.1). It uses zod 4, so GHSA-mrhx-c7xc-m3w5 (zod 3) does not
  apply now. supergateway now pins fixed releases of the MCP SDK
  packages, so agentbox does not override them now. A new override sets
  `cross-spawn` to 7.1.2, and `ws` is 8.23.1: `npm audit` and Trivy now
  find no vulnerabilities. The next start installs the new bridge and
  builds the bb4 image again; you do not have to do anything.
- New egress group `npm` (`registry.npmjs.org`, `registry.yarnpkg.com`),
  not enabled by default. Add `"npm"` to `AB_EGRESS` to install npm and
  yarn packages in the box. README, Node.js, gives the risks.
- Changed: by default, npm does not run install scripts of packages in
  the box (`npm_config_ignore_scripts=true`). To let them run for one
  project, set it to `false` in its `env/<repo>.env`. yarn does not use
  this setting and runs install scripts. The npm cache is now in
  `ab-cache` (`~/.cache/npm`). The next start builds the agentbox image
  again, because the `Containerfile` changed.

## v0.4.0

- New: modules from git. A module from git is a module of another person
  in a git repository. Write a source file
  `mcp-modules.local.d/<name>.toml` (`url`, and optional `ref` and
  `subdir`), or use the new item `g` of `agentbox setup`. README,
  "Modules from git", gives the details.
- agentbox clones such a module into a pending directory and runs nothing
  from it. A consent screen shows the origin, the servers, the egress
  hosts with warnings, the secrets, the images and the mark "runs code on
  the host". The module installs only after your yes. The consent is for
  the URL, the `subdir` and the git tree id of the `subdir`.
- The prompt is `[y/N/s]`. The answer `s` skips this version: no start
  asks for it again until a new version comes.
- The start checks a source with an `https://` URL and no `ref` for a new
  version every `AB_UPDATE_EVERY` seconds. An update shows a summary, the
  full change of `module.toml` and a command to read the change of the
  files, and asks again. `AB_CHECK_UPDATES = false` stops the check. A
  manual run of `./check-updates.sh` checks the modules from git too.
- A module from git gets prefixes: `GITMOD_<MODULE>__` for each setting,
  `git_<module>_` for each secret, and `<module>-` for each server. Its
  code gets the values by the short names, only in the arrays.
- A module from git can have the name of a shared module or of a module
  in `mcp.local/`. Then the start leaves out both modules, and asks you to
  rename the source file.
- When you remove a source file, the next start removes the module. Its
  secrets and images stay. `agentbox uninstall` asks a separate question
  about the images of the modules from git, and `--yes` keeps them.
- The settings `GITMOD_<MODULE>__*` of a module from git that is not
  installed or not allowed yet (no link) give no "unknown key" warning.
  After the removal of its source file, they give the warning.
- `agentbox setup` shows each module from git with its state and origin.
  The new command `a <number>` installs a module, allows it, or allows its
  update.
- In `agentbox setup`, the consent screen also shows when the input is not
  a terminal. Thus a script that pipes input to `agentbox setup` can
  answer the prompt.
- For authors: the code of each module gets `MCP_NAME`, the name of the
  module. The manifest can use `{module}`. A module in `mcp.local/` with
  `rules = "git"` gets the rules of a module from git, with no consent.
  Thus you can test a module before you publish it. With these rules, a
  server needs no `name`. New error codes: `bad-rules`, `rules-in-shared`,
  `bad-module-name`, `bad-short-name`, `reserved-short-name`,
  `no-server-name` and `wide-egress-domain`.
- Changed for all modules: a module cannot use the name of a sidecar or a
  host service that another module in `AB_MCP` owns. Before, a module
  could replace such a sidecar. Now the start of the module stops with
  `<name> belongs to MCP module '<owner>': use another name`, and the
  start leaves it out. If the owner is a module from git, the text is
  `<name> belongs to MCP module '<owner>' (from git): remove '<owner>'
  from AB_MCP or rename its source file`. A container or a host service
  with no owner mark (from a very old agentbox) does not block a name.
- Changed for skill sources: a `subdir` with a `..` part is now an error,
  and the start stops. agentbox now removes a `/` at the start, empty parts
  and `.` parts of a `subdir`. A skill source with such a `subdir` thus
  syncs one more time after the update.

## v0.3.1

- A module with a server URL that is empty in `module.toml` (`url = ""`)
  is now a broken module, with the code `empty-url`. The start leaves it
  out, and its sidecars stay. `agentbox setup` shows the reason in the
  line of the module. `release.sh --index` refuses it too. Before, the
  start removed its sidecars.
- A setting value that gives an empty server URL is now a setting that
  fails, with the code `empty-field`. An example is `url = "{C_URL.port}"`
  with a value of `C_URL` that has no port. The start leaves the module
  out and removes its sidecars, as for each setting that fails.
  `agentbox setup` shows "NOT USABLE" with the reason, and `e <number>`
  lets you correct the value.
- The reason `its server '<name>' has an empty URL` is gone. Both new
  reasons come before a missing Podman secret.
- A TOML file with a terminal control character in a value now fails
  with the code `control-character`. Before, only C0 and DEL failed. Now
  C1 (U+0080 to U+009F) and the bidirectional marks (U+061C, U+200E,
  U+200F, U+202A to U+202E, U+2066 to U+2069) fail too. This applies to
  each kind of file, also `config.toml`: the start stops, as for C0. A
  copy from a web page can add an invisible U+200E. The message names the
  key and the character.
- A message now shows a terminal control character as `\x1b` (C0, DEL,
  C1) or as `<U+202E>` (a bidirectional mark). Before, an item of a list
  setting or a part of a URL showed `?`. A key of `module.toml` in a
  message, and a value from the environment in the status line of
  `agentbox setup`, get the same form.
- A substituted value from the environment with such a character now
  gives `bad-value`. Before, a bidirectional mark passed in each locale,
  and C1 passed with `LC_ALL=C`. A substituted value with bytes that are
  not UTF-8 also gives `bad-value`, with the reason
  `the value has bytes that are not UTF-8`.
- The conversion of the files of v0.1.x uses the same rule. In
  `config.env`, a value with such a character becomes a comment with a
  warning, as for C0. In an egress group or a source, the file is not
  converted.
- `agentbox setup` refuses a typed value with such a character at once,
  and asks again. Before, a pasted U+200E passed, and the save failed. A
  typed value with bytes that are not UTF-8 gets its own reason.
- A cut of a long text in a message or in the menu of `agentbox setup`
  no longer splits a UTF-8 character, also with `LC_ALL=C`.

## v0.3.0

- The loader of the old-format modules is gone. An old-format module is
  an `mcp.sh` with no `module.toml`. v0.2.1 to v0.2.3 loaded such a module
  with a warning. Now the start leaves it out with
  `MCP module '<name>' left out of this session: old format: see README, Converting a module`.
  The other modules start. README, "Converting a module", shows how to
  convert a module.
- The start and `agentbox login` stop and remove the sidecars and the
  host services of an old-format module in `AB_MCP`. agentbox does not
  manage such a module. An old-format module that is not in `AB_MCP`
  gives no warning.
- For an old copy of a shared module in `mcp.local/`, the warning ends
  with `; remove <path> to use the shared module`. agentbox does not use
  the shared module in place of your copy.
- `agentbox setup` shows the reason of the start in the line of a module
  that it cannot read. The reason can be an old-format module or an error
  in its `module.toml`. Before, it showed "(cannot be read)". `e <number>` and
  the toggle of such a module show the reason too.
- `agentbox uninstall` still removes the secrets and images of an
  old-format module.
- The old files of v0.1.x now stay until you remove them with the new
  item `o` of `agentbox setup`. Before, the documents said that they stay
  until v0.3.0. The first start of v0.3.0 still converts the old files,
  so a user of v0.1.x can update directly.
- Item `o` of `agentbox setup` removes the old files that the conversion
  converted. It shows only when at least one old file can go. It shows
  the files that go, each other old file with the reason that it stays,
  and the rollback warning. After a yes, it removes the files at once.
  It never removes `env/<repo>.env`. README, "Removing the old files",
  gives the rules and the reasons.
- While at least one old file can go, a start shows one line at most one
  time a day: `agentbox: <N> old files of v0.1.x can go: agentbox setup, item o`.
  The start does not ask "start the session?" for this line, and
  `agentbox login` does not show it.
- The conversion message and the save note of `agentbox setup` now say:
  "The old files stay. To remove them, use agentbox setup, item o."
- A setting of a module cannot have a reserved name. agentbox sets the
  settings of a module as shell variables. Thus a setting `PATH`, `IFS`
  or `AB_MCP` could change the shell or agentbox. The reserved names are:
  - the prefixes `AB_`, `MCP_`, `GITMOD_`, `BASH`, `GIT_`, `LD_`, `XDG_`
    and `LC_`;
  - the names of the shell and of bash;
  - the names of the code of agentbox.

  README, "Reserved names", lists them. The settings of the shared modules
  do not change.
- A module with a setting that has a reserved name is left out with
  `MCP module '<name>' left out of this session: <KEY> is a reserved name: rename this setting`.
  What the module runs stays for open sessions. `agentbox setup` shows
  "NOT USABLE" with the same reason. The menu does not set, show or save
  such a setting.

Action:

- Stop your sessions of v0.2.x first. The first start of v0.3.0, or
  `agentbox login`, stops the sidecars of your old-format modules.
- If you have an old-format module in `mcp.local/`, convert it to
  `module.toml`. README, "Converting a module", shows the steps.
- If the start says that a setting has a reserved name, rename the
  setting:
  1. In `module.toml`, change the name in `[settings.<KEY>]`, in each
     `for_each = "<KEY>"`, and in each substitution (`{<KEY>}`,
     `{<KEY>.field}`).
  2. In `mcp.sh`, change each `$<KEY>`, `${<KEY>...}`, `MCP_ITEMS[<KEY>]`
     and `MCP_FIELD[<KEY>.<field>]`.
  3. In `config.toml` (or the file of `AB_CONFIG`) and in each
     `env/<repo>.toml`, change the key. If you export the setting, change
     the name in your environment too.
  4. Run `agentbox setup`.
  5. Make sure that the module shows no "NOT USABLE".
- If `agentbox setup` shows item `o`, read its list. After the removal,
  `agentbox rollback` to v0.1.x does not find your settings. A rollback
  to v0.2.x still works. Then remove the old files with a yes.

## v0.2.3

- A URL setting with a query or a fragment, such as a Grafana URL from the
  browser with `?orgId=1`, stays refused. Now the message also names the
  part to remove, for example `remove the part from "?": "?orgId=1"`.
  grafana and graylog now remove each `/` at the end of the URL, not
  only one.
- The message of a failed list setting names the first bad item again.
  v0.2.0 named all bad items, in a different form. The form is now
  `<place>: <KEY>: '<item>': <reason> (<check>)`. The v0.2.1 notes said
  that the message does not name the item. The message shows at most 40
  characters of the item, and a control character becomes `?`.
- A new line or a carriage return in the value of a list setting from
  the environment now separates items, for example
  `AB_MCP=$'grafana\ngithub'` or `GH_OWNERS=$'a\nb'`. Before, agentbox
  used only the first line.
- A start with no change writes no index file of an MCP module in
  `~/.cache/agentbox/modules/`. agentbox writes the index only when it
  changed. With the eight shared modules, this makes each start about
  90 ms faster. `agentbox uninstall` finds the same images and secrets.
- `agentbox uninstall` reads a damaged index file of an MCP module in
  `~/.cache/agentbox/modules/` better:
  - It keeps the last names of a file with no NUL at the end. Before, it
    lost them, and their secrets stayed.
  - A new line in a list of the index now separates names, also at a start
    and in `agentbox setup`. Before, agentbox used only the first line.
    agentbox writes no new line there, but a file from outside agentbox
    can have one.
  - For an index file that it cannot read, it shows
    `agentbox: cannot read <file>, so its secrets stay: ...`, and the same
    line for the images. Before, bash showed its own error.
- woodpecker: the copy of `WOODPECKER_CA` now has the fixed name
  `woodpecker-ca.pem`. Before, the copy kept the name of your file. A CA
  file named `.module` or `nginx.conf.template` replaced a file of the
  sidecar, and nginx did not start. A name with `:` broke the mount. The
  old copy stays in `~/.cache/agentbox/sidecars/ab-mcp-woodpecker/` until
  agentbox removes the module, for example when you disable it. The old
  copy does no harm.
- Better messages for a module that you write or copy:
  - A module with `[images]` in its `module.toml` and no `mcp.sh` starts
    no sidecar. Now agentbox shows a warning: copy the full directory of
    the module.
  - The messages of bb4 about a missing `package-lock.json` and of the
    tabularis bridge install name the directory of the module. A copy in
    `mcp.local/` shows its own path.
  - The `duplicate-secret` message has two texts: one for a name in
    `[secrets]` and in `own_secrets`, one for a name two times in
    `own_secrets`.
  - `TABULARIS_PORT` now has the `port` check. A value that is not a port
    gets the message of the check, for example `not a port: ... (port)`.
    A port below 1024 gets `TABULARIS_PORT must be 1024 or more, got
    '<port>'`.
- For developers: `tests/run.sh` now counts the skipped tests, for
  example `197 passed, 0 failed, 2 skipped`. Under the summary, it shows
  each skipped test and the reason, for example a missing `script`. An
  exported setting of an MCP module, such as `TABULARIS_PORT` or
  `GH_OWNERS`, no longer changes the tests.
- A new shared pi extension source, `pi-idle` (ZoRDoK/pi-idle). It shows
  the state of pi in the title of the terminal tab: a spinner while pi
  works, and `✓` when pi waits for you. Enable it with `AB_PI_EXTENSIONS`
  or in `agentbox setup`. In tmux, add `set -g set-titles on` to
  `~/.tmux.conf`.
- With `GH_OWNERS`, the `NO_PROXY` of the session now has `ab-mcp-github`
  one time. Before, it had the host one time for each server. Nothing else
  changes.

## v0.2.2

- An agent that stops or crashes can keep terminal modes on, for example
  mouse reports, bracketed paste or application keys. Now agentbox resets
  these modes and shows the cursor after the container of a session or of
  `agentbox login` stops. It does this only at a terminal and does not
  clear the screen. The exit status of the session does not change.
- Each session adds one line to `~/.cache/agentbox/sessions.log`: the
  times, the container, the agent, the exit status and the repository.
  The log keeps the last 1000 lines. After a crash (exit 139 or 134) or
  a SIGKILL (exit 137), agentbox shows the command to look further. The
  session container has the label `agentbox.repo`. README, "When the
  agent crashes", tells more.
- A new shared pi extension source, `pi-review`
  (earendil-works/pi-review). It gives pi `/review` and `/end-review`.
  Enable it with `AB_PI_EXTENSIONS` or in `agentbox setup`.

## v0.2.1

- Each shared MCP module has a manifest, `module.toml`: its description,
  settings, secrets, servers, images and egress hosts, as data. `mcp.sh`
  keeps only the code of a module. context7 has no `mcp.sh`. README,
  "Writing a module", describes the format, and "Converting a module"
  shows how to convert a module of the old format.
- Your settings files do not change. The settings of v0.2.0 work as they
  are: a port as a string or a number, and a list as an array or as a
  string with spaces or commas.
- A module of the old format (only `mcp.sh`) in `mcp.local/` still works.
  Each start shows a warning for it while it is enabled. A module with a
  `module.toml` and old `MCP_*` variables in its `mcp.sh` is left out with
  the reason.
- The modules check their settings with five built-in checks (`url`,
  `url-base`, `port`, `name`, `file`). All modules give a failed check in
  one message form: `<place>: <KEY>: <reason> (<check>)`. The place is the
  file and the line of the value (`config.toml:12`), `environment`, or the
  line of a default in `module.toml`. The start shows only the first failed
  setting of a module. The message of a list setting does not name the bad
  item.
- The checks refuse some values that v0.2.0 took. A module with such a
  value is left out, agentbox removes what it runs, and `agentbox setup`
  shows "NOT USABLE":
  - `GRAFANA_URL` and `GRAYLOG_URL` (no check before): a query
    (`?orgId=1`, which Grafana adds to browser URLs), a fragment (`#...`),
    `user@` in the host part, `@` in the path, `_` in a host, a scheme in
    uppercase, a host that ends with `.`, an IPv6 host, a port with a `0`
    at the start, a port above 65535 or an empty port, and a character in
    the path other than letters, digits and `. _ ~ : / % + = , ! * -`.
  - `WOODPECKER_URL`: a character other than a letter, a digit, `-` or `.`
    in the host (such as `_`); a host label with `-` at the start or the
    end; an empty label (`ci..example`, a host that ends with `.`); a port
    above 65535, with a `0` at the start, empty or not digits; a second
    `:` in the host part; no host.
  - `WOODPECKER_CA`: a missing or unreadable file now leaves the module
    out and removes its sidecars. In v0.2.0, the start of the module
    stopped, and open sessions kept the sidecars.
  - `BB4_USER`: a `-` at the end, `--`, and more than 39 characters.
  - `GH_TOOLSETS`: a toolset with a character other than `a-z` and `_`,
    and a value of only commas or spaces.
- `GH_TOOLSETS` is a list setting. Spaces and commas separate the
  toolsets, and nginx gets them joined with a comma, each once:
  `"repos issues"` and `"repos, issues"` become `repos,issues`.
- `GH_OWNERS`: a tab between names separates the names. A bad name
  gives the message of the `name` check, not the list of the bad names.
- `agentbox setup` shows the help of a setting when it asks for the value.
  It writes a list setting of a module as an array (`GH_OWNERS = ["acme"]`,
  `GH_TOOLSETS`).
- `agentbox uninstall` finds the images and secrets of the modules in an
  index: `mcp/<name>/module.index` of the release, and a file in
  `~/.cache/agentbox/modules/` that each start writes. `agentbox setup`
  adds the owner tokens that it stores.
  Uninstall without Python now removes them too. It removes each
  `github_pat_<owner>` that a start or `agentbox setup` of v0.2.1 or later
  used, also for an owner that you removed from `GH_OWNERS`. If it cannot
  read a manifest or `config.toml`, it removes only the owner tokens of
  the index, and says so. Without Python, it cannot read `config.toml`.
  The same is true when one owner in `config.toml` is bad. If it cannot
  find the names of a module at all, it says so too. If you keep the
  secrets, uninstall keeps `~/.cache/agentbox/modules`. An
  `agentbox uninstall --all` of a new install or a clone uses it.
- `agents/AGENTS.md.example` has a new section "Services and forwards".
  It tells the agent to look for the services of the box before it
  installs its own database or queue.

Action:

- If you have your own `~/.config/agentbox/AGENTS.md`, copy the section
  "Services and forwards" from `agents/AGENTS.md.example` into it.
- If you have modules in `mcp.local/`, convert them to `module.toml`
  before v0.3.0, which removes the old format. README, "Converting a
  module", shows the steps.
- v0.2.0 cannot run a module with a `module.toml`. Before
  `agentbox rollback` to v0.2.0, move the converted modules and the copies
  of shared modules out of `mcp.local/`.
- If a check now refuses a value of yours, the start names the setting.
  Correct the value in `config.toml`.

## v0.2.0

- Your settings are in `config.toml`, a flat TOML file, not in
  `config.env`. A list is an array (`AB_MCP = ["grafana", "bb4"]`), a flag
  is `true` or `false`, and a number has no quotes. The settings of one
  repository are in `env/<repo>.toml`, in the same form. `env/<repo>.env`
  does not change. `config.toml.example` replaces `config.env.example`.
- An environment variable still overrides a setting. In the environment, a
  list is a string with spaces or commas (`AB_MCP="grafana bb4"`).
- agentbox refuses a float, a date, a table, a quoted key and a multi-line
  string, with the file and the line. Put versions in quotes:
  `AB_PYTHON_VERSIONS = ["3.12", "3.13"]`. A key that agentbox and the
  enabled modules do not know gets a warning with its line. The settings
  of a module that is not enabled get no warning.
- Skill sources, pi extension sources and egress groups are `.toml` files
  with lowercase keys and arrays:
  - a skill source: `url`, `only`, `prefix`, `ref`, `subdir`;
  - a pi extension source: `url`, `ref`, `needs_skills`;
  - an egress group: `hosts`. A host can have a comment on its line.

  An unknown key, or a missing `url` (`hosts` in a group), is an error,
  with its line.
- The first start, or `agentbox setup`, converts your files one time:
  - `config.env`, or the `.env` file of `AB_CONFIG`;
  - `env/<repo>.conf`;
  - the `.conf` files in `skills.local.d/`, `pi-extensions.local.d/` and
    `egress.local.d/`.

  The start names each converted file. In a source, a key that the new
  format does not know becomes a comment, with a warning. In the settings
  files, each key stays a setting. A flag or a number with a wrong value,
  a line that is not `KEY=VALUE` and a second line of the same key become
  a comment, with a warning. `converted.list` in `~/.config/agentbox`
  (`AB_HOME`) lists the converted files. To convert a file again, remove
  its line from the list (README, "Conversion to TOML").
- While a `.conf` file of yours is not converted, agentbox does not use
  the shared file of the same name in its place.
- The conversion reads a skill or pi extension source with the parser of
  `config.env`. This parser removes quotes, `export ` and a ` # note` at
  the end, and it reads an indented line. The parser of sources in v0.1.x
  did not. If your `.conf` had such a line, agentbox now uses its value
  (an indented `REF=v1` now pins the source), and the first start syncs
  that source one more time.
- `agentbox setup` edits `config.toml` line by line. It keeps your
  comments and the order of the lines. It does not change a key whose
  value is on more than one line, and says why. It no longer writes
  `config.env`.
- agentbox needs Python 3.11 or newer on the host to start a session and
  to run `agentbox setup`. `install.sh` checks for it and tells you how to
  install it. `agentbox update`, `rollback` and `uninstall` work without
  it. Without it, `agentbox uninstall --all` cannot read `GH_OWNERS`: it
  keeps the `github_pat_<owner>` secrets and says so.
- The conversion uses `flock` (util-linux), so that only one start
  converts at a time.

Action:

- Read the converted files that the first start or `agentbox setup`
  names. The old files stay unchanged until v0.3.0, for
  `agentbox rollback`. After a rollback, v0.1.x reads only the old files,
  and v0.2.0 reads only the TOML files.
- If you do not have Python 3.11 or newer, install it before the update.
  README, "Requirements", gives the package for Fedora, RHEL 9 and
  Ubuntu 22.04.
- If `AB_CONFIG` names a `.env` file, change it to the `.toml` file next
  to it after the first start. Before a rollback, set it back to the
  `.env` file: v0.1.x cannot read a TOML file.
- If `AB_CONFIG` names a file without `.env`, do these steps before the
  first start:
  1. Copy the file to a name with the `.env` extension.
  2. Set `AB_CONFIG` to the copy.

## v0.1.14

- The settings of a module that is not enabled (for example, bb4 was
  configured and then removed from `AB_MCP`) no longer give "unknown key"
  warnings in `config.env`. agentbox ignores them. A key that no module
  has still gives the warning.

## v0.1.13

- New shared sources for ponytail (DietrichGebert/ponytail), a "lazy
  senior dev" prompt. The skill source `ponytail` gives both agents the
  skill and `/ponytail-review`, `/ponytail-audit` and other commands.
- The pi extension `ponytail` adds the rules at each turn of pi, with
  `/ponytail lite|full|ultra|off`. Its commands call the skills, so enable
  both sources for pi. agentbox does not enable them by default.
- A skill source can set `SUBDIR`: the directory in its repository where
  agentbox looks for skills. Use it for a repository that also keeps copies
  of its skills for other agents, as ponytail does.
- A pi extension source can set `NEEDS_SKILLS`. The start of pi says so
  when such a skill source is not in `AB_SKILLS`. The ponytail extension sets
  it.
- A disabled pi extension whose install stopped before its record is
  removed too.
- github: more resource owners. A fine-grained token has one owner, so
  `GH_OWNERS` lists the others. Each owner gets its token
  `github_pat_<owner>` and the MCP server `github-<owner>`. The same nginx
  serves them and keeps the tokens. `agentbox setup` asks for the tokens.
  `agentbox uninstall --all` removes the tokens of the owners in
  `config.env`, and no other secret with that prefix.

## v0.1.12

- pi extensions from git. The sources are in `pi-extensions.d/` (shared:
  `pi-subagents`, `pi-prompt-history`) or in `pi-extensions.local.d/`
  (yours). Enable them with `AB_PI_EXTENSIONS` or in `agentbox setup`.
- The next start of pi installs them on the host with
  `sync-pi-extension.sh`. It makes a new clone and checks that it is an
  extension. For dependencies, it runs `npm ci` without scripts, and it
  accepts only packages from the npm registry. This needs npm on the host.
- The update check offers new commits of an extension. It installs them
  only when you answer yes. An extension that you put into
  `pi-extensions/` yourself stays as it is.
- A skill source or a pi extension source with a `REF` that names a branch
  works now. Before, the sync failed for a branch; a tag or a commit
  worked.

## v0.1.11

- bb4: the server for the pages of the browser is now `bb4-devtools`, not
  `chrome-devtools`. The old name is the name that the instructions of
  chrome-devtools-mcp give for a server that you register yourself.
- These module faults leave the module out of the start, with the reason:
  a server marked `caller` without an `MCP_CALLER_SECRET`, two servers
  with the same name, a server or module without a URL, and an mcp.sh
  that does not parse. Before, the first two failed quietly in the
  session, and the last two stopped the whole start. Without a URL (an
  emptied setting), the sidecars of the module are removed.
- Modules check their settings in a new optional `mcp_check`. The start
  and `agentbox setup` both run it. If a setting of woodpecker or
  tabularis is not correct, the start now removes what the module runs,
  as for bb4 and for an emptied setting. Before, open sessions kept it.
- A module that is left out for a setting or a secret is removed at once,
  not at the end of the start.
- `agentbox setup` shows "NOT USABLE" and the reason under a module that
  the start would leave out. It also says so when you enable the module.
  If podman cannot list the secrets, setup still opens and shows them as
  MISSING.
- When podman cannot start the sidecar of a module, the warning before the
  session gives the error of podman as the reason (its `Error:` line, or
  else its last line). The output of podman, such as the progress of an
  image pull, shows as it comes.
- When `dbhub.toml` is refused, the warning gives the reason, not "see the
  output above".
- The warnings of the update check are in the list before the session
  too: an image or skill source that could not be updated, and a skill
  record that is not correct. "Could not check" is not in the list,
  because offline it would ask at every start.
- The update check also reminds you when the base of an image that a
  module builds (`agentbox-bb4-devtools`) is a month old.
- A module in `AB_MCP` that this version does not have keeps only the
  sidecars with its mark, not all sidecars with its name prefix.
- A module whose mcp.sh does not parse adds no "unknown key" warnings for
  its settings.
- `agentbox uninstall` also finds the images of a module of yours when
  `MCP_IMAGES` or the image variable is indented, in single quotes, or
  written as `${VAR}`.
- The start looks up the ID of the agentbox image once. The bb4 devtools
  image is built again once, because its fingerprint is now made like the
  fingerprints of the other images.
- New egress group `chatgpt` (`chatgpt.com`), not enabled by default: pi
  with "OpenAI Codex (legacy)". A business ChatGPT account refuses "Sign
  in with ChatGPT" ("operation not permitted"); the legacy provider is the
  way for it, and the README now says so. A group of yours with the same
  name (`egress.local.d/chatgpt.conf`) replaces this one.
- README: rewritten by the ASD-STE100 rules (Simplified Technical
  English). The facts, commands and links are the same.

Action: if permission rules (`.claude/settings*.json`) or other files of
yours name the page tools of bb4, change `mcp__chrome-devtools__` to
`mcp__bb4-devtools__`.

## v0.1.10

- New MCP module `bb4`: a remote browser on a browser server, one per
  user, that the agent drives. Two servers: `bb4`, the server's own (start
  and set up the browser), and `chrome-devtools` (open pages, read, click,
  type, screenshots), chrome-devtools-mcp in a sidecar built here from
  pinned packages, without usage statistics or CrUX. Settings `BB4_URL`,
  `BB4_USER`, `BB4_DEVTOOLS_PORT`. The browser reaches the whole internet
  past squid's allowlist, so every start warns in capitals while it is on.
  See README, Remote browser (bb4).
- A module can register more than one MCP server (`MCP_SERVERS`).
- A module in `AB_MCP` that this version does not have (one of a newer or
  older version, or a typo) is left out with a warning, like a module that
  cannot run, instead of stopping the start; sidecars of it that another
  version runs stay. Only a name that is not one
  (`../etc`) still stops it.
- Tabularis bridge: `@modelcontextprotocol/node` 2.1.0 and
  `@hono/node-server` 2.1.3 under supergateway, for a vulnerability in not
  limiting the size of a request (GHSA-f897-62hf-6gxq). `@hono/node-server`
  2.x goes past the range `@modelcontextprotocol/node` declares (^1); the
  SDK itself accepts it, and both bridges were checked with it. The first
  start with tabularis installs the bridge anew (the npm registry once).

## v0.1.9

- Faster start: a sidecar that needs no change costs two podman calls
  instead of five, the Podman secrets are listed with one podman call
  (twice per start) instead of checked one by one, and the dbhub module parses `dbhub.toml` in a
  container only when it, the module or the agentbox image changed.
- An MCP module that cannot run no longer stops the start: one without its
  settings or secrets, or whose start fails (a bad `WOODPECKER_URL`, a
  refused `dbhub.toml`, the Tabularis bridge failing to install), is left
  out of that session with a warning saying why, and the session starts
  with the other modules. If its start failed, what the module already
  runs stays for the sessions using it, unless that start had already
  replaced it, or the error means access should go (a deleted
  `dbhub.toml`, a woodpecker network that is not `--internal`, another
  program on the Tabularis port). A module without its setting or secret
  loses its sidecars, as one taken out of `AB_MCP` does: deleting a
  token's secret takes the access away. A module's sidecars, their cache
  copies and its host services carry its name as a mark
  (`agentbox.module`), and are kept or removed by that, never by a name
  that only starts like another's.
- README, GitHub (MCP): a token that can write Contents, or a classic
  token, lets the agent commit on GitHub around your local git; how to
  check yours.
- The warnings of a start scrolled away under the agent's screen. At a
  terminal, agentbox now lists them again right before the session and
  asks whether to start it (Enter: yes). No question without a terminal,
  with `-p`/`--print`, for `agentbox shell` with a command, or with
  `AB_WARNINGS_ASK=0` in `config.env`.

Action: none. The first start after the update recreates the MCP
sidecars once and restarts the Tabularis bridge once (they get the
mark).

## v0.1.8

- New MCP module `dbhub`: SQL databases you list in
  `~/.config/agentbox/dbhub.toml`, read only, through `bytebase/dbhub`. The
  agent searches schemas and runs queries; agentbox gives each database a
  read-only `execute_sql`. DBHub never reads your file: agentbox parses it
  and writes DBHub's config from the sources alone, and refuses anything
  else there. The passwords stay out of the session. See README, DBHub
  (MCP).
- A sidecar's copies in the cache go when its module is turned off.
- `agentbox uninstall` also removes the images of the woodpecker and dbhub
  modules, which it missed (a module names its image through a variable).

## v0.1.7

- New MCP module `woodpecker`: Woodpecker CI's repositories, pipelines,
  step logs and configs, read only, through `rtuszik/woodpecker-mcp`. The
  Woodpecker token stays in nginx, which lets the server read only (GET
  and HEAD); the server is on an --internal network of its own with nginx,
  without squid or outside DNS. See README, Woodpecker (MCP).
- A sidecar is recreated when a Podman secret it holds is made anew: a
  token renewed with `e <number>` in `agentbox setup` takes effect at the
  next start, without `AB_RESTART=1`. The first start after the update
  recreates every sidecar that holds a secret once.
- pi with a ChatGPT subscription stopped with "EACCES ... models.json" when
  it had once run with an API key: the mount of models.json had left an
  empty, root-owned file in pi's home volume, which pi then read in its
  place. The files a session may get (pi's models.json and AGENTS.md,
  Claude Code's CLAUDE.md and status line) are now always mounted, a
  neutral one when there is nothing to put there (models.json without
  overrides, an empty AGENTS.md), so no leftover is ever read.
  Without `~/.config/agentbox/AGENTS.md`, Claude Code's `~/.claude/CLAUDE.md`
  in its volume (written by `/memory` or `#` notes) is now covered by an
  empty read-only file, and so is a `models.json` in pi's volume in
  subscription mode: instructions for every session go in AGENTS.md.
  agentbox warns at each start while such a file of yours is there, with
  the commands to read and remove it.

## v0.1.6

- `fd` in the image (Debian's `fd-find`): pi uses it for file search and
  warned "fd not found" at every start.
- pi in API-key mode failed in an installed version with "EACCES ... models.json",
  and Claude Code's status line was not shown: both files were mounted from
  the read-only installed code, which podman cannot relabel for SELinux.
  Sessions now mount copies from `$XDG_CACHE_HOME/agentbox/session/`
  (default `~/.cache`).
- Every start prints which agentbox runs: `agentbox v0.1.6`, or
  `agentbox dev (<path>)` from a clone.
- `agentbox update` shows the changes of every release it brings, skipped
  ones included, newest first. (The update to v0.1.6 itself still runs the
  older code and shows only this section.)

Action: none. The first start after the update rebuilds the agentbox image
once, a few minutes.

## v0.1.5

- `agentbox setup`: a menu for `config.env`. It turns MCP modules, skill
  sources, egress groups and Trivy on and off, shows each module's settings
  and secrets, asks for them (hidden for secrets, which `e <number>` also
  replaces, for a renewed token), and edits the file in place (comments
  kept, the old one as `config.env.bak`). Tab completes it too.
- Modules can say what to type for a secret (`MCP_SECRET_HELP`) and how to
  store it (`mcp_secret_value`); graylog turns the token into its basic-auth
  value.
- Tabularis bridge: supergateway and every package under it come from
  `mcp/tabularis/bridge/package-lock.json`, installed with
  `npm ci --ignore-scripts`: npm checks each package against its hash, and
  no package's install script runs on your host. Before, `npx` resolved the
  dependencies itself at the first start.
- The MCP SDK packages supergateway pins are replaced with releases that
  fix vulnerabilities, two of them in serving several sessions at once.
- If the install fails (no npm registry, say), the start stops and says to
  take `tabularis` out of `AB_MCP` to start without it.

Action: none needed. The first start with `tabularis` installs the bridge
(Node.js with npm on the host, and the npm registry once) and restarts it.
`npx` is no longer used: its cache of the old, unpinned tree can go with
`rm -rf ~/.npm/_npx`.

## v0.1.4

- New MCP module `tabularis`: the database connections saved in the
  Tabularis desktop app, through its built-in MCP server. Passwords stay on
  the host; Tabularis's read-only mode and write approvals apply. It runs a
  bridge on the host (supergateway, as a transient systemd user service) and
  needs Node.js there. See README, Tabularis (MCP).
- Modules can run a program on the host with `start_host_unit`, and name
  secrets they create in `MCP_OWN_SECRETS`. `agentbox uninstall` stops such
  services and, with `--all`, removes those secrets.

## v0.1.3

- With git-guard, agentbox writes `~/.config/environment.d/agentbox.conf`
  (`~/.local/bin` first in `PATH` for the whole desktop session, editors
  included; `core.fsmonitor` off for any git): at install, and at the next
  start of an installed version that has git-guard but not the file. Once
  per installation: delete it to do without. A file that is there is never
  changed, and uninstall removes only the one agentbox wrote.
- README: the install steps find the latest release themselves.

Action: if agentbox says it wrote the environment.d file, log out and back
in.

## v0.1.2

- Tab completion for `agentbox` in bash (`completions/agentbox.bash`),
  linked at install and at every update.
- README: copying out of a session (OSC 52, kitty).
- Sidecars follow their image: squid after a rebuild (v0.1.1 rebuilds it
  once) and MCP images after a pull, without `AB_RESTART=1`.
- `agentbox login` on podman before 4.7 (no `secret create --replace`), and
  without building the squid image it does not use. A token pasted over
  several lines is kept whole; with another `AB_AGENT` it says which.
- `agentbox update`: a release missing a file is reported, not a silent
  exit; the download is removed after a failure; an install interrupted
  earlier no longer breaks the next one.
- `release.sh` deletes its tag again when it stops before the tag is
  pushed.
- `run.sh` refuses to mount the other installed versions (`agentbox
  rollback` would run code a session changed) and git-guard's directory.
- `install.sh` never puts git-guard over a `~/.local/bin/git` of your own.
- `agentbox update` and the update check no longer offer an older release
  as an update.
- The `docker.io/ubuntu/squid` image goes when an `ab-egress` still on it
  moves to the local squid; one that is merely there, maybe yours, stays.
  `agentbox uninstall` also removes images replaced earlier that a session
  still held, and with `--all` names the secrets and files it removes.
- The month-old reminder for the agentbox and squid images counts from the
  last build that pulled the base image, not from any rebuild.
- Trivy: a removed `ab-trivy` volume is filled again at the next start.

Action: open a new terminal tab after the update for Tab completion.

## v0.1.1

- Images rebuilt when their `Containerfile` or build settings change:
  a changed `AB_TRIVY`, `AB_PYTHON_VERSIONS`, `AB_GO_VERSION`,
  `AB_GOLANGCI_LINT_VERSION` or `AB_GRAPHIFY_EXTRAS` applies at the next
  start, no `AB_UPGRADE=1` needed. Each image carries a fingerprint of what
  it was built from (label `agentbox.build`).
- git-guard skips any copy of itself when it looks for the real git: with
  two copies in PATH (an installed one and another) each called the other
  forever. Hit by `tests/run.sh` on a host with git-guard installed.
- README: an Uninstall section; release, license and platform badges.

Action: none. The first start after the update rebuilds the agentbox and
squid images once (images from v0.1.0 have no fingerprint), a few minutes.

## v0.1.0

The first release.

- Claude Code, pi or a plain shell (`agentbox shell`) in a rootless Podman
  box: internal network only, no host credentials, no capabilities, read-only
  agent binary, external DNS cut off.
- Egress only through squid, by host groups (`AB_EGRESS`, `egress.d/`,
  `~/.config/agentbox/egress.local.d/`).
- Squid built here from Debian (`Containerfile.squid`), not pulled: its
  packages follow `AB_UPGRADE=1`; the update check reminds when the
  agentbox and squid images are a month old.
- MCP servers as modules (`AB_MCP`): context7, grafana, graylog, github.
  Tokens stay in sidecars; the agents send per-module caller tokens.
- Skill sources (`AB_SKILLS`, `skills.d/`), vendored with a prefix, no
  symlinks; update check every 6 hours (`check-updates.sh`).
- Local dev containers (`AB_SERVICES`) and services outside the box
  (`AB_FORWARD`, globally or per repository).
- Your files apart from the code, in `~/.config/agentbox/`.
- Trivy in the box (`AB_TRIVY=1`), its database fetched outside the session;
  CI reports fixable HIGH/CRITICAL issues in agentbox's images daily.
- `git-guard`: host git refuses repositories whose `.git` a session
  redirected (README, Git on the host).
- `agentbox login`: the Claude Code token through a browser sign-in in the
  box, also offered at the first start without one.
- Installation and signed updates: `install.sh`, `agentbox update`,
  `agentbox rollback`; `agentbox uninstall` removes it all again.
- Checks: `tests/run.sh` with a podman stand-in and real git attacks;
  `tests/escape.sh` inside a real box, also in CI.

Action: from a clone used before, move your files as `run.sh` tells you
(README, Your files), then install `git-guard` (README, Git on the host).
