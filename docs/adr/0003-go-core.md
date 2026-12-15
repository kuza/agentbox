---
status: accepted
---

# A Go core, moved step by step, with a shell launcher

agentbox moves from bash to Go. The Go binary is the entry point from the
first step. It gives the parts that are not moved yet to the old bash
scripts, and each step is a release that you can install and roll back.
The main goal is a full-screen `agentbox setup` menu. Other goals are a
host with no Python and code that tests can reach.

A release archive keeps its name and its files that older versions read
(`VERSION`, `CHANGELOG.md`, `git-guard`, `completions/agentbox.bash`,
`release/allowed_signers`). The file `agentbox` at the top of the archive
stays a small POSIX shell launcher, because `~/.local/bin/agentbox` links
to it in each installed version. It starts the binary for the system, now
only linux/amd64. `release.sh` builds the binary in a pinned Go container
and makes the archive in a fixed way, and CI builds it again and compares
the checksums. One SSH signature covers the archive, as before.

All that agentbox writes on disk or in Podman keeps its format and its
names: records, caches, labels, names of containers, Secrets and units,
and the lock protocol. Thus a rollback to a bash version works.

## Considered Options

- **Python, or Rust.** Python keeps Python 3.11 on the host for good.
  Rust takes more time to write and gives little more here.
- **Keep bash and Python.** The setup menu and the tests stay hard to
  change.
- **Rewrite all, then switch in one release.** No benefit for a long
  time, and a large risk at the switch.
- **Bash as the entry point, Go below it.** Bash then sets the structure
  of the Go code.
- **One archive for each architecture.** An older `agentbox update` cannot
  choose between archives.
- **Build in CI and sign there.** The signing key would go to CI.

## Consequences

- After step 1, Python is not needed on the host. It is still needed to
  roll back to a version before that step.
- `git-guard` stays bash until a later decision.
- The parts that depend on the operating system are behind small
  interfaces. Only Linux has an implementation; macOS is a later project.
- This record replaces the part of ADR 0001 that needs Python on the
  host, when step 1 is released. ADR 0001 has a "Changed in step 1 of
  the Go core" section for it.
