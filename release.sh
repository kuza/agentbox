#!/usr/bin/env bash
# release.sh: publish a release, on the maintainer's HOST (README, Releases).
#
#   ./release.sh vX.Y.Z
#   ./release.sh --index
#
# --index writes mcp/<name>/module.index for each shared module with
# module.toml (lib/mcp.sh, mcp_index_tree), and does no release. Commit the
# files: the tests fail when one is missing or stale.
#
# Checks first, and stops at the first problem:
#   - the version is vX.Y.Z, new, and has a "## vX.Y.Z" section in CHANGELOG.md;
#   - the pin of the Go container is good, podman is there, and no local
#     git setting changes the archive (release/build-archive.sh --check);
#   - go is there: tests/run.sh builds the binary with the Go of the host;
#   - you are on main, the tree is clean, and main is what origin has;
#   - the signing key's public half is in release/allowed_signers;
#   - tests/run.sh passes.
# Then, in this order:
#   - a signed tag;
#   - the archive (release/build-archive.sh): the tree of git archive with
#     the version in VERSION, and the Go binary from the pinned Go container;
#   - a check that the archive has the binary;
#   - the SSH signature of the archive;
#   - a check of the signature against allowed_signers, as `agentbox update`
#     does it;
#   - after you confirm, the push of the tag and the GitHub release (gh).
#
# Environment:
#   AB_RELEASE_KEY  the SSH key that signs, its private or its .pub file
#                   (default: git config user.signingkey, else
#                   ~/.ssh/agentbox-release). With the key in ssh-agent
#                   (ssh-add -t 1h ~/.ssh/agentbox-release) the agent signs
#                   and the passphrase is asked once; without, ssh-keygen and
#                   git ask for it at each signature.
#   AB_RELEASE_YES  1: do not ask before pushing and publishing
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/release.sh
source "$SCRIPT_DIR/lib/release.sh"
cd "$SCRIPT_DIR"

die() { echo "error: $*" >&2; exit 1; }

if [[ "${1:-}" == --index ]]; then
  # shellcheck source=lib/paths.sh
  source "$SCRIPT_DIR/lib/paths.sh"
  # shellcheck source=lib/config.sh
  source "$SCRIPT_DIR/lib/config.sh"
  # shellcheck source=lib/toml.sh
  source "$SCRIPT_DIR/lib/toml.sh"
  # shellcheck source=lib/egress.sh
  source "$SCRIPT_DIR/lib/egress.sh"
  # shellcheck source=lib/mcp.sh
  source "$SCRIPT_DIR/lib/mcp.sh"
  mcp_index_tree "$SCRIPT_DIR"
  exit
fi

v="${1:-}"
[[ "$v" =~ $VERSION_RE ]] || die "usage: $0 vX.Y.Z"
# Before the tests and the tag: the archive needs the pinned Go container.
release/build-archive.sh --check || exit 1
command -v go > /dev/null \
  || die "no go command: tests/run.sh builds the Go binary with the Go of the host" \
         "(Go $(sed -n 's/^toolchain go//p' go.mod), README, Releases, Publishing)"
key="${AB_RELEASE_KEY:-$(git config user.signingkey || true)}"
key="${key:-$HOME/.ssh/agentbox-release}"
key="${key/#\~/$HOME}"
# The public half names the key; the agent signs with it if it holds the key,
# else the private file does (asking for its passphrase).
if [[ "$key" == *.pub ]]; then pubfile="$key"; private="${key%.pub}"; else pubfile="$key.pub"; private="$key"; fi
[[ -f "$pubfile" ]] || die "no public key at $pubfile (AB_RELEASE_KEY)"
pub="$(cat "$pubfile")"
blob="$(awk '{ print $2 }' <<<"$pub")"
if ssh-add -L 2>/dev/null | awk '{ print $2 }' | grep -qxF -- "$blob"; then
  signer="$pubfile"
  echo "release: signing with ssh-agent"
elif [[ -f "$private" ]]; then
  signer="$private"
  echo "release: signing with $private (ssh-add it to type the passphrase once)"
else
  die "the key of $pubfile is neither in ssh-agent nor at $private"
fi

[[ "$(git branch --show-current)" == main ]] || die "not on main"
[[ -z "$(git status --porcelain)" ]] || die "the working tree is not clean"
git fetch -q origin main --tags
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || die "main differs from origin/main; push or pull first"
git rev-parse -q --verify "refs/tags/$v" >/dev/null && die "tag $v exists"
[[ -n "$(release_notes CHANGELOG.md "$v")" ]] || die "CHANGELOG.md has no '## $v' section"
grep -v '^#' release/allowed_signers | grep -qF -- "$blob" \
  || die "the key of $pubfile is not in release/allowed_signers; add it in a commit first"
echo "release: running the tests..."
./tests/run.sh > /dev/null || die "tests/run.sh fails"

dist="$SCRIPT_DIR/dist"
mkdir -p "$dist"
tarball="$dist/agentbox-$v.tar.gz"
git -c gpg.format=ssh -c user.signingkey="$signer" tag -s "$v" -m "agentbox $v"
# Until the tag is pushed, any stop takes it back, so that a rerun can make
# it again.
pushed=""
trap '[[ -n "$pushed" ]] || { git tag -d "$v" >/dev/null 2>&1 && echo "release: tag $v deleted again" >&2; }' EXIT
# The tag is at HEAD: build-archive.sh makes the archive of HEAD.
sum="$(release/build-archive.sh "$v" "$tarball")"
echo "release: $tarball, sha256 $sum (CI, archive.yml, compares it with its own build)"
# The launcher of the archive starts this binary. Without it, the release
# and a rollback to it do not start.
# grep reads a variable, not a pipe: with pipefail, grep -q that stops
# early would fail the pipe.
list="$(tar -tvzf "$tarball")"
grep -qE -- "^-rwxr-xr-x .* agentbox-$v/bin/agentbox-linux-amd64\$" <<<"$list" \
  || die "the archive has no executable bin/agentbox-linux-amd64"
rm -f -- "$tarball.sig"
ssh-keygen -q -Y sign -f "$signer" -n "$RELEASE_NAMESPACE" "$tarball"
git show "$v:release/allowed_signers" > "$dist/allowed_signers"
release_verify "$tarball" "$tarball.sig" "$dist/allowed_signers" \
  || die "the signature does not verify against allowed_signers of $v"
[[ "$(tar -xzOf "$tarball" "agentbox-$v/VERSION")" == "$v" ]] || die "VERSION in the archive is not $v"
release_notes CHANGELOG.md "$v" > "$dist/notes-$v.md"
echo "release: $tarball, signed and verified"

if [[ "${AB_RELEASE_YES:-}" != 1 ]]; then
  reply=""
  read -r -p "release: push tag $v and publish the GitHub release? [y/N] " reply || true
  [[ "$reply" == [yY]* ]] || { echo "release: stopped"; exit 0; }
fi
git push origin "$v"
pushed=1
gh release create "$v" "$tarball" "$tarball.sig" --title "agentbox $v" --notes-file "$dist/notes-$v.md"
echo "release: $v published"
