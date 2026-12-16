# Releases: the installed agentbox, its version, and the switch between
# versions.
#
#   <AB_INSTALL_DIR>                 default ~/.local/share/agentbox
#     versions/<version>/            one release each, read-only
#     current -> versions/<version>  what ~/.local/bin/agentbox runs
#     previous                       the version before the last switch
#
# A release is a GitHub release of AB_RELEASE_REPO (default kuza/agentbox)
# with agentbox-<version>.tar.gz and its SSH signature (.sig), both made by
# release.sh. An update is installed only if the signature verifies against
# release/allowed_signers of the version running now, so a new signing key
# becomes trusted only through a release signed by a key trusted already.
#
# The Go binary runs agentbox update and agentbox rollback (package
# internal/release). It reads and writes the same files, links and modes
# as the functions below, and gives the environment.d file the same text.
# Change both, or neither. The bash code stays for install.sh, for the
# start of each command of bash (lib/command.sh), and for agentbox
# rollback on a system with no build, where the launcher gives rollback to
# bash.
#
# Sourced by the agentbox command, install.sh, check-updates.sh, release.sh
# and tests/transition.sh; needs SCRIPT_DIR.

RELEASE_NAMESPACE=agentbox-release
INSTALL_DIR="${AB_INSTALL_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/agentbox}"
RELEASE_REPO="${AB_RELEASE_REPO:-kuza/agentbox}"
RELEASE_API="${AB_RELEASE_API:-https://api.github.com}"
VERSION_RE='^v[0-9]+\.[0-9]+\.[0-9]+$'

# The release tag git archive wrote into VERSION; "dev" in a clone.
agentbox_version() {  # [dir]
  local v
  v="$(head -n1 "${1:-$SCRIPT_DIR}/VERSION" 2>/dev/null)"
  if [[ "$v" =~ $VERSION_RE ]]; then echo "$v"; else echo dev; fi
}

# version_newer <a> <b>: 0 if release version a is newer than b.
version_newer() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "${1#v}" "${2#v}" | sort -V | tail -n1)" == "${1#v}" ]]
}

# release_verify <tarball> <signature> <allowed_signers>: 0 if a trusted key
# signed the tarball for agentbox releases.
release_verify() {
  local principal
  principal="$(ssh-keygen -Y find-principals -s "$2" -f "$3" 2>/dev/null | head -n1)"
  [[ -n "$principal" ]] || return 1
  ssh-keygen -Y verify -f "$3" -I "$principal" -n "$RELEASE_NAMESPACE" -s "$2" < "$1" >/dev/null 2>&1
}

# release_latest: prints "<tag> <tarball URL> <signature URL>" of the newest
# release, nothing if it cannot be found. JSON is read with sed: the host may
# have no python.
release_latest() {
  local json tag tar sig
  json="$(curl -fsSL --max-time "${RELEASE_TIMEOUT:-20}" "$RELEASE_API/repos/$RELEASE_REPO/releases/latest" 2>/dev/null)" || return 0
  tag="$(sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' <<<"$json" | head -n1)"
  [[ "$tag" =~ $VERSION_RE ]] || return 0
  tar="$(grep -o '"browser_download_url": *"[^"]*"' <<<"$json" | sed 's/.*"\([^"]*\)"$/\1/' | grep -F "/agentbox-$tag.tar.gz" | grep -v '\.sig$' | head -n1)"
  sig="$(grep -o '"browser_download_url": *"[^"]*"' <<<"$json" | sed 's/.*"\([^"]*\)"$/\1/' | grep -F "/agentbox-$tag.tar.gz.sig" | head -n1)"
  if [[ -n "$tar" && -n "$sig" ]]; then echo "$tag $tar $sig"; fi
}

# The CHANGELOG.md section of a version.
release_notes() {  # <changelog> <version>
  awk -v v="$2" '
    { sub(/\r$/, "") }
    /^## / { if (on) exit; on = ($2 == v) }
    on { print }' "$1"
}

release_installed() {  # 0 if this copy is an installed version
  [[ "$(realpath -m -- "$SCRIPT_DIR")" == "$(realpath -m -- "$INSTALL_DIR/versions")"/* ]]
}

# release_switch <version>: make an installed version the current one.
release_switch() {
  local old=""
  [[ -L "$INSTALL_DIR/current" ]] && old="$(basename -- "$(readlink -- "$INSTALL_DIR/current")")"
  ln -sfn "versions/$1" "$INSTALL_DIR/current.tmp"
  mv -fT -- "$INSTALL_DIR/current.tmp" "$INSTALL_DIR/current"
  if [[ -n "$old" && "$old" != "$1" ]]; then echo "$old" > "$INSTALL_DIR/previous"; fi
  release_sync_git_guard
  release_sync_completion
  release_sync_environment
  echo "agentbox: now $1"
}

# git-guard installed as ~/.local/bin/git follows the current version.
release_sync_git_guard() {
  local guard="$HOME/.local/bin/git" new="$INSTALL_DIR/current/git-guard"
  if grep -qs 'agentbox git-guard' "$guard" && ! cmp -s "$guard" "$new"; then
    install -m 755 "$new" "$guard"
    echo "agentbox: updated git-guard in $guard"
  fi
}

# Tab completion in bash: a link into bash-completion's directory for your
# own completions, to the current version's file, so that it follows every
# switch. Made at every switch, and by the agentbox command of an installed
# version: an update runs the old version's code, which may not know it.
COMPLETION_LINK="${XDG_DATA_HOME:-$HOME/.local/share}/bash-completion/completions/agentbox"
release_sync_completion() {
  [[ -L "$COMPLETION_LINK" || ! -e "$COMPLETION_LINK" ]] || return 0  # your own file stays
  [[ "$(readlink -- "$COMPLETION_LINK")" == "$INSTALL_DIR/current/completions/agentbox.bash" ]] && return 0
  mkdir -p "$(dirname "$COMPLETION_LINK")"
  ln -sfn "$INSTALL_DIR/current/completions/agentbox.bash" "$COMPLETION_LINK"
}

# With git-guard installed, ~/.config/environment.d/agentbox.conf puts
# ~/.local/bin first in PATH for the whole login session, programs started
# from the desktop (editors) too, and switches core.fsmonitor off for any
# git (README, Git on the host). Always ~/.config: systemd reads it there,
# whatever XDG_CONFIG_HOME a shell sets. Written once per installation (a
# stamp in INSTALL_DIR): a file you delete stays deleted, and one that is
# there, or a link, is never changed. agentbox uninstall removes it only if
# it is still exactly what agentbox wrote.
ENVIRONMENT_FILE="$HOME/.config/environment.d/agentbox.conf"
ENVIRONMENT_HEADER="# agentbox: git-guard (~/.local/bin/git) ahead of the system git, for every"
release_sync_environment() {
  local stamp="$INSTALL_DIR/environment-written"
  [[ -e "$stamp" ]] && return 0
  # A file or link of yours: settled for good, also once you delete it.
  if [[ -e "$ENVIRONMENT_FILE" || -L "$ENVIRONMENT_FILE" ]]; then
    touch "$stamp" 2>/dev/null || true
    return 0
  fi
  grep -qs 'agentbox git-guard' "$HOME/.local/bin/git" || return 0
  touch "$stamp" 2>/dev/null || true   # one try, one warning at most
  # Through a temporary file: an interrupted write leaves no half file.
  if ! { mkdir -p "$(dirname "$ENVIRONMENT_FILE")" \
         && release_environment_content > "$ENVIRONMENT_FILE.tmp" \
         && mv -f -- "$ENVIRONMENT_FILE.tmp" "$ENVIRONMENT_FILE"; } 2>/dev/null; then
    rm -f -- "$ENVIRONMENT_FILE.tmp" 2>/dev/null
    echo "agentbox: warning: could not write $ENVIRONMENT_FILE; put ~/.local/bin first in PATH" \
         "yourself (README, Git on the host)" >&2
    return 0
  fi
  echo "agentbox: wrote $ENVIRONMENT_FILE; log out and back in, then check that" \
       "'command -v git' prints ~/.local/bin/git (README, Git on the host)" >&2
}

# The same text as EnvironmentContent of internal/release (Go).
release_environment_content() {
  cat <<CONF
$ENVIRONMENT_HEADER
# program of the login session (README, Git on the host). Remove this file
# to do without; agentbox does not write it again.
PATH=\$HOME/.local/bin:\$PATH
# No repository config can switch on core.fsmonitor, even for a program that
# calls /usr/bin/git directly. Replaces GIT_CONFIG_* entries of your own set
# in an earlier environment.d file.
GIT_CONFIG_COUNT=1
GIT_CONFIG_KEY_0=core.fsmonitor
GIT_CONFIG_VALUE_0=false
CONF
}

# release_place <tree> <version>: copy a release into versions/, read-only.
release_place() {
  local dst="$INSTALL_DIR/versions/$2"
  mkdir -p "$INSTALL_DIR/versions"
  if [[ -e "$dst" ]]; then
    chmod -R u+w -- "$dst"
    rm -rf -- "${dst:?}"
  fi
  # Left by an interrupted install: cp would copy into it, one level down.
  if [[ -e "$dst.tmp" ]]; then
    chmod -R u+w -- "$dst.tmp"
    rm -rf -- "${dst:?}.tmp"
  fi
  cp -R -- "$1" "$dst.tmp"
  rm -rf -- "${dst:?}.tmp/.git"
  chmod -R a-w -- "$dst.tmp"
  chmod u+w -- "$dst.tmp"
  mv -- "$dst.tmp" "$dst"
  chmod u-w -- "$dst"
}

release_rollback() {
  local prev
  prev="$(cat "$INSTALL_DIR/previous" 2>/dev/null)"
  if [[ ! "$prev" =~ $VERSION_RE && "$prev" != dev ]] || [[ ! -d "$INSTALL_DIR/versions/$prev" ]]; then
    echo "error: no previous version to go back to" >&2
    return 1
  fi
  release_switch "$prev"
}
