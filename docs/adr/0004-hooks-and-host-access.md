---
status: accepted
---

# Modules as data, Hooks in a sandbox, and three kinds of Host access

A Module describes its Sidecars as data in a Manifest of format 2:
images, networks, environment, Secrets, files, arguments, and a short
list of built-in Checks, transforms of values and conditions on values.
The Manifest has no other logic. What the Manifest cannot describe goes
into a Hook: a program of the Module that runs only in a container with
no network, no capabilities and a read-only root. A Hook gets JSON and
answers JSON, and its answer only fills the slots that the Manifest
declares. agentbox, not the Module, starts all containers, networks and
Secrets. Among the shared Modules, only dbhub has a Hook.

A Module gets nothing on the host except three kinds of Host access: a
host file (read-only, as a copy), a relay to a host TCP port on
127.0.0.1, and a host program that speaks MCP over stdio. agentbox runs
the host program as a user unit behind a bridge in its own binary. A
Module from git may use all three. Its Consent screen lists each one,
and marks the relay and the host program as code that runs on the host
with your rights.

One set of rules applies to all Modules in format 2, also to the shared
ones. A value that the Manifest gives needs no confirmation: the
signed release or the Consent covers it. A path, port or command that
your Settings or your environment give needs a confirmation; a save in
`agentbox setup` is a confirmation, and the menu says so before the
save. agentbox refuses a path in a place that an agent can write. It
also refuses a path that another user (not root) owns, or with a parent
that others or a group can write. A parent that only the private group of
the user can write is accepted.

Script modules (a Manifest of format 1 and an `mcp.sh`) stop loading one
release after the release that completes format 2 and opens it for your
Modules and for Modules from git. A format-1 Manifest without
code stays valid as a part of format 2.

## Considered Options

- **Keep `mcp.sh` as bash functions that call the core.** The interface
  of the core stays in bash, and a Module from git runs code on the host.
- **Only a Manifest, no Hooks.** Some Modules need a computation, such
  as the config of dbhub.
- **Hooks as programs on the host, or as WebAssembly.** On the host, they
  need interpreters and run with your rights. WebAssembly is hard for
  authors and adds a runtime to the core.
- **No Host access for a Module from git.** The user chose to allow it,
  with a full list on the Consent screen.
- **Confirmations only for Modules from git.** One rule for all Modules
  comes first. The confirmation in the menu save keeps the cost low.
- **A compatibility layer for `mcp.sh`.** It keeps the bash interface
  that this decision removes.

## Consequences

- This record replaces the part of ADR 0002 that says that `mcp.sh` of a
  Module from git runs on the host, when Script modules stop loading.
- After the update to the release with this rule, you confirm each
  existing host value one time.
- A Module from git cannot build an image locally. Its images and its
  Hook image use `@sha256`.
- Code of a Module from git runs only with a proof that its tree has a
  Consent; the Hook runner checks the record again.
