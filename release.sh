#!/usr/bin/env bash
# release.sh: publish a release, on the maintainer's HOST (README, Releases).
#
#   ./release.sh vX.Y.Z
#   ./release.sh --index
#   ./release.sh --box-runs <commit>
#
# --index writes mcp/<name>/module.index for each shared module with
# module.toml (lib/mcp.sh, mcp_index_tree), and does no release. Commit the
# files: the tests fail when one is missing or stale.
#
# --box-runs prints the box.yml runs on main for <commit>, one line for
# each run, the newest first: "<status>/<conclusion> <url>". It is the
# query of the release gate (box_runs below), and does no release. CI
# (checks.yml, job workflows) runs it with the real gh. An empty result
# is not an error there.
#
# Checks first, and stops at the first problem:
#   - the version is vX.Y.Z, new, and has a "## vX.Y.Z" section in CHANGELOG.md;
#   - the pin of the Go container is good, podman is there, and no local
#     git setting changes the archive (release/build-archive.sh --check);
#   - go is there: tests/run.sh builds the binary with the Go of the host;
#   - gh is there;
#   - you are on main, the tree is clean, and main is what origin has;
#   - the signing key's public half is in release/allowed_signers;
#   - a run of .github/workflows/box.yml on main passed for the commit
#     (box_gate below). The script waits until each listed run is
#     complete, and then the newest run decides;
#   - tests/run.sh passes;
#   - after the gate and the tests, the checks of the commit again. HEAD
#     is still the commit that the gate accepted, on main. HEAD is still
#     what origin/main has. The tree is clean. The tag does not exist in
#     the clone or in origin.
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
#   AB_RELEASE_POLL the seconds between two queries of a box.yml run that
#                   is not complete (default 30)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/release.sh
source "$SCRIPT_DIR/lib/release.sh"
cd "$SCRIPT_DIR"

die() { echo "error: $*" >&2; exit 1; }

# box_runs <commit>: the box.yml runs on main for <commit>, as
# --box-runs prints them. The exit status is the status of gh.
box_runs() {
  gh run list --workflow box.yml --branch main --commit "$1" --limit 20 \
    --json status,conclusion,url --jq '.[] | "\(.status)/\(.conclusion) \(.url)"'
}

# box_gate <commit>: a run of box.yml on main passed for <commit>. box.yml
# runs the real podman and the transition from the previous release. While
# one of the listed runs for the commit is not complete, the script waits,
# and then queries again. When each listed run is complete, the newest run
# decides. No run, or a newest run with another result than success
# (failure, cancelled and others), stops the release.
box_gate() {
  local sha="$1" poll="${AB_RELEASE_POLL:-30}" runs state url waiting=""
  [[ "$poll" =~ ^[0-9]+$ ]] || die "AB_RELEASE_POLL must be a number of seconds, not '$poll'"
  while :; do
    runs="$(box_runs "$sha")" \
      || die "gh cannot list the box.yml runs of $sha (check gh auth status)"
    [[ -n "$runs" ]] \
      || die "no box.yml run on main for $sha; start one with 'gh workflow run box.yml --ref main', then run release.sh again"
    if grep -qv '^completed/' <<<"$runs"; then
      if [[ -z "$waiting" ]]; then
        echo "release: a box.yml run for $sha is not complete; the script waits for it (Ctrl-C stops it)"
        waiting=1
      fi
      sleep "$poll"
      continue
    fi
    # The first line is the newest run.
    read -r state url <<<"$runs"
    [[ "$state" == completed/success ]] \
      || die "the newest box.yml run for $sha did not pass (${state#completed/}): $url"
    echo "release: box.yml passed for $sha: $url"
    return 0
  done
}

if [[ "${1:-}" == --box-runs ]]; then
  [[ $# == 2 && "$2" =~ ^[0-9a-f]{40}$ ]] || die "usage: $0 --box-runs <commit: 40 hex digits>"
  box_runs "$2"
  exit
fi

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
  # The binary of the TOML reader, one time in this shell: the launcher of
  # the clone builds it (lib/internal.sh).
  internal_binary || exit 2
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
command -v gh > /dev/null || die "no gh command: release.sh checks the box.yml run and publishes the release with gh"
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
git fetch -q origin main --tags || die "git fetch origin main failed; check the network, then run release.sh again"
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || die "main differs from origin/main; push or pull first"
git rev-parse -q --verify "refs/tags/$v" >/dev/null && die "tag $v exists"
[[ -n "$(release_notes CHANGELOG.md "$v")" ]] || die "CHANGELOG.md has no '## $v' section"
grep -v '^#' release/allowed_signers | grep -qF -- "$blob" \
  || die "the key of $pubfile is not in release/allowed_signers; add it in a commit first"
# The commit that the gate accepts. The wait can be long: after the gate
# and the tests, the script checks again that it tags this commit.
sha="$(git rev-parse HEAD)"
box_gate "$sha"
echo "release: running the tests..."
./tests/run.sh > /dev/null || die "tests/run.sh fails"
[[ "$(git rev-parse HEAD)" == "$sha" ]] \
  || die "HEAD is not $sha any more, the commit that the gate accepted; run release.sh again"
[[ "$(git branch --show-current)" == main ]] || die "not on main any more; run release.sh again"
[[ -z "$(git status --porcelain)" ]] || die "the working tree is not clean any more; run release.sh again"
git fetch -q origin main --tags || die "git fetch origin main failed; check the network, then run release.sh again"
[[ "$(git rev-parse origin/main)" == "$sha" ]] \
  || die "origin/main is not $sha any more; run release.sh again"
git rev-parse -q --verify "refs/tags/$v" >/dev/null && die "tag $v exists now; run release.sh with another version"
remote_tag="$(git ls-remote --tags origin "refs/tags/$v")" \
  || die "git ls-remote origin failed; check the network, then run release.sh again"
[[ -z "$remote_tag" ]] || die "tag $v exists in origin now; run release.sh with another version"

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
