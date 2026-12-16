#!/usr/bin/env bash
# transition.sh: the update from the previous release to the archive of
# HEAD, and back, on the real podman of the runner. The transition job of
# .github/workflows/box.yml runs it. Run it only on a host or runner where
# agentbox is not installed: it installs agentbox for the user.
#
#   tests/transition.sh <work dir> <repo dir>
#
# <work dir> is a new directory for the downloads, the archive and the
# key. <repo dir> is the repository that the sessions open.
#
# The steps:
#   1. Find the previous release: the latest release of AB_RELEASE_REPO in
#      the API AB_RELEASE_API. No release is a failure, not a skip.
#   2. Download it, verify its signature against release/allowed_signers
#      of this clone, and install it with its own install.sh. Start a
#      session.
#   3. Give HEAD a local tag one patch version above the previous release,
#      and build the archive of HEAD with release/build-archive.sh. The
#      script deletes the tag again at its end.
#   4. Sign the archive with a new throwaway key. A fake API in the work
#      directory names the archive as the latest release, with file:// URLs.
#   5. Add the throwaway key to release/allowed_signers of the installed
#      previous release, run `agentbox update --yes` of that release, and
#      put the file and its mode back. Start a session.
#   6. Run `agentbox rollback`, and start a session again.
#   7. Run `agentbox rollback` of the previous release: it goes forward
#      to the new version. Then run `agentbox rollback` of the new version
#      again. Each checks the version. No start: the switches are the
#      same as in steps 5 and 6.
#
# Step 5 changes an installed version, which is read-only otherwise. This
# is a deviation from a real update: a real release has a signature of a
# key that the previous release trusts. The test cannot use that key.
#
# The update and the rollback run the code of the installed versions, not
# the code of this clone. Each start runs `agentbox shell <repo dir> -c`
# through ~/.local/bin/agentbox: after the update, that is the launcher
# and the Go binary of the new archive.
#
# Environment:
#   AB_RELEASE_REPO  the repository of the releases (default kuza/agentbox)
#   AB_RELEASE_API   the API with the previous release
#                    (default https://api.github.com)
#   GH_TOKEN         optional: a token for the API request of step 1. The
#                    script removes it from the environment after that
#                    request.
set -euo pipefail

ROOT="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/.." && pwd)"
SCRIPT_DIR="$ROOT"
# shellcheck source=lib/release.sh
source "$ROOT/lib/release.sh"

die() { echo "transition: error: $*" >&2; exit 1; }
say() { echo "transition: $*"; }

if (( $# != 2 )) || [[ -z "$1" || -z "$2" ]]; then
  echo "usage: $0 <work dir> <repo dir>" >&2
  exit 2
fi
work="$(realpath -m -- "$1")"
repo="$(realpath -m -- "$2")"
[[ -d "$repo" ]] || die "no repository directory $repo"
mkdir -- "$work" || die "the work directory $work must be new"
token="${GH_TOKEN:-}"
unset GH_TOKEN
cmd="$HOME/.local/bin/agentbox"
[[ ! -e "$cmd" && ! -L "$cmd" ]] || die "$cmd exists: run this only where agentbox is not installed"

# The cleanup at the end, also after a failure: put back the file of
# trusted keys, and delete the local tag.
signers="" signers_mode="" tag_made=""
restore_signers() {
  [[ -n "$signers" ]] || return 0
  chmod u+w -- "$signers"
  cat -- "$work/allowed_signers.orig" > "$signers"
  chmod -- "$signers_mode" "$signers"
  signers=""
}
cleanup() {
  restore_signers || echo "transition: error: cannot put back the trusted keys of the previous release" >&2
  if [[ -n "$tag_made" ]]; then
    git -C "$ROOT" tag -d "$tag_made" > /dev/null || echo "transition: error: cannot delete the local tag $tag_made" >&2
  fi
}
trap cleanup EXIT

# start <name>: a session with no agent, through the agentbox command. The
# exit status of the command is the status of the session.
start() {
  say "start after the $1"
  "$cmd" shell "$repo" -c true < /dev/null || die "the start after the $1 failed"
}
# version_is <version> <name>: the agentbox command runs <version>.
version_is() {
  local got
  got="$("$cmd" version < /dev/null)"
  [[ "$got" == "$1" ]] || die "after the $2, agentbox version is '$got', not $1"
  [[ "$(basename -- "$(readlink -- "$INSTALL_DIR/current")")" == "$1" ]] \
    || die "after the $2, $INSTALL_DIR/current does not point to $1"
}

# 1. The previous release. The answer of the API goes into a file, and
# release_latest of lib/release.sh reads it there. Thus the script reads
# the answer as `agentbox update` reads it.
say "find the latest release of $RELEASE_REPO at $RELEASE_API"
latest_dir="$work/api-answer/repos/$RELEASE_REPO/releases"
mkdir -p -- "$latest_dir"
# The token goes to curl through standard input (-H @-, curl 7.55 or
# later), not as an argument: other processes can read the arguments.
auth=()
[[ -z "$token" ]] || auth=(-H @-)
curl -fsSL --retry 3 --max-time 60 ${auth[@]+"${auth[@]}"} -o "$latest_dir/latest" \
  "$RELEASE_API/repos/$RELEASE_REPO/releases/latest" <<<"${token:+Authorization: Bearer $token}" \
  || die "no previous release: the API gives no latest release of $RELEASE_REPO"
unset token auth
read -r prev prev_tar prev_sig <<<"$(RELEASE_API="file://$work/api-answer" release_latest)" || true
[[ -n "${prev:-}" ]] || die "no previous release: the latest release of $RELEASE_REPO has no version tag, archive or signature"
say "previous release: $prev"

# 2. Download, verify, install, start.
mkdir -- "$work/prev"
curl -fsSL --retry 3 --max-time 300 -o "$work/prev/agentbox-$prev.tar.gz" "$prev_tar" \
  && curl -fsSL --retry 3 --max-time 60 -o "$work/prev/agentbox-$prev.tar.gz.sig" "$prev_sig" \
  || die "the download of $prev failed"
release_verify "$work/prev/agentbox-$prev.tar.gz" "$work/prev/agentbox-$prev.tar.gz.sig" "$ROOT/release/allowed_signers" \
  || die "the signature of $prev does not verify against $ROOT/release/allowed_signers"
tar -xzf "$work/prev/agentbox-$prev.tar.gz" -C "$work/prev"
[[ "$(agentbox_version "$work/prev/agentbox-$prev")" == "$prev" ]] \
  || die "the archive of $prev has no agentbox-$prev/ with that version"
say "install $prev with its install.sh"
bash "$work/prev/agentbox-$prev/install.sh" < /dev/null
version_is "$prev" install
start install

# 3. The archive of HEAD, with a version above the previous release.
[[ "$prev" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || die "the previous release $prev is not vX.Y.Z"
new="v${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"
! git -C "$ROOT" rev-parse -q --verify "refs/tags/$new" > /dev/null || die "the tag $new exists in $ROOT"
git -C "$ROOT" tag "$new" HEAD
tag_made="$new"
say "build the archive of HEAD as $new"
mkdir -- "$work/new"
tarball="$work/new/agentbox-$new.tar.gz"
"$ROOT/release/build-archive.sh" "$new" "$tarball" > /dev/null
[[ "$(tar -xzOf "$tarball" "agentbox-$new/VERSION")" == "$new" ]] || die "VERSION in the archive of HEAD is not $new"

# 4. The throwaway key, the signature, and the fake API.
ssh-keygen -q -t ed25519 -N '' -C transition-test -f "$work/key"
ssh-keygen -q -Y sign -f "$work/key" -n "$RELEASE_NAMESPACE" "$tarball"
mkdir -p -- "$work/api/repos/$RELEASE_REPO/releases"
printf '{"tag_name": "%s", "assets": [{"browser_download_url": "file://%s"}, {"browser_download_url": "file://%s"}]}\n' \
  "$new" "$tarball" "$tarball.sig" > "$work/api/repos/$RELEASE_REPO/releases/latest"

# 5. The update by the code of the previous release. The throwaway key is
# in the trusted keys of the previous release only for the update.
signers_file="$INSTALL_DIR/versions/$prev/release/allowed_signers"
[[ -f "$signers_file" && ! -L "$signers_file" ]] || die "the installed $prev has no file $signers_file"
cp -- "$signers_file" "$work/allowed_signers.orig"
signers_mode="$(stat -c %a -- "$signers_file")"
signers="$signers_file"
chmod u+w -- "$signers"
printf 'transition-test namespaces="%s" %s\n' "$RELEASE_NAMESPACE" "$(cut -d' ' -f1,2 "$work/key.pub")" >> "$signers"
chmod -- "$signers_mode" "$signers"
say "update $prev -> $new with agentbox update of $prev"
AB_RELEASE_API="file://$work/api" "$cmd" update --yes < /dev/null | tee "$work/update.out"
restore_signers
cmp -s -- "$signers_file" "$work/allowed_signers.orig" || die "the trusted keys of $prev differ from the original"
[[ "$(stat -c %a -- "$signers_file")" == "$signers_mode" ]] || die "the mode of $signers_file is not $signers_mode again"
grep -qF -- "$prev -> $new (signature verified)" "$work/update.out" || die "agentbox update of $prev did not install $new"
version_is "$new" update
# The command is now the POSIX launcher of the new archive, with its binary.
[[ "$(realpath -- "$cmd")" == "$(realpath -- "$INSTALL_DIR/versions/$new/agentbox")" ]] \
  || die "$cmd is not the launcher of $new"
[[ "$(head -n1 -- "$INSTALL_DIR/versions/$new/agentbox")" == '#!/bin/sh' ]] || die "the agentbox of $new is not the POSIX launcher"
[[ -x "$INSTALL_DIR/versions/$new/bin/agentbox-linux-amd64" ]] || die "the installed $new has no executable Go binary"
start update

# 6. The rollback by the code of the new archive.
say "roll back $new -> $prev"
"$cmd" rollback < /dev/null
version_is "$prev" rollback
start rollback

# 7. The previous release goes forward with its own rollback, and the new
# version goes back again.
say "roll forward $prev -> $new with agentbox rollback of $prev"
"$cmd" rollback < /dev/null
version_is "$new" "rollback of $prev"
say "roll back $new -> $prev again"
"$cmd" rollback < /dev/null
version_is "$prev" "second rollback of $new"
say "passed: install $prev, update to $new, rollback to $prev, a start after each; rollback by $prev to $new and back"
