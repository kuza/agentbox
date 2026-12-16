#!/usr/bin/env bash
# release/build-archive.sh: make the release archive of the commit HEAD.
# release.sh and CI (.github/workflows/archive.yml) use it, so that both
# make the archive the same way.
#
#   release/build-archive.sh <version> <file> [expected-commit]
#   release/build-archive.sh --check            check the pin and the tools only
#
# The archive (agentbox-<version>.tar.gz):
#   - the top directory agentbox-<version>/, as `agentbox update` expects
#     (internal/release, Update; release_update in lib/release.sh of
#     v0.6.0 and older);
#   - the tree of `git archive HEAD`: only what git tracks, with export-subst
#     applied (VERSION gets the tag of HEAD);
#   - bin/agentbox-linux-amd64, the Go binary.
#
# The host makes only the tree of git archive. One run of the pinned Go
# container GO_IMAGE does the rest:
#   1. build.sh of the tree builds the binary;
#   2. GNU tar of the image packs the tree and the binary;
#   3. gzip of the image compresses the tar.
# Thus the bytes of the archive do not depend on the tools of the host.
# The container runs this script of the tree, with --in-container.
#
# Two runs for one commit give the same bytes:
#   - the entries are in name order;
#   - each entry has owner 0:0 and mode 644 or 755;
#   - each entry has the commit time as mtime;
#   - gzip writes no name and no time;
#   - the Go build uses the pinned Go, -trimpath and a fixed source path.
#
# Needs git, tar and podman on the host (rootless podman is enough). No Go.
set -euo pipefail

# The pinned Go: the official golang image for linux/amd64, by its digest.
# The tag must be the Go of the toolchain line of go.mod. To change it, read
# README (Releases, The archive).
GO_IMAGE=docker.io/library/golang:1.26.12@sha256:18ca4da30c300da23df0aa5a8e4c2bd2d1bffdebdd157069347b9460a121273a

# The files that older versions read from the archive, and the binary.
REQUIRED_FILES=(agentbox VERSION CHANGELOG.md THIRD_PARTY_NOTICES git-guard completions/agentbox.bash release/allowed_signers
                install.sh bin/agentbox-linux-amd64)

die() { echo "error: $*" >&2; exit 1; }

# in_container <tree> <out dir> <mtime>: in the container, build the binary
# into a copy of the tree, and write <out dir>/archive.tar.gz. <tree> is
# read-only, and its last part is the top directory of the archive.
in_container() {
  local tree="$1" outdir="$2" mtime="$3" top work
  top="${tree##*/}"
  local version
  version="$(tar --version 2>/dev/null || true)"
  [[ "${version%%$'\n'*}" == *'GNU tar'* ]] || die "the tar of $GO_IMAGE is not GNU tar"
  command -v gzip > /dev/null || die "$GO_IMAGE has no gzip"
  work="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand now: work is local
  trap "rm -rf -- '$work'" EXIT
  cp -R -- "$tree" "$work/$top"
  [[ ! -e "$work/$top/bin" ]] || die "git tracks bin/: the archive gets its own bin/agentbox-linux-amd64"
  "$tree/build.sh" "$work/$top/bin/agentbox-linux-amd64" >&2 || die "the build of the Go binary failed"
  [[ "$(head -c4 -- "$work/$top/bin/agentbox-linux-amd64" | od -An -tx1 | tr -d ' \n')" == 7f454c46 ]] \
    || die "the built agentbox-linux-amd64 is not an ELF file"
  # The fixed form of the tar:
  #   - name order in each directory (--sort=name, LC_ALL=C);
  #   - owner and group 0, with no names;
  #   - mode 755 for directories and executables, 644 for other files;
  #   - the commit time as mtime;
  #   - no ACLs and no extended attributes;
  #   - GNU format: no atime and no ctime.
  # gzip -n: no file name and no time in the header.
  LC_ALL=C tar --create --format=gnu --sort=name \
    --owner=0 --group=0 --numeric-owner \
    --mode='u=rwX,go=rX' --mtime="@$mtime" \
    --no-acls --no-xattrs --no-selinux \
    -C "$work" -f - "$top" | gzip -9 -n > "$outdir/archive.tar.gz"
}

if [[ "${1:-}" == --in-container ]] && (( $# == 4 )); then
  in_container "$2" "$3" "$4"
  exit 0
fi

ROOT="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/.." && pwd)"

# check_pin: GO_IMAGE is a digest pin of the Go of the toolchain line in
# go.mod of HEAD.
check_pin() {
  local toolchain tag
  [[ "$GO_IMAGE" =~ ^docker\.io/library/golang:([0-9]+\.[0-9]+\.[0-9]+)@sha256:[0-9a-f]{64}$ ]] \
    || die "GO_IMAGE in release/build-archive.sh is not a pin of the form" \
           "docker.io/library/golang:<version>@sha256:<64 hex digits>: '$GO_IMAGE' (README, Releases, The archive)"
  tag="${BASH_REMATCH[1]}"
  toolchain="$(git -C "$ROOT" --no-replace-objects show "$commit:go.mod" | sed -n 's/^toolchain go//p')"
  [[ -n "$toolchain" ]] || die "go.mod of HEAD has no toolchain line"
  [[ "$tag" == "$toolchain" ]] \
    || die "GO_IMAGE in release/build-archive.sh has Go $tag, but the toolchain line of go.mod has go$toolchain"
}

# check_host: the tools, and no local attributes file of the repository.
check_host() {
  command -v podman > /dev/null || die "no podman command: the archive is built in a podman container"
  command -v tar > /dev/null || die "no tar command"
  # Local attributes can change the tree (export-ignore, export-subst,
  # eol). CI does not have them. No git setting disables this file, thus
  # the script stops. git_archive disables the other attributes files.
  [[ ! -e "$(git -C "$ROOT" rev-parse --path-format=absolute --git-path info/attributes)" ]] \
    || die "$(git -C "$ROOT" rev-parse --path-format=absolute --git-path info/attributes) exists:" \
           "it changes the archive, and another build would not give the same bytes; move it away"
}

# Use one commit for the toolchain, the source tree and the archive time.
commit="$(git -C "$ROOT" rev-parse HEAD)"
if [[ "${1:-}" == --check ]] && (( $# == 1 )); then
  check_pin
  check_host
  exit 0
fi
if (( $# != 2 && $# != 3 )) || [[ ! "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || [[ -z "$2" ]]; then
  echo "usage: $0 <version> <file> [expected-commit] | --check" >&2
  exit 2
fi
if (( $# == 3 )) && [[ "$commit" != "$3" ]]; then
  die "HEAD is not $3 any more; run release.sh again"
fi
version="$1"
# Before the cd: a relative path is relative to the directory of the caller.
out="$(realpath -m -- "$2")"
cd "$ROOT"
check_pin
check_host

top="agentbox-$version"
stage="$(mktemp -d)"
tmp="$out.tmp.$$"
trap 'rm -f -- "$tmp"; chmod -R u+w -- "$stage" 2>/dev/null; rm -rf -- "$stage"' EXIT
mkdir -- "$stage/tree" "$stage/out"
# The tree of git archive with no settings of the host that change it:
#   - no system attributes file (/etc/gitattributes);
#   - no global attributes file (core.attributesFile);
#   - no replace refs (refs/replace/);
#   - no line-end conversion (core.autocrlf, core.eol).
GIT_ATTR_NOSYSTEM=1 git --no-replace-objects -c core.attributesFile=/dev/null \
  -c core.autocrlf=false -c core.eol=lf \
  archive --format=tar --prefix="$top/" "$commit" | tar -x -C "$stage/tree"
mtime="$(git --no-replace-objects log -1 --format=%ct "$commit")"

# The source tree is read-only. Go uses the public module proxy without
# a fallback to direct downloads from source repositories. The user is
# root of the user namespace of the caller: in rootless podman, that is
# you. Thus a userns setting in containers.conf does not change the owner
# of the output. GOCACHE is in /tmp of the container.
echo "build-archive: the build of the binary and the archive in $GO_IMAGE starts" >&2
podman run --rm --userns=host --user 0:0 \
  -e GOPROXY=https://proxy.golang.org -e GOCACHE=/tmp/go-build \
  -v "$stage/tree:/src:ro,Z" \
  -v "$stage/out:/out:Z" \
  --entrypoint "/src/$top/release/build-archive.sh" \
  "$GO_IMAGE" --in-container "/src/$top" /out "$mtime" >&2 \
  || die "the build in $GO_IMAGE failed"
[[ -f "$stage/out/archive.tar.gz" && ! -L "$stage/out/archive.tar.gz" ]] || die "the build gave no archive"
mkdir -p -- "$(dirname -- "$out")"
cp -- "$stage/out/archive.tar.gz" "$tmp"

# The check of the result: each file that older versions read, and the
# binary as an executable.
list="$(tar -tvzf "$tmp")"
for f in "${REQUIRED_FILES[@]}"; do
  grep -qE -- "^-[rwx-]{9} .* $top/${f//./\\.}\$" <<<"$list" || die "the archive has no file $top/$f"
done
grep -qE -- "^-rwxr-xr-x .* $top/bin/agentbox-linux-amd64\$" <<<"$list" \
  || die "bin/agentbox-linux-amd64 in the archive is not executable"
mv -f -- "$tmp" "$out"
echo "build-archive: $out" >&2
sha256sum -- "$out" | sed 's/ .*//'
