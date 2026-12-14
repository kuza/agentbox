#!/usr/bin/env bash
# build.sh: build the Go binary of agentbox from the sources of this clone.
# The launcher (agentbox) of a clone runs it at each start, and
# tests/run.sh one time for each run.
#
#   ./build.sh <file>   build the binary into <file>, with mode 700
#
# Each call builds. The Go build cache makes a build with no change short.
# Needs Go, at least the version of the go line in go.mod.
# GOTOOLCHAIN=local: go never downloads another Go. GOFLAGS=-mod=vendor and
# GOWORK=off: the modules come only from vendor/, also with a go.work file
# in a parent directory or GOFLAGS of your own.
set -euo pipefail

ROOT="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")" && pwd)"

if (( $# != 1 )) || [[ -z "$1" ]]; then
  echo "usage: $0 <file>" >&2
  exit 2
fi
# Before the cd: a relative path is relative to the directory of the caller.
out="$(realpath -m -- "$1")"
cd "$ROOT"

if ! command -v go > /dev/null; then
  echo "agentbox: error: the agentbox command of a clone builds its Go binary at each start," \
       "and there is no go command." >&2
  echo "  Install Go $(sed -n 's/^go //p' go.mod) or newer (https://go.dev/dl/), then run the command again." >&2
  echo "  Or use an installed release (README, Quick start)." >&2
  exit 2
fi
mkdir -p -- "$(dirname -- "$out")"
# Through a temporary file: a stopped build leaves no half binary, and two
# builds at the same time each give a full one.
tmp="$out.tmp.$$"
trap 'rm -f -- "$tmp"' EXIT
GOTOOLCHAIN=local GOWORK=off GOFLAGS=-mod=vendor CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
  go build -trimpath -buildvcs=false -ldflags='-s -w' -o "$tmp" ./cmd/agentbox
chmod 700 -- "$tmp"
mv -f -- "$tmp" "$out"
