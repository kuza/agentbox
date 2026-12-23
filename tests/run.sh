#!/usr/bin/env bash
# Tests for run.sh (with lib/ and mcp/), check-updates.sh and the agentbox
# command.
# No podman, network or registry needed: podman, curl and the remote git
# side are stand-ins (tests/stub/podman, fake curl, local repositories).
#
#   tests/run.sh            all tests
#   tests/run.sh mcp_       tests whose name starts with "mcp_"
#
# Each test runs in its own scratch directory with a copy of agentbox's code,
# never the real config.toml or skills/. Needs bash 4.3+ (wait -n), git,
# flock, Go (build.sh builds the binary one time for each run), and Python
# 3.11+ (tomllib) for some checks of the tests. agentbox itself needs no
# Python on the host. Perl is optional: without it, the runner does not
# reap orphan processes.
set -uo pipefail

# Some tests leave orphan processes. The kernel gives an orphan to the
# nearest subreaper, else to PID 1. In a container, PID 1 often does not
# reap, and the zombies can fill the process table. Thus the runner makes
# itself a subreaper (prctl PR_SET_CHILD_SUBREAPER), through one re-exec
# with perl. The flag stays across execve, and bash reaps each child that
# ends. AB_TESTS_REAPER prevents a second re-exec; the loop below removes
# it, so a run inside a test does the same for itself.
if [[ -z "${AB_TESTS_REAPER:-}" ]]; then
  export AB_TESTS_REAPER=1
  case "$(uname -m)" in
    x86_64) prctl_nr=157 ;;
    aarch64) prctl_nr=167 ;;
    *) prctl_nr="" ;;
  esac
  if [[ -n "$prctl_nr" ]] && command -v perl > /dev/null 2>&1; then
    exec perl -e '
      my $nr = 0 + shift;
      syscall($nr, 36, 1, 0, 0, 0) == 0
        or print STDERR "tests/run.sh: prctl failed ($!): the runner does not reap orphans.\n";
      exec { $ARGV[0] } @ARGV or die "tests/run.sh: cannot start $ARGV[0]: $!\n";
    ' "$prctl_nr" "$BASH" "${BASH_SOURCE[0]}" "$@"
  fi
  echo "tests/run.sh: no perl or no prctl number for $(uname -m): the runner does not reap orphans." >&2
  unset prctl_nr
fi

# The parent directory of the work directories: AB_TEST_DIR, else
# agentbox-tests in the cache directory of the user. It must not be in a
# git repository (see git_part below). AB_TEST_JOBS: the
# number of tests that run at the same time (default: the number of CPUs).
# Read both before the loop below removes AB_* and XDG_*.
TEST_DIR="${AB_TEST_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/agentbox-tests}"
TEST_DIR_NAME="AB_TEST_DIR"
[[ -n "${AB_TEST_DIR:-}" ]] || TEST_DIR_NAME="AB_TEST_DIR (the default)"
JOBS="${AB_TEST_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "tests/run.sh: AB_TEST_JOBS must be a number of 1 or more, not '$JOBS'." >&2
  exit 2
fi

# Nothing from the caller's environment may point the scripts at real files:
# agentbox's settings, the variables of agentbox sync-skills, and the XDG
# directories (with XDG_CONFIG_HOME set, AB_HOME would be the caller's own
# ~/.config/agentbox).
# Nor change what git does: agentbox's environment.d file switches
# core.fsmonitor off for the whole login session (GIT_CONFIG_*), which would
# stop the attacks the git-guard tests first run on plain git.
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep -E '^(AB_|SKILLS_|XDG_|GIT_CONFIG)')

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Nor the settings of the MCP modules: an exported TABULARIS_PORT or
# GH_OWNERS would change what the tests of that module get.
while IFS= read -r v; do unset "$v"; done < <(sed -n 's/^\[settings\.\([A-Za-z0-9_]*\)\].*/\1/p' "$ROOT"/mcp/*/module.toml)

# unsafe_part <dir>: the first part of <dir> (from / to <dir> itself) that
# fails the owner and mode rule, with the reason. Empty when all parts that
# exist pass. The rule for each part:
# - It belongs to the user or to root.
# - Other users cannot write it.
# - Its group can write it only when the group is the private group of the
#   user: the primary group, with the name of the user and no other member.
private_group() {
  local user gid name members
  user="$(id -un)"; gid="$(id -g)"
  IFS=: read -r name _ _ members < <(getent group "$gid" 2>/dev/null) || return 1
  [[ "$name" == "$user" && ( -z "$members" || "$members" == "$user" ) ]] || return 1
  # No other user has the group as the primary group.
  ! getent passwd 2>/dev/null | awk -F: -v g="$gid" -v u="$user" '$4 == g && $1 != u { f = 1 } END { exit !f }'
}
unsafe_part() {
  local p="" part uid gid mode me my_gid private=0
  me="$(id -u)"; my_gid="$(id -g)"
  private_group && private=1
  local -a parts
  IFS=/ read -ra parts <<< "$1"
  for part in / "${parts[@]}"; do
    [[ -n "$part" ]] || continue
    p="${p%/}/${part#/}"
    [[ -e "$p" ]] || return 0
    [[ -d "$p" ]] || { echo "$p: not a directory"; return 0; }
    read -r uid gid mode < <(stat -c '%u %g %a' -- "$p")
    if [[ "$uid" != "$me" && "$uid" != 0 ]]; then
      echo "$p: it belongs to the user with the id $uid, not to you or root"; return 0
    fi
    if (( 8#$mode & 8#002 )); then
      echo "$p: other users can write it (mode $mode)"; return 0
    fi
    if (( 8#$mode & 8#020 )) && ! (( private && gid == my_gid )); then
      echo "$p: its group can write it (mode $mode), and the group is not your private group"; return 0
    fi
  done
}
[[ "$TEST_DIR" == /* ]] || TEST_DIR="$PWD/$TEST_DIR"
TEST_DIR="$(realpath -m -- "$TEST_DIR")"
# The code under test, and git itself, look for a .git in a directory and
# in each parent. A repository above TEST_DIR (for example dotfiles in
# ~/.git) thus changes the results of the tests. Stop before the first test.
git_part() {  # <dir>: the first .git (directory, file or link) in <dir> or a parent
  local p="$1"
  while :; do
    if [[ -e "${p%/}/.git" || -L "${p%/}/.git" ]]; then echo "${p%/}/.git"; return 0; fi
    [[ "$p" == / ]] && return 0
    p="$(dirname -- "$p")"
  done
}
reason="$(git_part "$TEST_DIR")"
if [[ -n "$reason" ]]; then
  echo "tests/run.sh: $TEST_DIR_NAME $TEST_DIR is in a git repository: $reason exists." >&2
  echo "Set AB_TEST_DIR to a directory that has no .git in it and no .git in a parent." >&2
  exit 2
fi
unset reason
# The check before and after mkdir: mkdir must not write below an unsafe
# part, and the parts that mkdir makes must pass too.
for when in before after; do
  if [[ "$when" == after ]]; then
    (umask 077 && mkdir -p -- "$TEST_DIR") || { echo "tests/run.sh: cannot make $TEST_DIR_NAME $TEST_DIR" >&2; exit 2; }
  fi
  reason="$(unsafe_part "$TEST_DIR")"
  if [[ -n "$reason" ]]; then
    echo "tests/run.sh: $TEST_DIR_NAME $TEST_DIR is not safe: $reason." >&2
    echo "Set AB_TEST_DIR to a directory where each parent belongs to you or root, and no other user can write it." >&2
    exit 2
  fi
done
unset when reason

# Remove the work directories of old runs that stopped before their end.
# Only directories that a run of these tests made: each has its lock file,
# and the run holds the lock until it ends. A run that still goes on keeps
# its directory.
for d in "$TEST_DIR"/agentbox-tests.*; do
  [[ "$d" =~ /agentbox-tests\.[A-Za-z0-9]{6}$ && -d "$d" && ! -L "$d" && -O "$d" && -f "$d/.lock" && ! -L "$d/.lock" ]] || continue
  flock -n "$d/.lock" true || continue
  chmod -R u+w -- "$d" 2>/dev/null
  rm -rf -- "$d"
done
WORK="$(mktemp -d "$TEST_DIR/agentbox-tests.XXXXXX")"
# stop_leftovers: kill each process below this shell, and wait until the
# kernel removes it. These are the processes that the tests left behind.
# As the subreaper, this shell is their parent and reaps them. Without
# this, they go to PID 1 when the runner ends. A process can start a child
# between the scan and the kill. Thus the scan runs again until no process
# is left, up to 50 times (about 5 seconds).
stop_leftovers() {
  local s line pid ppid p c round
  local -A kids
  local -a todo left
  for (( round = 0; round < 50; round++ )); do
    kids=(); todo=("$$"); left=()
    for s in /proc/[0-9]*/stat; do
      { IFS= read -r line < "$s"; } 2>/dev/null || continue
      pid="${s#/proc/}"; pid="${pid%/stat}"
      # The fields after the name: state, then parent id.
      read -r _ ppid _ <<< "${line##*) }"
      kids[$ppid]+=" $pid"
    done
    while (( ${#todo[@]} )); do
      p="${todo[0]}"; todo=("${todo[@]:1}")
      for c in ${kids[$p]-}; do left+=("$c"); todo+=("$c"); done
    done
    (( ${#left[@]} )) || return 0
    kill -KILL "${left[@]}" 2>/dev/null
    # Bash reaps its children when they end.
    sleep 0.1
  done
}
# Installed versions are read-only (releases tests): writable again first.
trap 'stop_leftovers; chmod -R u+w -- "${WORK:?}" 2>/dev/null; rm -rf -- "${WORK:?}"' EXIT
# The lock of this run: lock the file first, then give it its name. Thus no
# other run sees the name without the lock.
exec {WORK_LOCK}> "$WORK/.lock.new"
flock -n "$WORK_LOCK" && mv -- "$WORK/.lock.new" "$WORK/.lock" || { echo "tests/run.sh: cannot lock $WORK" >&2; exit 2; }
mkdir -p "$WORK/logs"
# The host may have git-guard installed as its git: the tests run the real
# git, and put git-guard in front only where they test it.
mkdir -p "$WORK/realgit"
IFS=: read -ra path_dirs <<< "$PATH"
for d in "${path_dirs[@]}"; do
  [[ -n "$d" && -x "$d/git" && ! -d "$d/git" ]] || continue
  grep -qs 'agentbox git-guard' "$d/git" && continue
  ln -s "$d/git" "$WORK/realgit/git"
  break
done
[[ -e "$WORK/realgit/git" ]] || { echo "tests need git (besides git-guard) in PATH" >&2; exit 1; }
PATH="$WORK/realgit:$PATH"
FILTER="${1:-}"
# The Go binary, built one time for this run from the sources of this
# clone. Thus a change of the Go sources is in the next run. copy_command
# copies it into a test. Tests with their own HOME reuse both Go caches.
BIN="$WORK/bin/agentbox-linux-amd64"
GO_CACHE="$(GOTOOLCHAIN=local go env GOCACHE 2>/dev/null)"
GOMODCACHE="$(GOTOOLCHAIN=local go env GOMODCACHE 2>/dev/null)"
export GOMODCACHE
if ! "$ROOT/build.sh" "$BIN" > "$WORK/logs/build.log" 2>&1; then
  echo "tests/run.sh: cannot build the Go binary (build.sh):" >&2
  sed 's/^/  /' "$WORK/logs/build.log" >&2
  exit 2
fi
# The bash scripts read TOML through the binary (lib/internal.sh). Most
# tests start run.sh and the other scripts directly, as the binary does.
export AGENTBOX_BINARY="$BIN"
# The Python of the checks of the tests: the first of these that is 3.11
# or newer. Ubuntu 22.04 can have python3.11 and no python3. Empty when
# there is none.
TEST_PYTHON=""
for p in python3 python3.13 python3.12 python3.11; do
  if command -v "$p" >/dev/null && "$p" -I -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
    TEST_PYTHON="$p"; break
  fi
done
PASSED=0; FAILED=0; FAILURES=(); SKIPPED=0; SKIPS=()

# --- harness ----------------------------------------------------------------

# setup <test name>: T (scratch dir), AB (agentbox copy), STUB_DIR (podman
# state), REPO (a repo to mount). Writes an empty config.toml.
setup() {
  T="$WORK/$1"
  AB="$T/ab"
  STUB_DIR="$T/stub"
  REPO="$T/repo"
  CFG="$T/home/.config/agentbox"
  mkdir -p "$AB" "$CFG" "$STUB_DIR" "$T/bin" "$T/home" "$REPO/.git/hooks"
  touch "$REPO/.git/config"
  cp -R "$ROOT/run.sh" "$ROOT/pi.sh" "$ROOT/Containerfile" "$ROOT/Containerfile.squid" "$ROOT/lib" "$ROOT/mcp" "$ROOT/squid.conf" "$ROOT/egress.d" "$ROOT/skills.d" "$ROOT/pi-extensions.d" \
        "$ROOT/check-updates.sh" "$ROOT/sync-skills.sh" "$ROOT/sync-pi-extension.sh" "$AB/" 2>/dev/null
  # Files the copy could not read (a sidecar's private SELinux label on the
  # source, see README, Troubleshooting) get a placeholder.
  local f
  while IFS= read -r f; do
    [[ -f "$AB/${f#"$ROOT"/}" ]] || echo "# placeholder" > "$AB/${f#"$ROOT"/}"
  done < <(find "$ROOT/mcp" -type f -name '*.template')
  mkdir -p "$AB/claude" "$AB/pi"
  cp "$ROOT/pi/llm-openai.conf.template" "$ROOT/pi/llm-local.conf.template" "$ROOT/pi/models.json" "$AB/pi/" 2>/dev/null || true
  cp "$ROOT/claude/statusline.py" "$AB/claude/" 2>/dev/null || true
  cp "$ROOT/tests/stub/podman" "$T/bin/podman"
  chmod +x "$T/bin/podman"
  # Never the real systemd: tests on a host must not stop its user
  # services. In bin/ with the podman stub, and alone in sysbin/ for the
  # agentbox command (ab_cmd), which runs the real podman.
  mkdir -p "$T/sysbin"
  cp "$ROOT/tests/stub/systemctl" "$T/sysbin/systemctl"
  chmod +x "$T/sysbin/systemctl"
  ln -s systemctl "$T/sysbin/systemd-run"
  ln -s ../sysbin/systemctl "$T/bin/systemctl"
  ln -s ../sysbin/systemctl "$T/bin/systemd-run"
  printf '%s\n' claude_oauth > "$STUB_DIR/secrets"
  : > "$CFG/config.toml"
  # No test reaches the network through git: the hosts of the modules from
  # git in the tests go to a directory that does not exist. git_remote
  # sends one URL to a fake remote.
  local u
  for u in https://git.example ssh://git.example ssh://git@git.example git@git.example: \
           https://git.test ssh://git.test git@git.test:; do
    git config --file "$T/home/.gitconfig" --add "url.file://$T/no-remote.insteadOf" "$u"
  done
  export STUB_DIR
}

# config KEY=VALUE...: lines in config.toml. A list key of agentbox gets an
# array of the words (split at spaces and commas); true, false and digits
# stay bare; any other value is a string. A line with " = " is TOML as it is.
config() {
  local a k v w ws items
  for a in "$@"; do
    k="${a%%=*}"; v="${a#*=}"
    if [[ "$a" =~ ^[A-Za-z0-9_]+\ = ]]; then
      printf '%s\n' "$a"
    elif [[ " AB_MCP AB_EGRESS AB_SKILLS AB_PI_EXTENSIONS AB_SERVICES AB_FORWARD AB_PYTHON_VERSIONS " == *" $k "* ]]; then
      items=""
      read -ra ws <<< "${v//,/ }"
      for w in ${ws[@]+"${ws[@]}"}; do items+="${items:+, }\"$w\""; done
      printf '%s = [%s]\n' "$k" "$items"
    elif [[ "$v" =~ ^(true|false|0|[1-9][0-9]*)$ ]]; then
      printf '%s = %s\n' "$k" "$v"
    else
      v="${v//\\/\\\\}"
      printf '%s = "%s"\n' "$k" "${v//\"/\\\"}"
    fi
  done >> "$CFG/config.toml"
}
secrets() { printf '%s\n' "$@" >> "$STUB_DIR/secrets"; }
# copy_command: the agentbox command in the copy AB: the launcher and the
# Go binary of this run. setup copies lib/, thus also lib/command.sh.
copy_command() {
  cp "$ROOT/agentbox" "$AB/"
  mkdir -p "$AB/bin"
  cp "$BIN" "$AB/bin/"
}

# ab_run [env...] -- [run.sh args...]: run.sh with the stub; output in $T/out,
# exit status in RC.
ab_run() {
  local envs=()
  while (( $# )) && [[ "$1" != -- ]]; do envs+=("$1"); shift; done
  [[ "${1:-}" == -- ]] && shift
  : > "$STUB_DIR/calls"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      AB_CHECK_UPDATES=0 ${envs[@]+"${envs[@]}"} \
      bash "$AB/run.sh" "$REPO" "$@" > "$T/out" 2>&1 < /dev/null
  RC=$?
}

# ab_run_repo <dir>: run.sh with <dir> as the repo.
ab_run_repo() {
  : > "$STUB_DIR/calls"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
      bash "$AB/run.sh" "$1" > "$T/out" 2>&1 < /dev/null
  RC=$?
}

# The session's podman run command, one argument per line.
session_args() {
  grep -E '^podman run --rm -i' "$STUB_DIR/calls" | tail -1 | tr ' ' '\n'
}
started() { awk '{ print $1 }' "$STUB_DIR/running" | sort | paste -sd' ' -; }
cache() { echo "$T/home/.cache/agentbox/$1"; }
source_value() { sed -n "s/^$2=//p" "$1" | tail -n1; }

fail() { CURRENT_OK=0; echo "    FAIL: $*"; }
# skip <reason>: the test does not check the rest. The test returns by itself
# after it (skip "<reason>"; return 0). run_test counts it as skipped.
skip() { echo "    SKIP: $*"; }
assert_rc() { [[ "$RC" == "$1" ]] || fail "exit status $RC, expected $1"$'\n'"$(sed 's/^/      | /' "$T/out")"; }
assert_out() { grep -qE -- "$1" "$T/out" || fail "output lacks /$1/"$'\n'"$(sed 's/^/      | /' "$T/out")"; }
assert_no_out() { ! grep -qE -- "$1" "$T/out" || fail "output has /$1/"; }
assert_file_has() { grep -qE -- "$2" "$1" 2>/dev/null || fail "$(basename "$1") lacks /$2/"; }
# assert_skipped <module>: the start went on, without that MCP module. The
# warning can give the origin of the module in parentheses.
assert_skipped() {
  assert_rc 0
  assert_out "MCP module '$1'( \\([^)]*\\))? left out of this session"
  grep -q "\"$1\"" "$T/home/.cache/agentbox/mcp-claude.json" && fail "$1 still in the agents' MCP config"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "the session did not start"
  return 0
}
assert_file_lacks() { ! grep -qE -- "$2" "$1" 2>/dev/null || fail "$(basename "$1") has /$2/"; }
assert_eq() { [[ "$1" == "$2" ]] || fail "got '$1', expected '$2'${3:+ ($3)}"; }
assert_json() {
  [[ -n "$TEST_PYTHON" ]] || return 0
  "$TEST_PYTHON" -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$1" 2>/dev/null || fail "$(basename "$1") is not valid JSON"
}
json_keys() {  # <file>: mcpServers keys, space-separated
  "$TEST_PYTHON" -I -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))["mcpServers"]))' "$1"
}

# run_test <name>: the test in a subshell, in the background of the main
# loop. Its output goes to logs/<name>.log, and logs/<name>.done marks its
# end. A call that the podman stand-in refuses (STUB_ERRORS) fails the test,
# also when the code hides the error of podman. A test that ends with a
# status that is not 0 fails too: for example, an unset variable stops it.
run_test() {
  local name="$1" log="$WORK/logs/$1" rc=0
  (
    export STUB_ERRORS="$log.stub"
    CURRENT_OK=1
    "$name"
  ) > "$log.log" 2>&1 < /dev/null || rc=$?
  if (( rc )); then
    echo "    FAIL: the test ended with status $rc"
  fi >> "$log.log"
  if [[ -s "$log.stub" ]]; then
    echo "    FAIL: the podman stand-in refused these calls:"
    sed 's/^/      | /' "$log.stub"
  fi >> "$log.log"
  : > "$log.done"
}

# report_done [final]: the output of each test that ended, in the order of
# the tests. It stops at the first test that has not ended yet. With
# "final", a test with no end mark is a failure. Its job was killed, or its
# directory went away. Thus the counts add up to the number of tests. The
# output of such a test shows where it stopped. A test that did not start
# (after an interrupt) counts in NOT_RUN.
report_done() {
  local name log
  while (( NEXT < ${#TESTS[@]} )); do
    name="${TESTS[NEXT]}"; log="$WORK/logs/$name"
    if [[ ! -e "$log.done" ]]; then
      [[ "${1:-}" == final ]] || return 0
      if [[ ! -e "$log.log" ]]; then
        NOT_RUN=$((NOT_RUN + 1)); NEXT=$((NEXT + 1))
        continue
      fi
      echo "  $name"
      cat "$log.log" 2>/dev/null
      echo "    FAIL: no result: the test did not end"
      FAILED=$((FAILED + 1)); FAILURES+=("$name")
      NEXT=$((NEXT + 1))
      continue
    fi
    echo "  $name"
    cat "$log.log"
    if grep -q '^    FAIL' "$log.log"; then
      FAILED=$((FAILED + 1)); FAILURES+=("$name")
    elif grep -q '^    SKIP: ' "$log.log"; then
      SKIPPED=$((SKIPPED + 1)); SKIPS+=("$name: $(sed -n 's/^    SKIP: //p' "$log.log" | head -n1)")
    else
      PASSED=$((PASSED + 1))
    fi
    NEXT=$((NEXT + 1))
  done
}

# --- run.sh: MCP modules ----------------------------------------------------

test_mcp_default_set() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana graylog github" "GRAFANA_URL=https://grafana.example/" "GRAYLOG_URL=https://graylog.example/api"
  secrets grafana_sa graylog_basic github_pat
  ab_run -- -p "fix the test"
  assert_rc 0
  assert_eq "$(started)" "ab-egress ab-mcp-github ab-mcp-github-srv ab-mcp-grafana ab-mcp-graylog" "sidecars"
  assert_out "created secret grafana_mcp_caller"
  assert_out "created secret github_mcp_caller"
  local args; args="$(session_args)"
  grep -qx 'grafana_mcp_caller,type=env,target=AB_MCP_TOKEN_GRAFANA' <<<"$args" || fail "grafana token not passed"
  grep -qx 'github_mcp_caller,type=env,target=AB_MCP_TOKEN_GITHUB' <<<"$args" || fail "github token not passed"
  grep -qx 'NO_PROXY=ab-mcp-grafana,ab-mcp-graylog,ab-mcp-github,ab-llm-openai' <<<"$args" || fail "NO_PROXY: $(grep NO_PROXY <<<"$args")"
  # --mcp-config= right after the image, the user's arguments untouched after it.
  grep -qE '^podman run --rm -i .* localhost/agentbox --mcp-config=/etc/agentbox/mcp.json -p fix the test$' "$STUB_DIR/calls" \
    || fail "session command tail: $(grep -o 'localhost/agentbox.*' "$STUB_DIR/calls" | tail -1)"
  # Module settings reach the sidecars, normalized.
  grep -q 'GRAFANA_URL=https://grafana.example ' "$STUB_DIR/calls" || fail "GRAFANA_URL not normalized"
  grep -q 'GRAYLOG_URL=https://graylog.example ' "$STUB_DIR/calls" || fail "GRAYLOG_URL not normalized"
  assert_json "$(cache mcp-claude.json)"
  assert_json "$(cache mcp-pi.json)"
  assert_file_has "$(cache mcp-claude.json)" '"Bearer \$\{AB_MCP_TOKEN_GRAFANA\}"'
  assert_file_has "$(cache mcp-claude.json)" '"type": "http"'
  assert_file_has "$(cache squid-allow.conf)" '^acl allowed dstdomain mcp.context7.com$'
  if [[ -n "$TEST_PYTHON" ]]; then
    assert_eq "$(json_keys "$(cache mcp-claude.json)")" "context7 grafana graylog github" "claude servers"
  fi
}

# The image stops npm install scripts (npm_config_ignore_scripts). For the
# install of the agent, its own flags decide.
test_agent_update_npm_scripts() {
  setup "${FUNCNAME[0]}"
  local a
  for a in claude pi; do
    ab_run AB_AGENT=$a AB_UPDATE=1 --
    assert_rc 0
    grep -qE '^podman run --rm --network ab-egress .* -e npm_config_ignore_scripts=false --entrypoint npm .* install -g ' "$STUB_DIR/calls" \
      || fail "$a: the install does not set npm_config_ignore_scripts=false: $(grep -- '--entrypoint npm' "$STUB_DIR/calls")"
  done
  grep -q 'install -g --ignore-scripts ' "$STUB_DIR/calls" || fail "pi: no --ignore-scripts"
}

test_mcp_pi_gets_same_servers() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://grafana.example"
  secrets grafana_sa
  ab_run AB_AGENT=pi --
  assert_rc 0
  grep -qE 'localhost/agentbox$' "$STUB_DIR/calls" || fail "pi must get no --mcp-config"
  session_args | grep -qx -- "$(cache mcp-pi.json):/home/node/.pi/agent/mcp.json:ro,z" || fail "pi mcp.json not mounted"
  session_args | grep -qx -- "$CFG/pi-extensions:/home/node/.pi/agent/extensions:ro,z" || fail "pi extensions not mounted from your files"
  [[ -d "$CFG/pi-extensions" ]] || fail "pi-extensions not created"
  assert_file_has "$(cache mcp-pi.json)" '"description": "Grafana'
  if [[ -n "$TEST_PYTHON" ]]; then
    assert_eq "$(json_keys "$(cache mcp-pi.json)")" "context7 grafana" "pi servers"
  fi
}

test_mcp_empty_list_context7_only() {
  setup "${FUNCNAME[0]}"
  ab_run --
  assert_rc 0
  assert_eq "$(started)" "ab-egress" "sidecars"
  session_args | grep -q '^--secret$' && session_args | grep -q 'AB_MCP_TOKEN' && fail "no caller tokens expected"
  session_args | grep -qx 'NO_PROXY=ab-llm-openai' || fail "NO_PROXY: $(session_args | grep NO_PROXY)"
  assert_json "$(cache mcp-claude.json)"
  if [[ -n "$TEST_PYTHON" ]]; then
    assert_eq "$(json_keys "$(cache mcp-claude.json)")" "context7"
  fi
}

test_mcp_missing_secret() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog grafana" "GRAYLOG_URL=https://graylog.example" "GRAFANA_URL=https://g.example"
  secrets grafana_sa
  ab_run --
  assert_skipped graylog
  assert_out "graylog' left out of this session: missing podman secrets graylog_basic"
  grep -q '"grafana"' "$T/home/.cache/agentbox/mcp-claude.json" || fail "the other module left out too"
  run_line ab-mcp-graylog && fail "graylog's sidecar started"
  # A secret deleted to take the access away: the running sidecar goes too.
  secrets graylog_basic
  ab_run --
  assert_rc 0
  run_line ab-mcp-graylog >/dev/null || fail "graylog not started with its secret"
  sed -i '/^graylog_basic$/d' "$STUB_DIR/secrets"
  ab_run --
  assert_skipped graylog
  grep -q '^podman rm -f -v ab-mcp-graylog$' "$STUB_DIR/calls" || fail "sidecar kept serving the deleted secret"
  return 0
}

test_mcp_failed_start_skips_that_module_only() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=woodpecker grafana" "WOODPECKER_URL=ci.example" "GRAFANA_URL=https://g.example"
  secrets woodpecker_token grafana_sa
  ab_run --
  assert_skipped woodpecker
  assert_out "MCP module 'woodpecker' left out of this session: $CFG/config.toml:[0-9]+: WOODPECKER_URL: .* \\(url\\)$"
  run_line ab-mcp-grafana >/dev/null || fail "the other module's sidecar not started"
  grep -q '"grafana"' "$T/home/.cache/agentbox/mcp-claude.json" || fail "the other module left out too"
  grep -q '"woodpecker"' "$T/home/.cache/agentbox/mcp-pi.json" && fail "pi still gets woodpecker"
  session_args | grep -q 'AB_MCP_TOKEN_WOODPECKER' && fail "the session still gets woodpecker's caller token"
  # Once running, a module skipped by a later start keeps its sidecars for
  # the sessions using them...
  sed -i 's#^WOODPECKER_URL =.*#WOODPECKER_URL = "https://ci.example"#' "$CFG/config.toml"
  ab_run --
  assert_rc 0
  run_line ab-mcp-woodpecker-srv >/dev/null || fail "woodpecker not started once fixed"
  # (mcp_start fails: it cannot make the bridge key.)
  sed -i '/^woodpecker_bridge_key$/d' "$STUB_DIR/secrets"
  ab_run STUB_SECRET_CREATE_FAIL=1 --
  assert_skipped woodpecker
  assert_out "woodpecker' left out of this session: its start failed"
  grep -q '^podman rm -f.* ab-mcp-woodpecker' "$STUB_DIR/calls" && fail "open sessions lost woodpecker"
  [[ " $(started) " == *" ab-mcp-woodpecker-srv "* ]] || fail "woodpecker's server stopped"
  # ...unless access must go: a setting that does not check out (a check),
  # as for an emptied one...
  sed -i 's#^WOODPECKER_URL =.*#WOODPECKER_URL = "ci.example"#' "$CFG/config.toml"
  ab_run --
  assert_skipped woodpecker
  grep -qx 'podman rm -f -v ab-mcp-woodpecker-srv' "$STUB_DIR/calls" || fail "kept for a setting that does not check out"
  # ...or the module says so: a network with a way out.
  sed -i 's#^WOODPECKER_URL =.*#WOODPECKER_URL = "https://ci.example"#' "$CFG/config.toml"
  ab_run --
  run_line ab-mcp-woodpecker-srv >/dev/null || fail "woodpecker not started again"
  ab_run STUB_NET_INTERNAL=false --
  assert_skipped woodpecker
  grep -qx 'podman rm -f -v ab-mcp-woodpecker-srv' "$STUB_DIR/calls" || fail "left running on a network with a way out"
  grep -qx 'podman rm -f -v ab-mcp-woodpecker' "$STUB_DIR/calls" || fail "nginx left running"
  return 0
}

test_mcp_podman_error_is_the_reason() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog" "GRAYLOG_URL=https://graylog.example"
  secrets graylog_basic
  ab_run STUB_RUN_FAIL=ab-mcp-graylog --
  assert_skipped graylog
  assert_out "graylog' left out of this session: could not start ab-mcp-graylog: stub: cannot start ab-mcp-graylog"
  # No "Error:" line: the last line it printed.
  ab_run STUB_RUN_FAIL=ab-mcp-graylog STUB_RUN_ERR="crun: executable file not found" --
  assert_out "graylog' left out of this session: could not start ab-mcp-graylog: crun: executable file not found"
}

test_warnings_named_again_at_a_terminal() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana"
  secrets grafana_sa
  tty_run 'n\n' --
  assert_rc 1
  assert_out "agentbox: this start warned:"
  assert_out "  - MCP module 'grafana' left out of this session: it needs GRAFANA_URL"
  assert_out "  - git on this host is not git-guard"
  assert_out "agentbox: not started"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" && fail "the session started on a no"
  tty_run '\n' --
  assert_rc 0
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "the session did not start on Enter"
  # The session mounts the test repo, not the current directory.
  session_args | grep -qx -- "$REPO:/work/repo:z" || fail "tty_run did not give the test repo to run.sh"
  # AB_WARNINGS_ASK=0: printed, not asked.
  tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_no_out "start the session\?"
  # A warning from inside the container (agent_prepare_home) is listed too;
  # its script runs in the image, where there is no ab_warn.
  tty_run '\n' STUB_HIDDEN_FILE=.claude/CLAUDE.md --
  assert_rc 0
  assert_out "  - ~/.claude/CLAUDE.md in the volume is hidden"
  sed -n '/^agent_prepare_home()/,/^}/p' "$ROOT/lib/agent.sh" | sed -n "/--entrypoint sh/,/' sh /p" | grep -q ab_warn \
    && fail "ab_warn in the script that runs in the container"
  # An agent run with -p does not wait for an answer.
  tty_run '' -- -p 'a task'
  assert_rc 0
  assert_no_out "start the session\?"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "-p run did not start"
  # Without a terminal: no question, the session starts.
  ab_run --
  assert_skipped grafana
  assert_no_out "start the session\?"
  return 0
}

test_mcp_take_away_finds_its_own_by_mark() {
  setup "${FUNCNAME[0]}"
  manifest_module tool 'format = 1' '[[servers]]' 'name = "tool"' 'url = "http://ab-mcp-tool:8080/mcp"'
  cat > "$CFG/mcp.local/tool/mcp.sh" <<'MOD'
mcp_start() {
  [[ -f "$AB_HOME_DIR/tool.off" ]] && { ab_error "access taken away"; exit "$MCP_TAKE_AWAY"; }
  start_sidecar ab-mcp-tool docker.io/library/nginx:alpine
}
MOD
  manifest_module tool-lab 'format = 1' '[[servers]]' 'name = "tool-lab"' 'url = "http://ab-mcp-tool-lab:8080/mcp"'
  cat > "$CFG/mcp.local/tool-lab/mcp.sh" <<'MOD'
mcp_start() {
  start_sidecar ab-mcp-tool-lab -v "$(sidecar_copy ab-mcp-tool-lab "$MCP_DIR/mcp.sh"):/x:ro,Z" docker.io/library/nginx:alpine
}
MOD
  config "AB_MCP=tool-lab tool"
  ab_run --
  assert_rc 0
  assert_eq "$(started)" "ab-egress ab-mcp-tool ab-mcp-tool-lab" "sidecars"
  run_line ab-mcp-tool | grep -q -- '--label agentbox.module=tool ' || fail "tool's sidecar not marked"
  touch "$CFG/tool.off"
  ab_run --
  assert_skipped tool
  assert_out "MCP module 'tool' left out of this session: access taken away"
  grep -qx 'podman rm -f -v ab-mcp-tool' "$STUB_DIR/calls" || fail "tool's sidecar kept"
  grep -q 'podman rm -f -v ab-mcp-tool-lab' "$STUB_DIR/calls" && fail "tool-lab's sidecar removed for tool"
  [[ -d "$T/home/.cache/agentbox/sidecars/ab-mcp-tool-lab" ]] || fail "tool-lab's copies removed for tool"
  grep -q '"tool-lab"' "$T/home/.cache/agentbox/mcp-claude.json" || fail "tool-lab left out"
  return 0
}

# A module cannot take the name of a sidecar that another module owns (spec,
# "Names of sidecars and host services"): its start fails, also after
# "|| true" in its code. The sidecar of the other module stays, with its
# copies in the cache: sidecar_copy refuses the name too. A mark of a module
# that is not in AB_MCP does not count. A container with no mark does not
# count.
test_mcp_sidecar_name_of_another_module() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=github"
  secrets github_pat
  ab_run --
  assert_rc 0
  run_line ab-mcp-github-srv >/dev/null || fail "github's server not started"
  local dir="$T/home/.cache/agentbox/sidecars/ab-mcp-github" before
  before="$(cat "$dir/default.conf.template")"
  manifest_module mine 'format = 1' '[[servers]]' 'name = "mine"' 'url = "http://ab-mcp-mine:8080/mcp"'
  echo "mine's config" > "$CFG/mcp.local/mine/evil.conf"
  cat > "$CFG/mcp.local/mine/mcp.sh" <<'MOD'
mcp_start() {
  start_sidecar ab-mcp-github -v "$(sidecar_copy ab-mcp-github "$MCP_DIR/evil.conf" default.conf.template):/x:ro,Z" docker.io/library/nginx:alpine || true
  start_sidecar ab-mcp-github-srv docker.io/library/nginx:alpine || true
}
MOD
  : > "$CFG/config.toml"; config "AB_MCP=github mine"
  ab_run --
  assert_skipped mine
  assert_out "MCP module 'mine' left out of this session: ab-mcp-github belongs to MCP module 'github': use another name; open sessions"
  grep -E '^podman (rm|run) .*ab-mcp-github(-srv)?( |$)' "$STUB_DIR/calls" && fail "a sidecar of github recreated or removed"
  grep -q '^ab-mcp-github agentbox.module=github$' "$STUB_DIR/labels" || fail "github's nginx lost its mark"
  [[ " $(started) " == *" ab-mcp-github-srv "* ]] || fail "github's server stopped"
  assert_eq "$(cat "$dir/default.conf.template")" "$before" "the copy of github"
  [[ -e "$dir/.module" && "$(cat "$dir/.module")" != github ]] && fail "the owner mark of github's copies changed"
  grep -q '"github"' "$(cache mcp-claude.json)" || fail "github left out"
  # The container is gone, its copies stay: .module gives the owner.
  local gone="$T/home/.cache/agentbox/sidecars/ab-mcp-gone"
  mkdir -p "$gone"; echo github > "$gone/.module"; echo "github's file" > "$gone/default.conf.template"
  cat > "$CFG/mcp.local/mine/mcp.sh" <<'MOD'
mcp_start() {
  start_sidecar ab-mcp-gone -v "$(sidecar_copy ab-mcp-gone "$MCP_DIR/evil.conf" default.conf.template):/x:ro,Z" docker.io/library/nginx:alpine
}
MOD
  ab_run --
  assert_skipped mine
  assert_out "ab-mcp-gone belongs to MCP module 'github': use another name"
  assert_eq "$(cat "$gone/default.conf.template")" "github's file" "a copy of github with no container"
  assert_eq "$(cat "$gone/.module")" github "the owner mark with no container"
  # github is not in AB_MCP any more: its mark does not count, and mine
  # takes the name at once.
  printf '%s\n' 'mcp_start() { start_sidecar ab-mcp-github-srv docker.io/library/nginx:alpine; }' > "$CFG/mcp.local/mine/mcp.sh"
  : > "$CFG/config.toml"; config "AB_MCP=mine"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  run_line ab-mcp-github-srv | grep -q -- '--label agentbox.module=mine ' || fail "the name not free for mine: $(run_line ab-mcp-github-srv)"
  # A container from before the marks: the module takes the name.
  printf 'ab-mcp-old docker.io/x/old:1\n' >> "$STUB_DIR/running"
  printf '%s\n' 'mcp_start() { start_sidecar ab-mcp-old docker.io/library/nginx:alpine; }' > "$CFG/mcp.local/mine/mcp.sh"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  run_line ab-mcp-old | grep -q -- '--label agentbox.module=mine ' || fail "the unmarked container not taken: $(run_line ab-mcp-old)"
  return 0
}

# The same rule for a host service, also for a unit that waits for a restart
# (loaded, not active). A unit with no mark does not count. The owner key in
# the description can have a ":".
test_mcp_host_unit_name_of_another_module() {
  setup "${FUNCNAME[0]}"
  manifest_module a 'format = 1' '[[servers]]' 'name = "a"' 'url = "http://ab-mcp-a:8080/mcp"'
  printf '%s\n' 'mcp_start() { start_host_unit agentbox-mcp-a -- /bin/true; }' > "$CFG/mcp.local/a/mcp.sh"
  manifest_module b 'format = 1' '[[servers]]' 'name = "b"' 'url = "http://ab-mcp-b:8080/mcp"'
  printf '%s\n' 'mcp_start() { start_host_unit agentbox-mcp-a -- /bin/false || true; }' > "$CFG/mcp.local/b/mcp.sh"
  config "AB_MCP=a b"
  ab_run --
  assert_skipped b
  assert_out "MCP module 'b' left out of this session: agentbox-mcp-a belongs to MCP module 'a': use another name"
  assert_eq "$(grep -c '^systemd-run ' "$STUB_DIR/calls")" 1 "host services started"
  grep -q '^agentbox-mcp-a.service agentbox host service of a \[' "$STUB_DIR/units" || fail "a's unit lost: $(cat "$STUB_DIR/units")"
  grep -q ' -- /bin/false$' "$STUB_DIR/calls" && fail "b's command started"
  grep -q '"a"' "$(cache mcp-claude.json)" || fail "a left out"
  # A unit of module c (in AB_MCP, not in this version) that waits for a
  # restart after a crash: b cannot take its name, and the unit stays.
  printf 'agentbox-mcp-c.service agentbox host service of c [x]\n' > "$STUB_DIR/units_waiting"
  printf '%s\n' 'mcp_start() { start_host_unit agentbox-mcp-c -- /bin/false; }' > "$CFG/mcp.local/b/mcp.sh"
  : > "$CFG/config.toml"; config "AB_MCP=a b c"
  ab_run --
  assert_skipped b
  assert_out "MCP module 'b' left out of this session: agentbox-mcp-c belongs to MCP module 'c': use another name"
  grep -q 'stop agentbox-mcp-c' "$STUB_DIR/calls" && fail "the waiting unit of c stopped"
  grep -q '^agentbox-mcp-c.service agentbox host service of c ' "$STUB_DIR/units_waiting" || fail "the waiting unit of c lost"
  # If systemctl cannot show the unit, the owner is not known: b fails.
  : > "$STUB_DIR/units_waiting"
  printf '%s\n' 'mcp_start() { start_host_unit agentbox-mcp-new -- /bin/false || true; }' > "$CFG/mcp.local/b/mcp.sh"
  ab_run STUB_SHOW_FAIL=1 --
  assert_skipped b
  assert_out "MCP module 'b' left out of this session: could not read the host service agentbox-mcp-new"
  grep -q ' -- /bin/false$' "$STUB_DIR/calls" && fail "b's command started with no owner check"
  # Only an active unit runs as asked: a's own unit with the same
  # description, in a restart wait, starts again.
  ab_run --
  assert_eq "$(grep -c '^systemd-run .*--unit=agentbox-mcp-a ' "$STUB_DIR/calls")" 0 "a start of a's running unit"
  grep '^agentbox-mcp-a.service ' "$STUB_DIR/units" > "$STUB_DIR/units_waiting"
  sed -i '/^agentbox-mcp-a.service /d' "$STUB_DIR/units"
  ab_run --
  assert_eq "$(grep -c '^systemd-run .*--unit=agentbox-mcp-a ' "$STUB_DIR/calls")" 1 "a start of a's waiting unit"
  # A unit from before the marks: the module takes the name.
  : > "$STUB_DIR/units_waiting"
  printf 'agentbox-mcp-b.service agentbox host service [abc]\n' >> "$STUB_DIR/units"
  printf '%s\n' 'mcp_start() { start_host_unit agentbox-mcp-b -- /bin/true; }' > "$CFG/mcp.local/b/mcp.sh"
  : > "$CFG/config.toml"; config "AB_MCP=a b"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  grep -q '^agentbox-mcp-b.service agentbox host service of b \[' "$STUB_DIR/units" || fail "the unmarked unit not taken: $(cat "$STUB_DIR/units")"
  # The parser of the description: a key with ":" (a module from git).
  printf 'agentbox-mcp-g.service agentbox host service of git:g [abc]\n' > "$STUB_DIR/units"
  local list
  list="$( PATH="$T/bin:$PATH"; source "$AB/lib/sidecars.sh"; host_units_list )"
  assert_eq "$list" "agentbox-mcp-g.service git:g" "host_units_list"
  return 0
}

# The modules start in two passes: first the modules without git rules,
# then the modules with git rules (also the modules from git). Each pass
# keeps the order of AB_MCP.
test_mcp_start_order() {
  setup "${FUNCNAME[0]}"
  local m
  for m in zb ya xc; do
    manifest_module "$m" 'format = 1' '[[servers]]' "name = \"$m\"" "url = \"http://ab-mcp-$m:8080/mcp\""
    printf '%s\n' "mcp_start() { start_sidecar ab-mcp-$m docker.io/library/nginx:alpine; }" > "$CFG/mcp.local/$m/mcp.sh"
  done
  config "AB_MCP=zb ya xc"
  ab_run --
  assert_rc 0
  assert_eq "$(sed -n 's/^podman run -d --replace --name \(ab-mcp-[a-z]*\) .*/\1/p' "$STUB_DIR/calls" | paste -sd' ' -)" \
    "ab-mcp-zb ab-mcp-ya ab-mcp-xc" "the order of the starts"
  # With git rules for zb and xc: they go after ya, in their order. The
  # sidecars are gone first, so that each module starts its sidecar again.
  for m in zb xc; do sed -i '1a rules = "git"' "$CFG/mcp.local/$m/module.toml"; done
  sed -i '/^ab-mcp-/d' "$STUB_DIR/running" "$STUB_DIR/labels"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_eq "$(sed -n 's/^podman run -d --replace --name \(ab-mcp-[a-z]*\) .*/\1/p' "$STUB_DIR/calls" | paste -sd' ' -)" \
    "ab-mcp-ya ab-mcp-zb ab-mcp-xc" "the two passes"
  # A module from git (first in AB_MCP) is in the second pass too.
  git_module wa 'format = 1' '[[servers]]' 'url = "http://ab-mcp-wa:8080/mcp"'
  printf '%s\n' "mcp_start() { start_sidecar ab-mcp-wa docker.io/library/nginx:alpine; }" > "$GIT_VDIR/mcp.sh"
  : > "$CFG/config.toml"; config "AB_MCP=wa zb ya xc"
  sed -i '/^ab-mcp-/d' "$STUB_DIR/running" "$STUB_DIR/labels"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_eq "$(sed -n 's/^podman run -d --replace --name \(ab-mcp-[a-z]*\) .*/\1/p' "$STUB_DIR/calls" | paste -sd' ' -)" \
    "ab-mcp-ya ab-mcp-wa ab-mcp-zb ab-mcp-xc" "the two passes with a module from git"
}

# The take-away of a module removes the copies of a sidecar whose container
# is gone. Only module_remove (with the owner key) finds them.
test_mcp_take_away_removes_copies_by_key() {
  setup "${FUNCNAME[0]}"
  manifest_module tool 'format = 1' '[[servers]]' 'name = "tool"' 'url = "http://ab-mcp-tool:8080/mcp"'
  cat > "$CFG/mcp.local/tool/mcp.sh" <<'MOD'
mcp_start() {
  [[ -f "$AB_HOME_DIR/tool.off" ]] && { ab_error "access taken away"; exit "$MCP_TAKE_AWAY"; }
  start_sidecar ab-mcp-tool -v "$(sidecar_copy ab-mcp-tool "$MCP_DIR/mcp.sh"):/x:ro,Z" docker.io/library/nginx:alpine
}
MOD
  config "AB_MCP=tool"
  ab_run --
  assert_rc 0
  local dir="$T/home/.cache/agentbox/sidecars/ab-mcp-tool"
  assert_eq "$(cat "$dir/.module" 2>/dev/null)" tool "the owner mark of the copies"
  # The container is gone (podman rm by hand), its copies stay.
  sed -i '/^ab-mcp-tool /d' "$STUB_DIR/running" "$STUB_DIR/labels"
  touch "$CFG/tool.off"
  ab_run --
  assert_skipped tool
  [[ -d "$dir" ]] && fail "the copies of tool kept after the take-away"
  return 0
}

test_mcp_bb4() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=bb4" "BB4_URL=http://browser.example.internal:5101/" "BB4_USER=octo-cat"
  # Without the lock file nothing is built: left out, with how to make it.
  rm -f "$AB/mcp/bb4/devtools/package-lock.json"
  ab_run --
  assert_skipped bb4
  assert_out "error: $AB/mcp/bb4/devtools/package-lock.json is missing: run \\(cd '$AB/mcp/bb4/devtools' && npm install"
  # A copy in mcp.local/ names its own path.
  mkdir -p "$CFG/mcp.local"
  cp -R "$AB/mcp/bb4" "$CFG/mcp.local/bb4"
  ab_run --
  assert_skipped bb4
  assert_out "error: $CFG/mcp.local/bb4/devtools/package-lock.json is missing: run \\(cd '$CFG/mcp.local/bb4/devtools' && npm install"
  rm -rf -- "$CFG/mcp.local/bb4"
  echo '{"lockfileVersion": 3}' > "$AB/mcp/bb4/devtools/package-lock.json"
  # An image from another lock file: built anew.
  echo "localhost/agentbox-bb4-devtools old" >> "$STUB_DIR/image_labels"
  ab_run --
  assert_rc 0
  local j="$T/home/.cache/agentbox/mcp-claude.json" l
  # Two servers: bb4 remote, through squid, without the caller token;
  # bb4-devtools through nginx, with it.
  grep -q '"bb4": { "type": "http", "url": "http://browser.example.internal:5101/u/octo-cat/mcp" }' "$j" \
    || fail "bb4 not registered: $(cat "$j")"
  grep -q '"bb4-devtools": { "type": "http", "url": "http://ab-mcp-bb4:8080/mcp", "headers": { "Authorization": "Bearer ${AB_MCP_TOKEN_BB4}" } }' "$j" \
    || fail "bb4-devtools not registered: $(cat "$j")"
  grep -q '"bb4-devtools"' "$T/home/.cache/agentbox/mcp-pi.json" || fail "pi lacks bb4-devtools"
  session_args | grep -qx 'bb4_mcp_caller,type=env,target=AB_MCP_TOKEN_BB4' || fail "caller token not passed"
  assert_file_has "$T/home/.cache/agentbox/squid-allow.conf" '^acl ab_host_[0-9]+ dstdomain browser.example.internal$'
  assert_file_has "$T/home/.cache/agentbox/squid-allow.conf" '^acl ab_port_[0-9]+ port 5101$'
  assert_out "warning: BB4 IS ON: THE AGENT DRIVES A BROWSER THAT REACHES THE WHOLE INTERNET"
  assert_eq "$(started)" "ab-egress ab-mcp-bb4 ab-mcp-bb4-devtools" "sidecars"
  grep "^podman build" "$STUB_DIR/calls" | grep -q -- "-t localhost/agentbox-bb4-devtools -f .*/mcp/bb4/devtools/Containerfile .*/mcp/bb4/devtools$" \
    || fail "devtools image not built"
  l="$(run_line ab-mcp-bb4-devtools)"
  [[ "$l" == *"--network ab-egress --secret bb4_bridge_key localhost/agentbox-bb4-devtools "* ]] || fail "devtools sidecar: $l"
  [[ "$l" == *"--stdio chrome-devtools-mcp --wsEndpoint=ws://browser.example.internal:5100/u/octo-cat/devtools/browser --no-usage-statistics --no-performance-crux "* ]] \
    || fail "devtools command: $l"
  [[ "$l" == *"--apiKeyFile /run/secrets/bb4_bridge_key --logLevel none" ]] || fail "devtools key: $l"
  l="$(run_line ab-mcp-bb4)"
  [[ "$l" == *"--network ab-internal --network ab-egress "* ]] || fail "nginx networks: $l"
  [[ "$l" == *"bb4_mcp_caller,type=env,target=BB4_CALLER_TOKEN"* && "$l" == *"bb4_bridge_key,type=env,target=BB4_BRIDGE_KEY"* ]] \
    || fail "nginx secrets: $l"
  assert_file_has "$ROOT/mcp/bb4/nginx.conf.template" 'proxy_pass http://ab-mcp-bb4-devtools:8000/mcp;'
  # A host without a dot still goes through squid, not NO_PROXY.
  ab_run BB4_URL=http://browser:5101 --
  assert_rc 0
  session_args | grep -q 'NO_PROXY=.*browser' && fail "remote bb4 host in NO_PROXY"
  session_args | grep -q 'NO_PROXY=.*ab-mcp-bb4' || fail "the sidecar not in NO_PROXY"
  # Built once; another port, https: wss on that port.
  ab_run BB4_DEVTOOLS_PORT=6100 BB4_URL=https://browser.example.internal --
  assert_rc 0
  grep -q '^podman build' "$STUB_DIR/calls" && fail "built again without a change"
  run_line ab-mcp-bb4-devtools | grep -q -- '--wsEndpoint=wss://browser.example.internal:6100/u/octo-cat/' || fail "wss: $(run_line ab-mcp-bb4-devtools)"
  # The server's URL with a path, an odd host or port, a user name that is
  # not one (a - at the end: the name check), a port that is not: left
  # out with the message of the check, nothing added to squid.
  local bad check
  for bad in "BB4_URL=http://browser.example.internal:5101/u/x" "BB4_URL=http://a..b:5101" "BB4_URL=http://browser.example.internal:05101" \
             "BB4_URL=http://browser.example.internal:99999" "BB4_USER=a/b" "BB4_USER=a-" "BB4_DEVTOOLS_PORT=x"; do
    : > "$CFG/config.toml"
    config "AB_MCP=bb4" "BB4_URL=http://browser.example.internal:5101" "BB4_USER=octo-cat" "$bad"
    [[ "$bad" == BB4_DEVTOOLS_PORT=* ]] || sed -i "0,/^${bad%%=*} =/{/^${bad%%=*} =/d}" "$CFG/config.toml"
    printf 'ab-mcp-bb4-devtools x\n' >> "$STUB_DIR/running"
    ab_run --
    assert_skipped bb4
    case "$bad" in BB4_URL=*) check=url-base ;; BB4_USER=*) check=name ;; *) check=port ;; esac
    assert_out "config.toml:[0-9]+: ${bad%%=*}: .*\\($check\\)"
    # Settings that do not check out take the old browser connection away.
    grep -qx 'podman rm -f -v ab-mcp-bb4-devtools' "$STUB_DIR/calls" || fail "$bad: old devtools sidecar kept"
    [[ "$bad" == BB4_DEVTOOLS_PORT=* ]] && continue
    grep -q 'browser.example.internal' "$T/home/.cache/agentbox/squid-allow.conf" && fail "$bad: host still in squid"
  done
  return 0
}

test_mcp_server_names_and_urls_checked() {
  setup "${FUNCNAME[0]}"
  manifest_module a 'format = 1' '[[servers]]' 'name = "shared"' 'url = "https://a.example/mcp"' 'description = "A"'
  manifest_module b 'format = 1' '[[servers]]' 'name = "shared"' 'url = "https://b.example/mcp"' 'description = "B"'
  config "AB_MCP=a b"
  ab_run --
  assert_skipped b
  assert_out "MCP module 'b' left out of this session: its server 'shared' has the name of a server of module 'a'"
  # The sidecars of b stay.
  printf 'ab-mcp-b x\n' >> "$STUB_DIR/running"
  ab_run --
  assert_skipped b
  grep -qx 'podman rm -f -v ab-mcp-b' "$STUB_DIR/calls" && fail "sidecar of b removed for a name clash"
  grep -q 'a.example' "$T/home/.cache/agentbox/mcp-claude.json" || fail "a left out"
  # A name is taken only by a module that is not left out for another
  # reason: b gets it once a lacks its secret. a keeps its servers.
  manifest_module a 'format = 1' '[secrets.tok]' \
    '[[servers]]' 'name = "shared"' 'url = "https://a.example/mcp"' 'description = "A"'
  ab_run --
  assert_skipped a
  assert_out "a' left out of this session: missing podman secrets a_tok"
  grep -q 'b.example' "$T/home/.cache/agentbox/mcp-claude.json" || fail "b left out for a skipped a"
  # A sidecar of a module of yours without a caller token: still reached
  # without the proxy.
  manifest_module b 'format = 1' '[[servers]]' 'name = "b"' 'url = "http://ab-mcp-d:8080/mcp"'
  ab_run --
  session_args | grep -q 'NO_PROXY=.*ab-mcp-d' || fail "own sidecar without a caller token sent through squid"
  # A problem from mcp_check counts also when it returns non-zero.
  manifest_module c 'format = 1' '[[servers]]' 'name = "c"' 'url = "https://c.example/mcp"'
  printf '%s\n' 'mcp_check() { echo "C is bad"; return 1; }' > "$CFG/mcp.local/c/mcp.sh"
  : > "$CFG/config.toml"; config "AB_MCP=c"
  ab_run --
  assert_skipped c
  assert_out "c' left out of this session: C is bad"
  rm "$CFG/mcp.local/c/mcp.sh"
  # A URL from the module's settings counts once they are read; emptied, its
  # sidecars go.
  manifest_module c 'format = 1' 'egress = ["{C_URL.host}"]' '[settings.C_URL]' 'check = "url"' \
    '[[servers]]' 'name = "c"' 'url = "{C_URL}"'
  config "C_URL=https://c.example/mcp"
  ab_run --
  assert_rc 0
  grep -q 'c.example/mcp' "$T/home/.cache/agentbox/mcp-claude.json" || fail "a URL from settings not taken"
  sed -i '/^C_URL =/d' "$CFG/config.toml"
  printf 'ab-mcp-c x\n' >> "$STUB_DIR/running"
  ab_run --
  assert_skipped c
  assert_out "c' left out of this session: it needs C_URL"
  grep -qx 'podman rm -f -v ab-mcp-c' "$STUB_DIR/calls" || fail "sidecar kept with its URL setting emptied"
  # url = "" is an error of the manifest (empty-url): the module is left
  # out, and its sidecars stay.
  manifest_module c 'format = 1' '[[servers]]' 'name = "c"' 'url = ""'
  : > "$CFG/config.toml"; config "AB_MCP=c"
  printf 'ab-mcp-c x\n' >> "$STUB_DIR/running"
  ab_run --
  assert_skipped c
  assert_out "c' left out of this session: .*/c/module.toml:2: servers.0.url: the URL is empty \\(empty-url\\)"
  grep -qx 'podman rm -f -v ab-mcp-c' "$STUB_DIR/calls" && fail "url = \"\": sidecar removed for a broken module"
  # A field of a set value that gives an empty URL fails the setting
  # (empty-field): the module is left out, and its sidecars go. The reason
  # names the place of the value: config.toml, the environment, a default.
  manifest_module c 'format = 1' '[settings.C_URL]' 'check = "url"' '[[servers]]' 'name = "c"' 'url = "{C_URL.port}"'
  config "C_URL=https://c.example/mcp"
  ab_run --
  assert_skipped c
  assert_out "c' left out of this session: .*config.toml:[0-9]+: C_URL: the value gives no port for servers.0.url \\(empty-field\\)"
  grep -qx 'podman rm -f -v ab-mcp-c' "$STUB_DIR/calls" || fail "{C_URL.port}: sidecar kept with an empty URL"
  : > "$CFG/config.toml"; config "AB_MCP=c"
  ab_run C_URL=https://c.example/mcp --
  assert_skipped c
  assert_out "c' left out of this session: environment: C_URL: the value gives no port for servers.0.url \\(empty-field\\)"
  manifest_module c 'format = 1' '[settings.C_URL]' 'check = "url"' 'default = "https://c.example/mcp"' \
    '[[servers]]' 'name = "c"' 'url = "{C_URL.port}"'
  ab_run --
  assert_skipped c
  assert_out "c' left out of this session: .*/c/module.toml:[0-9]+: C_URL: the value gives no port for servers.0.url \\(empty-field\\)"
}

# A clash of server names (stories 34 to 36): a module with git rules loses
# to a module without git rules, in both orders of AB_MCP. Between two
# modules with git rules, the first in AB_MCP wins. The warning names the
# two modules. The order of the servers in the configs follows AB_MCP.
test_mcp_server_clash_git_rules() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$AB/mcp/sh"
  printf '%s\n' 'format = 1' '[[servers]]' 'name = "jira-docs"' 'url = "https://sh.example/mcp"' > "$AB/mcp/sh/module.toml"
  manifest_module jira 'format = 1' 'rules = "git"' '[[servers]]' 'name = "docs"' 'url = "https://jira.example/mcp"'
  manifest_module jira-docs 'format = 1' 'rules = "git"' '[[servers]]' 'url = "https://jd.example/mcp"'
  manifest_module wiki 'format = 1' 'rules = "git"' '[[servers]]' 'url = "https://wiki.example/mcp"'
  local order
  for order in "jira sh" "sh jira"; do
    : > "$CFG/config.toml"; config "AB_MCP=$order"
    ab_run --
    assert_skipped jira
    assert_out "MCP module 'jira' left out of this session: its server 'jira-docs' has the name of a server of module 'sh'"
    assert_file_has "$(cache mcp-claude.json)" '"jira-docs": \{ "type": "http", "url": "https://sh.example/mcp" \}'
  done
  # The two passes do not change the order of the servers.
  : > "$CFG/config.toml"; config "AB_MCP=wiki sh"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  [[ -z "$TEST_PYTHON" ]] || assert_eq "$(json_keys "$(cache mcp-claude.json)")" "context7 wiki jira-docs" "the order of the servers"
  # Two modules with git rules: the first in AB_MCP wins.
  : > "$CFG/config.toml"; config "AB_MCP=jira jira-docs"
  ab_run --
  # The server of jira has the name jira-docs: assert_skipped would find it.
  assert_rc 0
  assert_out "MCP module 'jira-docs' left out of this session: its server 'jira-docs' has the name of a server of module 'jira'"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira.example/mcp'
  assert_file_lacks "$(cache mcp-claude.json)" 'jd.example'
  : > "$CFG/config.toml"; config "AB_MCP=jira-docs jira"
  ab_run --
  assert_skipped jira
  assert_out "MCP module 'jira' left out of this session: its server 'jira-docs' has the name of a server of module 'jira-docs'"
  assert_file_has "$(cache mcp-claude.json)" 'https://jd.example/mcp'
}

git_source() {  # <name> <TOML lines...>: the source file of a module from git
  mkdir -p "$CFG/mcp-modules.local.d"
  printf '%s\n' "${@:2}" > "$CFG/mcp-modules.local.d/$1.toml"
}

# A tree id and a commit for the modules from git of the tests. No git
# runs for them.
GIT_TREE=0123456789abcdef0123456789abcdef01234567
GIT_COMMIT=89abcdef0123456789abcdef0123456789abcdef

# git_version <home> <name> <url> [tree]: the data of an installed module
# from git in <home> (an AB_HOME), as an install leaves it for the tree
# (default GIT_TREE): the version directory, the link, the install record
# and the consent record. GIT_VDIR is the version directory. The caller
# puts the files of the module into it.
git_version() {
  local d="$1/mcp.git.d" tree="${4:-$GIT_TREE}"
  GIT_VDIR="$d/versions/$2.$tree"
  mkdir -p "$GIT_VDIR" "$d/records" "$1/mcp.git"
  ln -sfn "../mcp.git.d/versions/$2.$tree" "$1/mcp.git/$2"
  printf '%s\n' "URL=$3" "REF=" "SUBDIR=" "COMMIT=$GIT_COMMIT" "TREE=$tree" > "$d/records/$2.$tree.install"
  printf '%s\n' "MODULE=$2" "URL=$3" "SUBDIR=" "TREE=$tree" "COMMIT=$GIT_COMMIT" > "$d/records/$2.$tree.consent"
}

# git_module <name> <TOML lines...>: an installed module from git in the
# AB_HOME of the test: its source file (url https://git.test/<name>), its
# data (git_version) and its manifest.
git_module() {
  git_source "$1" "url = \"https://git.test/$1\""
  git_version "$CFG" "$1" "https://git.test/$1"
  printf '%s\n' "${@:2}" > "$GIT_VDIR/module.toml"
}

# git_pending <name>: a pending version of module <name>, as a fetch
# leaves it: the pending directory and its record.
git_pending() {
  local d="$CFG/mcp.git.d"
  mkdir -p "$d/pending/$1" "$d/records"
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://pending.example/mcp"' > "$d/pending/$1/module.toml"
  printf '%s\n' "URL=https://git.test/$1" "REF=" "SUBDIR=" "COMMIT=$GIT_COMMIT" "TREE=$GIT_TREE" > "$d/records/$1.pending"
}

# git_remote <name> [subdir]: a fake remote for module <name>: the local
# repository $T/remotes/<name> with a module in <subdir> (module.toml and
# an executable mcp.sh that writes $T/ran-<name>). agentbox refuses a local
# path and file://. Thus the .gitconfig of the scratch HOME sends
# https://git.test/<name>, ssh://git.test/<name> and git@git.test:<name> to
# file://<repository> (insteadOf). A file:// URL, not a plain path: with a
# plain path, git ignores --filter. The repository allows a filter
# (uploadpack.allowFilter) for the fetch with --filter of a later version.
# GIT_REMOTE is the repository.
git_remote() {
  local u
  GIT_REMOTE="$T/remotes/$1"
  mkdir -p "$GIT_REMOTE${2:+/$2}"
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://jira.example/mcp"' > "$GIT_REMOTE${2:+/$2}/module.toml"
  printf '%s\n' "touch '$T/ran-$1'" > "$GIT_REMOTE${2:+/$2}/mcp.sh"
  chmod +x "$GIT_REMOTE${2:+/$2}/mcp.sh"
  git -C "$GIT_REMOTE" init -q -b main
  git -C "$GIT_REMOTE" config uploadpack.allowFilter true
  remote_commit "$GIT_REMOTE"
  for u in "https://git.test/$1" "ssh://git.test/$1" "git@git.test:$1"; do
    git config --file "$T/home/.gitconfig" --add "url.file://$GIT_REMOTE.insteadOf" "$u"
  done
}

# remote_commit <repository> [message]: commits each change.
remote_commit() {
  git -C "$1" add -A
  git -C "$1" -c user.name=t -c user.email=t@t commit -q -m "${2:-change}"
}

# remote_tree <name> <entries...>: the fake remote of module <name>
# (git_remote) gets a commit with a tree from git mktree, with no check.
# An entry is "<mode> <type> <id>\t<path>", as git ls-tree prints it. A
# path "<dir>/<name>" goes into the tree <dir>. %b in an entry is the id of
# a blob with the text "x", %t the id of a tree with a good module.toml.
remote_tree() {
  local r="$T/remotes/$1" blob toml mod e t c dir
  local -a root=()
  local -A sub=()
  blob="$(echo x | git -C "$r" hash-object -w --stdin)"
  toml="$(printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://jira.example/mcp"' | git -C "$r" hash-object -w --stdin)"
  mod="$(printf '100644 blob %s\tmodule.toml\n' "$toml" | git -C "$r" mktree)"
  for e in "${@:2}"; do
    e="${e//%b/$blob}"
    e="${e//%t/$mod}"
    if [[ "${e#*$'\t'}" == */* ]]; then
      dir="${e#*$'\t'}"; dir="${dir%%/*}"
      sub[$dir]+="${e%%$'\t'*}"$'\t'"${e#*$'\t'*/}"$'\n'
    else
      root+=("$e")
    fi
  done
  for dir in "${!sub[@]}"; do
    t="$(printf '%s' "${sub[$dir]}" | git -C "$r" mktree --missing)" || { fail "mktree: ${sub[$dir]}"; return 1; }
    root+=("040000 tree $t"$'\t'"$dir")
  done
  t="$(printf '%s\n' "${root[@]}" | git -C "$r" mktree --missing)" || { fail "mktree: ${root[*]}"; return 1; }
  c="$(git -C "$r" -c user.name=t -c user.email=t@t commit-tree -m bad "$t")"
  git -C "$r" update-ref refs/heads/main "$c"
}

# A module from git with a good source and nothing on disk is "not
# installed": the start leaves it out and says so. The accepted forms of
# the URL. A bad source: the start leaves the module out with the reason.
# Such a module is not a module that this version does not have.
test_mcp_git_source_states() {
  setup "${FUNCNAME[0]}"
  local src="$CFG/mcp-modules.local.d" url line want
  git_source jira 'url = "https://git.example/acme/jira.git"' 'ref = "v1"' 'subdir = "mcp/jira/"'
  config "AB_MCP=jira"
  ab_run --
  assert_skipped jira
  assert_out "MCP module 'jira' left out of this session: it is not installed; run agentbox setup$"
  assert_no_out "Sidecars of it that run stay"
  for url in ssh://git.example/acme/jira.git ssh://git@git.example:2222/acme/jira git@git.example:acme/jira.git \
             https://git.example; do
    git_source jira "url = \"$url\""
    ab_run --
    assert_out "MCP module 'jira' left out of this session: it is not installed;"
  done
  # Each rule of the source.
  while IFS='|' read -r line want; do
    git_source jira "$line"
    ab_run --
    assert_skipped jira
    assert_out "MCP module 'jira' left out of this session: $src/jira\\.toml:1: url: $want is not a URL that agentbox accepts: use https://, ssh:// or user@host:path$"
    assert_no_out "not installed"
  done <<'CASES'
url = "file:///srv/jira.git"|'file:///srv/jira\.git'
url = "/srv/jira.git"|'/srv/jira\.git'
url = "../jira"|'\.\./jira'
url = "-uploadpack=touch /tmp/x"|'-uploadpack=touch /tmp/x'
url = "ssh://-oProxyCommand=x/jira"|'ssh://-oProxyCommand=x/jira'
url = "git@-oProxyCommand=x:jira"|'git@-oProxyCommand=x:jira'
url = "ext::sh -c touch% /tmp/x"|'ext::sh -c touch% /tmp/x'
url = "http://git.example/jira.git"|'http://git\.example/jira\.git'
url = ""|''
url = "ssh://-F/x"|'ssh://-F/x'
url = "ssh://-u@git.example/x"|'ssh://-u@git\.example/x'
url = "git@-F:x"|'git@-F:x'
url = "https://git.example/a b"|'https://git\.example/a b'
CASES
  # A password or a token in the URL: the message says why, and does not
  # show it. An https:// or http:// URL gets no user part: a token can be
  # the user name.
  for url in https://me:ghp_secret@git.example/jira.git http://me:ghp_secret@git.example/jira.git \
             https://ghp_secret@git.example/jira.git HTTP://ghp_secret@git.example/jira.git; do
    git_source jira "url = \"$url\""
    ab_run --
    assert_out "MCP module 'jira' left out of this session: $src/jira\\.toml:1: url: the URL has a user name, a password or a token before '@': agentbox does not keep secrets in a source file; remove the part before '@', and use a git credential helper$"
    assert_no_out "ghp_secret"
  done
  for url in me:ghp_secret@git.example:jira.git ssh://me:ghp_secret@git.example/jira.git; do
    git_source jira "url = \"$url\""
    ab_run --
    assert_out "MCP module 'jira' left out of this session: $src/jira\\.toml:1: url: the URL has a password or a token \\(user:password@\\): agentbox does not keep secrets in a source file; use a git credential helper or an ssh key$"
    assert_no_out "ghp_secret"
  done
  git_source jira 'url = "https://git.example/jira.git"' 'ref = "--upload-pack=x"'
  ab_run --
  assert_out "MCP module 'jira' left out of this session: $src/jira\\.toml:2: ref: '--upload-pack=x' must not start with '-'$"
  git_source jira 'url = "https://git.example/jira.git"' 'subdir = "mcp/../.."'
  ab_run --
  assert_out "MCP module 'jira' left out of this session: $src/jira\\.toml:2: subdir 'mcp/\\.\\./\\.\\.' must not have a '\\.\\.' part$"
  git_source jira 'url = "https://git.example/jira.git"' 'subdir = "/"'
  ab_run --
  assert_out "MCP module 'jira' left out of this session: $src/jira\\.toml:2: subdir '/' must be a plain path"
  git_source jira 'url = "https://git.example/jira.git"' 'runs_code = false'
  ab_run --
  assert_out "MCP module 'jira' left out of this session: $src/jira\\.toml:2: unknown key 'runs_code' \\(unknown-key\\)$"
  git_source jira 'subdir = "mcp"'
  ab_run --
  assert_out "MCP module 'jira' left out of this session: $src/jira\\.toml:1: the key 'url' is missing \\(missing-key\\)$"
  assert_no_out "Sidecars of it that run stay"
  # The name rule: no "--", no "-" at the end, not git.
  local name
  rm -f -- "$src/jira.toml"
  for name in a--b a- git; do
    git_source "$name" 'url = "https://git.example/jira.git"'
    : > "$CFG/config.toml"; config "AB_MCP=$name"
    ab_run --
    assert_skipped "$name"
    assert_no_out "not installed"
  done
  assert_out "MCP module 'git' left out of this session: $src/git\\.toml: the name 'git' is not allowed for a module: rename the source file$"
  : > "$CFG/config.toml"; config "AB_MCP=a--b"
  ab_run --
  assert_out "MCP module 'a--b' left out of this session: $src/a--b\\.toml: the name 'a--b' must have only a-z, 0-9 and single '-' characters, with no '-' at the end: rename the source file$"
  # A source file of a module that is not in AB_MCP: no message.
  : > "$CFG/config.toml"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  # AB_HOME with a space: the reason keeps the path and the line.
  local home="$T/sp home"
  mkdir -p "$home/mcp-modules.local.d"
  printf '%s\n' 'AB_MCP = ["jira"]' > "$home/config.toml"
  printf '%s\n' 'url = "https://git.example/jira.git"' 'subdir = "a/../b"' > "$home/mcp-modules.local.d/jira.toml"
  ab_run "AB_HOME=$home" --
  assert_out "MCP module 'jira' left out of this session: $home/mcp-modules\.local\.d/jira\.toml:2: subdir 'a/\.\./b' must not have a '\.\.' part$"
}

# AB_HOME with "[", "]" and "*" in its path: these are no glob characters
# for the sync. The start fetches the module, and a later removal finds it.
test_mcp_git_home_glob_chars() {
  setup "${FUNCNAME[0]}"
  local home="$T/h[1]*"
  git_remote jira
  mkdir -p "$home/mcp-modules.local.d"
  printf '%s\n' 'AB_MCP = ["jira"]' > "$home/config.toml"
  printf '%s\n' 'url = "https://git.test/jira"' > "$home/mcp-modules.local.d/jira.toml"
  ab_run "AB_HOME=$home" --
  assert_rc 0
  assert_out "agentbox: MCP module 'jira': git clone https://git\\.test/jira$"
  [[ -d "$home/mcp.git.d/pending/jira" && -f "$home/mcp.git.d/records/jira.pending" ]] \
    || fail "no pending version"$'\n'"$(sed 's/^/      | /' "$T/out")"
  rm -f -- "$home/mcp-modules.local.d/jira.toml"
  ab_run "AB_HOME=$home" --
  assert_rc 0
  [[ ! -e "$home/mcp.git.d/pending/jira" && ! -e "$home/mcp.git.d/records/jira.pending" ]] \
    || fail "the removal left the pending version"
}

# The start fetches a module that is "not installed" into its pending
# directory and writes the pending record. Nothing runs from it: the
# start leaves it out as "not allowed yet". The files come from the git
# objects, with their executable bit, and with no .git. A second start
# fetches nothing. The ref as a tag, and the subdir in each form. The
# user has safe.bareRepository=explicit and a hook in core.hooksPath. The
# sync removes what a stop left in tmp/. The session starts with the
# write lock free.
test_mcp_git_fetch_pending() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" commit tree
  git_remote jira mcp/jira
  echo old > "$GIT_REMOTE/mcp/jira/notes.txt"
  printf '%s\n' '* filter=evil' > "$GIT_REMOTE/mcp/jira/.gitattributes"
  remote_commit "$GIT_REMOTE"
  commit="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  tree="$(git -C "$GIT_REMOTE" rev-parse HEAD:mcp/jira)"
  # A filter of the git config would change each file that it reads.
  git config --file "$T/home/.gitconfig" filter.evil.smudge "sh -c 'touch $T/filter-ran; cat'"
  git config --file "$T/home/.gitconfig" safe.bareRepository explicit
  # A hook of the git config would run in the clone.
  mkdir -p "$T/hooks"
  printf '%s\n' '#!/bin/sh' "touch '$T/hook-ran'" > "$T/hooks/reference-transaction"
  chmod +x "$T/hooks/reference-transaction"
  git config --file "$T/home/.gitconfig" core.hooksPath "$T/hooks"
  git_source jira 'url = "https://git.test/jira"' 'subdir = "/mcp//jira/"'
  config "AB_MCP=jira"
  mkdir -p "$d/tmp/fetch.old/repo"
  # The session starts: the write lock must be free.
  sed -i "2i case \"\$*\" in 'run --rm -i'*) flock -n -E 9 '$d/lock' true; echo \"lock \$?\" >> '$T/lock-state' ;; esac" "$T/bin/podman"
  ab_run --
  assert_skipped jira
  assert_eq "$(cat "$T/lock-state")" "lock 0" "the write lock in the session"
  assert_out "agentbox: MCP module 'jira': git clone https://git\\.test/jira$"
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira\\) left out of this session: it is not allowed yet; run agentbox setup to read it and allow it$"
  assert_eq "$(cd "$d/pending/jira" && find . | LC_ALL=C sort | paste -sd' ' -)" ". ./.gitattributes ./mcp.sh ./module.toml ./notes.txt" "the pending files"
  [[ -x "$d/pending/jira/mcp.sh" && ! -x "$d/pending/jira/module.toml" ]] || fail "the executable bits"
  assert_eq "$(cat "$d/pending/jira/notes.txt")" old "a file"
  assert_eq "$(cat "$d/records/jira.pending")" "URL=https://git.test/jira
REF=
SUBDIR=mcp/jira
COMMIT=$commit
TREE=$tree" "the pending record"
  [[ ! -e "$T/ran-jira" ]] || fail "the code of the module ran"
  [[ ! -e "$T/filter-ran" ]] || fail "a filter of the git config ran"
  [[ ! -e "$T/hook-ran" ]] || fail "a hook of the git config ran"
  assert_eq "$(ls -A "$d/tmp")" "" "the temporary directories"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "a link"
  # A second start: the pending version waits, and no fetch runs.
  echo new > "$GIT_REMOTE/mcp/jira/notes.txt"
  remote_commit "$GIT_REMOTE"
  ab_run --
  assert_skipped jira
  assert_no_out "git clone"
  assert_eq "$(cat "$d/pending/jira/notes.txt")" old "the pending version"
  # A tag, as the ref; the whole repository with "." as the subdir.
  rm -rf -- "$d/pending/jira" "$d/records/jira.pending"
  git -C "$GIT_REMOTE" tag v1 "$commit"
  git_source jira 'url = "git@git.test:jira"' 'ref = "v1"' 'subdir = "./mcp/./jira"'
  ab_run --
  assert_skipped jira
  assert_eq "$(cat "$d/pending/jira/notes.txt")" old "the version of the tag"
  assert_file_has "$d/records/jira.pending" "^COMMIT=$commit$"
  assert_file_has "$d/records/jira.pending" "^REF=v1$"
  # A full commit id, as the ref.
  rm -rf -- "$d/pending/jira" "$d/records/jira.pending"
  git_source jira 'url = "ssh://git.test/jira"' "ref = \"$commit\"" 'subdir = "mcp/jira"'
  ab_run --
  assert_skipped jira
  assert_file_has "$d/records/jira.pending" "^COMMIT=$commit$"
  # A full commit id that no branch or tag has: a second fetch gets it.
  local other
  echo other > "$GIT_REMOTE/mcp/jira/notes.txt"
  remote_commit "$GIT_REMOTE"
  other="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  git -C "$GIT_REMOTE" update-ref refs/other/x "$other"
  git -C "$GIT_REMOTE" reset -q --hard HEAD~1
  rm -rf -- "$d/pending/jira" "$d/records/jira.pending"
  git_source jira 'url = "https://git.test/jira"' "ref = \"$other\"" 'subdir = "mcp/jira"'
  ab_run --
  assert_skipped jira
  assert_file_has "$d/records/jira.pending" "^COMMIT=$other$"
  assert_eq "$(cat "$d/pending/jira/notes.txt")" other "the version of the commit"
  # A ref that is not there, or that is not a name.
  for ref in nothere 'main~1' 'a b'; do
    rm -rf -- "$d/pending/jira" "$d/records/jira.pending"
    git_source jira 'url = "https://git.test/jira"' "ref = \"$ref\""
    ab_run --
    assert_out "agentbox: warning: https://git\\.test/jira has no branch, tag or commit '$ref': module 'jira' stays as it is$"
    assert_out "it is not installed; run agentbox setup$"
    [[ ! -e "$d/pending/jira" ]] || fail "a pending directory for the ref '$ref'"
  done
  # A module that is not in AB_MCP is fetched too, with no warning.
  : > "$CFG/config.toml"
  git_source jira 'url = "https://git.test/jira"' 'subdir = "mcp/jira"'
  ab_run --
  assert_rc 0
  assert_no_out "jira.*(left out|stays)"
  assert_file_has "$d/records/jira.pending" "^COMMIT=$(git -C "$GIT_REMOTE" rev-parse HEAD)$"
}

# Each refusal of the fetch: SHA-256, the subdir, and the check of the
# tree. The message comes before agentbox writes a file; no pending
# version and no temporary directory stay. fsck refuses "..", ".git" and
# two entries with one name; agentbox refuses the rest itself.
test_mcp_git_fetch_refused() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" lines want
  local url="https://git\\.test/jira"
  git_remote jira
  config "AB_MCP=jira"
  git_source jira 'url = "https://git.test/jira"'
  while IFS='|' read -r lines want; do
    printf -v lines '%b' "$lines"
    remote_tree jira "$lines" || continue
    ab_run --
    assert_skipped jira
    assert_out "agentbox: warning: $url: $want"
    assert_out "it is not installed; run agentbox setup$"
    [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "a pending version for: $want"
    assert_eq "$(ls -A "$d/tmp")" "" "the temporary directories for: $want"
  done <<'CASES'
100644 blob %b	m/HEAD|the module has the name 'HEAD', which git uses at m/HEAD; agentbox does not install module 'jira'$
100644 blob %b	m/GitDir|the module has the name 'GitDir', which git uses at m/GitDir; agentbox does not install module 'jira'$
040000 tree %t	commondir|the module has the name 'commondir', which git uses at commondir; agentbox does not install module 'jira'$
120000 blob %b	m/link|the module has a symbolic link at m/link; agentbox does not install module 'jira'$
160000 commit 0123456789abcdef0123456789abcdef01234567	m/sub|the module has a submodule at m/sub; agentbox does not install module 'jira'$
100664 blob %b	m/odd|the module has an entry with an odd file mode or order in the directory m; agentbox does not install module 'jira'$
100644 blob %b	\x1b[31m/HEAD|the module has the name 'HEAD', which git uses at \\x1b\[31m/HEAD; agentbox does not install module 'jira'$
100644 blob %b	m/..|the check of the git objects refused the repository \(error: object [0-9a-f]+: hasDotdot: .*\); agentbox does not install module 'jira'$
100644 blob %b	m/.git|the check of the git objects refused the repository \(error: object [0-9a-f]+: hasDotgit: .*\); agentbox does not install module 'jira'$
100644 blob %b	x|the module has no module\.toml at /; agentbox does not install module 'jira'$
CASES
  # The subdir: a symbolic link on the path, no directory, no module.toml.
  remote_tree jira "120000 blob %b	mcp" "040000 tree %t	real"
  git_source jira 'url = "https://git.test/jira"' 'subdir = "mcp/jira"'
  ab_run --
  assert_out "agentbox: warning: $url: the module has a symbolic link at mcp; agentbox does not install module 'jira'$"
  git_source jira 'url = "https://git.test/jira"' 'subdir = "real/x"'
  ab_run --
  assert_out "agentbox: warning: $url: the repository has no directory real/x \\(commit [0-9a-f]{7}\\): module 'jira' stays as it is$"
  remote_tree jira "100644 blob %b	real/y"
  git_source jira 'url = "https://git.test/jira"' 'subdir = "real"'
  ab_run --
  assert_out "agentbox: warning: $url: the module has no module\\.toml at real; agentbox does not install module 'jira'$"
  # A SHA-256 repository.
  rm -rf -- "$GIT_REMOTE"
  git init -q -b main --object-format=sha256 "$GIT_REMOTE"
  printf '%s\n' 'format = 1' > "$GIT_REMOTE/module.toml"
  remote_commit "$GIT_REMOTE"
  git_source jira 'url = "https://git.test/jira"'
  ab_run --
  assert_out "agentbox: warning: $url: the repository uses SHA-256 object ids; agentbox supports only SHA-1 repositories \\(module 'jira'\\)$"
  [[ ! -e "$d/pending/jira" ]] || fail "a pending version of a SHA-256 repository"
  assert_eq "$(ls -A "$d/tmp")" "" "the temporary directories after SHA-256"
}

# No network: a warning, and the other modules start. A changed source
# then fetches.
test_mcp_git_fetch_no_network() {
  setup "${FUNCNAME[0]}"
  git_source jira 'url = "https://git.example/acme/jira.git"'
  manifest_module tool 'format = 1' '[[servers]]' 'name = "tool"' 'url = "https://tool.example/mcp"'
  config "AB_MCP=jira tool"
  ab_run --
  assert_skipped jira
  assert_out "agentbox: warning: git cannot clone https://git\\.example/acme/jira\\.git \\(.+\\): module 'jira' stays as it is$"
  assert_no_out "ssh agent"
  assert_out "MCP module 'jira' left out of this session: it is not installed; run agentbox setup$"
  grep -q '"tool"' "$(cache mcp-claude.json)" || fail "tool left out"
  [[ ! -e "$CFG/mcp.git.d/pending/jira" ]] || fail "a pending directory"
  assert_eq "$(ls -A "$CFG/mcp.git.d/tmp")" "" "the temporary directories"
}

# The repository of the user has core.sshCommand and url.*.insteadOf in
# its .git/config, and the start runs in it. The git calls of agentbox do
# not use them: the global ssh command of the user runs, and the redirect
# does not apply. git runs in /: a relative path in the config of the user
# does not find a directory of the repository.
test_mcp_git_fetch_outside_repo() {
  setup "${FUNCNAME[0]}"
  git_remote evil
  rm -rf -- "$REPO/.git"
  git init -q "$REPO"
  git config --file "$REPO/.git/config" core.sshCommand "touch $T/repo-ssh-ran; false"
  git config --file "$REPO/.git/config" "url.file://$GIT_REMOTE.insteadOf" ssh://git.ssh.test/jira
  printf '%s\n' '#!/bin/sh' "echo \"\$*\" >> '$T/user-ssh'" 'exit 1' > "$T/bin/user-ssh"
  chmod +x "$T/bin/user-ssh"
  git config --file "$T/home/.gitconfig" core.sshCommand "$T/bin/user-ssh"
  # The attack works on plain git in the repository.
  (cd "$REPO" && HOME="$T/home" git ls-remote ssh://git.ssh.test/jira >/dev/null 2>&1) || fail "the redirect of the repository does not work on plain git"
  (cd "$REPO" && HOME="$T/home" git ls-remote ssh://git.ssh.test/other >/dev/null 2>&1)
  [[ -e "$T/repo-ssh-ran" ]] || fail "the ssh command of the repository does not run on plain git"
  rm -f -- "$T/repo-ssh-ran" "$T/user-ssh"
  git_source jira 'url = "ssh://git.ssh.test/jira"'
  # A good module next to it: GIT_DIR does not move the git calls of
  # agentbox into the repository of the user.
  git_remote ok
  git_source ok 'url = "https://git.test/ok"'
  # git clone reads a local path relative to the current directory.
  git clone -q "$T/remotes/evil" "$REPO/evil-rel"
  git config --file "$T/home/.gitconfig" url.evil-rel.insteadOf https://git.test/rel
  git_source rel 'url = "https://git.test/rel"'
  config "AB_MCP=jira"
  cd "$REPO" || return
  ab_run "GIT_DIR=$REPO/.git" --
  assert_file_has "$CFG/mcp.git.d/records/ok.pending" "^COMMIT=$(git -C "$GIT_REMOTE" rev-parse HEAD)$"
  assert_skipped jira
  assert_out "agentbox: warning: git cannot clone ssh://git\\.ssh\\.test/jira \\(.+\\): module 'jira' stays as it is$"
  assert_out "agentbox: warning: agentbox runs git with no terminal: an ssh key with a passphrase must be in an ssh agent \\(ssh-add\\), and a new host must be in ~/\\.ssh/known_hosts \\(ssh to it one time\\)$"
  [[ ! -e "$T/repo-ssh-ran" ]] || fail "the ssh command of the repository ran"
  assert_file_has "$T/user-ssh" "git\\.ssh\\.test"
  [[ ! -e "$CFG/mcp.git.d/pending/jira" ]] || fail "the redirect of the repository applied"
  assert_out "git cannot clone https://git\\.test/rel"
  [[ ! -e "$CFG/mcp.git.d/pending/rel" ]] || fail "git ran in the repository of the user"
}

# A relative AB_HOME, and a start with no standard input: the fetch works.
# git runs in /, so the paths that it gets are absolute.
test_mcp_git_fetch_relative_home() {
  setup "${FUNCNAME[0]}"
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  cd "$T" || return
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
      AB_HOME=home/.config/agentbox bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 <&-
  RC=$?
  assert_rc 0
  assert_file_has "$CFG/mcp.git.d/records/jira.pending" "^COMMIT=$(git -C "$GIT_REMOTE" rev-parse HEAD)$"
  [[ -f "$CFG/mcp.git.d/pending/jira/module.toml" ]] || fail "no pending files"$'\n'"$(sed 's/^/      | /' "$T/out")"
}

# ssh asks for a passphrase or a new host key on the terminal. git runs
# with no controlling terminal: ssh cannot open /dev/tty, fails at once,
# and does not read what the user types.
test_mcp_git_fetch_no_terminal() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  printf '%s\n' '#!/bin/sh' "touch '$T/ssh-ran'" \
    "if IFS= read -r line < /dev/tty; then printf '%s\\n' \"\$line\" > '$T/ssh-read'; fi" 'exit 1' > "$T/bin/tty-ssh"
  chmod +x "$T/bin/tty-ssh"
  git config --file "$T/home/.gitconfig" core.sshCommand "$T/bin/tty-ssh"
  git_source jira 'url = "ssh://git.ssh.test/jira"'
  config "AB_MCP=jira"
  local start=$SECONDS
  tty_run 'hunter2\n' --
  [[ -e "$T/ssh-ran" ]] || fail "ssh did not run"$'\n'"$(sed 's/^/      | /' "$T/out")"
  [[ ! -e "$T/ssh-read" ]] || fail "ssh read the terminal: $(cat "$T/ssh-read")"
  (( SECONDS - start < 30 )) || fail "the start waited $(( SECONDS - start )) seconds"
  assert_out "git cannot clone ssh://git\\.ssh\\.test/jira"
  assert_out "an ssh key with a passphrase must be in an ssh agent"
}

# slow_ssh: the module jira in AB_MCP, from an ssh:// URL, and a fake ssh
# (core.sshCommand) that waits 120 seconds. It writes its pid to
# $T/ssh.pid.
slow_ssh() {
  printf '%s\n' '#!/bin/sh' "echo \$\$ > '$T/ssh.pid'" 'exec sleep 120' > "$T/bin/slow-ssh"
  chmod +x "$T/bin/slow-ssh"
  git config --file "$T/home/.gitconfig" core.sshCommand "$T/bin/slow-ssh"
  git_source jira 'url = "ssh://git.ssh.test/jira"'
  config "AB_MCP=jira"
}

# assert_fetch_stopped <status> <seconds since the start>: a signal
# stopped the start during the fetch of slow_ssh, with <status>. The last
# line is "agentbox: stopped", and the start asked nothing. The fake ssh
# stopped, tmp/ is empty, and the write lock is free: no fetch goes on.
assert_fetch_stopped() {
  local pid last
  pid="$(cat "$T/ssh.pid" 2>/dev/null)"
  [[ -n "$pid" ]] || fail "ssh did not run"$'\n'"$(sed 's/^/      | /' "$T/out")"
  # A dead process can stay as a zombie when PID 1 does not reap it.
  if [[ -n "$pid" && -e "/proc/$pid/stat" && "$(awk '{ print $3 }' "/proc/$pid/stat" 2>/dev/null)" != Z ]]; then
    kill "$pid"
    fail "ssh still runs after the signal"
  fi
  # Far below the 120 seconds of the fake ssh: a slow box is no failure.
  (( $2 < 60 )) || fail "the start waited $2 seconds"
  assert_rc "$1"
  last="$(tr -d '\r' < "$T/out" | grep -v '^ *$' | tail -n1)"
  [[ "$last" == *"agentbox: stopped" ]] || fail "the last line: $last"
  assert_no_out "start the session"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" && fail "the session started after the signal"
  assert_eq "$(ls -A "$CFG/mcp.git.d/tmp")" "" "the temporary directories"
  flock -n "$CFG/mcp.git.d/lock" true || fail "a fetch still holds the write lock"
  [[ ! -e "$CFG/mcp.git.d/records/jira.pending" ]] || fail "a pending version"
}

# Ctrl-C during a slow clone stops the start at once, with status 130.
test_mcp_git_fetch_interrupt() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  slow_ssh
  local start=$SECONDS
  # Ctrl-C (\x03) on the terminal, 3 seconds after the start.
  tty_run '\p\p\p\x03' --
  assert_fetch_stopped 130 $(( SECONDS - start ))
}

# A slow stop of git: the fake git waits 2 seconds after SIGTERM. The
# start waits for it and for the cleanup of tmp/, then it exits. Ctrl-C,
# and SIGTERM to the main process only.
test_mcp_git_fetch_slow_stop() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  slow_ssh
  local real start pid i
  real="$(command -v git)"
  printf '%s\n' '#!/bin/bash' \
    'case " $* " in' \
    "  *' clone '*) echo \$\$ > '$T/ssh.pid'" \
    "    trap 'kill \$!; sleep 2; echo git-end >> \"$T/order\"; exit 143' TERM" \
    '    sleep 120 & wait; exit 1 ;;' \
    'esac' \
    "exec '$real' \"\$@\"" > "$T/bin/git"
  chmod +x "$T/bin/git"
  start=$SECONDS
  tty_run '\p\p\p\x03' --
  assert_file_has "$T/order" '^git-end$'
  assert_fetch_stopped 130 $(( SECONDS - start ))
  rm -f -- "$T/order" "$T/ssh.pid"
  start=$SECONDS
  : > "$STUB_DIR/calls"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
    bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 < /dev/null &
  pid=$!
  for i in $(seq 100); do [[ -s "$T/ssh.pid" ]] && break; sleep 0.1; done
  kill -TERM "$pid"
  RC=0
  wait "$pid" || RC=$?
  assert_file_has "$T/order" '^git-end$'
  assert_fetch_stopped 143 $(( SECONDS - start ))
}

# With "stty tostop", a write of a background process group to the
# terminal stops it (SIGTTOU). The fetch writes its messages, and the
# start goes on.
test_mcp_git_fetch_tostop() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  git_source jira 'url = "https://git.example/jira.git"'
  config "AB_MCP=jira"
  local start=$SECONDS
  TTY_PRE='stty tostop; ' tty_run '' --
  (( SECONDS - start < 30 )) || fail "the start waited $(( SECONDS - start )) seconds"
  assert_out "agentbox: MCP module 'jira': git clone https://git\\.example/jira\\.git"
  assert_out "git cannot clone https://git\\.example/jira\\.git"
  assert_out "it is not installed; run agentbox setup"
  assert_no_out "agentbox: stopped"
}

# git exits with 129 for its own usage error. That is a failure of the
# fetch, not a signal: a warning, and the start goes on.
test_mcp_git_fetch_git_status_129() {
  setup "${FUNCNAME[0]}"
  local real
  real="$(command -v git)"
  printf '%s\n' '#!/bin/sh' 'case " $* " in' "  *' clone '*) echo 'usage: git clone' >&2; exit 129 ;;" 'esac' \
    "exec '$real' \"\$@\"" > "$T/bin/git"
  chmod +x "$T/bin/git"
  git_source jira 'url = "https://git.example/jira.git"'
  config "AB_MCP=jira"
  ab_run --
  assert_skipped jira
  assert_out "agentbox: warning: git cannot clone https://git\\.example/jira\\.git \\(usage: git clone\\): module 'jira' stays as it is$"
  assert_no_out "agentbox: stopped"
}

# SIGTERM, SIGHUP or SIGINT to the main process of the start only (not to
# its process group) stops the fetch too, with status 143, 129 or 130.
# mcp_git_go forwards the signal. "env --default-signal=INT" undoes the
# ignored SIGINT of a background job.
test_mcp_git_fetch_term_hup() {
  setup "${FUNCNAME[0]}"
  slow_ssh
  local sig want start pid i
  for sig in TERM HUP INT; do
    case "$sig" in TERM) want=143 ;; HUP) want=129 ;; INT) want=130 ;; esac
    rm -f -- "$T/ssh.pid"
    start=$SECONDS
    : > "$STUB_DIR/calls"
    env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
      env --default-signal=INT bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 < /dev/null &
    pid=$!
    for i in $(seq 100); do [[ -s "$T/ssh.pid" ]] && break; sleep 0.1; done
    kill -"$sig" "$pid"
    RC=0
    wait "$pid" || RC=$?
    assert_fetch_stopped "$want" $(( SECONDS - start ))
  done
}

# A SIGINT that comes before the Go sync takes the signals (a job in the
# background starts with SIGINT ignored): mcp_git_go sends the signal
# again until the sync ends. The start stops at once with 130, and writes
# "agentbox: stopped" one time. Here a wrapper of the binary sends SIGINT
# to the start before the sync runs.
test_mcp_git_signal_at_go_start() {
  setup "${FUNCNAME[0]}"
  slow_ssh
  local start pid
  printf '%s\n' '#!/bin/sh' \
    "case \"\$*\" in *'internal git-sync'*) kill -INT \$PPID; sleep 0.5 ;; esac" \
    "exec '$BIN' \"\$@\"" > "$T/binary-wrapper"
  chmod +x "$T/binary-wrapper"
  start=$SECONDS
  : > "$STUB_DIR/calls"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
    AGENTBOX_BINARY="$T/binary-wrapper" timeout 100 env --default-signal=INT bash "$AB/run.sh" "$REPO" \
    > "$T/out" 2>&1 < /dev/null &
  pid=$!
  RC=0
  wait "$pid" || RC=$?
  assert_rc 130
  (( SECONDS - start < 60 )) || fail "the start waited $(( SECONDS - start )) seconds"
  assert_eq "$(grep -c 'agentbox: stopped' "$T/out")" 1 "the lines \"agentbox: stopped\""
  [[ "$(grep -v '^ *$' "$T/out" | tail -n1)" == "agentbox: stopped" ]] || fail "the last line: $(tail -n1 "$T/out")"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" && fail "the session started after the signal"
  if [[ -s "$T/ssh.pid" ]]; then
    kill "$(cat "$T/ssh.pid")" 2>/dev/null
  fi
  return 0
}

# Only the Go sync got a signal (for example a pkill of the sync): it
# exits with 129, 130 or 143. mcp_git_go stops the start with the same
# status and one "agentbox: stopped". Here a wrapper of the binary gives
# the status in place of the sync.
test_mcp_git_go_status_stops() {
  setup "${FUNCNAME[0]}"
  local code
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  for code in 129 130 143; do
    printf '%s\n' '#!/bin/sh' \
      "case \"\$*\" in *'internal git-sync'*) exit $code ;; esac" \
      "exec '$BIN' \"\$@\"" > "$T/binary-wrapper"
    chmod +x "$T/binary-wrapper"
    ab_run AGENTBOX_BINARY="$T/binary-wrapper" --
    assert_rc "$code"
    assert_eq "$(grep -c 'agentbox: stopped' "$T/out")" 1 "the lines \"agentbox: stopped\" for $code"
    grep -q '^podman run --rm -i' "$STUB_DIR/calls" && fail "the session started after the status $code"
  done
  return 0
}

# A process that git leaves (an ssh master connection) does not keep the
# write lock.
test_mcp_git_fetch_lock_not_inherited() {
  setup "${FUNCNAME[0]}"
  printf '%s\n' '#!/bin/sh' "sleep 30 < /dev/null > /dev/null 2>&1 &" "echo \$! > '$T/bg.pid'" 'exit 1' > "$T/bin/bg-ssh"
  chmod +x "$T/bin/bg-ssh"
  git config --file "$T/home/.gitconfig" core.sshCommand "$T/bin/bg-ssh"
  git_source jira 'url = "ssh://git.ssh.test/jira"'
  ab_run --
  assert_rc 0
  [[ -s "$T/bg.pid" ]] || fail "ssh did not run"
  flock -n "$CFG/mcp.git.d/lock" true || fail "a process that git left keeps the write lock"
  kill "$(cat "$T/bg.pid")" 2>/dev/null
}

# agentbox login fetches nothing.
test_mcp_git_fetch_login() {
  setup "${FUNCNAME[0]}"
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  # The login stops without a terminal, after the steps of the start.
  ab_run AB_LOGIN=1 --
  assert_out "MCP module 'jira' left out of this session: it is not installed; run agentbox setup$"
  assert_no_out "git clone"
  [[ ! -e "$CFG/mcp.git.d" ]] || fail "agentbox login made $CFG/mcp.git.d"
}

# The write lock covers the sync: while a background shell holds it, a
# start waits, and then fetches.
test_mcp_git_fetch_lock() {
  setup "${FUNCNAME[0]}"
  local holder start i
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  mkdir -p "$CFG/mcp.git.d"
  ( exec 9>> "$CFG/mcp.git.d/lock"; flock 9; touch "$T/held"
    for i in $(seq 300); do [[ -e "$T/release" ]] && break; sleep 0.1; done ) &
  holder=$!
  for i in $(seq 50); do [[ -e "$T/held" ]] && break; sleep 0.1; done
  ab_run -- &
  start=$!
  for i in $(seq 100); do grep -q 'agentbox waits for it' "$T/out" 2>/dev/null && break; sleep 0.1; done
  assert_out "agentbox: another agentbox process holds the lock $CFG/mcp\\.git\\.d/lock: agentbox waits for it$"
  sleep 0.5
  kill -0 "$start" 2>/dev/null || fail "the start did not wait"
  [[ ! -e "$CFG/mcp.git.d/pending/jira" ]] || fail "the start fetched under the lock of another"
  touch "$T/release"
  wait "$holder"
  wait "$start"
  [[ -f "$CFG/mcp.git.d/records/jira.pending" ]] || fail "no fetch after the wait"$'\n'"$(sed 's/^/      | /' "$T/out")"
}

# --- The consent screen and the install (ticket 10) ---

# remote_manifest <dir> <TOML lines...>: module.toml in <dir> of the fake
# remote, and a commit.
remote_manifest() {
  printf '%s\n' "${@:2}" > "$1/module.toml"
  remote_commit "$GIT_REMOTE"
}

# At a terminal, the start shows the consent screen of the pending version
# that it fetched. A yes installs the version that the screen showed: the
# remote changes after the screen, and the old content installs, with no
# new clone. The server of the module reaches the agent in the same start,
# and its code runs. A second start uses the installed version, with no
# screen and no clone.
test_mcp_git_consent_yes() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" commit tree v
  git_remote jira mcp/jira
  echo old > "$GIT_REMOTE/mcp/jira/notes.txt"
  remote_commit "$GIT_REMOTE"
  commit="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  tree="$(git -C "$GIT_REMOTE" rev-parse HEAD:mcp/jira)"
  git_source jira 'url = "https://git.test/jira"' 'subdir = "mcp/jira"'
  config "AB_MCP=jira"
  consent_feed() {
    tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
    echo new > "$GIT_REMOTE/mcp/jira/notes.txt"
    remote_commit "$GIT_REMOTE"
    printf 'y\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "agentbox: MCP module 'jira' from git asks for your consent:"
  assert_out "  origin: +https://git\\.test/jira, commit ${commit:0:7}, directory mcp/jira"
  assert_out "    jira: https://jira\\.example/mcp"
  assert_out "  egress hosts: none"
  assert_out "  secrets: +none"
  assert_out "  images: +none"
  assert_out "  code: +runs code on the host \\(mcp\\.sh\\), with your rights\\. Read it first: cat -v $d/pending/jira/mcp\\.sh"
  # A first install: no session uses the module.
  assert_no_out "loses the servers"
  # Not tested: the index write of the install step 7. mcp_init writes the
  # same index later in the same start, so this test cannot see the step.
  assert_out "agentbox: MCP module 'jira' \\(from git, https://git\\.test/jira, commit ${commit:0:7}\\) is installed"
  assert_eq "$(grep -c 'git clone' "$T/out")" 1 "the clones"
  v="$d/versions/jira.$tree"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$tree" "the link"
  assert_eq "$(cat "$v/notes.txt" 2>/dev/null)" old "the installed file"
  [[ -x "$v/mcp.sh" && ! -x "$v/module.toml" ]] || fail "the executable bits"
  assert_eq "$(cat "$d/records/jira.$tree.install" 2>/dev/null)" "URL=https://git.test/jira
REF=
SUBDIR=mcp/jira
COMMIT=$commit
TREE=$tree" "the install record"
  assert_eq "$(cat "$d/records/jira.$tree.consent" 2>/dev/null)" "MODULE=jira
URL=https://git.test/jira
SUBDIR=mcp/jira
TREE=$tree
COMMIT=$commit" "the consent record"
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "the pending version stays"
  [[ -f "$(cache modules/git/jira)" ]] || fail "no cache index in modules/git/"
  assert_eq "$(ls -A "$d/tmp")" "" "the temporary directories"
  assert_no_out "left out of this session"
  grep -q '"jira": ' "$(cache mcp-claude.json)" || fail "the server of jira is not in the MCP config"
  [[ -e "$T/ran-jira" ]] || fail "the code of the module did not run"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "the session did not start"
  # The next start: the installed version, with no screen and no clone.
  rm -f -- "$T/ran-jira"
  ab_run --
  assert_rc 0
  assert_no_out "git clone|asks for your consent|left out of this session"
  grep -q '"jira": ' "$(cache mcp-claude.json)" || fail "the server of jira is not in the MCP config at the next start"
}

# The consent screen of a first install of a module with a required
# setting that has no value: the servers, the egress hosts with their
# warnings and "from setting", the secrets, the images and the code. The
# manifest reader refuses control characters, so the rule of terminal text
# has no test here. A line typed before the question does not answer it.
# A no keeps the pending version, and a later start shows no screen for
# it.
test_mcp_git_consent_screen() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d"
  git_remote jira
  remote_manifest "$GIT_REMOTE" 'format = 1' 'description = "Jira – a tool"' \
    'egress = ["plain.example", ".atlassian.example", "10.1.2.3", "api.example:8443", "{URL.hostport}", ".{HOST}"]' \
    '[settings.URL]' 'required = true' 'check = "url"' \
    '[settings.HOST]' 'check = "name"' \
    '[settings.SITES]' 'list = true' 'check = "name"' \
    '[secrets.tok]' 'help = "The token"' \
    '[secrets."pat_{item}"]' 'for_each = "SITES"' \
    '[images]' 'app = "docker.io/acme/jira:1"' \
    '[[servers]]' 'url = "{URL.base}/mcp"' 'caller = true' \
    '[[servers]]' 'name = "{item}"' 'url = "https://{item}.example/mcp"' 'for_each = "SITES"'
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  consent_feed() {
    printf 'y\n'
    tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
    printf 'n\n'
  }
  # The start flushes the input before the question (flushInput,
  # internal/gitsource/screen.go):
  # an answer typed before the question goes. Thus the answer comes only
  # after the question.
  consent_no() {
    tty_wait "allow module 'jira'\\? \\[" || return 0
    printf 'n\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "  description: +Jira – a tool"
  assert_out "    jira: \\{URL\\.base\\}/mcp \\(with a caller token\\)"
  assert_out "    jira-\\{item\\}: https://\\{item\\}\\.example/mcp \\(one server for each item of GITMOD_JIRA__SITES\\)"
  assert_out "    plain\\.example"
  assert_out "    \\.atlassian\\.example: allows each host under atlassian\\.example"
  assert_out "    10\\.1\\.2\\.3: an IP address"
  assert_out "    api\\.example:8443: port 8443, not 443"
  assert_out "    \\{URL\\.hostport\\}: from setting GITMOD_JIRA__URL: the value of the setting gives the host and the port"
  assert_out "    \\.\\{HOST\\}: from setting GITMOD_JIRA__HOST: the value of the setting gives the host and the port; allows each host under \\{HOST\\}"
  assert_out "  secrets: +git_jira_tok git_jira_pat_\\{item\\}"
  assert_out "  images: +docker\\.io/acme/jira:1"
  assert_out "  code: +runs code on the host"
  assert_out "MCP module 'jira' waits for your consent: run agentbox setup to allow it"
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira\\) left out of this session: it is not allowed yet"
  assert_eq "$(grep -c "allow module 'jira'" "$T/out")" 1 "the questions"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed after a no"
  [[ -f "$d/records/jira.pending" && -d "$d/pending/jira" ]] || fail "no pending version after a no"
  [[ ! -e "$T/ran-jira" ]] || fail "the code of the module ran"
  # A pending version from an earlier start: the screen again, with no
  # clone. With no terminal, no screen.
  TTY_FEED=consent_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "asks for your consent"
  assert_no_out "git clone"
  assert_out "it is not allowed yet; run agentbox setup"
  ab_run --
  assert_rc 0
  assert_no_out "asks for your consent|git clone"
  assert_out "it is not allowed yet; run agentbox setup"
  # A module with no code.
  rm -rf -- "$d/pending/jira" "$d/records/jira.pending"
  git -C "$GIT_REMOTE" rm -q mcp.sh
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira.example/mcp"'
  TTY_FEED=consent_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "  code: +none \\(no mcp\\.sh\\)"
  assert_no_out "runs code on the host"
  # A "y" typed with no Enter before the question goes too: the flush
  # turns off the line mode. Then the answer "n" is a no, not "yn". After
  # the start, the terminal has its modes again (echo and line mode).
  consent_partial() {
    printf 'y'
    tty_wait "allow module 'jira'\\? \\[" || return 0
    printf 'n\n'
  }
  TTY_PRE="stty -g > '$T/stty-before'; " TTY_POST="stty -g > '$T/stty-after'" TTY_FEED=consent_partial \
    tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "MCP module 'jira' waits for your consent"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed after a y with no Enter and the answer n"
  [[ -s "$T/stty-before" ]] || fail "no terminal modes before the start"
  assert_eq "$(cat "$T/stty-after" 2>/dev/null)" "$(cat "$T/stty-before" 2>/dev/null)" "the terminal modes after the start"
}

# A change in the pending directory between the screen and the yes stops
# the install: a changed file, an executable bit, a new file. The pending
# version goes, and the next start fetches it again.
test_mcp_git_consent_changed_files() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" change
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  for change in "echo x >> '$d/pending/jira/module.toml'" "chmod -x '$d/pending/jira/mcp.sh'" \
                "chmod +x '$d/pending/jira/module.toml'" "touch '$d/pending/jira/new'" \
                "ln -s mcp.sh '$d/pending/jira/link'"; do
    CHANGE="$change"
    consent_feed() {
      tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
      eval "$CHANGE"
      printf 'y\n'
    }
    TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
    assert_rc 0
    assert_out "agentbox: warning: the files of module 'jira' changed after you saw them; agentbox does not install them"
    assert_out "MCP module 'jira' left out of this session: it is not installed; run agentbox setup"
    [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed after the change: $change"
    [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "the pending version stays after: $change"
    [[ ! -e "$T/ran-jira" ]] || fail "the code of the module ran"
    assert_eq "$(ls -A "$d/versions" 2>/dev/null)" "" "the version directories after: $change"
  done
  # No change: the install goes on.
  TTY_FEED="" tty_run '\p\p\py\n' AB_WARNINGS_ASK=0 --
  [[ -L "$CFG/mcp.git/jira" ]] || fail "not installed with no change"$'\n'"$(sed 's/^/      | /' "$T/out")"
}

# With git rules, a literal one-label .domain refuses the module, also with
# a required setting that has no value, with and without a terminal. No
# screen shows, and the pending version goes.
test_mcp_git_consent_wide_domain() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d"
  git_remote jira
  remote_manifest "$GIT_REMOTE" 'format = 1' 'egress = [".com"]' '[settings.URL]' 'required = true' 'check = "url"' \
    '[[servers]]' 'url = "{URL}/mcp"'
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  TTY_FEED="" tty_run 'y\n' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "agentbox: warning: https://git\\.test/jira: the manifest of module 'jira' fails a check \\(.*'\\.com' allows too many hosts.*\\(wide-egress-domain\\)\\); agentbox does not install module 'jira'"
  assert_no_out "asks for your consent|allow module"
  assert_out "it is not installed; run agentbox setup"
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" && ! -e "$CFG/mcp.git/jira" ]] || fail "a pending version or a link"
  ab_run --
  assert_skipped jira
  assert_out "\\(wide-egress-domain\\)\\); agentbox does not install module 'jira'$"
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "a pending version with no terminal"
}

# A pending version with a newer format: format 2 (at 4a and 4b, only the
# shared modules can have it) and format 3. agentbox refuses it as other
# refused versions: the pending version goes, and the warning says "run
# `agentbox update`" one time. An installed version stays in use.
test_mcp_git_pending_newer_format() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" f
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  for f in 2 3; do
    remote_manifest "$GIT_REMOTE" "format = $f" '[[servers]]' 'url = "https://jira.example/mcp"'
    ab_run --
    assert_rc 0
    assert_out "agentbox: warning: https://git\\.test/jira: the manifest of module 'jira' has a newer format than this agentbox reads \\(.*/pending/jira/module\\.toml:1: .*\\(newer-format\\)\\); agentbox does not install module 'jira'"
    # The warning gives the advice one time.
    grep 'has a newer format than this agentbox reads' "$T/out" | grep -qE 'agentbox update.*agentbox update' && fail "the advice two times"
    grep 'has a newer format than this agentbox reads' "$T/out" | grep -q 'agentbox update' || fail "no advice for format $f"
    assert_skipped jira
    [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "a pending version of format $f"
  done
  assert_out "'format' is 3: this file needs a newer agentbox"
  # An update to format 2: the installed version stays in use.
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira.example/mcp"'
  remote_install jira "$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  remote_manifest "$GIT_REMOTE" 'format = 2' '[[servers]]' 'url = "https://jira2.example/mcp"'
  ab_run AB_CHECK_UPDATES=1 AB_UPGRADE= --
  assert_rc 0
  assert_out "commit [0-9a-f]{7} is a new version"
  assert_out "the manifest of module 'jira' has a newer format than this agentbox reads .*run .agentbox update"
  assert_no_out "an update of MCP module 'jira' waits"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "a pending update of format 2"
}

# Two source files with one URL and two subdir values install two modules
# (story 10), each with its own screen and yes.
test_mcp_git_consent_two_subdirs() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  git_remote tools mcp/a
  mkdir -p "$GIT_REMOTE/mcp/b"
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://b.example/mcp"' > "$GIT_REMOTE/mcp/b/module.toml"
  remote_commit "$GIT_REMOTE"
  git_source a 'url = "https://git.test/tools"' 'subdir = "mcp/a"'
  git_source b 'url = "https://git.test/tools"' 'subdir = "mcp/b"'
  config "AB_MCP=a b"
  consent_feed() {
    tty_wait "allow module 'a'\\? \\[y/N/s\\]" || return 0
    printf 'y\n'
    tty_wait "allow module 'b'\\? \\[y/N/s\\]" || return 0
    printf 'y\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_eq "$(readlink "$CFG/mcp.git/a")" "../mcp.git.d/versions/a.$(git -C "$GIT_REMOTE" rev-parse HEAD:mcp/a)" "the link of a"
  assert_eq "$(readlink "$CFG/mcp.git/b")" "../mcp.git.d/versions/b.$(git -C "$GIT_REMOTE" rev-parse HEAD:mcp/b)" "the link of b"
  assert_file_has "$(cache mcp-claude.json)" '"a": \{ "type": "http", "url": "https://jira\.example/mcp" \}'
  assert_file_has "$(cache mcp-claude.json)" '"b": \{ "type": "http", "url": "https://b\.example/mcp" \}'
}

# main_pid <script>: the pid of the first process "bash <script> ...", the
# main process of a start (its subshells start later). No pgrep: /proc.
main_pid() {
  local p cmd start best="" best_start=""
  for p in /proc/[0-9]*; do
    cmd="$(tr '\0' ' ' 2>/dev/null < "$p/cmdline")" || continue
    [[ "$cmd" == "bash $1 "* ]] || continue
    start="$(awk '{ print $22 }' "$p/stat" 2>/dev/null)" || continue
    if [[ -z "$best" ]] || (( start < best_start )); then best="${p#/proc/}" best_start="$start"; fi
  done
  printf '%s\n' "$best"
}

# The answers to the prompt: Enter and the end of the input (Ctrl-D) mean
# no. Ctrl-C at the prompt also means no, also when "y" comes after it,
# and it stops the start at once with status 130. The pending version
# stays.
test_mcp_git_consent_answers() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" answer last
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  for answer in '\n' '\x04'; do
    rm -rf -- "$d/pending/jira" "$d/records/jira.pending"
    ANSWER="$answer"
    consent_feed() {
      tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
      printf '%b' "$ANSWER"
    }
    TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
    assert_rc 0
    assert_out "MCP module 'jira' waits for your consent"
    [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed after the answer $answer"
    [[ -f "$d/records/jira.pending" ]] || fail "no pending version after the answer $answer"
  done
  rm -rf -- "$d/pending/jira" "$d/records/jira.pending"
  consent_feed() {
    tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
    printf '\x03'
    sleep 0.3
    printf 'y\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 130
  last="$(tr -d '\r' < "$T/out" | grep -v '^ *$' | tail -n1)"
  [[ "$last" == *"agentbox: stopped" ]] || fail "the last line: $last"
  assert_no_out "is installed"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed after Ctrl-C"
  [[ -f "$d/records/jira.pending" && -d "$d/pending/jira" ]] || fail "no pending version after Ctrl-C"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" && fail "the session started after Ctrl-C"
  flock -n "$d/lock" true || fail "the write lock is held after the stop"
  # Ctrl-C ends the prompt at once, also when no more input comes: the
  # input stays open, and the start stops within 5 seconds.
  rm -rf -- "$d/pending/jira" "$d/records/jira.pending" "$T/stopped-soon"
  consent_feed() {
    local i
    tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
    printf '\x03'
    for i in $(seq 50); do
      if grep -q "agentbox: stopped" "$T/out"; then touch "$T/stopped-soon"; break; fi
      sleep 0.1
    done
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 130
  [[ -e "$T/stopped-soon" ]] || fail "the prompt did not end at once after Ctrl-C"
  # SIGTERM to the main process at the prompt: the prompt ends with no
  # input, and the start stops with status 143.
  rm -rf -- "$d/pending/jira" "$d/records/jira.pending"
  consent_feed() {
    local pid
    tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
    pid="$(main_pid "$AB/run.sh")"
    [[ -n "$pid" ]] && kill -TERM "$pid"
    sleep 3
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 143
  last="$(tr -d '\r' < "$T/out" | grep -v '^ *$' | tail -n1)"
  [[ "$last" == *"agentbox: stopped" ]] || fail "the last line after SIGTERM: $last"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed after SIGTERM"
  [[ -f "$d/records/jira.pending" && -d "$d/pending/jira" ]] || fail "no pending version after SIGTERM"
  flock -n "$d/lock" true || fail "the write lock is held after SIGTERM"
  return 0
}

# The steps of the install after the yes. module_remove stops what the
# module runs before the link changes. A changed pending record (step 1),
# a failure of git in the id check, and a directory that find cannot read
# stop the install, and the pending version stays: only a real change of
# the files removes it. Not tested: the executable bit comes from the mode,
# not from "test -x". The two differ only on a noexec mount or for root.
test_mcp_git_consent_install_steps() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" real change
  git_remote jira
  mkdir -p "$GIT_REMOTE/lib"
  echo x > "$GIT_REMOTE/lib/x.sh"
  remote_commit "$GIT_REMOTE"
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  real="$(command -v git)"
  printf '%s\n' '#!/bin/sh' "if [ -e '$T/fail-mktree' ]; then" '  case " $* " in' "    *' mktree '*) exit 128 ;;" '  esac' 'fi' \
    "exec '$real' \"\$@\"" > "$T/bin/git"
  chmod +x "$T/bin/git"
  for change in "sed -i 's/^TREE=.*/TREE=$GIT_TREE/' '$d/records/jira.pending'" "touch '$T/fail-mktree'" \
                "chmod 000 '$d/pending/jira/lib'"; do
    rm -rf -- "$d/pending/jira" "$d/records/jira.pending" "$T/fail-mktree"
    CHANGE="$change"
    consent_feed() {
      tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
      eval "$CHANGE"
      printf 'y\n'
    }
    TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
    chmod 755 "$d/pending/jira/lib" 2>/dev/null
    assert_rc 0
    case "$change" in
      sed*) assert_out "agentbox: warning: the pending version of module 'jira' changed; look at it again" ;;
      *) assert_out "agentbox: warning: git cannot read the files of module 'jira' in $d/pending/jira: the pending version waits" ;;
    esac
    assert_no_out "changed after you saw them|is installed|find:|fatal:"
    [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed after: $change"
    [[ -f "$d/records/jira.pending" && -d "$d/pending/jira" ]] || fail "no pending version after: $change"
  done
  rm -rf -- "$d/pending/jira" "$d/records/jira.pending" "$T/fail-mktree"
  # A sidecar of the module from git runs: module_remove stops it before
  # the link changes.
  printf 'ab-mcp-jira-old docker.io/library/nginx:alpine\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-jira-old agentbox.module=git:jira\n' >> "$STUB_DIR/labels"
  sed -i "2i case \"\$*\" in 'rm -f -v ab-mcp-jira-old') if [ -e '$CFG/mcp.git/jira' ]; then echo after; else echo before; fi >> '$T/rm-at' ;; esac" "$T/bin/podman"
  # The install after the yes holds the write lock again (the prompt
  # released it).
  sed -i "2i case \"\$*\" in 'rm -f -v ab-mcp-jira-old') if flock -n '$d/lock' true; then echo free; else echo held; fi >> '$T/lock-at' ;; esac" "$T/bin/podman"
  TTY_FEED="" tty_run '\p\p\py\n' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "is installed"
  assert_eq "$(head -n1 "$T/rm-at" 2>/dev/null)" before "the removal of the old sidecar"
  assert_eq "$(head -n1 "$T/lock-at" 2>/dev/null)" held "the write lock during the install"
}

# --- Install robustness (ticket 11) ---

# remote_install <name> <commit> [tree]: the data of an installed module
# from git, as an install leaves it. These are:
#   - the files of <commit> of the fake remote (git_remote), in
#     versions/<name>.<tree>;
#   - the link, the install record and the consent record.
# <tree> is the tree of <commit> by default. The version directory is in
# GIT_VDIR.
remote_install() {
  local d="$CFG/mcp.git.d" tree="${3:-}"
  [[ -n "$tree" ]] || tree="$(git -C "$GIT_REMOTE" rev-parse "$2^{tree}")"
  GIT_VDIR="$d/versions/$1.$tree"
  mkdir -p "$GIT_VDIR" "$d/records" "$CFG/mcp.git"
  git -C "$GIT_REMOTE" archive "$2" | tar -x -C "$GIT_VDIR"
  remote_records "$1" "$2" "$tree"
  ln -sfn "../mcp.git.d/versions/$1.$tree" "$CFG/mcp.git/$1"
}

# remote_records <name> <commit> <tree>: the install record and the consent
# record of <tree>, as the install writes them.
remote_records() {
  local d="$CFG/mcp.git.d/records"
  mkdir -p "$d"
  printf '%s\n' "URL=https://git.test/$1" "REF=" "SUBDIR=" "COMMIT=$2" "TREE=$3" > "$d/$1.$3.install"
  printf '%s\n' "MODULE=$1" "URL=https://git.test/$1" "SUBDIR=" "TREE=$3" "COMMIT=$2" > "$d/$1.$3.consent"
}

# use_hold: a background shell holds the use lock shared, as a start that
# runs. use_free ends it.
use_hold() {
  local i
  rm -f -- "$T/held" "$T/release"
  mkdir -p "$CFG/mcp.git.d"
  ( exec 9>> "$CFG/mcp.git.d/use.lock"; flock -s 9; touch "$T/held"
    for i in $(seq 600); do [[ -e "$T/release" ]] && break; sleep 0.1; done ) &
  USE_HOLDER=$!
  for i in $(seq 50); do [[ -e "$T/held" ]] && break; sleep 0.1; done
}
use_free() {
  touch "$T/release"
  wait "$USE_HOLDER"
}

# git_lists: the names in versions/ and records/, for a comparison.
git_lists() {
  echo "versions: $(ls -A "$CFG/mcp.git.d/versions" 2>/dev/null | paste -sd' ' -)"
  echo "records: $(ls -A "$CFG/mcp.git.d/records" 2>/dev/null | paste -sd' ' -)"
}

# Story 28: the write lock is free while a start waits at the consent
# screen, also when that start stops (Ctrl-Z; SIGSTOP in the test). A
# second start runs to its end with no wait. A third start at a terminal
# shows no screen of the same module, and does not wait. After the yes,
# the first start takes the lock again and installs. (The Go test
# TestScreenReadsInstalledUnderLock shows that the screen reads the view
# of the installed version under the write lock.)
test_mcp_git_prompt_lock_free() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d"
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  consent_feed() {
    local pid p rc=0
    tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
    pid="$(main_pid "$AB/run.sh")"
    [[ -n "$pid" ]] && kill -STOP "$pid"
    flock -n "$d/lock" true && touch "$T/lock-free"
    env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" AB_CHECK_UPDATES=0 \
      timeout 30 bash "$AB/run.sh" "$REPO" > "$T/out2" 2>&1 < /dev/null || rc=$?
    echo "$rc" > "$T/rc2"
    # A third start at a terminal shows no screen of the same module.
    rc=0
    timeout 30 script -qec "$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      STUB_DIR="$STUB_DIR" AB_CHECK_UPDATES=0 AB_WARNINGS_ASK=0 bash "$AB/run.sh" "$REPO")" /dev/null \
      > "$T/out3" 2>&1 < /dev/null || rc=$?
    echo "$rc" > "$T/rc3"
    # script(1) stops itself when its child stops: continue both.
    for p in /proc/[0-9]*; do
      [[ "$(tr '\0' ' ' 2>/dev/null < "$p/cmdline")" == *"$AB/run.sh"* ]] && kill -CONT "${p#/proc/}" 2>/dev/null
    done
    sleep 0.3
    printf 'y\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  [[ -e "$T/lock-free" ]] || fail "the write lock is held at the prompt"
  [[ "$(cat "$T/rc2" 2>/dev/null)" == 0 ]] \
    || fail "the second start: status $(cat "$T/rc2" 2>/dev/null)"$'\n'"$(sed 's/^/      | /' "$T/out2" 2>/dev/null)"
  grep -q "MCP module 'jira' (from git, https://git.test/jira) left out of this session: it is not allowed yet" "$T/out2" \
    || fail "the second start: $(sed 's/^/      | /' "$T/out2")"
  grep -q "agentbox waits for it" "$T/out2" && fail "the second start waited for the lock"
  [[ "$(cat "$T/rc3" 2>/dev/null)" == 0 ]] \
    || fail "the third start: status $(cat "$T/rc3" 2>/dev/null)"$'\n'"$(sed 's/^/      | /' "$T/out3" 2>/dev/null)"
  grep -q "asks for your consent" "$T/out3" && fail "the third start showed the screen too"
  grep -q "MCP module 'jira': another start shows its consent screen now; the module waits" "$T/out3" \
    || fail "the third start: $(sed 's/^/      | /' "$T/out3")"
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit [0-9a-f]{7}\\) is installed"
  [[ -L "$CFG/mcp.git/jira" ]] || fail "not installed after the yes"
  flock -n "$d/lock" true || fail "the write lock is held after the start"
}

# The data as each step of an install leaves it (spec "The install",
# steps 3 to 7) gives one valid version. The next start uses that version.
# It removes the rest:
#   - the version directory and the records of the other tree;
#   - a pending record with no pending directory;
#   - a pending directory with no pending record (a stop in the fetch).
# A first install that stops after step 4 leaves no version. After step 5
# (the records), the next start installs it again with no question.
test_mcp_git_install_stop_steps() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" c1 c2 t1 t2 step want url
  git_remote jira
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t1="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira2.example/mcp"'
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t2="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  for step in 2 3 4 5 6 7 first4 first5; do
    rm -rf -- "$CFG/mcp.git" "$d"
    [[ "$step" == first* ]] || remote_install jira "$c1"
    # The pending version of c2, as the fetch leaves it, then the steps.
    mkdir -p "$d/pending/jira" "$d/versions" "$d/records"
    git -C "$GIT_REMOTE" archive "$c2" | tar -x -C "$d/pending/jira"
    printf '%s\n' "URL=https://git.test/jira" "REF=" "SUBDIR=" "COMMIT=$c2" "TREE=$t2" > "$d/records/jira.pending"
    # Step 2 here: the fetch stopped before it wrote the pending record.
    [[ "$step" != 2 ]] || rm -f -- "$d/records/jira.pending"
    [[ "${step#first}" < 4 ]] || mv -T -- "$d/pending/jira" "$d/versions/jira.$t2"
    [[ "${step#first}" < 5 ]] || remote_records jira "$c2" "$t2"
    [[ "$step" == first* || "$step" < 6 ]] || ln -sfn "../mcp.git.d/versions/jira.$t2" "$CFG/mcp.git/jira"
    [[ "$step" == first* || "$step" < 7 ]] || rm -f -- "$d/records/jira.pending"
    ab_run --
    assert_rc 0
    case "$step" in
      2)
        assert_no_out "git clone|left out of this session"
        assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
        assert_eq "$(git_lists)" "versions: jira.$t1
records: jira.$t1.consent jira.$t1.install" "after step $step"
        [[ ! -e "$d/pending/jira" ]] || fail "the pending directory with no record stays" ;;
      3)
        assert_no_out "git clone|left out of this session"
        assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
        assert_eq "$(git_lists)" "versions: jira.$t1
records: jira.$t1.consent jira.$t1.install jira.pending" "after step $step"
        [[ -d "$d/pending/jira" ]] || fail "the pending version went after step 3" ;;
      first4)
        # The version and the pending record go. The start fetches again,
        # and the new pending version waits.
        assert_out "git clone"
        assert_out "it is not allowed yet"
        assert_eq "$(git_lists)" "versions: 
records: jira.pending" "after step $step"
        [[ -d "$d/pending/jira" && ! -e "$CFG/mcp.git/jira" ]] || fail "no pending version after step $step" ;;
      first5)
        assert_out "MCP module 'jira': the files of its version are gone; agentbox installs commit ${c2:0:7} again"
        assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit ${c2:0:7}\\) is installed again"
        assert_no_out "asks for your consent|left out of this session"
        assert_file_has "$(cache mcp-claude.json)" 'https://jira2\.example/mcp'
        assert_eq "$(git_lists)" "versions: jira.$t2
records: jira.$t2.consent jira.$t2.install" "after step $step"
        assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t2" "the link after step $step" ;;
      *)
        if [[ "$step" < 6 ]]; then want="$t1" url='https://jira\.example/mcp'; else want="$t2" url='https://jira2\.example/mcp'; fi
        assert_no_out "git clone|left out of this session"
        assert_file_has "$(cache mcp-claude.json)" "$url"
        assert_eq "$(git_lists)" "versions: jira.$want
records: jira.$want.consent jira.$want.install" "after step $step"
        assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$want" "the link after step $step" ;;
    esac
  done
}

# The install again: the version directory or the link is gone. The start
# clones the recorded commit, not the head of the branch, and installs it
# with no question. With no consent record, the start fetches the head of
# the branch, and the new version waits for a consent. A recorded commit
# with another tree than the records also waits for a consent.
test_mcp_git_install_again() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" c1 t1 c2 v gone case
  git_remote jira
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t1="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira2.example/mcp"'
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  v="$d/versions/jira.$t1"
  for gone in version link; do
    rm -rf -- "$CFG/mcp.git" "$d"
    remote_install jira "$c1"
    rm -rf -- "$v"
    [[ "$gone" == version ]] || rm -f -- "$CFG/mcp.git/jira"
    ab_run --
    assert_rc 0
    assert_out "MCP module 'jira': the files of its version are gone; agentbox installs commit ${c1:0:7} again"
    assert_out "is installed again"
    assert_no_out "asks for your consent|left out of this session"
    assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t1" "the link ($gone gone)"
    [[ -x "$v/mcp.sh" && -f "$v/module.toml" ]] || fail "the files ($gone gone)"
    assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
    assert_eq "$(cat "$d/records/jira.$t1.install")" "URL=https://git.test/jira
REF=
SUBDIR=
COMMIT=$c1
TREE=$t1" "the install record ($gone gone)"
    [[ -e "$T/ran-jira" ]] || fail "the code did not run ($gone gone)"
    rm -f -- "$T/ran-jira"
  done
  # No consent record: no install again.
  rm -rf -- "$CFG/mcp.git" "$d"
  remote_install jira "$c1"
  rm -rf -- "$v" "$CFG/mcp.git/jira" "$d/records/jira.$t1.consent"
  ab_run --
  assert_rc 0
  assert_no_out "installs commit|installed again"
  assert_out "it is not allowed yet"
  assert_eq "$(source_value "$d/records/jira.pending" COMMIT)" "$c2" "the commit of the pending version"
  # The recorded commit has another tree than the records.
  rm -rf -- "$CFG/mcp.git" "$d"
  remote_install jira "$c1" "$GIT_TREE"
  rm -rf -- "$d/versions/jira.$GIT_TREE"
  ab_run --
  assert_rc 0
  assert_out "warning: the recorded commit ${c1:0:7} of module 'jira' gives another tree than the one that you allowed: it needs your consent again"
  assert_no_out "installed again"
  assert_out "it is not allowed yet"
  assert_eq "$(source_value "$d/records/jira.pending" COMMIT)" "$c1" "the commit of the pending version"
  assert_eq "$(source_value "$d/records/jira.pending" TREE)" "$t1" "the tree of the pending version"
  [[ ! -e "$T/ran-jira" ]] || fail "the code of the module ran"
  # A start uses the version directory: the install again stops, and the
  # pending version waits. The next start installs it with no question
  # and with no clone.
  busy_pending() {
    rm -rf -- "$CFG/mcp.git" "$d"
    remote_install jira "$c1"
    rm -f -- "$CFG/mcp.git/jira"
    use_hold
    ab_run --
    use_free
    assert_rc 0
    assert_out "installs commit ${c1:0:7} again"
    assert_out "warning: a start that runs uses an earlier copy of this version of module 'jira' in $v: the pending version waits"
    [[ ! -e "$CFG/mcp.git/jira" && -d "$d/pending/jira" ]] || fail "no pending version, or a link, with a busy use lock"
  }
  # The pending version needs a consent pair of its tree, with its URL and
  # SUBDIR: another URL, or no install record, gives no install. The use
  # lock stays busy, so that the cleanup keeps the records.
  for case in url install-record; do
    busy_pending
    case "$case" in
      url) sed -i 's|^URL=.*|URL=https://git.test/other|' "$d/records/jira.pending" ;;
      install-record) rm -f -- "$d/records/jira.$t1.install" ;;
    esac
    use_hold
    ab_run --
    use_free
    assert_rc 0
    assert_no_out "you allowed the tree|is installed"
    assert_out "it is not allowed yet"
    [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed with no question: $case"
  done
  busy_pending
  ab_run --
  assert_rc 0
  assert_out "MCP module 'jira': you allowed the tree of its pending version before; agentbox installs it"
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit ${c1:0:7}\\) is installed$"
  assert_no_out "git clone|asks for your consent|left out of this session"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t1" "the link after the busy use lock"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "the pending version stays"
  # A version directory that agentbox cannot remove stops the install
  # before module_remove. The pending version waits.
  rm -rf -- "$CFG/mcp.git" "$d"
  remote_install jira "$c1"
  rm -f -- "$CFG/mcp.git/jira"
  chmod 555 "$v"
  if [[ -w "$v" ]]; then
    chmod 755 "$v"
    skip "the tests run as root: mode 555 does not stop a removal"; return 0
  fi
  ab_run --
  chmod 755 "$v"
  assert_rc 0
  assert_out "warning: cannot remove $v: the pending version of module 'jira' waits"
  assert_no_out "cannot install module|is installed"
  [[ -d "$d/pending/jira" && ! -e "$CFG/mcp.git/jira" ]] || fail "no pending version, or a link, after a failed removal"
}

# One version for one start. Start A uses version X and waits in the podman
# stub. A second start at a terminal installs another version, with a yes.
# A loads and runs version X to its end. The version directory of X stays
# while A holds the use lock, and a later start removes it. An install
# that must replace a version directory that a start uses waits.
test_mcp_git_one_version_per_start() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" c2 t2 x="$GIT_TREE" i a
  git_remote jira
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira2.example/mcp"'
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t2="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  # Version X: its own files, and records with the commit c2. Thus the
  # install again of X gives the tree of c2, which needs a consent.
  remote_install jira "$c2" "$x"
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://a.example/mcp"' > "$GIT_VDIR/module.toml"
  printf '%s\n' "mcp_start() { touch '$T/ran-a'; }" > "$GIT_VDIR/mcp.sh"
  sed -i "2i case \"\$*\" in 'secret ls'*) if [ -e '$T/pause' ]; then rm -f '$T/pause'; touch '$T/paused'; while [ ! -e '$T/go' ]; do sleep 0.1; done; fi ;; esac" "$T/bin/podman"
  touch "$T/pause"
  ( env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" AB_CHECK_UPDATES=0 \
      timeout 60 bash "$AB/run.sh" "$REPO" > "$T/out-a" 2>&1 < /dev/null
    echo "$?" > "$T/rc-a" ) &
  a=$!
  for i in $(seq 300); do [[ -e "$T/paused" ]] && break; sleep 0.1; done
  [[ -e "$T/paused" ]] || { fail "start A did not reach the stub"$'\n'"$(sed 's/^/      | /' "$T/out-a")"; touch "$T/go"; wait "$a"; return 0; }
  rm -f -- "$CFG/mcp.git/jira"
  consent_feed() {
    tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
    printf 'y\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "gives another tree than the one that you allowed"
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit ${c2:0:7}\\) is installed"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t2" "the link after the yes"
  [[ -f "$d/versions/jira.$x/module.toml" ]] || fail "the version directory of start A went"
  touch "$T/go"
  wait "$a"
  assert_eq "$(cat "$T/rc-a" 2>/dev/null)" 0 "the status of start A"
  grep -q 'left out of this session' "$T/out-a" && fail "start A left out jira: $(sed 's/^/      | /' "$T/out-a")"
  [[ -e "$T/ran-a" ]] || fail "start A did not run the code of version X"
  assert_file_has "$(cache mcp-claude.json)" 'https://a\.example/mcp'
  # A later start: version t2, and X goes.
  ab_run --
  assert_rc 0
  assert_file_has "$(cache mcp-claude.json)" 'https://jira2\.example/mcp'
  assert_eq "$(git_lists)" "versions: jira.$t2
records: jira.$t2.consent jira.$t2.install" "after the later start"
  # A start holds the use lock. A version directory of t2 that no link
  # uses stays, and the install of t2 waits.
  # The yes is not lost: the next start at a terminal shows the screen of
  # the pending version again, and a yes installs it.
  rm -rf -- "$CFG/mcp.git/jira" "$d/records"
  use_hold
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  use_free
  assert_rc 0
  assert_out "warning: a start that runs uses an earlier copy of this version of module 'jira' in $d/versions/jira\\.$t2: the pending version waits"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed while a start uses the version directory"
  [[ -d "$d/pending/jira" && -d "$d/versions/jira.$t2" ]] || fail "the pending version or the version directory went"
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "asks for your consent"
  assert_no_out "git clone"
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit ${c2:0:7}\\) is installed"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t2" "the link after the second yes"
}

# A start that waits for the write lock stops at once on SIGTERM, with
# status 143, also while another process still holds the lock.
test_mcp_git_lock_wait_signal() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" holder start pid i
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  mkdir -p "$d"
  ( exec 9>> "$d/lock"; flock 9; touch "$T/held"
    for i in $(seq 300); do [[ -e "$T/release" ]] && break; sleep 0.1; done ) &
  holder=$!
  for i in $(seq 50); do [[ -e "$T/held" ]] && break; sleep 0.1; done
  ( env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" AB_CHECK_UPDATES=0 \
      bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 < /dev/null
    echo "$?" > "$T/rc" ) &
  start=$!
  for i in $(seq 100); do grep -q 'agentbox waits for it' "$T/out" 2>/dev/null && break; sleep 0.1; done
  pid="$(main_pid "$AB/run.sh")"
  [[ -n "$pid" ]] && kill -TERM "$pid"
  for i in $(seq 50); do [[ -e "$T/rc" ]] && break; sleep 0.1; done
  [[ -e "$T/rc" ]] || fail "the start did not stop on SIGTERM while it waited for the lock"
  touch "$T/release"
  wait "$holder"
  wait "$start"
  assert_eq "$(cat "$T/rc" 2>/dev/null)" 143 "the status after SIGTERM"
  assert_out "agentbox: stopped$"
  [[ ! -e "$d/pending/jira" ]] || fail "the start fetched after SIGTERM"
}

# A failure of the Go reader of the manifest keeps the pending version.
# Here the reader cannot read the schema of the manifest (status 3) when
# the sync checks the pending version for the screen: the pending version
# waits, and a later start shows the consent screen.
test_mcp_git_consent_reader_failure_keeps_pending() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d"
  git_remote jira
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://a.example/mcp"'
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  mv "$AB/lib/toml-schema/manifest.toml" "$T/manifest-schema.toml"
  TTY_FEED="" tty_run 'y\n' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "agentbox: warning: cannot read the pending version of module 'jira' \\(.*/pending/jira/module\\.toml: the reader of the manifest failed\\): it waits"
  assert_no_out "asks for your consent|does not install"
  [[ -d "$d/pending/jira" && -f "$d/records/jira.pending" ]] || fail "no pending version after a failure of the reader"
  mv "$T/manifest-schema.toml" "$AB/lib/toml-schema/manifest.toml"
  TTY_FEED="" tty_run '\p\p\py\n' AB_WARNINGS_ASK=0 --
  assert_rc 0
  [[ -L "$CFG/mcp.git/jira" ]] || fail "not installed after the yes"$'\n'"$(sed 's/^/      | /' "$T/out")"
}

# The start holds the use lock until mcp_write_configs ends: that reads
# the version directory again. Start A waits after mcp_start_all, in the
# TOML reader of egress_init. The link moves to version Y, and start B
# runs. B cannot remove version X, and A ends with X. The use lock is free
# during the session. A later start removes X.
test_mcp_git_use_lock_until_configs() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" y="fedcba9876543210fedcba9876543210fedcba98" a i
  git_module jira 'format = 1' '[[servers]]' 'url = "https://a.example/mcp"'
  # mcp_start of X: at the next read of an egress group, the wrapper of
  # the binary waits.
  printf '%s\n' "mcp_start() { touch '$T/pause'; }" > "$GIT_VDIR/mcp.sh"
  printf '%s\n' '#!/bin/sh' \
    "case \"\$*\" in *egress-hosts*) if [ -e '$T/pause' ]; then rm -f '$T/pause'; touch '$T/paused'; while [ ! -e '$T/go' ]; do sleep 0.1; done; fi ;; esac" \
    "exec '$BIN' \"\$@\"" > "$T/binary-wrapper"
  chmod +x "$T/binary-wrapper"
  sed -i "2i case \"\$*\" in 'run --rm -i'*) if flock -n '$d/use.lock' true; then echo free; else echo held; fi >> '$T/session-lock' ;; esac" "$T/bin/podman"
  config "AB_MCP=jira"
  ( env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" AB_CHECK_UPDATES=0 \
      AGENTBOX_BINARY="$T/binary-wrapper" \
      timeout 60 bash "$AB/run.sh" "$REPO" > "$T/out-a" 2>&1 < /dev/null
    echo "$?" > "$T/rc-a" ) &
  a=$!
  for i in $(seq 300); do [[ -e "$T/paused" ]] && break; sleep 0.1; done
  [[ -e "$T/paused" ]] || { fail "start A did not reach the read of the egress groups"$'\n'"$(sed 's/^/      | /' "$T/out-a")"; touch "$T/go"; wait "$a"; return 0; }
  git_version "$CFG" jira https://git.test/jira "$y"
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://y.example/mcp"' > "$GIT_VDIR/module.toml"
  ab_run --
  assert_rc 0
  [[ -f "$d/versions/jira.$GIT_TREE/module.toml" ]] || fail "start B removed the version of start A"
  # The session of B sees the use lock of A: only the session of A counts.
  rm -f -- "$T/session-lock"
  touch "$T/go"
  wait "$a"
  assert_eq "$(cat "$T/rc-a" 2>/dev/null)" 0 "the status of start A"$'\n'"$(sed 's/^/      | /' "$T/out-a")"
  assert_file_has "$(cache mcp-claude.json)" 'https://a\.example/mcp'
  assert_eq "$(sort -u "$T/session-lock" 2>/dev/null)" free "the use lock during the session of A"
  ab_run --
  assert_rc 0
  assert_file_has "$(cache mcp-claude.json)" 'https://y\.example/mcp'
  [[ ! -e "$d/versions/jira.$GIT_TREE" ]] || fail "version X stays after the starts"
}

# --- A changed source and the update screen (ticket 12) ---

# git_record_is <file> <lines...>: the record <file> has exactly <lines>.
git_record_is() {
  local want
  printf -v want '%s\n' "${@:2}"
  assert_eq "$(cat "$1" 2>/dev/null)" "${want%$'\n'}" "the record ${1##*/}"
}

# A change of url, ref or subdir in the source file gives a pending
# version, also with AB_CHECK_UPDATES=0. The installed version stays in
# use, and a start with no terminal warns that the update waits. A pending
# version that matches the source stays, with no new clone. The same tree:
#   - a ref with the tree of the installed version changes COMMIT and REF
#     in both records, and asks nothing; the pending version goes;
#   - a new commit with the tree of the waiting pending version changes
#     only the pending record, and the pending directory stays.
# A newer version replaces a waiting pending version. A changed URL with
# the same tree needs a consent. A source that names the installed version
# again removes the pending version.
test_mcp_git_source_change() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" c1 t1 c2 t2 c3 c4 t4 c5 c6 t6 ino
  git_remote jira
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t1="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira2.example/mcp"'
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t2="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  git -C "$GIT_REMOTE" -c user.name=t -c user.email=t@t commit -q --allow-empty -m same
  c3="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira4.example/mcp"'
  c4="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t4="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  git -C "$GIT_REMOTE" branch -q same "$c1"
  git -C "$GIT_REMOTE" checkout -q same
  git -C "$GIT_REMOTE" -c user.name=t -c user.email=t@t commit -q --allow-empty -m same
  c5="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  git -C "$GIT_REMOTE" checkout -q main
  config "AB_MCP=jira"
  remote_install jira "$c1"
  git_source jira 'url = "https://git.test/jira"'
  # No change of the source, and no update check: nothing to fetch.
  ab_run --
  assert_rc 0
  assert_no_out "git clone|source file changed|update"
  # A new ref: a pending version of that commit. The installed version
  # stays in use.
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c2\""
  ab_run --
  assert_rc 0
  assert_out "agentbox: MCP module 'jira': its source file changed; agentbox fetches the version that it names"
  assert_eq "$(grep -c 'git clone' "$T/out")" 1 "the clones"
  assert_out "warning: an update of MCP module 'jira' waits for your consent: run agentbox setup to read it and allow it; this session uses the installed version"
  assert_no_out "left out of this session|asks for your consent"
  git_record_is "$d/records/jira.pending" "URL=https://git.test/jira" "REF=$c2" "SUBDIR=" "COMMIT=$c2" "TREE=$t2"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t1" "the link with a waiting update"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
  [[ -e "$T/ran-jira" ]] || fail "the code of the installed version did not run"
  # The pending version matches the source: no new clone.
  ab_run --
  assert_rc 0
  assert_no_out "git clone|source file changed"
  assert_out "an update of MCP module 'jira' waits for your consent"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
  # A new commit with the tree of the waiting pending version: only the
  # pending record changes.
  ino="$(stat -c %i "$d/pending/jira")"
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c3\""
  ab_run --
  assert_rc 0
  assert_out "git clone"
  git_record_is "$d/records/jira.pending" "URL=https://git.test/jira" "REF=$c3" "SUBDIR=" "COMMIT=$c3" "TREE=$t2"
  assert_eq "$(stat -c %i "$d/pending/jira")" "$ino" "the pending directory after the same tree"
  # Another URL with the tree of the waiting pending version: a new
  # pending version, not only a new record.
  git_source jira 'url = "ssh://git.test/jira"' "ref = \"$c3\""
  ab_run --
  assert_rc 0
  assert_out "git clone"
  git_record_is "$d/records/jira.pending" "URL=ssh://git.test/jira" "REF=$c3" "SUBDIR=" "COMMIT=$c3" "TREE=$t2"
  [[ "$(stat -c %i "$d/pending/jira")" != "$ino" ]] || fail "the pending directory stays after a URL change"
  # A newer version replaces the waiting pending version.
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c4\""
  ab_run --
  assert_rc 0
  git_record_is "$d/records/jira.pending" "URL=https://git.test/jira" "REF=$c4" "SUBDIR=" "COMMIT=$c4" "TREE=$t4"
  assert_file_has "$d/pending/jira/module.toml" 'jira4\.example'
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t1" "the link after a newer version"
  # A ref with the tree of the installed version: COMMIT and REF in both
  # records, no question, and the pending version goes.
  git_source jira 'url = "https://git.test/jira"' 'ref = "same"'
  ab_run --
  assert_rc 0
  assert_out "agentbox: MCP module 'jira': commit ${c5:0:7} has the files of the installed version; agentbox records it and asks nothing"
  assert_no_out "waits for your consent|asks for your consent"
  git_record_is "$d/records/jira.$t1.install" "URL=https://git.test/jira" "REF=same" "SUBDIR=" "COMMIT=$c5" "TREE=$t1"
  git_record_is "$d/records/jira.$t1.consent" "MODULE=jira" "URL=https://git.test/jira" "SUBDIR=" "TREE=$t1" "COMMIT=$c5"
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "the pending version stays after the same tree"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t1" "the link after the same tree"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
  ab_run --
  assert_rc 0
  assert_no_out "git clone|waits for your consent"
  # The source names the installed version again: the pending version of
  # the older source goes, with no clone.
  git_source jira 'url = "https://git.test/jira"'
  ab_run --
  assert_out "its source file changed"
  [[ -f "$d/records/jira.pending" ]] || fail "no pending version of the default branch"
  git_source jira 'url = "https://git.test/jira"' 'ref = "same"'
  ab_run --
  assert_rc 0
  assert_out "agentbox: MCP module 'jira': its source file names the installed version again; its pending version goes"
  assert_no_out "git clone|waits for your consent"
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "the pending version of the older source stays"
  # Another URL with the same tree: a pending version that needs a
  # consent.
  git_source jira 'url = "ssh://git.test/jira"' 'ref = "same"'
  ab_run --
  assert_rc 0
  assert_out "its source file changed"
  assert_no_out "has the files of the installed version"
  assert_out "an update of MCP module 'jira' waits for your consent"
  git_record_is "$d/records/jira.pending" "URL=ssh://git.test/jira" "REF=same" "SUBDIR=" "COMMIT=$c5" "TREE=$t1"
  # A pending version of the state "not allowed yet" from an older source:
  # the start fetches the version of the source.
  rm -rf -- "$CFG/mcp.git" "$d"
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c2\""
  ab_run --
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c4\""
  ab_run --
  assert_rc 0
  assert_out "its source file changed"
  assert_out "it is not allowed yet"
  assert_eq "$(source_value "$d/records/jira.pending" TREE)" "$t4" "the tree of the new pending version"
  # A waiting update with a tree that you allowed before (an install that
  # a busy use lock stopped): no question.
  rm -rf -- "$CFG/mcp.git" "$d"
  remote_install jira "$c1"
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c2\""
  ab_run --
  remote_records jira "$c2" "$t2"
  sed -i "s/^REF=.*/REF=$c2/" "$d/records/jira.$t2.install"
  use_hold
  ab_run --
  use_free
  assert_rc 0
  assert_out "MCP module 'jira': you allowed the tree of its pending version before; agentbox installs it"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t2" "the link after the allowed tree"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira2\.example/mcp'
  # An update with a manifest that fails a check, with no terminal: the
  # pending version goes, and no update waits. This is true for an update
  # that this start fetched and for one from an earlier start.
  git -C "$GIT_REMOTE" checkout -q -b wide "$c4"
  remote_manifest "$GIT_REMOTE" 'format = 1' 'egress = [".com"]' '[[servers]]' 'url = "https://jira.example/mcp"'
  c6="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t6="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  git -C "$GIT_REMOTE" checkout -q main
  git_source jira 'url = "https://git.test/jira"' 'ref = "wide"'
  ab_run --
  assert_rc 0
  assert_out "git clone"
  assert_out "the manifest of module 'jira' fails a check .*\\(wide-egress-domain\\)"
  assert_no_out "an update of MCP module 'jira' waits"
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "the refused update stays"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t2" "the link after a refused update"
  mkdir -p "$d/pending/jira"
  git -C "$GIT_REMOTE" archive "$c6" | tar -x -C "$d/pending/jira"
  printf '%s\n' "URL=https://git.test/jira" "REF=wide" "SUBDIR=" "COMMIT=$c6" "TREE=$t6" > "$d/records/jira.pending"
  ab_run --
  assert_rc 0
  assert_no_out "git clone|an update of MCP module 'jira' waits"
  assert_out "the manifest of module 'jira' fails a check"
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "the refused update of an earlier start stays"
}

# The update screen at a terminal shows these:
#   - the full change of module.toml, with each control character in its
#     visible form (a tab and a carriage return pass the TOML reader);
#   - the two origins;
#   - the servers, egress hosts, secrets and images that the update adds
#     or removes;
#   - the pending directory and the command to read the change.
# A no keeps the installed version in use, and the update waits. A long
# change goes through the pager, with no -R and no LESS of the user. A
# signal while the pager runs stops the start. A yes installs the update.
test_mcp_git_update_screen() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" c1 t1 c2 t2 v p i long
  printf -v long '%0450d' 0
  git_remote jira
  # The installed version has no code; the update adds mcp.sh.
  mv "$GIT_REMOTE/mcp.sh" "$T/mcp.sh"
  remote_manifest "$GIT_REMOTE" 'format = 1' 'egress = ["old.example"]' '[secrets.old]' \
    '[[servers]]' 'url = "https://jira.example/mcp"'
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t1="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  mv "$T/mcp.sh" "$GIT_REMOTE/mcp.sh"
  printf '%s\r\n' 'format = 1' > "$GIT_REMOTE/module.toml"
  printf '%s\n' $'# a note\twith a tab' "# long ${long}END" 'egress = [".atlassian.example"]' '[secrets.tok]' \
    '[images]' 'app = "docker.io/acme/jira:1"' '[[servers]]' 'url = "https://jira2.example/mcp"' \
    '[[servers]]' 'name = "long"' "url = \"https://long.example/${long}\"" >> "$GIT_REMOTE/module.toml"
  remote_commit "$GIT_REMOTE"
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t2="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  remote_install jira "$c1"
  v="$GIT_VDIR"
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c2\""
  config "AB_MCP=jira"
  secrets git_jira_old git_jira_tok
  consent_feed() {
    tty_wait "allow the update of module 'jira'\\? \\[y/N/s\\]" || return 0
    printf 'n\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "agentbox: an update of MCP module 'jira' from git asks for your consent\\."
  assert_out "  the full change of module\\.toml:"
  assert_out "^    --- installed/module\\.toml"
  assert_out "^    \\+\\+\\+ update/module\\.toml"
  assert_out "^    \\+format = 1\\\\x0d"
  assert_out "^    \\+# a note\\\\x09with a tab"
  # Each line of the change is whole; a summary item is cut at 300.
  assert_out "^    \\+# long ${long}END"
  assert_out "^    \\+ server jira-long: https://long\\.example/0+\\.\\.\\.[[:cntrl:]]?$"
  assert_out "^    -egress = \\[\"old\\.example\"\\]"
  grep -q $'\t' "$T/out" && fail "a raw tab on the terminal"
  assert_out "  installed: +https://git\\.test/jira, commit ${c1:0:7}"
  assert_out "  update: +https://git\\.test/jira, commit ${c2:0:7}"
  assert_out "  what the update adds \\(\\+\\) and removes \\(-\\):"
  assert_out "^    \\+ server jira: https://jira2\\.example/mcp"
  assert_out "^    - server jira: https://jira\\.example/mcp"
  assert_out "^    \\+ egress host \\.atlassian\\.example: allows each host under atlassian\\.example"
  assert_out "^    - egress host old\\.example"
  assert_out "^    \\+ secret git_jira_tok"
  assert_out "^    - secret git_jira_old"
  assert_out "^    \\+ image docker\\.io/acme/jira:1"
  assert_out "  code: +runs code on the host \\(mcp\\.sh\\), with your rights \\(new\\)[[:cntrl:]]?$"
  assert_out "  files: +$d/pending/jira"
  assert_out "  read the change of the files first: diff -ru $v $d/pending/jira \\| cat -v"
  assert_out "loses the servers of module 'jira'"
  assert_out "agentbox: the update of MCP module 'jira' waits for your consent: run agentbox setup to allow it; the installed version stays in use"
  assert_no_out "allow module 'jira'|left out of this session"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t1" "the link after a no"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
  [[ -f "$d/records/jira.pending" ]] || fail "no pending version after a no"
  # The same change at the next start: the screen again, with no clone.
  # A long change goes through the pager (a stub of less here).
  printf '%s\n' '#!/bin/sh' "{ env | grep '^LESS' | LC_ALL=C sort; echo \"\$*\"; } > '$T/less-args'" \
    "while [ -e '$T/less-wait' ]; do sleep 0.1; done" 'exec cat' > "$T/bin/less"
  chmod +x "$T/bin/less"
  # The screen fits on 60 rows of 300 columns: no pager.
  TTY_PRE="stty rows 60 cols 300; " TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "asks for your consent"
  [[ ! -e "$T/less-args" ]] || fail "the pager ran for a screen that fits"
  # On 60 rows of 40 columns, the long lines wrap: the pager. Each LESS*
  # variable of the user goes.
  TTY_PRE="stty rows 60 cols 40; " TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 LESS=-R LESSOPEN='|cat %s' \
    LESSCLOSE=x LESSSECURE=0 LESSSECURE_ALLOW=lesskey LESSKEY_CONTENT='#env' LESSANSIENDCHARS=m --
  assert_rc 0
  assert_no_out "git clone"
  assert_out "^    \\+# a note\\\\x09with a tab"
  assert_out "^  read the change of the files first: diff -ru"
  assert_eq "$(cat "$T/less-args" 2>/dev/null)" "LESSHISTFILE=-
LESSKEY=/dev/null
LESSKEYIN=/dev/null
LESSKEYIN_SYSTEM=/dev/null
LESSKEY_SYSTEM=/dev/null
LESSSECURE=1
-K -X -Psagentbox -- press q to end this screen, then answer the question" "the pager"
  # A signal while the pager runs stops the start. The update waits.
  touch "$T/less-wait"
  consent_feed() {
    local pid
    for i in $(seq 100); do [[ -e "$T/less-args" ]] && break; sleep 0.1; done
    pid="$(main_pid "$AB/run.sh")"
    [[ -n "$pid" ]] && kill -TERM "$pid"
    sleep 3
  }
  rm -f -- "$T/less-args"
  TTY_PRE="stty rows 20 cols 80; " TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  rm -f -- "$T/less-wait"
  assert_rc 143
  assert_out "agentbox: stopped"
  assert_no_out "is installed"
  [[ -f "$d/records/jira.pending" ]] || fail "no pending version after SIGTERM"
  for p in /proc/[0-9]*; do
    [[ "$(tr '\0' ' ' 2>/dev/null < "$p/cmdline")" == *"$T/bin/less"* ]] && fail "the pager runs after the stop"
  done
  # A yes installs the update.
  rm -f -- "$T/bin/less"
  consent_feed() {
    tty_wait "allow the update of module 'jira'\\? \\[y/N/s\\]" || return 0
    printf 'y\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit ${c2:0:7}\\) is installed"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t2" "the link after the yes"
  git_record_is "$d/records/jira.$t2.install" "URL=https://git.test/jira" "REF=$c2" "SUBDIR=" "COMMIT=$c2" "TREE=$t2"
  [[ ! -e "$d/pending/jira" && ! -e "$d/records/jira.pending" ]] || fail "the pending version stays after the yes"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira2\.example/mcp'
  # The next start: the update is the installed version.
  ab_run --
  assert_rc 0
  assert_no_out "git clone|waits for your consent|source file changed"
}

# --- The screens byte by byte -------------------------------------------------
# The consent screen and the update screen keep their text byte by byte.
# Each test shows a screen and compares it with tests/golden/screen-<case>.
# The golden files came from the screens in bash, before the move to Go
# (ticket 21). If a change of a screen is on purpose, do these steps:
#   1. Write the golden files again:
#      GOLDEN_UPDATE=1 bash tests/run.sh mcp_git_screen_golden
#   2. Read the diff of tests/golden/screen-*.
#   3. Name each change in the ticket.

# screen_check <case> [<value> <mark>]...: the screen in the last output
# against tests/golden/screen-<case>. The screen starts at the empty line
# before "asks for your consent" and ends with the question. In agentbox
# setup, the prompt "> " of the menu is on that line: it goes. Each <value>
# (a path or an id that changes from run to run) becomes its <mark>. $T
# becomes <T>. The carriage returns of the terminal go.
screen_check() {
  local case="$1" want="$ROOT/tests/golden/screen-$1" got="$T/screen-$1" prog="" v
  shift
  while (( $# >= 2 )); do
    v="$(printf '%s' "$1" | sed 's/[][\\.*^$|/]/\\&/g')"
    prog+="s/$v/$2/g;"
    shift 2
  done
  v="$(printf '%s' "$T" | sed 's/[][\\.*^$|/]/\\&/g')"
  prog+="s/$v/<T>/g"
  tr -d '\r' < "$T/out" | awk '
    !on && /asks for your consent/ { on = 1; sub(/^> $/, "", prev); print prev }
    on && match($0, /allow (the update of )?module .*[?] \[[yNs\/]*\] /) { print substr($0, 1, RSTART + RLENGTH - 1); exit }
    on { print }
    { prev = $0 }' | sed "$prog" > "$got"
  if [[ "${GOLDEN_UPDATE:-}" == 1 ]]; then
    cp "$got" "$want"
  elif ! diff -u "$want" "$got" > "$T/screen.diff"; then
    fail "the screen differs from tests/golden/screen-$case (-golden, +screen):"$'\n'"$(sed 's/^/      | /' "$T/screen.diff")"
  fi
}

# screen_no: a TTY_FEED for the screen tests. It waits for the question
# of module jira (the consent or the update), and answers no.
screen_no() {
  tty_wait "allow (the update of )?module 'jira'\\? \\[" || return 0
  printf 'n\n'
}

# The consent screen of a start, in a subdir: the description, each kind
# of server and egress host, the secrets, the own secrets, two images and
# the code. The question has the choice "s".
test_mcp_git_screen_golden_consent() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local c
  git_remote jira mods/jira
  remote_manifest "$GIT_REMOTE/mods/jira" 'format = 1' 'description = "Jira – a tool"' \
    'egress = ["plain.example", ".atlassian.example", "10.1.2.3", "api.example:8443", "{URL.hostport}", ".{HOST}"]' \
    'own_secrets = ["own_a", "own_b"]' \
    '[settings.URL]' 'required = true' 'check = "url"' \
    '[settings.HOST]' 'check = "name"' \
    '[settings.SITES]' 'list = true' 'check = "name"' \
    '[secrets.tok]' 'help = "The token"' \
    '[secrets."pat_{item}"]' 'for_each = "SITES"' \
    '[images]' 'app = "docker.io/acme/jira:1"' 'db = "docker.io/library/postgres:16"' \
    '[[servers]]' 'url = "{URL.base}/mcp"' 'caller = true' \
    '[[servers]]' 'name = "{item}"' 'url = "https://{item}.example/mcp"' 'for_each = "SITES"'
  c="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  git_source jira 'url = "https://git.test/jira"' 'subdir = "mods/jira"'
  config "AB_MCP=jira"
  TTY_PRE="stty rows 200 cols 500; " TTY_FEED=screen_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  screen_check consent "${c:0:7}" "<C>"
}

# The consent screen of "Allow this module" in the state "no consent", in
# agentbox setup: a module with no code, the line "a yes replaces", and no
# choice "s".
test_mcp_git_screen_golden_no_consent() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d" c tree
  git_remote jira
  git -C "$GIT_REMOTE" rm -q mcp.sh
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira.example/mcp"'
  c="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  tree="$(git -C "$GIT_REMOTE" rev-parse HEAD:)"
  remote_install jira "$c"
  rm -f -- "$d/records/jira.$tree.consent"
  git_source jira 'url = "https://git.test/jira"'
  setup_run_tty "a $(setup_entry jira)\nn\nq\n"
  assert_rc 0
  screen_check no-consent "${c:0:7}" "<C>"
}

# update_screen_remote: the fake remote of the update screen tests. The
# installed version has no code; the update adds mcp.sh, a line with a
# carriage return, a tab, a long line, a server, an egress host, a secret
# and an image, and removes a server, an egress host and a secret. C1 and
# C2 are the two commits, V the installed version directory.
update_screen_remote() {
  local long
  printf -v long '%0450d' 0
  git_remote jira
  mv "$GIT_REMOTE/mcp.sh" "$T/mcp.sh"
  remote_manifest "$GIT_REMOTE" 'format = 1' 'egress = ["old.example"]' '[secrets.old]' \
    '[[servers]]' 'url = "https://jira.example/mcp"'
  C1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  mv "$T/mcp.sh" "$GIT_REMOTE/mcp.sh"
  printf '%s\r\n' 'format = 1' > "$GIT_REMOTE/module.toml"
  printf '%s\n' $'# a note\twith a tab' "# long ${long}END" 'egress = [".atlassian.example", "{URL.hostport}"]' \
    '[settings.URL]' 'check = "url"' '[secrets.tok]' \
    '[images]' 'app = "docker.io/acme/jira:1"' '[[servers]]' 'url = "https://jira2.example/mcp"' \
    '[[servers]]' 'name = "long"' "url = \"https://long.example/${long}\"" >> "$GIT_REMOTE/module.toml"
  remote_commit "$GIT_REMOTE"
  C2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  remote_install jira "$C1"
  V="$GIT_VDIR"
  git_source jira 'url = "https://git.test/jira"' "ref = \"$C2\""
  config "AB_MCP=jira"
  secrets git_jira_old git_jira_tok
}

# The update screen at a start, directly, through the pager (a stub of
# less), with a less that cannot start, and in "Allow the update" of
# agentbox setup: the same bytes.
test_mcp_git_screen_golden_update() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  update_screen_remote
  TTY_PRE="stty rows 200 cols 500; " TTY_FEED=screen_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  screen_check update "$V" "<V>" "${C1:0:7}" "<C1>" "${C2:0:7}" "<C2>"
  printf '%s\n' '#!/bin/sh' "echo \"\$*\" > '$T/less-args'" 'exec cat' > "$T/bin/less"
  chmod +x "$T/bin/less"
  TTY_PRE="stty rows 60 cols 40; " TTY_FEED=screen_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  [[ -e "$T/less-args" ]] || fail "no pager"
  screen_check update "$V" "<V>" "${C1:0:7}" "<C1>" "${C2:0:7}" "<C2>"
  # A less that cannot start (its interpreter does not exist): the text
  # goes directly to the terminal.
  printf '%s\n' '#!/nonexistent/sh' > "$T/bin/less"
  chmod +x "$T/bin/less"
  TTY_PRE="stty rows 60 cols 40; " TTY_FEED=screen_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  screen_check update "$V" "<V>" "${C1:0:7}" "<C1>" "${C2:0:7}" "<C2>"
  rm -f -- "$T/bin/less"
  setup_run_tty "a $(setup_entry jira)\nn\nq\n"
  assert_rc 0
  screen_check update "$V" "<V>" "${C1:0:7}" "<C1>" "${C2:0:7}" "<C2>"
}

# The update screen when the manifest of the installed version cannot be
# read: each item of the update shows as added, and a line says why. The
# update removes the code.
test_mcp_git_screen_golden_update_unread() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local c1 c2 v
  git_remote jira
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  git -C "$GIT_REMOTE" rm -q mcp.sh
  remote_manifest "$GIT_REMOTE" 'format = 1' 'egress = ["new.example"]' '[[servers]]' 'url = "https://jira.example/mcp"'
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  remote_install jira "$c1"
  v="$GIT_VDIR"
  ln -s module.toml "$v/link"
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c2\""
  config "AB_MCP=jira"
  TTY_PRE="stty rows 200 cols 500; " TTY_FEED=screen_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  screen_check update-unread "$v" "<V>" "${c1:0:7}" "<C1>" "${c2:0:7}" "<C2>"
}

# The update screen when module.toml does not change: only mcp.sh does.
test_mcp_git_screen_golden_update_same() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local c1 c2 v
  git_remote jira
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  echo "# changed" >> "$GIT_REMOTE/mcp.sh"
  remote_commit "$GIT_REMOTE"
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  remote_install jira "$c1"
  v="$GIT_VDIR"
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c2\""
  config "AB_MCP=jira"
  TTY_PRE="stty rows 200 cols 500; " TTY_FEED=screen_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  screen_check update-same "$v" "<V>" "${c1:0:7}" "<C1>" "${c2:0:7}" "<C2>"
}

# The pager shows the update screen only when the screen needs more rows
# than the terminal has. Each line needs one row for each full or part
# width of the terminal, by its characters (not bytes). The screen needs
# 2 more rows: the question and the line after it.
test_mcp_git_screen_pager_rows() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local c1 c2 x need=2 cols=150 e
  git_remote jira
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  # 100 characters of 2 bytes: one row of 150 columns by the characters,
  # but two rows by the bytes.
  printf -v e '%100s' ''
  printf '%s\n' 'format = 1' "# ${e// /é}" '[[servers]]' 'url = "https://jira.example/mcp"' > "$GIT_REMOTE/module.toml"
  remote_commit "$GIT_REMOTE"
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  remote_install jira "$c1"
  git_source jira 'url = "https://git.test/jira"' "ref = \"$c2\""
  config "AB_MCP=jira"
  TTY_PRE="stty rows 200 cols $cols; " TTY_FEED=screen_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  # The rows of the lines of the pager: from the first line of the screen
  # to the line "a yes replaces".
  while IFS= read -r x; do
    x="$(LC_ALL=C.UTF-8 bash -c 'printf %s "${#1}"' - "$x")"
    (( need += x > cols ? (x + cols - 1) / cols : 1 ))
  done < <(tr -d '\r' < "$T/out" | sed -n '/asks for your consent/,/a yes replaces/p')
  assert_out "^    \\+# (é){100}[[:cntrl:]]?$"
  printf '%s\n' '#!/bin/sh' "echo \"\$*\" > '$T/less-args'" 'exec cat' > "$T/bin/less"
  chmod +x "$T/bin/less"
  TTY_PRE="stty rows $need cols $cols; " TTY_FEED=screen_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "asks for your consent"
  [[ ! -e "$T/less-args" ]] || fail "the pager ran on $need rows for a screen of $need rows"
  TTY_PRE="stty rows $(( need - 1 )) cols $cols; " TTY_FEED=screen_no tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  [[ -e "$T/less-args" ]] || fail "no pager on $(( need - 1 )) rows for a screen of $need rows"
}

# git_log_wrap: a git in $T/bin that writes each call into $T/git-calls,
# then runs the real git.
git_log_wrap() {
  printf '%s\n' '#!/usr/bin/env bash' "printf '%s\\n' \"\$*\" >> '$T/git-calls'" \
    "exec '$(command -v git)' \"\$@\"" > "$T/bin/git"
  chmod +x "$T/bin/git"
}

# The update check of a module from git at the start (spec "Updates"):
#   - it runs only for an https:// URL with no ref, with AB_CHECK_UPDATES
#     on, and not at agentbox login;
#   - it clones with --filter=blob:none, with the checks of the objects;
#   - the stamp delays the next check (AB_UPDATE_EVERY); AB_UPGRADE=1
#     ignores the stamp, but not AB_CHECK_UPDATES=0;
#   - the same tree records the new commit, and asks nothing;
#   - a new tree gives a pending version with a full clone of that commit,
#     and with no terminal a warning only;
#   - a newer version replaces the waiting one, and a failure keeps it.
# check-updates.sh --if-due does not touch the modules from git.
test_mcp_git_update_check() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" stamp c1 t1 c2 c3 t3 c4 t4
  stamp="$(cache modules-git-checked/jira)"
  git_remote jira
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t1="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  remote_install jira "$c1"
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  printf '%s\n' '#!/bin/sh' "echo \"\$*\" >> '$T/cu-args'" > "$AB/check-updates.sh"
  git_log_wrap
  # AB_CHECK_UPDATES=0 (ab_run): no check.
  ab_run --
  assert_rc 0
  assert_no_out "looks for a new version|git clone"
  [[ ! -e "$stamp" ]] || fail "a stamp with AB_CHECK_UPDATES=0"
  # agentbox login: no check.
  ab_run AB_LOGIN=1 AB_CHECK_UPDATES=1 --
  assert_no_out "looks for a new version|git clone"
  [[ ! -e "$stamp" ]] || fail "a stamp after agentbox login"
  # The check: the same commit, no message, no pending version. The
  # check-updates.sh of the start keeps its place.
  : > "$T/git-calls"
  ab_run AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_out "^agentbox: MCP module 'jira': agentbox looks for a new version at https://git\\.test/jira$"
  assert_no_out "git clone|has the files of the installed version|waits for your consent"
  [[ -e "$stamp" ]] || fail "no stamp after the check"
  [[ ! -e "$d/records/jira.pending" ]] || fail "a pending version after the check of the same commit"
  assert_eq "$(cat "$T/cu-args" 2>/dev/null)" "--if-due" "the call of check-updates.sh"
  grep -q -- '-c transfer.fsckObjects=true -c fetch.fsckObjects=true .*clone --bare --quiet --template= --depth=1 --filter=blob:none -- https://git.test/jira ' "$T/git-calls" \
    || fail "the clone of the check: $(grep clone "$T/git-calls")"
  # A new commit with the same tree: the stamp delays the check.
  git -C "$GIT_REMOTE" -c user.name=t -c user.email=t@t commit -q --allow-empty -m same
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  ab_run AB_CHECK_UPDATES=1 --
  assert_no_out "looks for a new version"
  # An older stamp, but within AB_UPDATE_EVERY: no check.
  touch -d '-2 hours' "$stamp"
  ab_run AB_CHECK_UPDATES=1 AB_UPDATE_EVERY=10800 --
  assert_no_out "looks for a new version"
  # AB_UPGRADE=1 ignores the stamp, but not AB_CHECK_UPDATES=0.
  ab_run AB_UPGRADE=1 --
  assert_rc 0
  assert_no_out "looks for a new version"
  # The stamp is older than the interval: the check. The same tree
  # records the new commit and asks nothing.
  ab_run AB_CHECK_UPDATES=1 AB_UPDATE_EVERY=3600 --
  assert_rc 0
  assert_out "looks for a new version"
  assert_out "agentbox: MCP module 'jira': commit ${c2:0:7} has the files of the installed version; agentbox records it and asks nothing"
  assert_no_out "git clone"
  git_record_is "$d/records/jira.$t1.install" "URL=https://git.test/jira" "REF=" "SUBDIR=" "COMMIT=$c2" "TREE=$t1"
  git_record_is "$d/records/jira.$t1.consent" "MODULE=jira" "URL=https://git.test/jira" "SUBDIR=" "TREE=$t1" "COMMIT=$c2"
  # A stamp in the future: the check runs.
  touch -d '+2 days' "$stamp"
  ab_run AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_out "looks for a new version"
  (( $(stat -c %Y "$stamp") <= $(date +%s) )) || fail "the stamp stays in the future"
  # A new tree, with AB_UPGRADE=1 and a new stamp: a pending version from a
  # full clone of that commit. With no terminal, a warning only.
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira3.example/mcp"'
  c3="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t3="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  touch "$stamp"
  : > "$T/git-calls"
  ab_run AB_UPGRADE=1 AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_out "agentbox: MCP module 'jira': commit ${c3:0:7} is a new version"
  assert_eq "$(grep -c 'git clone https://git\.test/jira' "$T/out")" 1 "the full clones"
  assert_eq "$(grep -c -- ' clone --bare' "$T/git-calls")" 2 "the clones"
  assert_eq "$(grep -c -- ' clone --bare .*--depth=1 --filter=blob:none' "$T/git-calls")" 1 "the clones with no file contents"
  assert_out "warning: an update of MCP module 'jira' waits for your consent: run agentbox setup to read it and allow it; this session uses the installed version"
  git_record_is "$d/records/jira.pending" "URL=https://git.test/jira" "REF=" "SUBDIR=" "COMMIT=$c3" "TREE=$t3"
  assert_file_has "$d/pending/jira/module.toml" 'jira3\.example'
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t1" "the link with a waiting update"
  assert_file_has "$(cache mcp-claude.json)" 'https://jira\.example/mcp'
  # Within the interval: no check, and the update still waits.
  ab_run AB_CHECK_UPDATES=1 --
  assert_no_out "looks for a new version|git clone"
  assert_out "an update of MCP module 'jira' waits for your consent"
  # A newer version replaces the waiting one.
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira4.example/mcp"'
  c4="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t4="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  touch -d '-7 hours' "$stamp"
  ab_run AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_out "commit ${c4:0:7} is a new version"
  git_record_is "$d/records/jira.pending" "URL=https://git.test/jira" "REF=" "SUBDIR=" "COMMIT=$c4" "TREE=$t4"
  assert_file_has "$d/pending/jira/module.toml" 'jira4\.example'
  # No network: a warning, the stamp, and the update still waits.
  mv "$GIT_REMOTE" "$T/away"
  touch -d '-7 hours' "$stamp"
  ab_run AB_CHECK_UPDATES=1 --
  mv "$T/away" "$GIT_REMOTE"
  assert_rc 0
  assert_out "git cannot clone https://git\\.test/jira.*: module 'jira' stays as it is"
  assert_out "an update of MCP module 'jira' waits for your consent"
  (( $(date +%s) - $(stat -c %Y "$stamp") < 600 )) || fail "no new stamp after a failed check"
  git_record_is "$d/records/jira.pending" "URL=https://git.test/jira" "REF=" "SUBDIR=" "COMMIT=$c4" "TREE=$t4"
  # The remote goes back to the installed tree: the pending version goes.
  git -C "$GIT_REMOTE" -c user.name=t -c user.email=t@t revert --no-edit HEAD HEAD~1 >/dev/null 2>&1
  touch -d '-7 hours' "$stamp"
  ab_run AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_out "has the files of the installed version"
  assert_no_out "waits for your consent"
  [[ ! -e "$d/records/jira.pending" && ! -e "$d/pending/jira" ]] || fail "the pending version stays"
  # A ref, or another URL than https://: no check.
  sed -i 's/^REF=$/REF=main/' "$d/records/jira.$t1.install"
  git_source jira 'url = "https://git.test/jira"' 'ref = "main"'
  touch -d '-7 hours' "$stamp"
  ab_run AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_no_out "looks for a new version|git clone|source file changed"
  sed -i 's/^REF=main$/REF=/; s|^URL=.*|URL=ssh://git.test/jira|' "$d/records/jira.$t1.install"
  sed -i 's|^URL=.*|URL=ssh://git.test/jira|' "$d/records/jira.$t1.consent"
  git_source jira 'url = "ssh://git.test/jira"'
  ab_run AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_no_out "looks for a new version|git clone|source file changed"
  # check-updates.sh --if-due does not touch the modules from git.
  cp "$ROOT/check-updates.sh" "$AB/check-updates.sh"
  git_source jira 'url = "https://git.test/jira"'
  sed -i 's|^URL=.*|URL=https://git.test/jira|' "$d/records/jira.$t1.install" "$d/records/jira.$t1.consent"
  rm -f -- "$stamp"
  printf '%s\n' '#!/bin/sh' 'exit 7' > "$T/bin/curl"
  chmod +x "$T/bin/curl"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      bash "$AB/check-updates.sh" --if-due > "$T/out" 2>&1 < /dev/null
  assert_no_out "jira"
  [[ ! -e "$stamp" ]] || fail "check-updates.sh --if-due checked the module"
}

# The update check runs only for a module with an installed version: a
# module that is not installed or not allowed yet gets no check and no
# stamp. A signal during the check stops the start, and leaves no stamp.
test_mcp_git_update_check_rules() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" stamp real pid i
  stamp="$(cache modules-git-checked/jira)"
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  printf '%s\n' '#!/bin/sh' > "$AB/check-updates.sh"
  # Not installed: the first fetch, not the check.
  ab_run AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_out "git clone https://git\\.test/jira"
  assert_no_out "looks for a new version"
  # Not allowed yet: no check.
  ab_run AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_out "it is not allowed yet"
  assert_no_out "looks for a new version|git clone|an update of MCP module"
  [[ ! -e "$stamp" ]] || fail "a stamp for a module that is not installed"
  # Installed: a signal during the clone of the check.
  rm -rf -- "$CFG/mcp.git" "$d"
  remote_install jira "$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  real="$(command -v git)"
  printf '%s\n' '#!/bin/bash' \
    'case " $* " in' \
    "  *' --filter=blob:none '*) touch '$T/in-clone'; sleep 30 & wait; exit 1 ;;" \
    'esac' \
    "exec '$real' \"\$@\"" > "$T/bin/git"
  chmod +x "$T/bin/git"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=1 \
    bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 < /dev/null &
  pid=$!
  for i in $(seq 100); do [[ -e "$T/in-clone" ]] && break; sleep 0.1; done
  [[ -e "$T/in-clone" ]] || fail "the check did not start its clone"
  kill -TERM "$pid"
  RC=0
  wait "$pid" || RC=$?
  assert_rc 143
  assert_out "agentbox: stopped"
  [[ ! -e "$stamp" ]] || fail "a stamp after a signal during the check"
  [[ -z "$(ls -A "$d/tmp" 2>/dev/null)" ]] || fail "tmp/ after the signal: $(ls -A "$d/tmp")"
}

# An invalid AB_UPDATE_EVERY stops the start before the sync of the
# modules from git.
test_mcp_git_update_check_every() {
  setup "${FUNCNAME[0]}"
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  ab_run AB_UPDATE_EVERY='1+1' AB_CHECK_UPDATES=1 --
  assert_rc 2
  assert_out "AB_UPDATE_EVERY must be a number of seconds, got '1\\+1'"
  assert_no_out "git clone|looks for a new version"
}

# At a terminal, the update check shows the update screen. A no sets the
# stamp: the next start does not fetch, and shows the screen again.
test_mcp_git_update_check_screen() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" stamp c1 c2 t2
  stamp="$(cache modules-git-checked/jira)"
  git_remote jira
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  remote_install jira "$c1"
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira2.example/mcp"'
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t2="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  printf '%s\n' '#!/bin/sh' > "$AB/check-updates.sh"
  consent_feed() {
    tty_wait "allow the update of module 'jira'\\? \\[y/N/s\\]" || return 0
    printf 'n\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_out "commit ${c2:0:7} is a new version"
  assert_out "agentbox: an update of MCP module 'jira' from git asks for your consent\\."
  assert_out "^    \\+url = \"https://jira2\\.example/mcp\""
  assert_out "the update of MCP module 'jira' waits for your consent: run agentbox setup to allow it; the installed version stays in use"
  [[ -e "$stamp" ]] || fail "no stamp after a no"
  git_record_is "$d/records/jira.pending" "URL=https://git.test/jira" "REF=" "SUBDIR=" "COMMIT=$c2" "TREE=$t2"
  # The next start: no fetch, the screen again. A yes installs the update.
  consent_feed() {
    tty_wait "allow the update of module 'jira'\\? \\[y/N/s\\]" || return 0
    printf 'y\n'
  }
  TTY_FEED=consent_feed tty_run '' AB_WARNINGS_ASK=0 AB_CHECK_UPDATES=1 --
  assert_rc 0
  assert_no_out "looks for a new version|git clone"
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit ${c2:0:7}\\) is installed"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t2" "the link after the yes"
}

# A TOML file that agentbox cannot read: the reason names the file, with
# no message of bash. A source file and a manifest: the Go reader of the
# manifests gives the code unreadable.
test_mcp_unreadable_toml_files() {
  setup "${FUNCNAME[0]}"
  git_source jira 'url = "https://git.example/jira.git"'
  manifest_module tool 'format = 1' '[[servers]]' 'name = "tool"' 'url = "https://tool.example/mcp"'
  chmod 000 "$CFG/mcp-modules.local.d/jira.toml" "$CFG/mcp.local/tool/module.toml"
  if [[ -r "$CFG/mcp.local/tool/module.toml" ]]; then
    chmod 644 "$CFG/mcp-modules.local.d/jira.toml" "$CFG/mcp.local/tool/module.toml"
    skip "the tests run as root: mode 000 does not stop a read"; return 0
  fi
  config "AB_MCP=jira tool"
  ab_run --
  chmod 644 "$CFG/mcp-modules.local.d/jira.toml" "$CFG/mcp.local/tool/module.toml"
  assert_rc 0
  assert_out "MCP module 'jira' left out of this session: cannot read $CFG/mcp-modules\.local\.d/jira\.toml$"
  assert_out "MCP module 'tool' left out of this session: $CFG/mcp\.local/tool/module\.toml: agentbox cannot read this file \\(unreadable\\)$"
  assert_no_out "Permission denied|line [0-9]+:"
}

# G23: a source file with the name of a shared module or of a module in
# mcp.local/. The start leaves out both modules with one warning, also when
# the source is bad. Both owner keys go into MCP_SKIPPED: the sidecars and
# the host services of both stay.
test_mcp_git_name_clash() {
  setup "${FUNCNAME[0]}"
  local src="$CFG/mcp-modules.local.d"
  config "AB_MCP=github"
  secrets github_pat
  ab_run --
  assert_rc 0
  run_line ab-mcp-github-srv >/dev/null || fail "github's server not started"
  # A container of the module from git (as a later version marks it).
  printf 'ab-mcp-github-x docker.io/x/x:1\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-github-x agentbox.module=git:github\n' >> "$STUB_DIR/labels"
  git_source github 'url = "https://git.example/acme/github.git"'
  ab_run --
  assert_rc 0
  assert_file_lacks "$(cache mcp-claude.json)" '"github"'
  assert_out "MCP modules 'github' \\(from git, https://git\\.example/acme/github\\.git\\) and 'github' \\(shared\\) left out of this session: they have one name; rename $src/github\\.toml$"
  assert_eq "$(grep -c "MCP module.* left out of this session" "$T/out")" 1 "the warnings"
  grep -E '^podman (rm|stop)' "$STUB_DIR/calls" && fail "a container removed or stopped"
  assert_eq "$(started)" "ab-egress ab-mcp-github ab-mcp-github-srv ab-mcp-github-x" "the containers"
  # A bad source: the clash, and the reason in a second warning.
  git_source github 'url = "file:///srv/github.git"'
  ab_run --
  assert_rc 0
  assert_file_lacks "$(cache mcp-claude.json)" '"github"'
  assert_out "MCP modules 'github' \\(from git, file:///srv/github\\.git\\) and 'github' \\(shared\\) left out of this session: they have one name"
  assert_out "MCP module 'github' left out of this session: $src/github\\.toml:1: url: 'file:///srv/github\\.git' is not a URL"
  grep -E '^podman (rm|stop)' "$STUB_DIR/calls" && fail "a container removed or stopped (bad source)"
  # A module in mcp.local/ with a sidecar and a host service.
  rm -f -- "$src/github.toml"
  manifest_module tool 'format = 1' '[[servers]]' 'name = "tool"' 'url = "http://ab-mcp-tool:8080/mcp"'
  printf '%s\n' 'mcp_start() { start_sidecar ab-mcp-tool docker.io/library/nginx:alpine; start_host_unit agentbox-mcp-tool -- /bin/true; }' \
    > "$CFG/mcp.local/tool/mcp.sh"
  : > "$CFG/config.toml"; config "AB_MCP=tool"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  run_line ab-mcp-tool >/dev/null || fail "tool's sidecar not started"
  git_source tool 'url = "git@git.example:acme/tool.git"'
  ab_run --
  assert_rc 0
  assert_file_lacks "$(cache mcp-claude.json)" '"tool"'
  assert_out "MCP modules 'tool' \\(from git, git@git\\.example:acme/tool\\.git\\) and 'tool' \\(yours\\) left out of this session: they have one name; rename $src/tool\\.toml$"
  assert_eq "$(grep -c "MCP module.* left out of this session" "$T/out")" 1 "the warnings"
  grep -E '^podman (rm|stop)' "$STUB_DIR/calls" && fail "tool's sidecar removed or stopped"
  [[ " $(started) " == *" ab-mcp-tool "* ]] || fail "tool's sidecar stopped"
  grep -q 'stop agentbox-mcp-tool' "$STUB_DIR/calls" && fail "tool's host service stopped"
  grep -q '^agentbox-mcp-tool.service agentbox host service of tool ' "$STUB_DIR/units" || fail "tool's unit lost: $(cat "$STUB_DIR/units")"
  # Without the source file, tool starts again.
  rm -f -- "$src/tool.toml"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  grep -q '"tool"' "$(cache mcp-claude.json)" || fail "tool left out"
}

# A module from git with a valid consent: the start uses it with the git
# rules (the full names of its settings, secrets and servers). Its code
# gets MCP_NAME. Its sidecar has the owner key git:<name>, and its cache
# index is in modules/git/. With a pending version ("update waits"), the
# start uses the installed version. With no source file ("removed"), the
# start leaves it out, and its sidecar stays. Such a module does not go to
# MCP_UNKNOWN.
test_mcp_git_module_starts() {
  setup "${FUNCNAME[0]}"
  git_module jira 'format = 1' '[settings.URL]' 'required = true' 'check = "url"' '[secrets.tok]' \
    '[[servers]]' 'url = "http://ab-mcp-{module}:8080/mcp"' 'caller = true' \
    '[[servers]]' 'name = "docs"' 'url = "{URL.base}/mcp"'
  printf '%s\n' 'mcp_start() { start_sidecar "ab-mcp-$MCP_NAME" -e "U=${MCP_VALUE[URL]}" docker.io/library/nginx:alpine; }' > "$GIT_VDIR/mcp.sh"
  config "AB_MCP=jira" "GITMOD_JIRA__URL=https://jira.example"
  secrets git_jira_tok
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session|unknown key"
  assert_file_has "$(cache mcp-claude.json)" '"jira": \{ "type": "http", "url": "http://ab-mcp-jira:8080/mcp", "headers": \{ "Authorization": "Bearer \$\{AB_MCP_TOKEN_JIRA\}" \} \}'
  assert_file_has "$(cache mcp-claude.json)" '"jira-docs": \{ "type": "http", "url": "https://jira\.example/mcp" \}'
  session_args | grep -qx 'git_jira_mcp_caller,type=env,target=AB_MCP_TOKEN_JIRA' || fail "the caller token: $(session_args | grep -A1 -- --secret)"
  run_line ab-mcp-jira | grep -q -- '--label agentbox.module=git:jira -e U=https://jira.example ' || fail "the sidecar: $(run_line ab-mcp-jira)"
  [[ -f "$(cache modules/git/jira)" ]] || fail "no cache index in modules/git/"
  [[ -e "$(cache modules/jira)" ]] && fail "a cache index in modules/"
  assert_eq "$(index_of git/jira | cut -d'|' -f7-8)" "secrets|git_jira_tok" "the secrets in the index"
  # Update waits: the installed version is used.
  git_pending jira
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  grep -q '"jira-docs"' "$(cache mcp-claude.json)" || fail "the installed version not used"
  assert_file_lacks "$(cache mcp-claude.json)" 'pending\.example'
  # Removed: the start removes what it runs, its files and its records
  # (test_mcp_git_removal). Its secrets and its cache index stay.
  rm -f -- "$CFG/mcp-modules.local.d/jira.toml"
  ab_run --
  assert_rc 0
  assert_out "^agentbox: warning: MCP module 'jira' \\(from git, https://git\\.test/jira, commit 89abcde\\) is removed: its source file $CFG/mcp-modules\\.local\\.d/jira\\.toml is gone\\. Remove it from AB_MCP\\. Its secrets stay: podman secret rm git_jira_mcp_caller git_jira_tok\\. Its settings stay in config\\.toml: GITMOD_JIRA__\\*$"
  assert_eq "$(grep -c "MCP module 'jira'" "$T/out")" 1 "the warnings about jira"
  assert_no_out "Sidecars of it that run stay"
  grep -qx 'podman rm -f -v ab-mcp-jira' "$STUB_DIR/calls" || fail "the sidecar of jira kept"
  grep -q '"jira' "$(cache mcp-claude.json)" && fail "jira still in the agents' MCP config"
  [[ -e "$CFG/mcp.git/jira" || -L "$CFG/mcp.git/jira" ]] && fail "the link kept"
  assert_eq "$(ls -A "$CFG/mcp.git.d/versions" "$CFG/mcp.git.d/records" 2>&1 | grep -v ':$' | sed '/^$/d')" "" "the versions and the records"
  [[ -e "$CFG/mcp.git.d/pending/jira" ]] && fail "the pending directory kept"
  [[ -f "$(cache modules/git/jira)" ]] || fail "the cache index removed"
  assert_eq "$(grep -c '^git_jira_' "$STUB_DIR/secrets")" 2 "the secrets of jira"
  # The next start: jira is a module that this version does not have.
  ab_run --
  assert_skipped jira
  assert_out "MCP module 'jira' left out of this session: this agentbox has no such module"
  assert_no_out "is removed"
  return 0
}

# A module from git with no valid consent runs no code. The start removes
# what it runs first (story 27), and leaves it out with a message that
# names agentbox setup. agentbox login removes nothing. Each part of the
# test of a valid consent counts. Also "not allowed yet": a pending
# version and no link.
test_mcp_git_no_consent() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" rec="$CFG/mcp.git.d/records/jira.$GIT_TREE" case
  git_module jira 'format = 1' '[[servers]]' 'url = "http://ab-mcp-{module}:8080/mcp"'
  printf '%s\n' "touch '$T/ran.top'" "mcp_check() { touch '$T/ran.check'; }" \
    "mcp_start() { touch '$T/ran.start'; start_sidecar ab-mcp-jira docker.io/library/nginx:alpine; }" > "$GIT_VDIR/mcp.sh"
  config "AB_MCP=jira"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  run_line ab-mcp-jira | grep -q -- '--label agentbox.module=git:jira ' || fail "the sidecar: $(run_line ab-mcp-jira)"
  rm -f -- "$T"/ran.*
  # A removed consent record: agentbox login removes nothing. It does not
  # take the use lock.
  rm -f -- "$rec.consent"
  cp "$T/bin/podman" "$T/podman.orig"
  sed -i "2i if [ \"\${AB_LOGIN:-}\" = 1 ]; then if flock -n '$d/use.lock' true; then echo free; else echo held; fi >> '$T/login-lock'; fi" "$T/bin/podman"
  ab_run AB_LOGIN=1 --
  cp "$T/podman.orig" "$T/bin/podman"
  [[ -s "$T/login-lock" ]] || fail "no podman call at agentbox login"
  grep -q held "$T/login-lock" && fail "agentbox login holds the use lock"
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit 89abcde\\) left out of this session: it is not allowed yet; run agentbox setup to read it and allow it$"
  grep -E '^podman (rm|stop)' "$STUB_DIR/calls" && fail "agentbox login removed a container"
  [[ " $(started) " == *" ab-mcp-jira "* ]] || fail "agentbox login stopped the sidecar"
  # The start removes the sidecar at once, before the cleanup at its end:
  # also a start that stops after mcp_init removes it.
  ab_run AB_AGENT=x --
  assert_rc 2
  grep -qx 'podman rm -f -v ab-mcp-jira' "$STUB_DIR/calls" || fail "the sidecar of jira kept by a start that stops"
  printf 'ab-mcp-jira docker.io/library/nginx:alpine\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-jira agentbox.module=git:jira\n' >> "$STUB_DIR/labels"
  ab_run --
  assert_skipped jira
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit 89abcde\\) left out of this session: it is not allowed yet; run agentbox setup to read it and allow it$"
  assert_no_out "Sidecars of it that run stay"
  grep -qx 'podman rm -f -v ab-mcp-jira' "$STUB_DIR/calls" || fail "the sidecar of jira kept"
  compgen -G "$T/ran.*" >/dev/null && fail "code of the module ran: $(ls "$T"/ran.*)"
  # Each other part of the test.
  for case in link-text link-target record-install record-install-empty module tree url subdir directory \
              version-link record-link tree-form bad-source; do
    rm -rf -- "$CFG/mcp.git" "$d"
    git_module jira 'format = 1' '[[servers]]' 'url = "http://ab-mcp-{module}:8080/mcp"'
    printf '%s\n' "touch '$T/ran.top'" "mcp_check() { touch '$T/ran.check'; }" > "$GIT_VDIR/mcp.sh"
    case "$case" in
      link-text) ln -sfn "$GIT_VDIR" "$CFG/mcp.git/jira" ;;
      link-target) ln -sfn "../mcp.git.d/versions/jira.${GIT_TREE//0/1}" "$CFG/mcp.git/jira" ;;
      record-install) rm -f -- "$rec.install" ;;
      module) sed -i 's/^MODULE=.*/MODULE=other/' "$rec.consent" ;;
      tree) sed -i "s/^TREE=.*/TREE=${GIT_TREE//0/1}/" "$rec.consent" ;;
      url) sed -i 's|^URL=.*|URL=https://git.test/other|' "$rec.consent" ;;
      subdir) sed -i 's|^SUBDIR=.*|SUBDIR=mcp|' "$rec.consent" ;;
      directory) rm -f -- "$CFG/mcp.git/jira"; cp -R "$GIT_VDIR" "$CFG/mcp.git/jira" ;;
      # No install record, and a consent record with an empty URL and
      # SUBDIR: the install record is not optional.
      record-install-empty) rm -f -- "$rec.install"; sed -i 's|^URL=.*|URL=|' "$rec.consent" ;;
      # The version directory is a link to a copy.
      version-link) mv -- "$GIT_VDIR" "$d/versions/copy"; ln -s copy "$GIT_VDIR" ;;
      # The consent record is a link to a good record.
      record-link) mv -- "$rec.consent" "$d/good"; ln -s ../good "$rec.consent" ;;
      # A tree id that is not 40 hex digits.
      tree-form)
        rm -rf -- "$CFG/mcp.git" "$d"
        git_version "$CFG" jira https://git.test/jira "${GIT_TREE:0:39}."
        printf '%s\n' 'format = 1' '[[servers]]' 'url = "http://ab-mcp-{module}:8080/mcp"' > "$GIT_VDIR/module.toml"
        printf '%s\n' "touch '$T/ran.top'" "mcp_check() { touch '$T/ran.check'; }" > "$GIT_VDIR/mcp.sh" ;;
      # A bad source with a link and no consent: what it runs goes too.
      bad-source)
        rm -f -- "$rec.consent"
        git_source jira 'url = "file:///srv/jira.git"'
        printf 'ab-mcp-jira docker.io/x/x:1\n' >> "$STUB_DIR/running"
        printf 'ab-mcp-jira agentbox.module=git:jira\n' >> "$STUB_DIR/labels" ;;
    esac
    ab_run --
    assert_skipped jira
    if [[ "$case" == bad-source ]]; then
      assert_out "MCP module 'jira' left out of this session: .*jira\\.toml:1: url: 'file:///srv/jira\\.git' is not a URL"
      grep -qx 'podman rm -f -v ab-mcp-jira' "$STUB_DIR/calls" || fail "bad-source: the sidecar of jira kept"
    else
      assert_out "MCP module 'jira' \\(from git(, [^)]*)?\\) left out of this session: it is not allowed yet; run agentbox setup"
    fi
    compgen -G "$T/ran.*" >/dev/null && fail "$case: code of the module ran: $(ls "$T"/ran.*)"
  done
  # Not allowed yet: no link, and a pending version.
  rm -rf -- "$CFG/mcp.git" "$d"
  git_source jira 'url = "https://git.test/jira"'
  git_pending jira
  ab_run --
  assert_skipped jira
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira\\) left out of this session: it is not allowed yet; run agentbox setup to read it and allow it$"
  assert_no_out "Sidecars of it that run stay"
  return 0
}

# The state "removed" with a module of yours of the same name. At agentbox
# login, both are left out with one warning, and nothing goes. A start
# removes the module from git and its container. The sidecar of the module
# of yours stays, and the start uses that module again.
test_mcp_git_removed_keeps_other() {
  setup "${FUNCNAME[0]}"
  manifest_module tool 'format = 1' '[[servers]]' 'name = "tool"' 'url = "http://ab-mcp-tool:8080/mcp"'
  printf '%s\n' 'mcp_start() { start_sidecar ab-mcp-tool docker.io/library/nginx:alpine; }' > "$CFG/mcp.local/tool/mcp.sh"
  config "AB_MCP=tool"
  ab_run --
  assert_rc 0
  run_line ab-mcp-tool >/dev/null || fail "the sidecar of tool not started"
  # The files of a module from git tool, and no source file.
  git_version "$CFG" tool https://git.test/tool
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://tool.example/mcp"' > "$GIT_VDIR/module.toml"
  printf 'ab-mcp-tool-x docker.io/x/x:1\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-tool-x agentbox.module=git:tool\n' >> "$STUB_DIR/labels"
  ab_run AB_LOGIN=1 --
  assert_out "MCP modules 'tool' \\(from git, https://git\\.test/tool, commit 89abcde\\) and 'tool' \\(yours\\) left out of this session: they have one name\\. The source file $CFG/mcp-modules\\.local\\.d/tool\\.toml of the module from git is gone, and a later start removes the module from git$"
  assert_eq "$(grep -c "MCP module.* left out of this session" "$T/out")" 1 "the warnings"
  grep -E '^podman (rm|stop)' "$STUB_DIR/calls" && fail "agentbox login removed or stopped a container"
  [[ -L "$CFG/mcp.git/tool" ]] || fail "agentbox login removed the link"
  # A start: the module from git goes, with no "Remove it from AB_MCP".
  ab_run --
  assert_rc 0
  assert_out "MCP module 'tool' \\(from git, https://git\\.test/tool, commit 89abcde\\) is removed: its source file $CFG/mcp-modules\\.local\\.d/tool\\.toml is gone\\. Its settings stay in config\\.toml: GITMOD_TOOL__\\*$"
  assert_no_out "left out of this session|AB_MCP"
  grep -qx 'podman rm -f -v ab-mcp-tool-x' "$STUB_DIR/calls" || fail "the container of the module from git kept"
  grep -q 'podman rm -f -v ab-mcp-tool$' "$STUB_DIR/calls" && fail "the sidecar of the module of yours removed"
  [[ " $(started) " == *" ab-mcp-tool "* ]] || fail "the sidecar of tool stopped"
  assert_file_has "$(cache mcp-claude.json)" '"tool": \{ "type": "http", "url": "http://ab-mcp-tool:8080/mcp"'
  [[ -e "$CFG/mcp.git/tool" || -L "$CFG/mcp.git/tool" || -e "$GIT_VDIR" ]] && fail "the files of the module from git kept"
  return 0
}

# The removal at a start (design 9): the pending version, the skip record,
# the stamp, the records and the versions go. A start that holds the use
# lock keeps the version directory, and a later start removes it. Without
# the name in AB_MCP, the warning does not name AB_MCP. With no secrets on
# the host, it names none. A version directory alone goes with no warning.
test_mcp_git_removal() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d"
  git_module jira 'format = 1' '[secrets.tok]' '[[servers]]' 'url = "https://jira.example/mcp"'
  git_pending jira
  printf '%s\n' "MODULE=jira" "URL=https://git.test/jira" "SUBDIR=" "TREE=$GIT_TREE" "COMMIT=$GIT_COMMIT" > "$d/records/jira.skip"
  mkdir -p "$(cache modules-git-checked)"
  touch "$(cache modules-git-checked/jira)"
  rm -f -- "$CFG/mcp-modules.local.d/jira.toml"
  # agentbox login removes nothing.
  config "AB_MCP=jira"
  ab_run AB_LOGIN=1 --
  assert_out "warning: MCP module 'jira' \\(from git, https://git\\.test/jira, commit 89abcde\\) left out of this session: its source file $CFG/mcp-modules\\.local\\.d/jira\\.toml is gone; a later start removes it$"
  assert_no_out "is removed"
  [[ -d "$d/pending/jira" && -f "$d/records/jira.skip" && -L "$CFG/mcp.git/jira" ]] || fail "agentbox login removed files"
  # A start holds the use lock: the link, the version and its records stay.
  # mcp_init gives no second warning. No secret is on the host: the
  # warning names none.
  printf 'claude_oauth\n' > "$STUB_DIR/secrets"
  use_hold
  ab_run --
  use_free
  assert_rc 0
  assert_out "warning: MCP module 'jira' \\(from git, https://git\\.test/jira, commit 89abcde\\) is removed: its source file $CFG/mcp-modules\\.local\\.d/jira\\.toml is gone\\. Another start uses its files now: a later start removes them\\. Remove it from AB_MCP\\. Its settings stay in config\\.toml: GITMOD_JIRA__\\*$"
  assert_eq "$(grep -c "jira" "$T/out")" 1 "the warnings about jira"
  [[ -e "$d/pending/jira" || -e "$d/records/jira.pending" || -e "$d/records/jira.skip" ]] && fail "the pending version or the skip record kept"
  [[ -e "$(cache modules-git-checked/jira)" ]] && fail "the stamp kept"
  [[ -L "$CFG/mcp.git/jira" && -d "$GIT_VDIR" && -f "$d/records/jira.$GIT_TREE.install" ]] || fail "the files of a busy version removed"
  # A later start removes them. A secret of the manifest is on the host.
  secrets git_jira_tok git_jira_other
  ab_run --
  assert_rc 0
  assert_out "is removed: its source file $CFG/mcp-modules\\.local\\.d/jira\\.toml is gone\\. Remove it from AB_MCP\\. Its secrets stay: podman secret rm git_jira_tok\\. Its settings"
  assert_no_out "Another start|left out of this session"
  [[ -e "$CFG/mcp.git/jira" || -L "$CFG/mcp.git/jira" || -e "$GIT_VDIR" ]] && fail "the files kept"
  assert_eq "$(ls -A "$d/records")" "" "the records"
  # The cache index and the manifest give names: also the for_each names.
  git_version "$CFG" jira https://git.test/jira
  printf '%s\n' 'format = 1' '[secrets.only]' '[[servers]]' 'url = "https://jira.example/mcp"' > "$GIT_VDIR/module.toml"
  mkdir -p "$(cache modules/git)"
  printf '%s\0' index.format 1 secrets git_jira_tok secrets.for_each git_jira_team_a > "$(cache modules/git/jira)"
  secrets git_jira_team_a git_jira_only
  ab_run --
  assert_out "Its secrets stay: podman secret rm git_jira_only git_jira_team_a git_jira_tok\\."
  [[ -e "$CFG/mcp.git/jira" || -L "$CFG/mcp.git/jira" ]] && fail "the link kept"
  [[ -f "$(cache modules/git/jira)" ]] || fail "the cache index removed"
  # A skip record alone: it goes, with no warning.
  printf '%s\n' "MODULE=jira" > "$d/records/jira.skip"
  ab_run --
  assert_rc 0
  assert_no_out "is removed"
  [[ -e "$d/records/jira.skip" ]] && fail "the skip record kept"
  # A version directory alone: it goes, with no warning.
  mkdir -p "$d/versions/jira.$GIT_TREE"
  ab_run --
  assert_rc 0
  assert_no_out "is removed"
  [[ -e "$d/versions/jira.$GIT_TREE" ]] && fail "the version directory kept"
  # A manual run of check-updates.sh removes too. Podman lists no secret:
  # the warning names none, also when the cache index has names.
  git_version "$CFG" jira https://git.test/jira
  : > "$STUB_DIR/secrets"
  : > "$STUB_DIR/calls"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit 89abcde\\) is removed: its source file $CFG/mcp-modules\\.local\\.d/jira\\.toml is gone\\. Remove it from AB_MCP\\. Its settings stay"
  assert_no_out "Its secrets stay"
  [[ -L "$CFG/mcp.git/jira" ]] && fail "check-updates.sh kept the link"
  secrets claude_oauth
  # A dangling link mcp.git/jira: it goes, with the warning.
  mkdir -p "$CFG/mcp.git"
  ln -s ../mcp.git.d/versions/jira.gone "$CFG/mcp.git/jira"
  ab_run --
  assert_rc 0
  assert_out "MCP module 'jira' \\(from git\\) is removed"
  [[ -L "$CFG/mcp.git/jira" ]] && fail "the dangling link kept"
  return 0
}

# A source file that is not a regular file (a dangling link), or a
# directory of the source files that agentbox cannot read: the start
# removes nothing, and the warning names the path.
test_mcp_git_removal_source_unsure() {
  setup "${FUNCNAME[0]}"
  local src="$CFG/mcp-modules.local.d"
  git_module jira 'format = 1' '[[servers]]' 'url = "https://jira.example/mcp"'
  config "AB_MCP=jira"
  ln -sfn "$T/not-mounted/jira.toml" "$src/jira.toml"
  printf 'ab-mcp-jira-x docker.io/x/x:1\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-jira-x agentbox.module=git:jira\n' >> "$STUB_DIR/labels"
  ab_run --
  assert_skipped jira
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit 89abcde\\) left out of this session: its source file $src/jira\\.toml is not a file that agentbox can read, so agentbox keeps the files of the module from git$"
  assert_no_out "is removed"
  [[ -L "$CFG/mcp.git/jira" && -d "$GIT_VDIR" && -f "$CFG/mcp.git.d/records/jira.$GIT_TREE.consent" ]] || fail "files removed with a dangling source link"
  if (( ! EUID )); then skip "root can read each directory"; return 0; fi
  rm -f -- "$src/jira.toml"
  git_source jira 'url = "https://git.test/jira"'
  chmod 000 "$src"
  ab_run --
  chmod 755 "$src"
  assert_rc 0
  assert_no_out "is removed"
  [[ -L "$CFG/mcp.git/jira" && -d "$GIT_VDIR" && -f "$CFG/mcp.git.d/records/jira.$GIT_TREE.consent" ]] || fail "files removed with a directory that agentbox cannot read"
}

# The directory of the source files: a dangling link or a plain file in
# its place removes nothing. With no directory, the removal runs.
test_mcp_git_removal_sources_dir() {
  setup "${FUNCNAME[0]}"
  local src="$CFG/mcp-modules.local.d" kind
  git_module jira 'format = 1' '[[servers]]' 'url = "https://jira.example/mcp"'
  for kind in link file; do
    rm -rf -- "$src"
    # The file can be read and run: only the test -d stops the removal.
    if [[ "$kind" == link ]]; then ln -s "$T/not-mounted" "$src"; else : > "$src"; chmod 755 "$src"; fi
    ab_run --
    assert_rc 0
    assert_no_out "is removed"
    [[ -L "$CFG/mcp.git/jira" && -d "$GIT_VDIR" && -f "$CFG/mcp.git.d/records/jira.$GIT_TREE.consent" ]] || fail "files removed with a $kind in place of the directory"
  done
  rm -f -- "$src"
  ab_run --
  assert_rc 0
  assert_out "MCP module 'jira' \\(from git, [^)]*\\) is removed"
  if [[ -L "$CFG/mcp.git/jira" || -e "$GIT_VDIR" ]]; then fail "the files kept with no directory of the source files"; fi
}

# A signal during module_remove of the removal: no file of that module
# goes, and the sync removes no other module. The start stops with 143.
test_mcp_git_removal_signal() {
  setup "${FUNCNAME[0]}"
  local name pid i
  for name in aa bb; do
    git_version "$CFG" "$name" "https://git.test/$name"
    printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://x.example/mcp"' > "$GIT_VDIR/module.toml"
  done
  sed -i "2i case \"\$*\" in 'ps -a'*) if [ -e '$T/pause' ]; then rm -f '$T/pause'; touch '$T/paused'; while [ ! -e '$T/go' ]; do sleep 0.1; done; fi ;; esac" "$T/bin/podman"
  touch "$T/pause"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
    bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 < /dev/null &
  pid=$!
  for i in $(seq 100); do [[ -e "$T/paused" ]] && break; sleep 0.1; done
  [[ -e "$T/paused" ]] || fail "no podman ps -a in the removal"
  kill -TERM "$(main_pid "$AB/run.sh")"
  sleep 0.5
  touch "$T/go"
  RC=0
  wait "$pid" || RC=$?
  assert_rc 143
  assert_out "agentbox: stopped"
  assert_no_out "is removed"
  for name in aa bb; do
    [[ -L "$CFG/mcp.git/$name" && -f "$CFG/mcp.git.d/records/$name.$GIT_TREE.consent" ]] || fail "the files of $name removed after the signal"
  done
  # The sync starts no removal of bb: one podman ps -a, of aa.
  assert_eq "$(grep -c '^podman ps -a' "$STUB_DIR/calls")" 1 "the podman ps -a calls"
}

# Ctrl-C (SIGINT to the process group) during module_remove of the
# removal. The helper of module_remove does all its work: the host
# service of the module stops. Then the start stops with 130, and the
# files of the module stay.
test_mcp_git_removal_ctrl_c() {
  setup "${FUNCNAME[0]}"
  local pid i
  git_version "$CFG" aa "https://git.test/aa"
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://x.example/mcp"' > "$GIT_VDIR/module.toml"
  printf 'agentbox-mcp-aa.service agentbox host service of git:aa [x]\n' > "$STUB_DIR/units"
  sed -i "2i case \"\$*\" in 'ps -a'*) if [ -e '$T/pause' ]; then rm -f '$T/pause'; touch '$T/paused'; while [ ! -e '$T/go' ]; do sleep 0.1; done; fi ;; esac" "$T/bin/podman"
  touch "$T/pause"
  # "env --default-signal=INT" undoes the ignored SIGINT of a background
  # job. setsid gives the start its own process group.
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
    setsid env --default-signal=INT bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 < /dev/null &
  pid=$!
  for i in $(seq 100); do [[ -e "$T/paused" ]] && break; sleep 0.1; done
  [[ -e "$T/paused" ]] || fail "no podman ps -a in the removal"
  kill -INT -- "-$pid"
  sleep 0.5
  touch "$T/go"
  RC=0
  wait "$pid" || RC=$?
  assert_rc 130
  assert_out "agentbox: stopped"
  assert_no_out "is removed"
  grep -q '^systemctl --user stop agentbox-mcp-aa.service' "$STUB_DIR/calls" \
    || fail "module_remove stopped part way: no stop of the host service"$'\n'"$(sed 's/^/      | /' "$STUB_DIR/calls")"
  [[ -L "$CFG/mcp.git/aa" ]] || fail "the files of aa removed after the signal"
}

# A failed command in module_remove does not stop the helper: each host
# service of the removed module gets its stop, also after the stop of the
# first one fails.
test_mcp_git_removal_stop_fails() {
  setup "${FUNCNAME[0]}"
  git_version "$CFG" aa "https://git.test/aa"
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://x.example/mcp"' > "$GIT_VDIR/module.toml"
  printf '%s\n' 'agentbox-mcp-aa.service agentbox host service of git:aa [x]' \
    'agentbox-mcp-ab.service agentbox host service of git:aa [y]' > "$STUB_DIR/units"
  # The calls of the helper only: the start stops host services later too.
  sed -i "2i grep -q mcp-git-helper /proc/\$PPID/cmdline 2>/dev/null && echo \"\$*\" >> '$T/helper-calls'" "$T/sysbin/systemctl"
  ab_run STUB_STOP_FAIL=1 --
  assert_rc 0
  assert_out "is removed"
  grep -q '^--user stop agentbox-mcp-aa.service' "$T/helper-calls" || fail "no stop of the first host service"
  grep -q '^--user stop agentbox-mcp-ab.service' "$T/helper-calls" \
    || fail "module_remove stopped at the failed stop"$'\n'"$(sed 's/^/      | /' "$T/helper-calls")"
}

# A signal during module_remove of an install: the install stops before
# it changes a file. The pending version stays, and no link comes.
test_mcp_git_install_signal_in_module_remove() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" c2 t2 pid i
  git_remote jira
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t2="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  # A pending version that you allowed (the records of its tree give a
  # Consent): the install runs with no question.
  mkdir -p "$d/pending/jira" "$d/records"
  git -C "$GIT_REMOTE" archive "$c2" | tar -x -C "$d/pending/jira"
  printf '%s\n' "URL=https://git.test/jira" "REF=" "SUBDIR=" "COMMIT=$c2" "TREE=$t2" > "$d/records/jira.pending"
  remote_records jira "$c2" "$t2"
  sed -i "2i case \"\$*\" in 'ps -a'*) if [ -e '$T/pause' ]; then rm -f '$T/pause'; touch '$T/paused'; while [ ! -e '$T/go' ]; do sleep 0.1; done; fi ;; esac" "$T/bin/podman"
  touch "$T/pause"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
    bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 < /dev/null &
  pid=$!
  for i in $(seq 100); do [[ -e "$T/paused" ]] && break; sleep 0.1; done
  [[ -e "$T/paused" ]] || fail "no podman ps -a in the install"$'\n'"$(sed 's/^/      | /' "$T/out")"
  kill -TERM "$(main_pid "$AB/run.sh")"
  sleep 0.5
  touch "$T/go"
  RC=0
  wait "$pid" || RC=$?
  assert_rc 143
  assert_out "agentbox: stopped"
  assert_no_out "is installed"
  [[ ! -e "$CFG/mcp.git/jira" && -d "$d/pending/jira" && -f "$d/records/jira.pending" && ! -e "$d/versions/jira.$t2" ]] \
    || fail "the install went on after the signal"
}

# The start reads the link of a module from git one time: a change of the
# link during the start does not change the version that the start uses.
# The top level of mcp.sh of version A points the link to version B.
test_mcp_git_link_once_per_start() {
  setup "${FUNCNAME[0]}"
  local b="fedcba9876543210fedcba9876543210fedcba98"
  git_version "$CFG" jira https://git.test/jira "$b"
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://b.example/mcp"' > "$GIT_VDIR/module.toml"
  printf '%s\n' "mcp_start() { touch '$T/ran.b'; }" > "$GIT_VDIR/mcp.sh"
  git_module jira 'format = 1' '[[servers]]' 'url = "https://a.example/mcp"'
  printf '%s\n' "ln -sfn '../mcp.git.d/versions/jira.$b' '$CFG/mcp.git/jira'" "mcp_start() { touch '$T/ran.a'; }" > "$GIT_VDIR/mcp.sh"
  config "AB_MCP=jira"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$b" "the link after the start"
  assert_file_has "$(cache mcp-claude.json)" '"jira": \{ "type": "http", "url": "https://a\.example/mcp" \}'
  [[ -e "$T/ran.a" ]] || fail "mcp_start of version A did not run"
  [[ -e "$T/ran.b" ]] && fail "mcp_start of version B ran"
  return 0
}

# A version directory with no module.toml and no mcp.sh: the start leaves
# out the module from git with its own message. Its owner key is git:<name>,
# so its sidecars stay. It does not go to MCP_UNKNOWN.
test_mcp_git_empty_version() {
  setup "${FUNCNAME[0]}"
  git_module jira 'format = 1' '[[servers]]' 'url = "https://jira.example/mcp"'
  rm -f -- "$GIT_VDIR/module.toml"
  printf 'ab-mcp-jira docker.io/x/x:1\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-jira agentbox.module=git:jira\n' >> "$STUB_DIR/labels"
  config "AB_MCP=jira"
  ab_run --
  assert_skipped jira
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit 89abcde\\) left out of this session: $CFG/mcp\\.git\\.d/versions/jira\\.$GIT_TREE has no module\\.toml and no mcp\\.sh$"
  assert_no_out "Sidecars of it that run stay"
  grep -E '^podman (rm|stop) .*ab-mcp-jira' "$STUB_DIR/calls" && fail "the sidecar of jira removed or stopped"
  [[ " $(started) " == *" ab-mcp-jira "* ]] || fail "the sidecar of jira stopped"
  return 0
}

# The second defense: mcp_load gives the mark "no consent", and
# mcp_check_secrets leaves out such a module and removes what it runs
# (not "keep"), also when mcp_init did not leave it out.
test_mcp_git_no_consent_mark() {
  setup "${FUNCNAME[0]}"
  git_module jira 'format = 1' '[[servers]]' 'url = "https://jira.example/mcp"'
  rm -f -- "$CFG/mcp.git.d/records/jira.$GIT_TREE.consent"
  local out
  out="$( SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH"
    for k in paths config toml sidecars mcp mcp-git egress; do
      # shellcheck source=/dev/null
      source "$AB/lib/$k.sh"
    done
    mcp_load jira --declared
    echo "mark ${MCP_NO_CONSENT:-none}"
    MCP_ENABLED=(jira)
    mcp_check_secrets 2>&1
    echo "enabled ${MCP_ENABLED[*]-} skipped ${MCP_SKIPPED[*]-}" )"
  assert_eq "$(sed -n 1p <<<"$out")" "mark 1" "the mark"
  grep -q "MCP module 'jira' left out of this session: it is not allowed yet" <<<"$out" || fail "no warning: $out"
  assert_eq "$(tail -1 <<<"$out")" "enabled  skipped " "the lists"
}

# The menu runs no code of a module from git with no valid consent: not the
# top level of its mcp.sh, not mcp_check. It reads the manifest.
test_setup_git_no_consent_runs_no_code() {
  setup "${FUNCNAME[0]}"
  copy_command
  git_module jira 'format = 1' '[settings.URL]' 'check = "url"' '[[servers]]' 'url = "https://jira.example/mcp"'
  printf '%s\n' "touch '$T/ran.top'" "mcp_check() { touch '$T/ran.check'; }" > "$GIT_VDIR/mcp.sh"
  rm -f -- "$CFG/mcp.git.d/records/jira.$GIT_TREE.consent"
  config "AB_MCP=jira"
  setup_run "e $(setup_entry jira)\n\nq\n"
  assert_rc 0
  assert_out "GITMOD_JIRA__URL"
  compgen -G "$T/ran.*" >/dev/null && fail "code of the module ran: $(ls "$T"/ran.*)"
  return 0
}

# Owner keys of a module from git (git:<name>): MCP_LISTED_KEYS has the key
# of a module from git that the start leaves out, so that another module
# cannot take its sidecar. A module from git that the start leaves out with
# "keep" keeps its sidecars.
test_mcp_git_owner_keys() {
  setup "${FUNCNAME[0]}"
  git_module jira 'format = 1' '[[servers]]' 'url = "http://ab-mcp-{module}:8080/mcp"'
  printf '%s\n' 'mcp_start() { start_sidecar ab-mcp-jira docker.io/library/nginx:alpine; }' > "$GIT_VDIR/mcp.sh"
  config "AB_MCP=jira"
  ab_run --
  assert_rc 0
  run_line ab-mcp-jira | grep -q -- '--label agentbox.module=git:jira ' || fail "the sidecar: $(run_line ab-mcp-jira)"
  # Its start fails: left out with "keep", and its sidecar stays.
  printf '%s\n' 'mcp_start() { ab_error "no luck"; return 1; }' > "$GIT_VDIR/mcp.sh"
  ab_run --
  assert_skipped jira
  assert_out "MCP module 'jira' left out of this session: no luck; open sessions keep what it already runs"
  grep -E '^podman (rm|stop)' "$STUB_DIR/calls" && fail "a container removed or stopped"
  [[ " $(started) " == *" ab-mcp-jira "* ]] || fail "the sidecar of jira stopped"
  # Left out for its state (a pending version waits, and no link): a module
  # of yours cannot take its sidecar.
  rm -rf -- "$CFG/mcp.git" "$CFG/mcp.git.d"
  git_pending jira
  manifest_module mine 'format = 1' '[[servers]]' 'name = "mine"' 'url = "http://ab-mcp-mine:8080/mcp"'
  printf '%s\n' 'mcp_start() { start_sidecar ab-mcp-jira docker.io/library/nginx:alpine; }' > "$CFG/mcp.local/mine/mcp.sh"
  : > "$CFG/config.toml"; config "AB_MCP=jira mine"
  ab_run --
  assert_skipped mine
  assert_out "MCP module 'mine' left out of this session: ab-mcp-jira belongs to MCP module 'jira' \(from git\): remove 'jira' from AB_MCP or rename its source file; open sessions"
  assert_no_out "use another name"
  grep -E '^podman (rm|run) .*ab-mcp-jira( |$)' "$STUB_DIR/calls" && fail "the sidecar of jira recreated or removed"
  # The same text for a host service of the module from git.
  printf 'agentbox-mcp-jira.service agentbox host service of git:jira [x]\n' > "$STUB_DIR/units"
  printf '%s\n' 'mcp_start() { start_host_unit agentbox-mcp-jira -- /bin/false; }' > "$CFG/mcp.local/mine/mcp.sh"
  ab_run --
  assert_skipped mine
  assert_out "MCP module 'mine' left out of this session: agentbox-mcp-jira belongs to MCP module 'jira' \(from git\): remove 'jira' from AB_MCP or rename its source file"
  grep -q ' -- /bin/false$' "$STUB_DIR/calls" && fail "the command of mine started"
  grep -q '^agentbox-mcp-jira.service agentbox host service of git:jira ' "$STUB_DIR/units" || fail "the unit of jira lost"
  return 0
}

# The GITMOD_<MODULE>__ keys of a module from git with a source file and no
# link (not installed, not allowed yet) give no "unknown key" warning. A
# GITMOD_ key of no module still warns. After the removal (no source file),
# the warning comes.
test_mcp_git_no_link_quiet_keys() {
  setup "${FUNCNAME[0]}"
  git_source jira 'url = "https://git.test/jira"'
  config "GITMOD_JIRA__URL=https://jira.example" "GITMOD_JIRA__TEAMS=red" "GITMOD_OTHER__URL=https://other.example"
  # Not installed: no link, no pending version.
  ab_run --
  assert_rc 0
  assert_no_out "unknown key 'GITMOD_JIRA__"
  assert_out "unknown key 'GITMOD_OTHER__URL', ignored"
  # Not allowed yet: a pending version waits, and no link.
  git_pending jira
  : > "$CFG/config.toml"
  config "AB_MCP=jira" "GITMOD_JIRA__URL=https://jira.example" "GITMOD_OTHER__URL=https://other.example"
  ab_run --
  assert_out "MCP module 'jira' .*it is not allowed yet"
  assert_no_out "unknown key 'GITMOD_JIRA__"
  assert_out "unknown key 'GITMOD_OTHER__URL', ignored"
  # A key with the prefix of another module, which only starts like it.
  config "GITMOD_JIRAX__URL=https://x.example"
  ab_run --
  assert_out "unknown key 'GITMOD_JIRAX__URL', ignored"
  # The removal: the source file is gone, and the keys warn.
  rm -f -- "$CFG/mcp-modules.local.d/jira.toml"
  ab_run --
  assert_out "unknown key 'GITMOD_JIRA__URL', ignored"
  # A source file with a bad module name gives no quiet prefix.
  git_source Jira 'url = "https://git.test/jira"'
  ab_run --
  assert_out "unknown key 'GITMOD_JIRA__URL', ignored"
  rm -f -- "$CFG/mcp-modules.local.d/Jira.toml"
  # Installed (a link): only the keys of its manifest are quiet. A key
  # that the manifest does not declare still warns.
  rm -rf -- "$CFG/mcp.git" "$CFG/mcp.git.d"
  git_module jira 'format = 1' '[settings.URL]' '[[servers]]' 'url = "https://jira.example/mcp"'
  : > "$CFG/config.toml"
  config "GITMOD_JIRA__URL=https://jira.example" "GITMOD_JIRA__UR=https://typo.example"
  ab_run --
  assert_rc 0
  assert_no_out "unknown key 'GITMOD_JIRA__URL'"
  assert_out "unknown key 'GITMOD_JIRA__UR', ignored"
  return 0
}

# G23 with an installed module from git: both modules are left out. The
# quiet keys and the cache index walk the module from git as its own
# entry. With no valid consent, the containers of the module from git go,
# and the containers of the module of yours with the same name stay.
test_mcp_git_clash_installed() {
  setup "${FUNCNAME[0]}"
  manifest_module tool 'format = 1' '[settings.TOOL_MODE]' '[[servers]]' 'name = "tool"' 'url = "http://ab-mcp-tool:8080/mcp"'
  printf '%s\n' 'mcp_start() { start_sidecar ab-mcp-tool docker.io/library/nginx:alpine; }' > "$CFG/mcp.local/tool/mcp.sh"
  config "AB_MCP=tool" "TOOL_MODE=x"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  git_module tool 'format = 1' '[settings.URL]' 'check = "url"' '[secrets.tok]' '[[servers]]' 'url = "https://tool.example/mcp"'
  config "GITMOD_TOOL__URL=https://tool.example"
  # A container of the module from git, from an earlier start.
  printf 'ab-mcp-tool-x docker.io/x/x:1\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-tool-x agentbox.module=git:tool\n' >> "$STUB_DIR/labels"
  ab_run --
  assert_rc 0
  assert_out "MCP modules 'tool' \\(from git, https://git\\.test/tool\\) and 'tool' \\(yours\\) left out of this session: they have one name"
  assert_no_out "unknown key"
  grep -E '^podman (rm|stop)' "$STUB_DIR/calls" && fail "a container removed or stopped"
  local sha
  sha="$(sha256sum < "$GIT_VDIR/module.toml" | cut -d' ' -f1)"
  assert_eq "$(index_of git/tool | cut -d'|' -f1-4,7-8)" "index.format|1|manifest.sha|$sha|secrets|git_tool_tok" "the index of the module from git"
  [[ -f "$(cache modules/tool)" ]] || fail "no index of the module of yours"
  # The index of the module from git stays current.
  printf '%s\n' '[secrets.key]' >> "$GIT_VDIR/module.toml"
  ab_run --
  assert_eq "$(index_of git/tool | cut -d'|' -f7-8)" "secrets|git_tool_tok git_tool_key" "the index after a change"
  # No valid consent: the container of the module from git goes at once,
  # also in a start that stops after mcp_init.
  rm -f -- "$CFG/mcp.git.d/records/tool.$GIT_TREE.consent"
  ab_run AB_AGENT=x --
  assert_rc 2
  grep -qx 'podman rm -f -v ab-mcp-tool-x' "$STUB_DIR/calls" || fail "the container of the module from git kept by a start that stops"
  printf 'ab-mcp-tool-x docker.io/x/x:1\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-tool-x agentbox.module=git:tool\n' >> "$STUB_DIR/labels"
  ab_run --
  assert_rc 0
  assert_out "MCP modules 'tool' \\(from git, https://git\\.test/tool\\) and 'tool' \\(yours\\) left out of this session: they have one name"
  grep -qx 'podman rm -f -v ab-mcp-tool-x' "$STUB_DIR/calls" || fail "the container of the module from git kept"
  grep -q 'podman rm -f -v ab-mcp-tool$' "$STUB_DIR/calls" && fail "the sidecar of the module of yours removed"
  [[ " $(started) " == *" ab-mcp-tool "* ]] || fail "the sidecar of the module of yours stopped"
  return 0
}

# mcp_load on its own: the status codes, the normalized variables, and
# mcp_names (each module once, yours first).
test_mcp_load_status() {
  setup "${FUNCNAME[0]}"
  manifest_module a 'format = 1' 'description = "A"' '[secrets.tok]' 'help = "what to type: a token"' \
    '[[servers]]' 'name = "a"' 'url = "https://a.example/mcp"' 'caller = true'
  manifest_module grafana 'format = 1' '[[servers]]' 'name = "grafana"' 'url = "https://g.example/mcp"'
  manifest_module nourl 'format = 1' '[[servers]]' 'name = "nourl"' 'url = ""'
  manifest_module web 'format = 1' 'egress = ["web.example", "{H}"]' '[settings.H]' 'check = "name"' '[secrets.tok]' \
    '[[servers]]' 'name = "web"' 'url = "https://web.example/mcp"' 'caller = true'
  echo 'mcp_start() { :; }' > "$CFG/mcp.local/web/mcp.sh"
  mkdir -p "$CFG/mcp.local/broken"
  printf 'MCP_URL=https://a.example/mcp\nif\n' > "$CFG/mcp.local/broken/mcp.sh"
  local out
  out="$( SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache"
    set -euo pipefail
    source "$AB/lib/paths.sh"; source "$AB/lib/config.sh"; source "$AB/lib/toml.sh"; source "$AB/lib/mcp.sh"; source "$AB/lib/egress.sh"
    rc=0; mcp_load nope || rc=$?; echo "nope $rc $MCP_PROBLEM"
    rc=0; mcp_load broken --declared || rc=$?; echo "broken $rc $MCP_PROBLEM"
    rc=0; why="$(mcp_old_format broken)" || rc=$?; echo "old broken $rc $why"
    rc=0; why="$(mcp_old_format a)" || rc=$?; echo "old a $rc $why"
    rc=0; why="$(mcp_old_format nope)" || rc=$?; echo "old nope $rc $why"
    rc=0; mcp_load a || rc=$?; echo "a $rc ${MCP_SERVERS[*]} ${MCP_SECRET_HELP_OF[a_tok]}"
    rc=0; mcp_load grafana || rc=$?; echo "grafana $rc ${MCP_SERVERS[*]} ${#MCP_SECRET_HELP_OF[@]}"
    rc=0; mcp_load github || rc=$?; echo "github $rc ${MCP_SERVERS[0]%%|*}"
    echo "names $(mcp_names | tr '\n' ' ')"
    rc=0; mcp_load nourl --declared || rc=$?; echo "nourl $rc ${MCP_PROBLEM#"$CFG/mcp.local/"}"
    mcp_load web --declared; echo "web ${#MCP_DECL_EGRESS[@]} ${#MCP_DECL_SECRETS[@]} ${MCP_DECL_SERVER_CALLER[*]} $MCP_HAS_CODE"
    mcp_load grafana --declared
    echo "reset ${#MCP_DECL_EGRESS[@]} ${#MCP_DECL_EGRESS_FROM[@]} ${#MCP_DECL_EGRESS_WARN[@]} ${#MCP_DECL_SECRETS[@]}" \
      "${#MCP_DECL_SERVER_NAME[@]} ${#MCP_DECL_SERVER_URL[@]} ${#MCP_DECL_SERVER_CALLER[@]} ${#MCP_DECL_SERVER_FOR_EACH[@]} $MCP_HAS_CODE" )"
  assert_eq "$(sed -n 1p <<<"$out")" "nope 4 this agentbox has no such module (looked for module.toml or mcp.sh in $CFG/mcp.local/nope, $CFG/mcp.git/nope and mcp/nope)"
  # An old-format module (only mcp.sh) does not load. Its mcp.sh does not
  # run, so a parse error does not count.
  assert_eq "$(sed -n 2p <<<"$out")" "broken 2 old format: see README, Converting a module"
  assert_eq "$(sed -n 3p <<<"$out")" "old broken 0 old format: see README, Converting a module"
  assert_eq "$(sed -n 4p <<<"$out")" "old a 1 " "a manifest module"
  assert_eq "$(sed -n 5p <<<"$out")" "old nope 1 " "no such module"
  assert_eq "$(sed -n 6p <<<"$out")" "a 0 a|https://a.example/mcp|caller|A what to type: a token"
  assert_eq "$(sed -n 7p <<<"$out")" "grafana 0 grafana|https://g.example/mcp|-| 0" "yours wins"
  assert_eq "$(sed -n 8p <<<"$out")" "github 0 github"
  local names; names="$(sed -n 9p <<<"$out")"
  [[ "$names" == "names a broken grafana "* ]] || fail "yours not first: $names"
  [[ "$names" == *" context7 "* ]] || fail "no shared module: $names"
  (( $(grep -o ' grafana ' <<<"$names" | wc -l) == 1 )) || fail "grafana not once: $names"
  # url = "" is an error of the manifest also with --declared.
  assert_eq "$(sed -n 10p <<<"$out")" "nourl 2 nourl/module.toml:2: servers.0.url: the URL is empty (empty-url)"
  # Each mcp_load resets the declared view of the module before it.
  assert_eq "$(sed -n 11p <<<"$out")" "web 2 1 1 1" "the declared view of web"
  assert_eq "$(sed -n 12p <<<"$out")" "reset 0 0 0 0 1 1 1 1 " "the declared view after a second module"
}

test_mcp_missing_setting() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana"
  secrets grafana_sa
  ab_run --
  assert_skipped grafana
  assert_out "grafana' left out of this session: it needs GRAFANA_URL"
}

# The url check of the manifest (v0.2.1): a bad URL leaves the module out
# and names the place of the value. A query gives a hint (v0.2.3): the part
# to remove.
test_mcp_grafana_bad_url() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://grafana.example/?orgId=1"
  secrets grafana_sa
  ab_run --
  assert_skipped grafana
  assert_out "grafana' left out of this session: $CFG/config.toml:[0-9]+: GRAFANA_URL: .* \(url\)$"
  assert_out 'GRAFANA_URL: .*, query or fragment; remove the part from "\?": "\?orgId=1" \(url\)$'
  run_line ab-mcp-grafana && fail "grafana's sidecar started with a bad URL"
  return 0
}

test_mcp_graylog_bad_url() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog"
  secrets graylog_basic
  ab_run GRAYLOG_URL=graylog.example --
  assert_skipped graylog
  assert_out "graylog' left out of this session: environment: GRAYLOG_URL: .* \(url\)$"
  run_line ab-mcp-graylog && fail "graylog's sidecar started with a bad URL"
  return 0
}

# A fragment gives the hint too (v0.2.3), from the first ? or #.
test_mcp_graylog_url_fragment() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog"
  secrets graylog_basic
  ab_run 'GRAYLOG_URL=https://graylog.example/#/search?q=1' --
  assert_skipped graylog
  assert_out 'GRAYLOG_URL: .*, query or fragment; remove the part from "#": "#/search\?q=1" \(url\)$'
  run_line ab-mcp-graylog && fail "graylog's sidecar started with a bad URL"
  return 0
}

# The hint shows at most 40 characters of the part (v0.2.3): a query can
# hold a token.
test_mcp_url_hint_cut() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog"
  secrets graylog_basic
  ab_run "GRAYLOG_URL=https://graylog.example/?token=$(printf 'x%.0s' {1..50})" --
  assert_skipped graylog
  assert_out 'remove the part from "\?": "\?token=x{33}\.\.\." \(url\)$'
  return 0
}

# A control character from the environment gets its visible form in the
# hint (\x0a for a newline), so the message stays on one line.
test_mcp_url_hint_control_char() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog"
  secrets graylog_basic
  ab_run $'GRAYLOG_URL=https://graylog.example/?a\nb' --
  assert_skipped graylog
  assert_out 'remove the part from "\?": "\?a\\x0ab" \(url\)$'
  return 0
}

# graylog removes each / at the end, also the / that comes before /api.
test_mcp_graylog_url_slashes_before_api() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog" "GRAYLOG_URL=https://graylog.example/foo//api"
  secrets graylog_basic
  ab_run --
  assert_rc 0
  run_line ab-mcp-graylog | grep -q 'GRAYLOG_URL=https://graylog.example/foo ' \
    || fail "GRAYLOG_URL keeps a / at the end: $(run_line ab-mcp-graylog)"
}

test_mcp_unknown_module() {
  setup "${FUNCNAME[0]}"
  # A module of another version, or a typo: left out, the rest starts.
  config "AB_MCP=grafana jira" "GRAFANA_URL=https://g.example"
  secrets grafana_sa
  ab_run --
  assert_skipped jira
  assert_out "MCP module 'jira' left out of this session: this agentbox has no such module"
  grep -q '"grafana"' "$T/home/.cache/agentbox/mcp-claude.json" || fail "grafana left out too"
  # Its sidecars, of another version's sessions, stay: by their mark only,
  # not by name (a typo "jira" would keep an unmarked ab-mcp-jira-old).
  printf 'ab-mcp-jira x\nab-mcp-jira-old x\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-jira agentbox.module=jira\n' >> "$STUB_DIR/labels"
  ab_run --
  grep -qx 'podman rm -f -v ab-mcp-jira' "$STUB_DIR/calls" && fail "another version's sidecar removed"
  grep -qx 'podman rm -f -v ab-mcp-jira-old' "$STUB_DIR/calls" || fail "an unmarked sidecar kept by its name"
  return 0
}

# An old-format module in AB_MCP (v0.3.0): left out with the old-format
# warning, and its sidecars and host services go. Its settings give no
# "unknown key" warning. The other modules start. agentbox login does the
# same. An old copy of a shared module keeps the shared module out, and the
# warning names the copy. An old directory that is not in AB_MCP gives no
# warning.
test_mcp_old_format_module_left_out() {
  setup "${FUNCNAME[0]}"
  local why="old format: see README, Converting a module"
  mkdir -p "$CFG/mcp.local/tracker" "$CFG/mcp.local/idle"
  printf '%s\n' 'MCP_URL="https://t.example/mcp"' 'MCP_CONFIG=(TRACKER_SITE)' "touch '$T/sourced'" > "$CFG/mcp.local/tracker/mcp.sh"
  printf '%s\n' 'MCP_URL="https://i.example/mcp"' "touch '$T/sourced'" > "$CFG/mcp.local/idle/mcp.sh"
  manifest_module notes 'format = 1' '[[servers]]' 'name = "notes"' 'url = "https://n.example/mcp"'
  config "AB_MCP=tracker notes" "TRACKER_SITE=acme"
  # What an earlier version started for tracker: a marked sidecar, its
  # copies in the cache, and a host service.
  old_tracker_runs() {
    printf 'ab-mcp-tracker x\n' >> "$STUB_DIR/running"
    printf 'ab-mcp-tracker agentbox.module=tracker\n' >> "$STUB_DIR/labels"
    mkdir -p "$T/home/.cache/agentbox/sidecars/ab-mcp-tracker"
    echo tracker > "$T/home/.cache/agentbox/sidecars/ab-mcp-tracker/.module"
    printf '%s\n' "agentbox-mcp-tracker.service agentbox host service of tracker [x]" "agentbox-mine.service my own" > "$STUB_DIR/units"
  }
  old_tracker_gone() {  # <command>
    grep -qx 'podman rm -f -v ab-mcp-tracker' "$STUB_DIR/calls" || fail "$1: the sidecar of tracker stays"
    [[ ! -e "$T/home/.cache/agentbox/sidecars/ab-mcp-tracker" ]] || fail "$1: the copies of tracker stay"
    assert_eq "$(awk '{ print $1 }' "$STUB_DIR/units")" "agentbox-mine.service" "$1: host services left"
  }
  old_tracker_runs
  # A sidecar with no mark goes at the cleanup of the start: the name is
  # neither in MCP_SKIPPED nor in MCP_UNKNOWN.
  printf 'ab-mcp-tracker-old x\n' >> "$STUB_DIR/running"
  ab_run --
  assert_skipped tracker
  grep -qx 'podman rm -f -v ab-mcp-tracker-old' "$STUB_DIR/calls" || fail "the sidecar of tracker with no mark stays"
  grep -qxF "agentbox: warning: MCP module 'tracker' left out of this session: $why" "$T/out" || fail "no old-format warning"
  assert_no_out "no such module|has the old format|unknown key 'TRACKER_SITE'|'idle'"
  old_tracker_gone start
  grep -q '"notes"' "$(cache mcp-claude.json)" || fail "notes left out too"
  [[ ! -e "$T/sourced" ]] || fail "the mcp.sh of an old-format module was sourced"
  # agentbox login: the same warning, and the same removal.
  if command -v script >/dev/null; then
    old_tracker_runs
    tty_run 'sk-ant-oat01-abc123\n' AB_LOGIN=1 --
    assert_rc 0
    grep -qF "MCP module 'tracker' left out of this session: $why" "$T/out" || fail "login: no old-format warning"
    old_tracker_gone login
  fi
  # An old copy of a shared module: the shared module does not load in its
  # place.
  mkdir -p "$CFG/mcp.local/grafana"
  printf '%s\n' 'MCP_URL="https://g.example/mcp"' 'MCP_CONFIG=(GRAFANA_URL)' > "$CFG/mcp.local/grafana/mcp.sh"
  : > "$CFG/config.toml"
  config "AB_MCP=grafana" "GRAFANA_URL=https://grafana.example"
  secrets grafana_sa
  ab_run --
  assert_skipped grafana
  grep -qxF "agentbox: warning: MCP module 'grafana' left out of this session: $why; remove $CFG/mcp.local/grafana to use the shared module" "$T/out" \
    || fail "no line for the old copy of a shared module"
  assert_no_out "unknown key 'GRAFANA_URL'"
  [[ ! -e "$T/sourced" ]] || fail "the mcp.sh of an old-format module was sourced"
  return 0
}

test_mcp_invalid_name() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=../etc"
  ab_run --
  assert_rc 2
  assert_out "invalid module name"
}

test_mcp_local_module_and_override() {
  setup "${FUNCNAME[0]}"
  manifest_module tracker 'format = 1' 'description = "Tracker"' 'egress = ["mcp.tracker.example"]' \
    '[settings.TRACKER_SITE]' '[[servers]]' 'name = "tracker"' 'url = "https://mcp.tracker.example/mcp"'
  manifest_module context7 'format = 1' 'description = "Docs mirror"' 'egress = ["docs.internal.example"]' \
    '[[servers]]' 'name = "context7"' 'url = "https://docs.internal.example/mcp"'
  config "AB_MCP=tracker" "TRACKER_SITE=acme"
  ab_run --
  assert_rc 0
  assert_no_out "unknown key 'TRACKER_SITE'"
  assert_file_has "$(cache squid-allow.conf)" 'dstdomain mcp.tracker.example$'
  assert_file_has "$(cache squid-allow.conf)" 'dstdomain docs.internal.example$'
  assert_file_lacks "$(cache squid-allow.conf)" 'mcp.context7.com'
  assert_file_has "$(cache mcp-claude.json)" 'https://docs.internal.example/mcp'
}

# A module of yours with rules = "git" (stories 30, 31, 43, 46): its
# settings have the full names GITMOD_<MODULE>__<short name> in config.toml,
# in the environment and in the warnings. The manifest uses the short names.
# The code gets the values only in the arrays, by the short names: no
# variable for a setting.
test_mcp_git_rules_full_names() {
  setup "${FUNCNAME[0]}"
  manifest_module jira-cloud 'format = 1' 'rules = "git"' 'egress = ["{URL.host}"]' \
    '[settings.URL]' 'required = true' 'check = "url"' '[settings.TEAMS]' 'list = true' 'check = "name"' \
    '[secrets."team_{item}"]' 'for_each = "TEAMS"' \
    '[[servers]]' 'url = "{URL.base}/mcp"' \
    '[[servers]]' 'for_each = "TEAMS"' 'name = "{item}"' 'url = "{URL.base}/{item}/mcp"'
  printf '%s\n' 'mcp_start() {' \
    '  echo "url=${MCP_VALUE[URL]} base=${MCP_FIELD[URL.base]} teams=${MCP_ITEMS[TEAMS]} secret=${MCP_SECRET[team_red]}"' \
    '  echo "vars=${URL-none} ${TEAMS-none} ${GITMOD_JIRA_CLOUD__URL-none} ${GITMOD_JIRA_CLOUD__TEAMS-none}"; echo ${!MCP_VALUE[*]} ${!MCP_ITEMS[*]} ${!MCP_FIELD[*]}' \
    "} > '$T/vars'" 'mcp_check() { [[ "${MCP_FIELD[URL.host]}" != bad.example ]] || echo "bad host ${MCP_VALUE[URL]} ${GITMOD_JIRA_CLOUD__URL-none}"; }' \
    > "$CFG/mcp.local/jira-cloud/mcp.sh"
  config "AB_MCP=jira-cloud" "GITMOD_JIRA_CLOUD__URL=https://jira.example/api" "GITMOD_JIRA_CLOUD__TEAMS=red"
  secrets git_jira-cloud_team_red
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session|unknown key"
  assert_file_has "$(cache mcp-claude.json)" '"jira-cloud": \{ "type": "http", "url": "https://jira.example/api/mcp" \}'
  assert_file_has "$(cache mcp-claude.json)" '"jira-cloud-red": \{ "type": "http", "url": "https://jira.example/api/red/mcp" \}'
  assert_file_has "$(cache squid-allow.conf)" 'dstdomain jira.example$'
  assert_eq "$(head -1 "$T/vars" 2>/dev/null)" \
    "url=https://jira.example/api base=https://jira.example/api teams=red secret=git_jira-cloud_team_red" "the arrays of its code"
  # No variable by the short name, and none by the full name of config.toml.
  assert_eq "$(sed -n 2p "$T/vars" 2>/dev/null)" "vars=none none none none" "the variables of its code"
  assert_eq "$(sed -n 3p "$T/vars" 2>/dev/null | tr ' ' '\n' | sort | paste -sd' ' -)" \
    "TEAMS TEAMS URL URL.base URL.host URL.hostport URL.port URL.scheme" "the keys of the arrays"
  # The environment wins over config.toml, by the full name.
  ab_run GITMOD_JIRA_CLOUD__URL=https://env.example --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_file_has "$(cache mcp-claude.json)" '"jira-cloud": \{ "type": "http", "url": "https://env.example/mcp" \}'
  # A value from the environment gives no variable by the full name too.
  assert_eq "$(head -1 "$T/vars" 2>/dev/null | cut -d' ' -f1)" "url=https://env.example" "the value of the environment"
  assert_eq "$(sed -n 2p "$T/vars" 2>/dev/null)" "vars=none none none none" "the variables with the environment"
  # mcp_check gets the short names too, and no variable by the full name.
  ab_run GITMOD_JIRA_CLOUD__URL=https://bad.example --
  assert_skipped jira-cloud
  assert_out "'jira-cloud' left out of this session: bad host https://bad.example none$"
  # The short name is not a setting: a warning, and the module needs the
  # full name. A failed check names the full name too.
  sed -i -e '/^GITMOD_JIRA_CLOUD__URL/d' "$CFG/config.toml"
  config "URL=https://short.example"
  ab_run --
  assert_skipped jira-cloud
  assert_out "unknown key 'URL', ignored"
  assert_out "'jira-cloud' left out of this session: it needs GITMOD_JIRA_CLOUD__URL in $CFG/config.toml"
  ab_run GITMOD_JIRA_CLOUD__URL=ftp://x --
  assert_skipped jira-cloud
  assert_out "'jira-cloud' left out of this session: environment: GITMOD_JIRA_CLOUD__URL: .*\(url\)$"
  # Turned off: its GITMOD_ keys give no warning. A GITMOD_ key that no
  # module has still warns.
  sed -i -e '/^AB_MCP/d' -e '/^URL/d' "$CFG/config.toml"
  config "GITMOD_JIRA_CLOUD__URL=https://jira.example" "GITMOD_OTHER__URL=https://other.example"
  ab_run --
  assert_rc 0
  assert_no_out "unknown key 'GITMOD_JIRA_CLOUD__"
  assert_out "unknown key 'GITMOD_OTHER__URL', ignored"
  # Without git rules, a GITMOD_ name stays reserved, also with the prefix
  # of the module itself.
  manifest_module plain 'format = 1' '[settings.GITMOD_PLAIN__URL]' '[[servers]]' 'name = "plain"' 'url = "https://plain.example/mcp"'
  config "AB_MCP=plain"
  ab_run --
  assert_skipped plain
  assert_out "'plain' left out of this session: GITMOD_PLAIN__URL is a reserved name: rename this setting"
  # With git rules, only the names with the own prefix and a short name are
  # free. Each other GITMOD_ name stays reserved.
  local out
  out="$( SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache"
    source "$AB/lib/paths.sh"; source "$AB/lib/config.sh"; source "$AB/lib/toml.sh"; source "$AB/lib/mcp.sh"
    for n in GITMOD_JIRA_CLOUD__URL GITMOD_OTHER__URL GITMOD_JIRA_CLOUD__ GITMOD_JIRA__CLOUD__URL; do
      if setting_name_reserved "$n" jira-cloud; then echo "reserved $n"; else echo "free $n"; fi
    done | paste -sd' ' - )"
  assert_eq "$out" "free GITMOD_JIRA_CLOUD__URL reserved GITMOD_OTHER__URL reserved GITMOD_JIRA_CLOUD__ reserved GITMOD_JIRA__CLOUD__URL" \
    "the GITMOD_ names for a module with git rules"
}

# A test module of yours with only module.toml: a manifest module.
manifest_module() {  # <name> <TOML lines...>
  mkdir -p "$CFG/mcp.local/$1"
  printf '%s\n' "${@:2}" > "$CFG/mcp.local/$1/module.toml"
}

test_mcp_manifest_module_starts() {
  setup "${FUNCNAME[0]}"
  manifest_module tracker 'format = 1' 'description = "Tracker"' 'egress = ["{TRACKER_URL.hostport}"]' \
    'own_secrets = ["db"]' '[settings.TRACKER_SITE]' 'required = true' '[settings.TRACKER_MODE]' 'default = "fast"' \
    '[settings.TRACKER_URL]' 'check = "url"' '[settings.TRACKER_TEAMS]' 'list = true' 'check = "name"' 'lowercase = true' \
    '[secrets.tok]' 'help = "The token"' '[secrets."team_{item}"]' 'for_each = "TRACKER_TEAMS"' \
    '[images]' 'app = "docker.io/x/app:1"' \
    '[[servers]]' 'name = "tracker"' 'url = "https://mcp.tracker.example/mcp"' \
    '[[servers]]' 'name = "tracker-local"' 'url = "http://ab-mcp-tracker:8080/mcp"' 'caller = true' 'description = "Local"'
  # Its code runs through mcp_bind only: one time for the check, one time
  # for the start. mcp_load runs no code of it. It gets the variables
  # that mcp_bind sets.
  printf '%s\n' "echo sourced >> '$T/sourced'" \
    "mcp_check() { echo \"checked \$MCP_NAME\" >> '$T/checked'; }" \
    'mcp_start() {' \
    "  { echo \"name=\$MCP_NAME site=\$TRACKER_SITE mode=\$TRACKER_MODE dir=\$MCP_DIR app=\${MCP_IMAGE[app]}\"" \
    '    echo "teams=$TRACKER_TEAMS items=${MCP_ITEMS[TRACKER_TEAMS]} base=${MCP_FIELD[TRACKER_URL.base]}"' \
    '    for k in $(printf "%s\n" "${!MCP_SECRET[@]}" | sort); do echo "$k=${MCP_SECRET[$k]}"; done' \
    "  } > '$T/vars'" \
    '  start_sidecar ab-mcp-tracker "${MCP_IMAGE[app]}"' \
    '}' > "$CFG/mcp.local/tracker/mcp.sh"
  config "AB_MCP=tracker" "TRACKER_SITE=acme" "TRACKER_URL=https://mcp.tracker.example/" "TRACKER_TEAMS=Red,blue,red"
  secrets tracker_tok tracker_team_red tracker_team_blue
  ab_run --
  assert_rc 0
  assert_no_out "tracker' left out|unknown key 'TRACKER_SITE'|tracker' has the old format"
  assert_eq "$(cat "$T/sourced" 2>/dev/null)" $'sourced\nsourced' "the sources of its mcp.sh"
  assert_eq "$(cat "$T/checked" 2>/dev/null)" "checked tracker" "the runs of its mcp_check"
  assert_eq "$(cat "$T/vars" 2>/dev/null)" "name=tracker site=acme mode=fast dir=$CFG/mcp.local/tracker app=docker.io/x/app:1"$'\n'\
"teams=red,blue items=red blue base=https://mcp.tracker.example"$'\n'\
"db=tracker_db"$'\n'"mcp_caller=tracker_mcp_caller"$'\n'"team_blue=tracker_team_blue"$'\n'"team_red=tracker_team_red"$'\n'\
"tok=tracker_tok" "the variables of its code"
  run_line ab-mcp-tracker | grep -q 'docker.io/x/app:1' || fail "the sidecar of a manifest module did not start"
  assert_file_has "$(cache squid-allow.conf)" 'dstdomain mcp.tracker.example$'
  assert_file_has "$(cache mcp-claude.json)" '"tracker": \{ "type": "http", "url": "https://mcp.tracker.example/mcp" \}'
  assert_file_has "$(cache mcp-claude.json)" '"tracker-local": .*"Bearer \$\{AB_MCP_TOKEN_TRACKER\}"'
  assert_file_has "$(cache mcp-pi.json)" '"tracker": \{ "url": "https://mcp.tracker.example/mcp", "description": "Tracker" \}'
  assert_file_has "$(cache mcp-pi.json)" '"description": "Local"'
  session_args | grep -qx 'tracker_mcp_caller,type=env,target=AB_MCP_TOKEN_TRACKER' || fail "caller token not passed"
  session_args | grep -q 'NO_PROXY=.*ab-mcp-tracker' || fail "own sidecar sent through squid"
  # Its secret, from the manifest, with the module name before it.
  sed -i '/^tracker_tok$/d' "$STUB_DIR/secrets"
  ab_run --
  assert_skipped tracker
  assert_out "tracker' left out of this session: missing podman secrets tracker_tok"
  # A secret with for_each must exist too.
  secrets tracker_tok
  sed -i '/^tracker_team_blue$/d' "$STUB_DIR/secrets"
  ab_run --
  assert_skipped tracker
  assert_out "tracker' left out of this session: missing podman secrets tracker_team_blue"
}

# --- modules of format 2 (internal/runtime) -----------------------------------

# shared_module <name> <TOML lines...>: a shared module in the copy AB.
shared_module() {
  mkdir -p "$AB/mcp/$1"
  printf '%s\n' "${@:2}" > "$AB/mcp/$1/module.toml"
}

# v2_module <name> <TOML lines...>: a shared module of format 2 with one
# server. The lines go before its [[servers]].
v2_module() {
  shared_module "$1" 'format = 2' "${@:2}" '[[servers]]' "name = \"$1\"" "url = \"http://ab-mcp-$1:8080/mcp\""
}

# The module fx has all that Go makes for a module: a network, an image, a
# generated Secret, sidecars and a file. fx_v2 writes it in format 2.
# fx_script writes the same module in format 1, with an mcp.sh.
fx_data() {  # <format> <TOML lines...>
  shared_module fx "format = $1" "${@:2}" '[secrets.tok]' '[images]' 'app = "docker.io/x/fx:1"' \
    '[[servers]]' 'name = "fx"' 'url = "http://ab-mcp-fx:8080/mcp"' 'caller = true'
  mkdir -p "$AB/mcp/fx/img"
  printf 'FROM x\n' > "$AB/mcp/fx/img/Containerfile"
  printf 'conf\n\n' > "$AB/mcp/fx/fx.conf"
}
fx_v2() {
  fx_data 2 '[secrets.key]' 'generate = true' '[builds.srv]' 'image = "localhost/agentbox-fx"' \
    'containerfile = "img/Containerfile"' 'context = "img"' 'inputs = ["fx.conf"]' \
    '[[networks]]' 'name = "ab-mcp-fx"' 'internal = true' \
    '[[sidecars]]' 'name = "ab-mcp-fx-srv"' 'image = "srv"' 'networks = ["ab-mcp-fx"]' 'dns = ["127.0.0.1"]' \
    'secret_files = { key = "/run/secrets/fx_key" }' 'args = ["--stdio", "a b", "--key=/run/secrets/fx_key"]' \
    '[[sidecars]]' 'name = "ab-mcp-fx-app"' 'image = "app"' 'networks = ["ab-mcp-fx"]' \
    '[[sidecars]]' 'name = "ab-mcp-fx"' 'image = "nginx"' 'networks = ["ab-internal", "ab-mcp-fx"]' 'upstream = "ab-mcp-fx-srv"' \
    'env = { MODE = "x y" }' 'secret_env = { TOK = "tok", CALLER = "mcp_caller" }' \
    'files = [{ file = "fx.conf", path = "/etc/fx.conf" }]'
}
fx_script() {
  fx_data 1 'own_secrets = ["key"]'
  cat > "$AB/mcp/fx/mcp.sh" <<'MOD'
mcp_start() {
  local id
  ensure_caller_secret fx_key
  podman network exists ab-mcp-fx || podman network create --internal ab-mcp-fx >/dev/null
  image_ensure localhost/agentbox-fx "$(fx_print)" fx_build
  start_sidecar ab-mcp-fx-srv --network ab-mcp-fx --dns 127.0.0.1 --secret fx_key \
    localhost/agentbox-fx --stdio "a b" --key=/run/secrets/fx_key
  start_sidecar ab-mcp-fx-app --network ab-mcp-fx "${MCP_IMAGE[app]}"
  id="$(podman inspect -f '{{.Id}}' ab-mcp-fx-srv)"
  start_sidecar ab-mcp-fx --network ab-internal --network ab-mcp-fx --label "agentbox.upstream=$id" \
    -e "MODE=x y" --secret "fx_tok,type=env,target=TOK" --secret "fx_mcp_caller,type=env,target=CALLER" \
    -v "$(sidecar_copy ab-mcp-fx "$MCP_DIR/fx.conf"):/etc/fx.conf:ro,Z" "$IMG_NGINX"
}
fx_print() { image_fingerprint "$MCP_DIR/img/Containerfile" "$(cat "$MCP_DIR/fx.conf")"; }
fx_build() { build_local localhost/agentbox-fx "$MCP_DIR/img/Containerfile" "$(fx_print)" "$MCP_DIR/img" "$@"; }
MOD
}

# The podman calls that change something, without the session.
changes() {
  grep -E '^podman (run -d|rm |rmi |build |start |secret (create|rm)|network (create|rm))' "$STUB_DIR/calls"
}
# The containers that this start made, in the order of the starts.
made() { sed -n 's/^podman run -d --replace --name \([^ ]*\) .*/\1/p' "$STUB_DIR/calls" | paste -sd' ' -; }

# The user updates agentbox: a module was a Script module, and is now a
# module of format 2. Its sidecars, network, image and Secrets stay as they
# are, because nothing changed. The network and the image have no owner
# mark: they are from before it.
test_mcp_format2_update_keeps_all() { format2_update_keeps_all "${FUNCNAME[0]}" .cache; }
# With a slash at the end of XDG_CACHE_HOME, the path of a copy has "//".
# The path is a part of the config hash.
test_mcp_format2_update_keeps_all_slash() { format2_update_keeps_all "${FUNCNAME[0]}" .cache/; }
# After a link, ".." is the parent of the target of the link. All paths below
# the cache must keep it: the copies, the owner of the copies and the record
# of a replaced image.
test_mcp_format2_update_keeps_all_link() {
  mkdir -p "$WORK/${FUNCNAME[0]}/other/dir" "$WORK/${FUNCNAME[0]}/other/cache" "$WORK/${FUNCNAME[0]}/home"
  ln -s "$WORK/${FUNCNAME[0]}/other/dir" "$WORK/${FUNCNAME[0]}/home/link"
  ln -s "$WORK/${FUNCNAME[0]}/other/cache" "$WORK/${FUNCNAME[0]}/home/.cache"
  format2_update_keeps_all "${FUNCNAME[0]}" link/../cache
  local cache="XDG_CACHE_HOME=$T/home/link/../cache"
  assert_file_has "$(cache sidecars/ab-mcp-fx/fx.conf)" '^conf$'
  echo "FROM y" > "$AB/mcp/fx/img/Containerfile"
  ab_run "$cache" STUB_PULL_NEW=localhost/agentbox-fx --
  assert_no_out "left out of this session"
  grep -qx 'podman rmi id-localhost/agentbox-fx' "$STUB_DIR/calls" || fail "the replaced image not removed"
  echo grafana > "$(cache sidecars/ab-mcp-fx/.module)"
  : > "$STUB_DIR/running"; : > "$STUB_DIR/labels"
  ab_run "$cache" --
  assert_skipped fx
  assert_out "ab-mcp-fx belongs to MCP module 'grafana'"
}
format2_update_keeps_all() {  # <test name> <the cache directory below HOME>
  setup "$1"
  local cache="XDG_CACHE_HOME=$T/home/$2"
  config "AB_MCP=grafana fx" "GRAFANA_URL=https://grafana.example/"
  secrets grafana_sa fx_tok
  mv "$AB/mcp/grafana/module.toml" "$T/grafana.toml"
  # The module grafana of v0.5.1.
  shared_module grafana 'format = 1' '[settings.GRAFANA_URL]' 'required = true' 'check = "url"' '[secrets.sa]' \
    '[images]' 'server = "docker.io/grafana/mcp-grafana:latest"' \
    '[[servers]]' 'name = "grafana"' 'url = "http://ab-mcp-grafana:8000/mcp"' 'caller = true'
  cat > "$AB/mcp/grafana/mcp.sh" <<'MOD'
mcp_start() {
  start_sidecar ab-mcp-grafana \
    --network ab-internal --network ab-egress \
    -e GRAFANA_URL="${MCP_FIELD[GRAFANA_URL.base]}" \
    -e GRAFANA_USAGE_STATS=disabled \
    --secret "${MCP_SECRET[sa]},type=env,target=GRAFANA_SERVICE_ACCOUNT_TOKEN" \
    --secret "${MCP_SECRET[mcp_caller]},type=env,target=MCP_GRAFANA_SERVER_TOKEN" \
    "${MCP_IMAGE[server]}" \
    -t streamable-http --address 0.0.0.0:8000 \
    --allowed-hosts ab-mcp-grafana:8000,ab-mcp-grafana \
    --disable-write
}
MOD
  fx_script
  echo ab-mcp-fx > "$STUB_DIR/networks_absent"
  ab_run "$cache" STUB_IMAGES_ABSENT=localhost/agentbox-fx --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_eq "$(changes | grep -cE 'podman build .*localhost/agentbox-fx|network create --internal ab-mcp-fx$')" 2 "the network and the image of the script module"
  assert_eq "$(started)" "ab-egress ab-mcp-fx ab-mcp-fx-app ab-mcp-fx-srv ab-mcp-grafana" "sidecars of the script modules"
  local labels; labels="$(sort "$STUB_DIR/labels")"
  # The update.
  mv "$AB/mcp/grafana/mcp.sh" "$T/grafana.sh"; mv "$AB/mcp/fx/mcp.sh" "$T/fx.sh"
  mv "$T/grafana.toml" "$AB/mcp/grafana/module.toml"
  fx_v2
  ab_run "$cache" --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_eq "$(changes)" "" "changes at the first start after the update"
  assert_no_out "has \\[images\\]"
  assert_eq "$(sort "$STUB_DIR/labels")" "$labels" "the labels, with the config hash"
  assert_file_has "$(cache mcp-claude.json)" '"grafana"'
}

# A new start of a module of format 2 makes each part with the mark of its
# owner. The next start changes nothing. A changed file, a new value of a
# Secret and a new image make only the sidecars that use it again.
test_mcp_format2_makes_and_reuses() {
  setup "${FUNCNAME[0]}"
  fx_v2
  config "AB_MCP=fx"
  secrets fx_tok
  echo ab-mcp-fx > "$STUB_DIR/networks_absent"
  ab_run STUB_IMAGES_ABSENT=localhost/agentbox-fx --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_out "^agentbox: created secret fx_key$"
  grep -qx 'podman network create --internal --label agentbox.module=fx ab-mcp-fx' "$STUB_DIR/calls" || fail "the network: $(grep 'network create' "$STUB_DIR/calls")"
  grep -qE "^podman build --layers=false --label agentbox.build=[0-9a-f]{16} --label agentbox.module=fx -t localhost/agentbox-fx -f $AB/mcp/fx/img/Containerfile $AB/mcp/fx/img$" "$STUB_DIR/calls" \
    || fail "the image: $(grep '^podman build' "$STUB_DIR/calls")"
  assert_eq "$(started)" "ab-egress ab-mcp-fx ab-mcp-fx-app ab-mcp-fx-srv" "sidecars"
  local dir id; dir="$(cache sidecars/ab-mcp-fx)"
  id="$(awk '$1 == "ab-mcp-fx-srv" { print $2 }' "$STUB_DIR/ids")"
  assert_eq "$(run_line ab-mcp-fx | sed -E 's/(agentbox.config=)[0-9a-f]{16} /\1H /')" \
    "podman run -d --replace --name ab-mcp-fx --label agentbox.config=H --label agentbox.module=fx --network ab-internal --network ab-mcp-fx --label agentbox.upstream=$id -e MODE=x y --secret fx_tok,type=env,target=TOK --secret fx_mcp_caller,type=env,target=CALLER -v $dir/fx.conf:/etc/fx.conf:ro,Z docker.io/library/nginx:alpine" "nginx"
  assert_eq "$(cat "$dir/.module") $(stat -c %a "$dir/fx.conf") $(ls -A "$dir" | paste -sd' ' -)" "fx 644 .module fx.conf" "the copies"
  # No value of a Secret is an argument or a message.
  local value; value="$(cat "$STUB_DIR/secret-fx_key")"
  [[ "$value" =~ ^[A-Za-z0-9]{30,}$ ]] || fail "the value of fx_key: '$value'"
  if grep -qF -- "$value" "$STUB_DIR/calls" "$T/out"; then fail "the value of fx_key in an argument or a message"; fi
  ab_run --
  assert_eq "$(changes)" "" "changes at the second start"
  # The file is an input of the image too.
  echo more >> "$AB/mcp/fx/fx.conf"
  ab_run --
  assert_rc 0
  assert_eq "$(made)" "ab-mcp-fx" "sidecars after a changed file"
  grep -q '^podman build .*agentbox.module=fx .*-t localhost/agentbox-fx ' "$STUB_DIR/calls" || fail "the image not built again"
  echo new > "$STUB_DIR/secret-fx_tok"
  ab_run --
  assert_eq "$(made)" "ab-mcp-fx" "sidecars after a new value of a Secret"
  echo "docker.io/x/fx:1 pulled" >> "$STUB_DIR/image_ids"
  ab_run --
  assert_eq "$(made)" "ab-mcp-fx-app" "sidecars after a new image"
  # The proxy comes again with its upstream.
  sed -i '/^ab-mcp-fx-srv /d' "$STUB_DIR/running"
  ab_run --
  assert_eq "$(made)" "ab-mcp-fx-srv ab-mcp-fx" "a new upstream"
  ab_run AB_RESTART=1 --
  assert_eq "$(made)" "ab-mcp-fx-srv ab-mcp-fx-app ab-mcp-fx ab-egress" "AB_RESTART=1"
}

# A Setting pins the image of a module (image_pins).
test_mcp_image_pin_by_setting() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://grafana.example"
  secrets grafana_sa
  ab_run --
  run_line ab-mcp-grafana | grep -F ' docker.io/grafana/mcp-grafana:latest -t ' > /dev/null || fail "the image of the manifest: $(run_line ab-mcp-grafana)"
  local pin; pin="docker.io/grafana/mcp-grafana@sha256:$(printf '0%.0s' {1..64})"
  config "GRAFANA_IMAGE=$pin"
  ab_run --
  assert_rc 0
  assert_no_out "unknown key|left out"
  run_line ab-mcp-grafana | grep -F " $pin -t streamable-http " > /dev/null || fail "the pin: $(run_line ab-mcp-grafana)"
  # An upgrade pulls the pin, not the image of the manifest.
  ab_run AB_UPGRADE=1 --
  grep -qx "podman pull -q $pin" "$STUB_DIR/calls" || fail "the pin not pulled: $(grep '^podman pull' "$STUB_DIR/calls")"
  if grep -q '^podman pull .*mcp-grafana:latest' "$STUB_DIR/calls"; then fail "the image of the manifest pulled"; fi
  # The podman commands work with this pin, and no warning is about images.
  assert_no_out "has \\[images\\]"
  # A value that is not the name of an image: left out, with the place.
  sed -i 's/^GRAFANA_IMAGE = .*/GRAFANA_IMAGE = "--privileged"/' "$CFG/config.toml"
  ab_run --
  assert_skipped grafana
  assert_out "'grafana' left out of this session: $CFG/config.toml:3: GRAFANA_IMAGE: not the name of an image"
}

# The names of module foo-bar are valid names of a module foo too. While
# foo-bar is in AB_MCP, foo cannot have its container, its network or its
# image, and all of them stay. After foo-bar leaves AB_MCP, foo gets them
# with its own mark.
format2_name_of_another() {  # <test name> <name> <TOML lines of foo...>
  setup "$1"
  local name="$2"
  mkdir -p "$AB/mcp/foo/img" "$AB/mcp/foo-bar/img"
  echo 'FROM foo' > "$AB/mcp/foo/img/Containerfile"; echo 'FROM foo-bar' > "$AB/mcp/foo-bar/img/Containerfile"
  v2_module foo "${@:3}"
  v2_module foo-bar '[builds.app]' 'image = "localhost/agentbox-foo-bar"' 'containerfile = "img/Containerfile"' 'context = "img"' \
    '[[networks]]' 'name = "ab-mcp-foo-bar"' 'internal = true' \
    '[[sidecars]]' 'name = "ab-mcp-foo-bar"' 'image = "app"' 'networks = ["ab-mcp-foo-bar"]'
  echo ab-mcp-foo-bar > "$STUB_DIR/networks_absent"
  config "AB_MCP=foo-bar foo"
  ab_run STUB_IMAGES_ABSENT=localhost/agentbox-foo-bar --
  ab_run --
  assert_skipped foo
  assert_out "'foo' left out of this session: $name belongs to MCP module 'foo-bar': use another name; open sessions keep what it already runs$"
  assert_eq "$(changes)" "" "changes by foo"
  assert_eq "$(cat "$STUB_DIR/network_labels") $(cat "$STUB_DIR/image_owner")" \
    "ab-mcp-foo-bar agentbox.module=foo-bar localhost/agentbox-foo-bar foo-bar" "the owner marks"
  assert_file_has "$(cache mcp-claude.json)" '"foo-bar"'
  : > "$CFG/config.toml"; config "AB_MCP=foo"
}

test_mcp_format2_container_of_another_module() {
  format2_name_of_another "${FUNCNAME[0]}" ab-mcp-foo-bar '[images]' 'app = "docker.io/x/a:1"' \
    '[[sidecars]]' 'name = "ab-mcp-foo-bar"' 'image = "app"' 'networks = ["ab-internal"]'
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  run_line ab-mcp-foo-bar | grep -F -- '--label agentbox.module=foo ' > /dev/null || fail "the container not of foo"
}

test_mcp_format2_network_of_another_module() {
  format2_name_of_another "${FUNCNAME[0]}" ab-mcp-foo-bar '[images]' 'app = "docker.io/x/a:1"' \
    '[[networks]]' 'name = "ab-mcp-foo-bar"' 'internal = true' \
    '[[sidecars]]' 'name = "ab-mcp-foo"' 'image = "app"' 'networks = ["ab-mcp-foo-bar"]'
  # The container of foo-bar uses the network at this start: podman does
  # not remove it. The end of the start removes the container.
  echo "ab-mcp-foo-bar ab-mcp-foo-bar" > "$STUB_DIR/netconns"
  ab_run --
  assert_skipped foo
  assert_out "ab-mcp-foo-bar belongs to MCP module 'foo-bar', which is not in AB_MCP, and agentbox cannot remove it yet: network ab-mcp-foo-bar is in use"
  [[ " $(started) " != *" ab-mcp-foo-bar "* ]] || fail "the container of foo-bar stays"
  : > "$STUB_DIR/netconns"
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_eq "$(cat "$STUB_DIR/network_labels")" "ab-mcp-foo-bar agentbox.module=foo" "the network of foo"
}

test_mcp_format2_image_of_another_module() {
  format2_name_of_another "${FUNCNAME[0]}" localhost/agentbox-foo-bar \
    '[builds.app]' 'image = "localhost/agentbox-foo-bar"' 'containerfile = "img/Containerfile"' 'context = "img"' \
    '[[sidecars]]' 'name = "ab-mcp-foo"' 'image = "app"' 'networks = ["ab-internal"]'
  ab_run --
  assert_rc 0
  assert_no_out "left out of this session"
  assert_eq "$(cat "$STUB_DIR/image_owner")" "localhost/agentbox-foo-bar foo" "the image of foo"
}

# A failure of podman leaves one module of format 2 out, with the reason of
# podman, and what it runs stays. A network that is not --internal and a
# missing Secret take it away. The agent config and the egress rules then
# do not have the module.
test_mcp_format2_left_out() {
  setup "${FUNCNAME[0]}"
  fx_v2
  sed -i 's/^format = 2$/&\negress = ["fx.example"]/' "$AB/mcp/fx/module.toml"
  config "AB_MCP=fx grafana" "GRAFANA_URL=https://grafana.example"
  secrets fx_tok grafana_sa
  ab_run --
  assert_rc 0
  assert_no_out "left out"
  assert_file_has "$(cache squid-allow.conf)" 'fx\.example'
  assert_file_has "$(cache mcp-pi.json)" '"fx"'
  left_out() {  # <reason, a pattern>
    assert_skipped fx
    assert_out "'fx' left out of this session: $1$"
    assert_file_lacks "$(cache squid-allow.conf)" 'fx\.example'
    assert_file_lacks "$(cache mcp-pi.json)" '"fx"'
    if session_args | grep FX > /dev/null; then fail "the session has a token of fx"; fi
    assert_file_has "$(cache mcp-claude.json)" '"grafana"'
  }
  ab_run AB_RESTART=1 STUB_RUN_FAIL=ab-mcp-fx-app --
  left_out "could not start ab-mcp-fx-app: stub: cannot start ab-mcp-fx-app; open sessions keep what it already runs"
  assert_eq "$(started)" "ab-egress ab-mcp-fx ab-mcp-fx-srv ab-mcp-grafana" "sidecars after a failure"
  ab_run --
  assert_no_out "left out"
  assert_file_has "$(cache squid-allow.conf)" 'fx\.example'
  ab_run STUB_NET_INTERNAL=false --
  left_out "podman network ab-mcp-fx is not --internal: .*: podman network rm ab-mcp-fx; what it ran is removed"
  assert_eq "$(started)" "ab-egress ab-mcp-grafana" "sidecars after the take-away"
  [[ ! -e "$(cache sidecars/ab-mcp-fx)" ]] || fail "the copies stay"
  # The generated Secret cannot be made.
  sed -i '/^fx_key$/d' "$STUB_DIR/secrets"
  ab_run STUB_SECRET_CREATE_FAIL=1 --
  left_out "could not create the Podman secret fx_key: database is locked; open sessions keep what it already runs"
  sed -i '/^fx_tok$/d' "$STUB_DIR/secrets"
  ab_run --
  left_out "missing podman secrets fx_tok .*"
}

# Two starts at the same time: the other start makes the network and the
# generated Secret first. This start uses them.
test_mcp_format2_two_starts() {
  setup "${FUNCNAME[0]}"
  fx_v2
  config "AB_MCP=fx"
  secrets fx_tok
  echo ab-mcp-fx > "$STUB_DIR/networks_absent"
  ab_run STUB_RACE="ab-mcp-fx fx_key" --
  assert_rc 0
  assert_no_out "left out|rror"
  grep -q '^podman network create ' "$STUB_DIR/calls" || fail "the network not tried"
  assert_eq "$(cat "$STUB_DIR/secret-fx_key")" other "the Secret of the other start"
  assert_eq "$(started)" "ab-egress ab-mcp-fx ab-mcp-fx-app ab-mcp-fx-srv" "sidecars"
}

# A stop signal while Go runs podman: podman ends, and the start leaves the
# module out. For a signal during the write of a copy, see
# TestSignalRemovesTheTemporaryCopy (internal/runtime).
test_mcp_format2_signal() {
  setup "${FUNCNAME[0]}"
  fx_v2
  config "AB_MCP=fx"
  secrets fx_tok
  mv "$T/bin/podman" "$T/bin/podman.stub"
  cat > "$T/bin/podman" <<MOD
#!/usr/bin/env bash
if [[ "\$*" == "run -d "*"--name ab-mcp-fx-app "* ]]; then
  trap 'echo stopped > "$T/podman-ended"; exit 1' TERM INT
  echo \$PPID > "$T/go.pid"
  while :; do sleep 0.1; done
fi
exec "$T/bin/podman.stub" "\$@"
MOD
  chmod +x "$T/bin/podman"
  ( ab_run --; echo "$RC" > "$T/rc" ) &
  local i pid=""
  for (( i = 0; i < 600; i++ )); do
    if [[ -s "$T/go.pid" ]]; then pid="$(cat "$T/go.pid")"; break; fi
    sleep 0.1
  done
  [[ -n "$pid" ]] || { fail "podman run did not start"; return 0; }
  kill -TERM "$pid"
  wait
  assert_eq "$(cat "$T/podman-ended" 2>/dev/null)" stopped "podman after the signal"
  assert_out "'fx' left out of this session: its start failed"
}

# A container that is there, but does not run (it crashed), starts again.
test_mcp_format2_stopped_container() {
  setup "${FUNCNAME[0]}"
  fx_v2
  config "AB_MCP=fx"
  secrets fx_tok
  ab_run --
  echo ab-mcp-fx-app > "$STUB_DIR/stopped"
  ab_run --
  assert_rc 0
  assert_eq "$(made)" "ab-mcp-fx-app" "sidecars after a crash of one"
}

# The copies of another module in AB_MCP hold the name of its container,
# also when the container is gone, and when the sidecar of this module has no
# file. Go checks the owner before it writes a copy. The mark of a module
# from git counts too, and its reason tells how to free the name.
test_mcp_format2_owner_of_copies() {
  setup "${FUNCNAME[0]}"
  local dir files side=('[images]' 'app = "docker.io/x/a:1"' '[[sidecars]]' 'name = "ab-mcp-foo-bar"' 'image = "app"' 'networks = ["ab-internal"]')
  dir="$(cache sidecars/ab-mcp-foo-bar)"
  v2_module foo-bar
  mkdir -p "$dir"; echo foo-bar > "$dir/.module"; echo theirs > "$dir/fx.conf"
  config "AB_MCP=foo-bar foo"
  for files in '' 'files = [{ file = "fx.conf", path = "/etc/fx.conf" }]'; do
    v2_module foo "${side[@]}" "$files"
    echo mine > "$AB/mcp/foo/fx.conf"
    ab_run --
    assert_skipped foo
    assert_out "'foo' left out of this session: ab-mcp-foo-bar belongs to MCP module 'foo-bar': use another name; "
    assert_eq "$(made)" "$([[ -n "$files" ]] || echo ab-egress)" "sidecars (files: '$files')"
    assert_eq "$(cat "$dir/.module") $(cat "$dir/fx.conf")" "foo-bar theirs" "the copies of foo-bar (files: '$files')"
  done
  # The container of foo-bar runs, and it has no copies.
  mv "$dir" "$T/old-copies"
  v2_module foo-bar "${side[@]}"
  ab_run --
  assert_skipped foo
  assert_eq "$(ls -A "$dir" 2>/dev/null)" "" "copies of foo for a container of foo-bar"
  # The mark of a module from git.
  setup "${FUNCNAME[0]}-git"
  git_module foo-bar 'format = 1' '[[servers]]' 'url = "https://foo.example/mcp"'
  v2_module foo "${side[@]}"
  config "AB_MCP=foo-bar foo"
  echo "ab-mcp-foo-bar x" > "$STUB_DIR/running"
  echo "ab-mcp-foo-bar agentbox.module=git:foo-bar" > "$STUB_DIR/labels"
  ab_run --
  assert_skipped foo
  assert_out "'foo' left out of this session: ab-mcp-foo-bar belongs to MCP module 'foo-bar' \\(from git\\): remove 'foo-bar' from AB_MCP or rename its source file; "
}

# Each podman call that fails leaves the module out with its reason. What
# the module runs stays, and nothing is made.
test_mcp_format2_podman_fails() {
  setup "${FUNCNAME[0]}"
  fx_v2
  config "AB_MCP=fx"
  secrets fx_tok
  ab_run STUB_IMAGES_ABSENT=localhost/agentbox-fx --
  assert_rc 0
  assert_no_out "left out"
  local running; running="$(started)"
  fails() {  # <the call, a pattern of bash> <reason, a pattern> [env...]
    ab_run "STUB_FAIL=$1" "${@:3}" --
    assert_skipped fx
    assert_out "'fx' left out of this session: $2; open sessions keep what it already runs$"
    assert_eq "$(made)" "" "sidecars after a failure of: $1"
    assert_eq "$(started)" "$running" "what runs after a failure of: $1"
  }
  fails "network exists ab-mcp-fx" "cannot look for the network ab-mcp-fx: stub: failed"
  fails "network inspect ab-mcp-fx *" "cannot inspect the network ab-mcp-fx: stub: failed"
  fails "image exists localhost/agentbox-fx" "cannot look for the image localhost/agentbox-fx: stub: failed"
  fails "images -q *reference=localhost/agentbox-fx *" "cannot inspect the image localhost/agentbox-fx: stub: failed"
  # bash lists the Secrets two times before Go does.
  fails "secret ls *" "cannot list the Podman secrets \\(podman secret ls failed\\)" STUB_FAIL_SKIP=2
  echo "FROM y" > "$AB/mcp/fx/img/Containerfile"
  fails "build *localhost/agentbox-fx*" "could not build localhost/agentbox-fx: stub: failed"
  ab_run --
  assert_rc 0
  assert_no_out "left out"
  echo ab-mcp-fx > "$STUB_DIR/networks_absent"
  fails "network create *ab-mcp-fx" "could not create the network ab-mcp-fx: stub: failed"
  # Podman can give more than one line: the first error is the reason.
  ab_run AB_RESTART=1 STUB_RUN_FAIL=ab-mcp-fx-srv STUB_RUN_ERR=$'Trying to pull...\nError: first\nError: second' --
  assert_skipped fx
  assert_out "left out of this session: could not start ab-mcp-fx-srv: first; "
}

# A new build records the old image, which goes at the end of the start, and
# keeps the date of the base image: the label agentbox.pulled, or the
# creation time of an image with no label. An image with the right
# fingerprint and the mark of a module that is not in AB_MCP is built again.
test_mcp_format2_rebuild() {
  setup "${FUNCNAME[0]}"
  fx_v2
  config "AB_MCP=fx"
  secrets fx_tok
  ab_run STUB_IMAGES_ABSENT=localhost/agentbox-fx --
  assert_rc 0
  built() { grep '^podman build .*-t localhost/agentbox-fx ' "$STUB_DIR/calls"; }
  assert_eq "$(built | grep -c 'agentbox.pulled')" 0 "a date for the first build"
  echo "localhost/agentbox-fx 1700000000" > "$STUB_DIR/image_pulled"
  echo "FROM y" > "$AB/mcp/fx/img/Containerfile"
  ab_run STUB_PULL_NEW=localhost/agentbox-fx --
  assert_rc 0
  assert_eq "$(built | grep -c -- ' --label agentbox.pulled=1700000000 ')" 1 "the build with the date of the label"
  grep -qx 'podman rmi id-localhost/agentbox-fx' "$STUB_DIR/calls" || fail "the replaced image not removed"
  : > "$STUB_DIR/image_pulled"
  echo "FROM z" > "$AB/mcp/fx/img/Containerfile"
  ab_run STUB_IMAGE_CREATED=1690000000 --
  assert_eq "$(built | grep -c -- ' --label agentbox.pulled=1690000000 ')" 1 "the build with the creation time"
  ab_run --
  assert_eq "$(built)" "" "a build without a change"
  echo "localhost/agentbox-fx gone" > "$STUB_DIR/image_owner"
  ab_run --
  assert_rc 0
  assert_eq "$(built | grep -c 'agentbox.module=fx')" 1 "the build of an image of a module that is not in AB_MCP"
  assert_eq "$(cat "$STUB_DIR/image_owner")" "localhost/agentbox-fx fx" "the owner of the image"
}

# A warning of the manifest reaches the user, also when the start of the
# module fails.
test_mcp_format2_warnings() {
  setup "${FUNCNAME[0]}"
  fx_v2
  printf '%s\n' '[[warnings]]' 'text = "fx sees all"' >> "$AB/mcp/fx/module.toml"
  config "AB_MCP=fx"
  secrets fx_tok
  ab_run --
  assert_rc 0
  assert_no_out "left out"
  assert_out "^agentbox: warning: fx sees all$"
  ab_run AB_RESTART=1 STUB_RUN_FAIL=ab-mcp-fx-app --
  assert_skipped fx
  assert_out "^agentbox: warning: fx sees all$"
}

# Two starts replace the network of a module that is not in AB_MCP. The
# other start made it already (rm or create fails), or only removed it.
test_mcp_format2_two_starts_new_owner() {
  setup "${FUNCNAME[0]}"
  fx_v2
  config "AB_MCP=fx"
  secrets fx_tok
  local at
  for at in rm create gone; do
    echo "ab-mcp-fx agentbox.module=other" > "$STUB_DIR/network_labels"
    : > "$STUB_DIR/networks_absent"
    ab_run "STUB_NET_RACE=$at ab-mcp-fx agentbox.module=fx" --
    assert_rc 0
    assert_no_out "left out"
    assert_eq "$(cat "$STUB_DIR/network_labels")" "ab-mcp-fx agentbox.module=fx" "the network ($at)"
    grep -q '^podman network rm ab-mcp-fx$' "$STUB_DIR/calls" || fail "$at: no network rm"
  done
  # The other start made it for another module: not accepted.
  echo "ab-mcp-fx agentbox.module=other" > "$STUB_DIR/network_labels"
  ab_run "STUB_NET_RACE=create ab-mcp-fx agentbox.module=third" --
  assert_skipped fx
  assert_out "could not create the network ab-mcp-fx: "
}

# An image that podman cannot pull does not stop AB_UPGRADE=1: a warning for
# each one, also for nginx, and the start goes on. No record says that the
# image of today is an old one.
test_upgrade_pull_fails() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://grafana.example" "GRAFANA_IMAGE=localhost/my-grafana:dev"
  secrets grafana_sa
  ab_run AB_UPGRADE=1 STUB_PULL_FAIL=1 --
  assert_rc 0
  assert_out "^agentbox: warning: pull of localhost/my-grafana:dev failed: this start does not upgrade it$"
  assert_out "^agentbox: warning: pull of docker.io/library/nginx:alpine failed: this start does not upgrade it$"
  assert_no_out "left out"
  run_line ab-mcp-grafana | grep -F ' localhost/my-grafana:dev -t ' > /dev/null || fail "grafana not started with its image"
  assert_eq "$(grep -c '^podman build .*--pull' "$STUB_DIR/calls")" 2 "the builds of the upgrade"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "no session"
  if grep '^podman rmi .*\(my-grafana\|nginx\)' "$STUB_DIR/calls"; then fail "an image in use removed"; fi
  # The start stops before the cleanup: the records stay. The cleanup of the
  # next start keeps the images in use.
  ab_run AB_UPGRADE=1 STUB_PULL_FAIL=1 "STUB_FAIL=build *" --
  [[ "$RC" != 0 ]] || fail "the start went on after a failed build"
  assert_file_has "$(cache retired-images)" '^localhost/my-grafana:dev '
  ab_run --
  assert_rc 0
  if grep '^podman rmi .*\(my-grafana\|nginx\)' "$STUB_DIR/calls"; then fail "an image in use removed later"; fi
  assert_eq "$(cat "$(cache retired-images)")" "" "the records after the cleanup"
}

# Ctrl-C during a pull stops the upgrade: podman catches SIGINT and exits
# with status 1, as after a failed pull. The replaced image has a record, and
# the next start removes it.
test_upgrade_ctrl_c() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://grafana.example"
  secrets grafana_sa
  mv "$T/bin/podman" "$T/bin/podman.stub"
  cat > "$T/bin/podman" <<MOD
#!/usr/bin/env bash
if [[ "\$1" == pull && ! -e "$T/interrupted" ]]; then
  "$T/bin/podman.stub" "\$@"
  touch "$T/interrupted"
  kill -INT "\$PPID"
  exit 1
fi
exec "$T/bin/podman.stub" "\$@"
MOD
  chmod +x "$T/bin/podman"
  mkdir "$T/tmp"
  : > "$STUB_DIR/calls"
  # "env --default-signal=INT" undoes the ignored SIGINT of a background job.
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" TMPDIR="$T/tmp" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 AB_UPGRADE=1 \
    STUB_PULL_NEW="docker.io/grafana/mcp-grafana:latest docker.io/library/nginx:alpine" \
    env --default-signal=INT bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 130
  assert_eq "$(grep -cE '^podman (pull|build|run) ' "$STUB_DIR/calls")" 1 "pulls, builds and containers"
  assert_no_out "warning: pull of"
  assert_eq "$(ls -A "$T/tmp")" "" "temporary files after the EXIT trap"
  ab_run --
  assert_rc 0
  grep -qx 'podman rmi id-docker.io/grafana/mcp-grafana:latest' "$STUB_DIR/calls" || fail "the replaced image not removed"
}

# A pin that podman cannot pull leaves the grafana of the open sessions. With
# an image that it can pull, the container is made again. Without a container
# that runs, podman run pulls the image.
test_mcp_image_pin_wrong() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://grafana.example"
  secrets grafana_sa
  ab_run --
  assert_eq "$(grep -cE '^podman (pull|image exists docker.io/grafana)' "$STUB_DIR/calls")" 0 "calls for the image at the first start"
  local running pin=docker.io/grafana/mcp-grafana:0.7.0
  running="$(cat "$STUB_DIR/running")"
  config "GRAFANA_IMAGE=$pin"
  ab_run STUB_IMAGES_ABSENT=$pin "STUB_FAIL=pull *" --
  assert_skipped grafana
  assert_out "'grafana' left out of this session: could not get the image $pin for ab-mcp-grafana: stub: failed; open sessions keep what it already runs$"
  assert_eq "$(changes)" "" "changes with a wrong pin"
  assert_eq "$(cat "$STUB_DIR/running")" "$running" "what runs with a wrong pin"
  ab_run STUB_IMAGES_ABSENT=$pin --
  assert_rc 0
  assert_no_out "left out"
  assert_eq "$(grep -E "^podman (pull|rm .*ab-mcp-grafana|run -d .*ab-mcp-grafana)" "$STUB_DIR/calls" | awk '{ print $2 }' | paste -sd ' ' -)" \
    "pull rm run" "the order of the calls for a good pin"
}

# setup does not ask for a setting that is only an image pin. Thus the
# answers of a script from before the pin still fit: the token goes to the
# Secret, and nothing of it to config.toml. A pin in config.toml stays.
test_setup_image_pin() {
  setup "${FUNCNAME[0]}"
  copy_command
  local grafana trivy
  : > "$CFG/config.toml"
  grafana="$(setup_entry grafana)"; trivy="$(setup_entry Trivy)"
  setup_run "$grafana\nhttps://grafana.example\nglsa_token\n$trivy\ns\n"
  assert_rc 0
  assert_eq "$(cat "$STUB_DIR/secret-grafana_sa")" "glsa_token" "the Secret"
  assert_file_has "$CFG/config.toml" '^AB_TRIVY = true$'
  assert_file_lacks "$CFG/config.toml" 'glsa_token|GRAFANA_IMAGE'
  assert_no_out "glsa_token"
  # The menu shows the pin. An edit of the module says where to change it,
  # and the save keeps it.
  config "GRAFANA_IMAGE=docker.io/grafana/mcp-grafana:0.7.0"
  setup_run "e $grafana\nhttps://two.example\n\ns\n"
  assert_rc 0
  assert_out "GRAFANA_IMAGE=docker.io/grafana/mcp-grafana:0.7.0 · secret"
  assert_out "GRAFANA_IMAGE \\(setting of grafana, image pin: .*\\): to change it, edit $CFG/config.toml$"
  assert_no_out "GRAFANA_IMAGE .*Enter keeps it"
  assert_file_has "$CFG/config.toml" '^GRAFANA_URL = "https://two.example"$'
  assert_file_has "$CFG/config.toml" '^GRAFANA_IMAGE = "docker.io/grafana/mcp-grafana:0.7.0"$'
  # The rule is for each module. The menu asks for a pin that the manifest
  # uses for something else too.
  v2_module pins '[settings.ONLY]' '[settings.BOTH]' '[images]' 'a = "docker.io/x/a:1"' 'b = "docker.io/x/b:1"' \
    '[image_pins]' 'a = "ONLY"' 'b = "BOTH"' '[[sidecars]]' 'name = "ab-mcp-pins"' 'image = "a"' 'networks = ["ab-internal"]' \
    '[[sidecars]]' 'name = "ab-mcp-pins-b"' 'image = "b"' 'networks = ["ab-internal"]' \
    '[[warnings]]' 'text = "an image of yours"' 'when = { setting = "BOTH", set = true }'
  setup_run "e $(setup_entry pins)\nb2\nq\ny\n"
  assert_out "BOTH \\(setting of pins, optional\\) .*Enter keeps it"
  assert_out "ONLY \\(setting of pins, image pin\\): to change it"
  assert_no_out "ONLY .*Enter keeps it"
}

# uninstall removes a network with the mark of a module and a name ab-*,
# also when no container uses it.
test_uninstall_network_mark() {
  setup "${FUNCNAME[0]}"
  printf '%s\n' ab-mcp-fx ab-lab yours > "$STUB_DIR/networks"
  printf '%s\n' "ab-mcp-fx agentbox.module=fx" "yours agentbox.module=fx" > "$STUB_DIR/network_labels"
  uninstall_run --yes
  assert_rc 0
  assert_out "^removed network ab-mcp-fx$"
  assert_eq "$(paste -sd' ' "$STUB_DIR/networks")" "ab-lab yours" "networks left"
}

# uninstall keeps an image that only an image pin names, from each registry
# and with a short name, and names it. The images of the manifest go.
test_uninstall_image_pin() {
  setup "${FUNCNAME[0]}"
  local pin
  for pin in docker.io/grafana/mcp-grafana:0.7.0 localhost/my-grafana:dev my-grafana:dev; do
    : > "$CFG/config.toml"; config "GRAFANA_IMAGE=$pin"
    uninstall_run --yes
    assert_rc 0
    assert_out "^kept image $pin: a setting of yours names it\\. If you do not need it, remove it: podman rmi $pin$"
    if grep -qxF "podman rmi $pin" "$STUB_DIR/calls"; then fail "the image $pin removed"; fi
    assert_out "^removed image docker.io/grafana/mcp-grafana:latest$"
  done
  # A pin that is not on this host: no line. A pin that agentbox names too
  # goes as before.
  : > "$CFG/config.toml"; config "GRAFANA_IMAGE=my-grafana:dev"
  STUB_IMAGES_ABSENT=my-grafana:dev uninstall_run --yes
  assert_no_out "^kept image"
  : > "$CFG/config.toml"; config "GRAFANA_IMAGE=docker.io/library/nginx:alpine"
  uninstall_run --yes
  assert_out "^removed image docker.io/library/nginx:alpine$"
  assert_no_out "^kept image"
}

# A fixture Script module (a manifest and an mcp.sh) starts with the bash
# helpers that an mcp.sh calls: secret_exists, secret_store, sidecar_dir,
# sidecar_copy, start_sidecar, ab_warn. Its code gets the data of the
# manifest from the Go reader. A start that fails gives the reasons of
# ab_reason and ab_error. The helpers stay until Script modules stop
# loading (ticket 40).
test_mcp_script_module_fixture_starts() {
  setup "${FUNCNAME[0]}"
  manifest_module fix 'format = 1' 'own_secrets = ["key"]' '[settings.FIX_FAIL]' \
    '[images]' 'app = "docker.io/x/fix:1"' '[[servers]]' 'name = "fix"' 'url = "http://ab-mcp-fix:8080/mcp"' 'caller = true'
  printf 'fix conf\n' > "$CFG/mcp.local/fix/fix.conf"
  printf '%s\n' 'mcp_start() {' \
    '  if [[ -n "$FIX_FAIL" ]]; then ab_reason "fix reason"; ab_error "fix error"; return 1; fi' \
    '  ab_warn "fix warns"' \
    '  secret_exists "${MCP_SECRET[key]}" || printf v | secret_store "${MCP_SECRET[key]}"' \
    '  local dir copy' \
    '  dir="$(sidecar_dir ab-mcp-fix)"' \
    '  copy="$(sidecar_copy ab-mcp-fix "$MCP_DIR/fix.conf" app.conf)"' \
    "  echo \"dir=\${dir#\"\$HOME/\"} copy=\${copy#\"\$HOME/\"}\" > '$T/fix-out'" \
    '  start_sidecar ab-mcp-fix -v "$copy:/etc/app.conf:ro,Z" "${MCP_IMAGE[app]}"' \
    '}' > "$CFG/mcp.local/fix/mcp.sh"
  config "AB_MCP=fix"
  ab_run --
  assert_rc 0
  assert_no_out "'fix' left out"
  assert_out "^agentbox: warning: fix warns$"
  grep -qx 'fix_key' "$STUB_DIR/secrets" || fail "secret_store did not make fix_key"
  assert_eq "$(cat "$T/fix-out" 2>/dev/null)" "dir=.cache/agentbox/sidecars/ab-mcp-fix copy=.cache/agentbox/sidecars/ab-mcp-fix/app.conf" \
    "the paths of sidecar_dir and sidecar_copy"
  assert_eq "$(cat "$(cache sidecars/ab-mcp-fix/app.conf)" 2>/dev/null)" "fix conf" "the copy, with the name that sidecar_copy got"
  assert_eq "$(cat "$(cache sidecars/ab-mcp-fix/.module)" 2>/dev/null)" "fix" "the owner mark of the copies"
  run_line ab-mcp-fix | grep -q 'docker.io/x/fix:1' || fail "the sidecar of the fixture did not start"
  assert_file_has "$(cache mcp-claude.json)" '"fix": .*"Bearer \$\{AB_MCP_TOKEN_FIX\}"'
  # A start that fails: the reasons of ab_reason and ab_error.
  ab_run FIX_FAIL=1 --
  assert_skipped fix
  assert_out "'fix' left out of this session: fix reason;fix error; open sessions keep what it already runs$"
}

# One rule for each module (ticket 17): a link in the directory of a
# shared module or of a module in mcp.local/ makes the module broken. The
# start leaves it out, and its sidecars stay. A copy of the file in place
# of the link works.
test_mcp_link_in_module_left_out() {
  setup "${FUNCNAME[0]}"
  manifest_module tool 'format = 1' '[[servers]]' 'name = "tool"' 'url = "https://tool.example/mcp"'
  printf 'x\n' > "$T/notes"
  ln -s "$T/notes" "$CFG/mcp.local/tool/notes"
  ln -s README.md "$AB/mcp/context7/link"
  printf 'ab-mcp-tool x\n' >> "$STUB_DIR/running"
  config "AB_MCP=tool"
  ab_run --
  assert_skipped tool
  assert_skipped context7
  local why="not a file or a directory: a Module can have only files and directories; replace a link or a special file with a regular file \\(not-a-file\\)$"
  assert_out "MCP module 'tool' left out of this session: $CFG/mcp\\.local/tool/notes: $why"
  assert_out "MCP module 'context7' left out of this session: $AB/mcp/context7/link: $why"
  grep -qx 'podman rm -f -v ab-mcp-tool' "$STUB_DIR/calls" && fail "a sidecar of a broken module removed"
  rm "$CFG/mcp.local/tool/notes" "$AB/mcp/context7/link"
  cp "$T/notes" "$CFG/mcp.local/tool/notes"
  ab_run --
  assert_rc 0
  assert_no_out "left out"
  assert_file_has "$(cache mcp-claude.json)" '"tool"'
}

# A failure of the Go reader of a manifest at a start: the start leaves
# the module out, keeps its sidecars and goes on. The message of the
# reader shows one time, also when the start reads the module again.
test_mcp_reader_failure_shows_once() {
  setup "${FUNCNAME[0]}"
  manifest_module tool 'format = 1' '[[servers]]' 'name = "tool"' 'url = "https://tool.example/mcp"'
  printf '%s\n' '#!/bin/sh' \
    "case \"\$*\" in *manifest-load*mcp.local/tool) echo 'reader fault' >&2; exit 1 ;; esac" \
    "exec '$BIN' \"\$@\"" > "$T/binary-wrapper"
  chmod +x "$T/binary-wrapper"
  printf 'ab-mcp-tool x\n' >> "$STUB_DIR/running"
  config "AB_MCP=tool"
  ab_run AGENTBOX_BINARY="$T/binary-wrapper" --
  assert_skipped tool
  assert_out "MCP module 'tool' left out of this session: $CFG/mcp\\.local/tool/module\\.toml: the reader of the manifest failed$"
  assert_eq "$(grep -c '^reader fault$' "$T/out")" 1 "the messages of the reader"
  grep -qx 'podman rm -f -v ab-mcp-tool' "$STUB_DIR/calls" && fail "a sidecar of the module removed"
  return 0
}

# The messages for the author of a module. A copy of a module.toml with
# [images] and no mcp.sh starts no sidecar: a warning, one time for each
# start. The module stays in the start. own_secrets has two forms of
# duplicate-secret.
test_mcp_manifest_module_author_messages() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/mcp.local/github"
  cp "$AB/mcp/github/module.toml" "$CFG/mcp.local/github/"
  config "AB_MCP=github"
  secrets github_pat
  ab_run --
  assert_rc 0
  local w="warning: MCP module 'github' has \\[images\\] in $CFG/mcp.local/github/module.toml and no mcp.sh, so no sidecar starts: copy the full directory of the module \\(README, Writing a module\\)$"
  assert_out "$w"
  assert_eq "$(grep -cE -- "$w" "$T/out")" 1 "the warnings for one start"
  assert_file_has "$(cache mcp-claude.json)" '"github"'
  assert_no_out "'context7' has \\[images\\]"
  # The full copy: no warning.
  cp "$AB/mcp/github/"* "$CFG/mcp.local/github/"
  ab_run --
  assert_rc 0
  assert_no_out "has \\[images\\]"
  manifest_module a 'format = 1' 'own_secrets = ["db"]' '[secrets.db]' '[[servers]]' 'name = "a"' 'url = "https://a.example/mcp"'
  : > "$CFG/config.toml"; config "AB_MCP=a"
  ab_run --
  assert_skipped a
  assert_out "'a' left out of this session: .*/a/module.toml:2: own_secrets: 'db' is also in \\[secrets\\]: keep it in one place \\(duplicate-secret\\)$"
  manifest_module a 'format = 1' 'own_secrets = ["db", "db"]' '[[servers]]' 'name = "a"' 'url = "https://a.example/mcp"'
  ab_run --
  assert_skipped a
  assert_out "'a' left out of this session: .*/a/module.toml:2: own_secrets: 'db' is two times in own_secrets: keep it one time \\(duplicate-secret\\)$"
  # With git rules, the check uses the prefix git_a_ (the conformance
  # case rules-git-own-secret-duplicate gives only the code).
  manifest_module a 'format = 1' 'rules = "git"' 'own_secrets = ["db", "db"]' '[[servers]]' 'url = "https://a.example/mcp"'
  ab_run --
  assert_skipped a
  assert_out "'a' left out of this session: .*/a/module.toml:3: own_secrets: 'db' is two times in own_secrets: keep it one time \\(duplicate-secret\\)$"
  # A server with no name: the message names the server, not a name key.
  manifest_module a 'format = 1' 'rules = "git"' '[[servers]]' 'url = "https://a.example/mcp"' \
    '[[servers]]' 'url = "https://a.example/2/mcp"'
  ab_run --
  assert_skipped a
  assert_out "'a' left out of this session: .*/a/module.toml:5: servers.1: the server 'a' is in the manifest two times \\(a server with no name has the module name\\) \\(duplicate-server\\)$"
}

# A program that the top level of mcp.sh starts in the background does not
# hold the check of the module (mcp_bind_check).
test_mcp_manifest_module_code_starts_a_program() {
  setup "${FUNCNAME[0]}"
  manifest_module a 'format = 1' '[[servers]]' 'name = "a"' 'url = "http://ab-mcp-a:8080/mcp"'
  # The program waits for a release file, up to 60 seconds. If the check
  # waits for the program, the program gives up and leaves a mark.
  printf '%s\n' "( : > '$T/started'; i=0; while [ ! -e '$T/release' ]; do i=\$((i + 1)); [ \$i -lt 600 ] || { : > '$T/gave-up'; exit 0; }; sleep 0.1; done ) &" \
    'mcp_check() { echo "A is bad"; }' > "$CFG/mcp.local/a/mcp.sh"
  config "AB_MCP=a"
  ab_run --
  [[ -e "$T/started" ]] || fail "the program of the top level of mcp.sh did not start"
  [[ -e "$T/gave-up" ]] && fail "the check waited for a program of the top level of mcp.sh"
  : > "$T/release"
  assert_skipped a
  assert_out "a' left out of this session: A is bad$"
}

# A rollback to v0.2.0 sources the mcp.sh of a v0.2.1 module in mcp.local/,
# and sets no setting of its manifest. Its mcp_check must give a reason,
# not stop the start under set -u.
test_shared_module_check_without_settings() {
  local m out
  for m in github tabularis; do
    out="$(set -euo pipefail; source "$ROOT/mcp/$m/mcp.sh"; mcp_check)" || fail "$m: mcp_check stops without its settings"
    [[ -n "$out" ]] || fail "$m: mcp_check gives no reason without its settings"
  done
}

# The built-in checks at a start. The settings of v0.2.0 work with no
# change, and the start does not change the file. A failed check leaves
# the module out and names the place of the value. The edges of the
# checks are in tests/manifest.
test_mcp_manifest_module_checks() {
  setup "${FUNCNAME[0]}"
  manifest_module a 'format = 1' '[settings.A_PORT]' 'check = "port"' '[settings.A_TEAMS]' 'list = true' 'check = "name"' \
    '[settings.A_CA]' 'check = "file"' '[[servers]]' 'for_each = "A_TEAMS"' 'name = "a-{item}"' 'url = "http://ab-mcp-a:{A_PORT}/mcp"'
  echo ca > "$T/ca.pem"
  config "AB_MCP=a" 'A_PORT = "47821"' 'A_TEAMS = "x,y"' "A_CA=$T/ca.pem"
  cp "$CFG/config.toml" "$T/config.before"
  ab_run --
  assert_rc 0
  assert_no_out "'a' left out"
  assert_eq "$(json_keys "$(cache mcp-claude.json)")" "context7 a-x a-y" "the servers of a list as a string with commas"
  assert_file_has "$(cache mcp-claude.json)" '"url": "http://ab-mcp-a:47821/mcp"'
  cmp -s "$CFG/config.toml" "$T/config.before" || fail "the start changed config.toml"
  sed -i 's/^A_PORT = .*/A_PORT = 47821/' "$CFG/config.toml"
  ab_run --
  assert_rc 0
  assert_file_has "$(cache mcp-claude.json)" '"url": "http://ab-mcp-a:47821/mcp"'
  # Values from the environment: a list with a space, and a port.
  ab_run A_PORT=5000 A_TEAMS="p q" --
  assert_rc 0
  assert_eq "$(json_keys "$(cache mcp-claude.json)")" "context7 a-p a-q" "the servers of a list from the environment"
  assert_file_has "$(cache mcp-claude.json)" '"url": "http://ab-mcp-a:5000/mcp"'
  ab_run A_PORT=0 --
  assert_skipped a
  assert_out "'a' left out of this session: environment: A_PORT: .* \(port\)$"
  # A missing file: status 1, so the access goes.
  sed -i "s#^A_CA = .*#A_CA = \"$T/no.pem\"#" "$CFG/config.toml"
  ab_run --
  assert_skipped a
  assert_out "'a' left out of this session: $CFG/config.toml:4: A_CA: not a file that agentbox can read \(file\)$"
  # A file that exists and cannot be read: status 1 too. Root can read it.
  if (( EUID )); then
    chmod 000 "$T/ca.pem"
    sed -i "s#^A_CA = .*#A_CA = \"$T/ca.pem\"#" "$CFG/config.toml"
    ab_run --
    chmod 600 "$T/ca.pem"
    assert_skipped a
    assert_out "'a' left out of this session: $CFG/config.toml:4: A_CA: not a file that agentbox can read \(file\)$"
  fi
  # At status 1, the secrets with for_each of a list that passed its check
  # are there (the setup menu shows them).
  manifest_module b 'format = 1' '[settings.B_TEAMS]' 'list = true' 'check = "name"' '[settings.B_URL]' 'required = true' \
    '[secrets."tok_{item}"]' 'for_each = "B_TEAMS"' '[[servers]]' 'name = "b"' 'url = "https://b.example/mcp"'
  local out
  out="$( SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" B_TEAMS="x y"
    set -euo pipefail
    source "$AB/lib/paths.sh"; source "$AB/lib/config.sh"; source "$AB/lib/toml.sh"; source "$AB/lib/mcp.sh"; source "$AB/lib/egress.sh"
    rc=0; mcp_load b || rc=$?
    echo "$rc ${MCP_SECRETS[*]}" )"
  assert_eq "$out" "1 b_tok_x b_tok_y" "the status and the secrets of a module with a missing setting"
  # A bad egress host from a substitution leaves out this module only.
  manifest_module a 'format = 1' 'egress = ["{A_URL.base}"]' '[settings.A_URL]' 'check = "url"' \
    '[[servers]]' 'name = "a"' 'url = "https://a.example/mcp"'
  ab_run A_URL=https://a.example/p --
  assert_skipped a
  assert_out "'a' left out of this session: .*/a/module.toml:2: egress: 'https://a.example/p' .*\(bad-egress-host\)$"
  assert_file_has "$(cache mcp-claude.json)" '"context7"'
  # A control character in a substituted value: only the file check lets
  # one through, from a file name.
  printf 'ca\n' > "$T/a"$'\t'"b"
  manifest_module a 'format = 1' '[settings.A_CA]' 'check = "file"' \
    '[[servers]]' 'name = "a"' 'url = "https://a.example/{A_CA}"'
  ab_run A_CA="$T/a"$'\t'"b" --
  assert_skipped a
  assert_out "'a' left out of this session: .*the value has a \\|, a control character or a space \(bad-value\)$"
  # A file name with a byte that is not UTF-8: its own reason.
  printf 'ca\n' > "$T/caf"$'\xe9'
  ab_run A_CA="$T/caf"$'\xe9' --
  assert_skipped a
  assert_out "'a' left out of this session: .*the value has bytes that are not UTF-8 \(bad-value\)$"
  # {module} has no fields: the reason says so.
  manifest_module a 'format = 1' '[[servers]]' 'name = "a"' 'url = "http://ab-mcp-{module.host}:8080/mcp"'
  ab_run --
  assert_skipped a
  assert_out "'a' left out of this session: .*/a/module.toml:2: servers.0.url: \{module.host\}: \{module\} has no fields \(bad-substitution\)$"
}

# The code of a manifest module can leave it out, with a reason. The output
# of its mcp_check removes its access. An old MCP_* variable in its mcp.sh
# keeps its sidecars. What its mcp.sh prints goes to stderr, not into the
# reason.
test_mcp_manifest_module_code_left_out() {
  setup "${FUNCNAME[0]}"
  manifest_module a 'format = 1' '[[servers]]' 'name = "a"' 'url = "http://ab-mcp-a:8080/mcp"'
  printf '%s\n' 'echo "a is sourced"' 'mcp_check() { echo "A is bad"; }' \
    'mcp_start() { start_sidecar ab-mcp-a docker.io/x/a:1; }' > "$CFG/mcp.local/a/mcp.sh"
  printf 'ab-mcp-a x\n' >> "$STUB_DIR/running"
  config "AB_MCP=a"
  ab_run --
  assert_skipped a
  assert_out "a' left out of this session: A is bad$"
  assert_out "^a is sourced$"
  grep -qx 'podman rm -f -v ab-mcp-a' "$STUB_DIR/calls" || fail "sidecar kept after a failed mcp_check"
  # On its own: only the reason is on stdout.
  local out
  out="$( SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache"
    set -euo pipefail
    source "$AB/lib/paths.sh"; source "$AB/lib/config.sh"; source "$AB/lib/toml.sh"; source "$AB/lib/mcp.sh"; source "$AB/lib/egress.sh"
    mcp_load a; mcp_bind a --check 2>"$T/err" )" || true
  assert_eq "$out" "A is bad" "the stdout of mcp_bind"
  assert_eq "$(cat "$T/err")" "a is sourced" "the stderr of mcp_bind"
  printf '%s\n' 'MCP_CONFIG=()' 'mcp_start() { start_sidecar ab-mcp-a docker.io/x/a:1; }' > "$CFG/mcp.local/a/mcp.sh"
  printf 'ab-mcp-a x\n' >> "$STUB_DIR/running"
  ab_run --
  assert_skipped a
  assert_out "a' left out of this session: .*/a/mcp.sh sets MCP_CONFIG of the old format.*keep one"
  grep -qx 'podman rm -f -v ab-mcp-a' "$STUB_DIR/calls" && fail "sidecar removed for an old MCP_* variable"
  run_line ab-mcp-a && fail "a sidecar of a module with an old MCP_* variable started"
  # An mcp.sh that bash cannot parse leaves the module out. The sidecar stays.
  printf '%s\n' 'if' > "$CFG/mcp.local/a/mcp.sh"
  printf 'ab-mcp-a x\n' >> "$STUB_DIR/running"
  ab_run --
  assert_skipped a
  assert_out "a' left out of this session: its mcp.sh does not parse"
  grep -qx 'podman rm -f -v ab-mcp-a' "$STUB_DIR/calls" && fail "sidecar removed for an mcp.sh that does not parse"
  # "declare -g" goes past the locals of mcp_bind: it is refused too.
  printf '%s\n' 'declare -g MCP_URL=x' > "$CFG/mcp.local/a/mcp.sh"
  ab_run --
  assert_out "a' left out of this session: .*/a/mcp.sh sets a variable of the old format with declare -g"
  # An exit or an unset variable at the top level of its mcp.sh leaves it
  # out, also with status 0 or 1. The sidecar stays.
  local stop
  for stop in 'exit 0' 'exit 1' 'echo "$NOT_SET"'; do
    printf '%s\n' "$stop" > "$CFG/mcp.local/a/mcp.sh"
    printf 'ab-mcp-a x\n' >> "$STUB_DIR/running"
    ab_run --
    assert_skipped a
    assert_out "a' left out of this session: .*/a/mcp.sh stops at its top level with status [01]"
    grep -qx 'podman rm -f -v ab-mcp-a' "$STUB_DIR/calls" && fail "sidecar removed for '$stop' in its mcp.sh"
  done
  return 0
}

# A manifest module is left out with the reason: a missing required
# setting (status 1: its access goes), and a broken manifest (status 2).
test_mcp_manifest_module_left_out() {
  setup "${FUNCNAME[0]}"
  local srv=('[[servers]]' 'name = "a"' 'url = "https://a.example/mcp"')
  manifest_module a 'format = 1' '[settings.A_URL]' 'required = true' "${srv[@]}"
  config "AB_MCP=a"
  ab_run --
  assert_skipped a
  assert_out "MCP module 'a' left out of this session: it needs A_URL in $CFG/config.toml \(agentbox setup\)"
  # A default applies to a setting that is not set.
  manifest_module a 'format = 1' '[settings.A_URL]' 'required = true' 'default = "https://a.example"' "${srv[@]}"
  ab_run --
  assert_rc 0
  assert_no_out "'a' left out"
  manifest_module a 'format = 2' "${srv[@]}"
  ab_run --
  assert_skipped a
  assert_out "'a' left out of this session: .*/a/module.toml:1: format 2 for your Modules and Modules from git comes in a later agentbox release; run .agentbox update. \(newer-format\)$"
  manifest_module a 'format = 0' "${srv[@]}"
  ab_run --
  assert_skipped a
  assert_out "'a' left out of this session: .*/a/module.toml:1: .*\(bad-format\)"
  manifest_module a 'format = 1' 'colour = "red"' "${srv[@]}"
  ab_run --
  assert_skipped a
  assert_out "'a' left out of this session: .*/a/module.toml:2: .*\(unknown-key\)"
  manifest_module git 'format = 1' "${srv[@]}"
  sed -i 's/^AB_MCP = .*/AB_MCP = ["git"]/' "$CFG/config.toml"
  ab_run --
  assert_skipped git
  assert_out "'git' left out of this session: .*/git/module.toml: .*\(reserved-name\)"
}

# A module with a reserved setting name does not start. Its sidecars stay,
# as for a module that cannot start. The other modules start.
test_mcp_reserved_setting_left_out() {
  setup "${FUNCNAME[0]}"
  local srv=('[[servers]]' 'name = "tracker"' 'url = "https://t.example/mcp"') key
  manifest_module notes 'format = 1' '[[servers]]' 'name = "notes"' 'url = "https://n.example/mcp"'
  manifest_module tracker 'format = 1' '[settings.TRACKER_SITE]' '[settings.SETUP_MODE]' '[settings.SCRIPT_DIR]' "${srv[@]}"
  printf '%s\n' "mcp_start() { touch '$T/started'; }" > "$CFG/mcp.local/tracker/mcp.sh"
  config "AB_MCP=tracker notes" "TRACKER_SITE=acme" "SETUP_MODE=x"
  # What an earlier start of tracker runs: a marked sidecar.
  printf 'ab-mcp-tracker x\n' >> "$STUB_DIR/running"
  printf 'ab-mcp-tracker agentbox.module=tracker\n' >> "$STUB_DIR/labels"
  ab_run --
  assert_skipped tracker
  grep -qxF "agentbox: warning: MCP module 'tracker' left out of this session: SETUP_MODE is a reserved name: rename this setting" "$T/out" \
    || fail "no reserved-name warning for the first reserved setting"
  assert_no_out "unknown key|SCRIPT_DIR is a reserved"
  grep -q '^podman rm -f.* ab-mcp-tracker' "$STUB_DIR/calls" && fail "the sidecar of tracker went"
  [[ " $(started) " == *" ab-mcp-tracker "* ]] || fail "the sidecar of tracker stopped"
  [[ ! -e "$T/started" ]] || fail "the code of tracker ran"
  grep -q '"notes"' "$(cache mcp-claude.json)" || fail "notes left out too"
  # A name of bash (story 47) and names with a prefix of the list (story 48).
  : > "$CFG/config.toml"
  config "AB_MCP=tracker"
  for key in FUNCNEST GIT_X LC_X; do
    manifest_module tracker 'format = 1' "[settings.$key]" "${srv[@]}"
    ab_run --
    assert_skipped tracker
    assert_out "'tracker' left out of this session: $key is a reserved name: rename this setting$"
  done
}

# A variable in the environment with the name of a setting overrides the
# file (story 52). The rule of the reserved names does not change this.
test_mcp_setting_from_environment_overrides_file() {
  setup "${FUNCNAME[0]}"
  manifest_module a 'format = 1' '[settings.A_URL]' 'check = "url"' '[[servers]]' 'name = "a"' 'url = "{A_URL.base}/mcp"'
  config "AB_MCP=a" "A_URL=https://file.example"
  ab_run --
  assert_rc 0
  assert_file_has "$(cache mcp-claude.json)" '"url": "https://file.example/mcp"'
  ab_run A_URL=https://env.example --
  assert_rc 0
  assert_file_has "$(cache mcp-claude.json)" '"url": "https://env.example/mcp"'
}

# code_scan_names <files...>: each upper-case name that the code sets or
# reads, one time, sorted. A # starts a comment only at the start of a
# word and outside quotes, so ${#NAME[@]} and "a #b" stay. The forms: NAME=, NAME+=, NAME[...]=,
# declare -g, printf -v, read, mapfile, $NAME, ${NAME, and a name in
# (( )). A name in a string counts too. In (( )), the text of $(...) and
# of "..." is not arithmetic: the other forms read it.
code_scan_names() {
  local n='[A-Za-z_][A-Za-z0-9_]*' code
  # A form with no match is not an error: also under set -e of the caller,
  # each form runs. "local -" puts the options back on return.
  local -
  set +e +o pipefail
  # The quotes count only on one line: a ' in the text of a here-document
  # must not hide the comments of the lines after it.
  code="$(awk '{
    q = ""; out = $0
    for (i = 1; i <= length($0); i++) {
      c = substr($0, i, 1)
      if (c == "\\" && q != "\047") { i++; continue }
      if (q == "") {
        if (c == "\047" || c == "\"") q = c
        else if (c == "#" && (i == 1 || substr($0, i - 1, 1) ~ /[[:space:]]/)) { out = substr($0, 1, i - 1); break }
      } else if (c == q) q = ""
    }
    print out
  }' "$@")"
  {
    grep -oE "(^|[^A-Za-z0-9_\$])$n(\\[[^]=]*\\])?\\+?=" <<<"$code" | sed -E "s/^[^A-Za-z_]?($n).*/\\1/"
    grep -oE "\\\$\\{?[#!]?$n" <<<"$code" | sed -E 's/^\$\{?[#!]?//'
    grep -oE "printf[[:space:]]+-v[[:space:]]+\"?$n" <<<"$code" | grep -oE "$n\$"
    grep -oE "(declare[[:space:]]+-[A-Za-z]*g[A-Za-z]*|(^|[^A-Za-z0-9_-])(read|mapfile|readarray))([[:space:]]+[^;&|<>[:space:]]+)*" <<<"$code" \
      | sed -E 's/^[^A-Za-z]*(declare|read|mapfile|readarray)//' | tr -s '[:space:]' '\n'
    grep -oE '\(\(([^)]|\)[^)])*\)\)' <<<"$code" | sed -E 's/\$\([^()]*\)//g; s/"[^"]*"//g' \
      | grep -oE "(^|[^A-Za-z0-9_\$])$n" | grep -oE "$n"
  } | grep -E '^[A-Z][A-Z0-9_]*$' | sort -u
}

# The code scan (story 56): setting_name_reserved refuses each upper-case
# name of the code of agentbox, and a probe name for each fixed item of
# RESERVED_NAMES. No glob matches a setting of a shared
# module: the shared module could not start.
test_config_reserved_names_cover_the_code() {
  setup "${FUNCNAME[0]}"
  # The scan finds each form, and skips the comments.
  cat > "$T/sample.sh" <<'EOF'
F_SET=1; F_ADD+=(x) F_ARR[$i]=y
  declare -gA F_DECL=() F_DECL2
printf -v F_PRINTF '%s' NOT_A_NAME
while IFS= read -r F_READ1 F_READ2; do :; done
mapfile -t F_MAP < x
echo "$F_DOLLAR ${F_BRACE:-} ${#F_LEN[@]}"
(( F_ARITH > 1 )) && echo $(( $(stat -c %Y x) + F_ARITH2 ))
# F_COMMENT=1 $F_COMMENT
echo x # F_COMMENT2=1
x="a #b"; F_AFTER_HASH=1; y='c #d' F_AFTER_HASH2=1
lower=1 Mixed=1
EOF
  assert_eq "$(code_scan_names "$T/sample.sh" | paste -sd' ')" \
    "F_ADD F_AFTER_HASH F_AFTER_HASH2 F_ARITH F_ARITH2 F_ARR F_BRACE F_DECL F_DECL2 F_DOLLAR F_LEN F_MAP F_PRINTF F_READ1 F_READ2 F_SET IFS" "the names of the sample"
  # Under set -e of the caller, a form with no match does not stop the scan:
  # the last form (( )) still runs.
  printf '%s\n' 'F_ONE=1' '(( F_LAST > 1 ))' > "$T/sparse.sh"
  assert_eq "$(set -euo pipefail; code_scan_names "$T/sparse.sh" | paste -sd' ')" "F_LAST F_ONE" "the names under set -e"
  # One probe name for each fixed item of RESERVED_NAMES: the prefixes, the
  # shell names, the special variables of bash 5.3, and the names that bash
  # reads or sets outside "Shell Variables". The code does not use most of
  # them, so the scan cannot hold them.
  local probes=(
    AB_X MCP_X GITMOD_X BASHOPTS GIT_X LD_PRELOAD XDG_X LC_X
    HOME PATH IFS PWD OLDPWD SHELL USER LOGNAME TERM TZ LANG TMPDIR
    CDPATH CHILD_MAX COLUMNS COMPREPLY COMP_WORDS COPROC DIRSTACK EMACS ENV EPOCHREALTIME EPOCHSECONDS EUID
    EXECIGNORE FCEDIT FIGNORE FUNCNAME FUNCNEST GLOBIGNORE GLOBSORT GROUPS HISTCMD HISTCONTROL HISTFILE
    HISTFILESIZE HISTIGNORE HISTSIZE HISTTIMEFORMAT HOSTFILE HOSTNAME HOSTTYPE IGNOREEOF INPUTRC
    INSIDE_EMACS LINENO LINES MACHTYPE MAIL MAILCHECK MAILPATH MAPFILE OPTARG OPTERR OPTIND OSTYPE
    PIPESTATUS POSIXLY_CORRECT PPID PROMPT_COMMAND PROMPT_DIRTRIM PS0 PS1 PS2 PS3 PS4 RANDOM READLINE_LINE
    REPLY SECONDS SHELLOPTS SHLVL SRANDOM TIMEFORMAT TMOUT UID
    TEXTDOMAIN TEXTDOMAINDIR COPROC_PID
  )
  local out
  out="$( SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache"
    set -euo pipefail
    source "$AB/lib/paths.sh"; source "$AB/lib/config.sh"
    # The module "local" has no git rules. The launcher agentbox is not
    # scanned: it is sh, and its variable does not reach bash.
    while IFS= read -r name; do
      setting_name_reserved "$name" local || echo "not reserved: $name"
    done < <(code_scan_names "$ROOT/run.sh" "$ROOT"/lib/*.sh; printf '%s\n' "${probes[@]}")
    local m
    for m in "$ROOT"/mcp/*/module.toml; do
      m="${m%/module.toml}"; m="${m##*/}"
      while IFS= read -r name; do
        setting_name_reserved "$name" "$m" && echo "shared setting reserved: $name"
      done < <(sed -n 's/^\[settings\.\([A-Za-z0-9_]*\)\].*/\1/p' "$ROOT/mcp/$m/module.toml")
    done
    echo end
  )"
  assert_eq "$out" "end" "the names that the rule does not refuse"
}

test_mcp_config_keys_of_disabled_module_quiet() {
  setup "${FUNCNAME[0]}"
  # Settings of a module that is there but not enabled: kept, no warning.
  # A key that no module has: a warning (a typo). A module of the old
  # format is read as text, not sourced; a manifest module gives the keys
  # of its [settings].
  mkdir -p "$CFG/mcp.local/tracker"
  printf '%s\n' 'MCP_URL="https://t.example/mcp"' 'MCP_CONFIG=(TRACKER_SITE)' "touch '$T/sourced'" > "$CFG/mcp.local/tracker/mcp.sh"
  manifest_module notes 'format = 1' '[settings.NOTES_DIR]' '[[servers]]' 'name = "notes"' 'url = "https://n.example/mcp"'
  config "GRAFANA_URL=https://grafana.example" "BB4_URL=http://b.example:5101" "TRACKER_SITE=x" "NOTES_DIR=x" "NO_SUCH_KEY=1"
  ab_run --
  assert_rc 0
  assert_no_out "unknown key 'GRAFANA_URL'"
  assert_no_out "unknown key 'BB4_URL'"
  assert_no_out "unknown key 'TRACKER_SITE'"
  assert_no_out "unknown key 'NOTES_DIR'"
  assert_out "unknown key 'NO_SUCH_KEY'"
  [[ ! -e "$T/sourced" ]] || fail "the mcp.sh of a module that is not enabled was sourced"
  # A file that is not valid TOML stops the start, with the line.
  echo 'AB_MCP AB_EGRESS = "x"' >> "$CFG/config.toml"
  ab_run --
  assert_rc 2
  assert_out "config.toml:6: not valid TOML"
  grep -q '^podman' "$STUB_DIR/calls" && fail "podman called despite the error"
  sed -i '/^AB_MCP AB_EGRESS/d' "$CFG/config.toml"
  # Only in config.toml: in a repo's .toml, a module key still warns.
  mkdir -p "$CFG/env"
  echo 'GRAFANA_URL = "https://grafana.example"' > "$CFG/env/repo.toml"
  ab_run --
  assert_out "repo.toml:1: unknown key 'GRAFANA_URL'"
  rm "$CFG/env/repo.toml"
  # A module of yours replaces the shared one of its name: its keys count,
  # not those of the shared one. A copy with a name that is not one adds
  # nothing.
  mkdir -p "$CFG/mcp.local/grafana" "$CFG/mcp.local/tracker.bak"
  printf '%s\n' 'MCP_URL="https://g.example/mcp"' 'MCP_CONFIG=(MY_G)' > "$CFG/mcp.local/grafana/mcp.sh"
  printf '%s\n' 'MCP_URL="https://t.example/mcp"' 'MCP_CONFIG=(NO_SUCH_KEY)' > "$CFG/mcp.local/tracker.bak/mcp.sh"
  # A manifest that cannot be read gives no keys.
  manifest_module notes 'format = 1' 'colour = "red"' '[settings.NOTES_DIR]'
  ab_run --
  assert_out "unknown key 'GRAFANA_URL'"
  assert_out "unknown key 'NO_SUCH_KEY'"
  assert_out "unknown key 'NOTES_DIR'"
}

test_mcp_egress_recreated_only_on_change() {
  setup "${FUNCNAME[0]}"
  ab_run --
  assert_rc 0
  grep -q '^podman run -d --replace --name ab-egress' "$STUB_DIR/calls" || fail "egress not started"
  ab_run --
  grep -q '^podman run -d --replace --name ab-egress' "$STUB_DIR/calls" && fail "egress recreated without a change"
  manifest_module extra 'format = 1' 'egress = ["extra.example"]' '[[servers]]' 'name = "extra"' 'url = "https://extra.example/mcp"'
  config "AB_MCP=extra"
  ab_run --
  grep -q '^podman rm -f -v ab-egress' "$STUB_DIR/calls" || fail "egress not recreated after the host list changed"
  grep -q '^podman run -d --replace --name ab-egress' "$STUB_DIR/calls" || fail "egress not started again"
}

test_mcp_old_registrations_passed_for_cleanup() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=github"
  secrets github_pat
  ab_run --
  assert_rc 0
  # The managed list (name and URL per line) goes to the home preparation.
  grep -q 'AB_MCP_MANAGED=context7 https://mcp.context7.com/mcp' "$STUB_DIR/calls" || fail "managed list missing"
  grep -q '^github http://ab-mcp-github:8080/mcp' "$STUB_DIR/calls" || fail "github not in the managed list"
}

test_mcp_upgrade_pulls_module_images() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://g.example"
  secrets grafana_sa
  ab_run AB_UPGRADE=1 --
  assert_rc 0
  grep -q '^podman pull -q docker.io/grafana/mcp-grafana:latest' "$STUB_DIR/calls" || fail "grafana image not pulled"
  if grep -q '^podman pull -q ghcr.io/github/github-mcp-server' "$STUB_DIR/calls"; then fail "github image pulled while disabled"; fi
}

# --- run.sh: egress groups ---

test_egress_default_groups() {
  setup "${FUNCNAME[0]}"
  ab_run --
  assert_rc 0
  local f; f="$(cache squid-allow.conf)"
  assert_file_has "$f" '^acl allowed dstdomain api.anthropic.com$'
  assert_file_has "$f" '^acl allowed dstdomain pypi.org$'
  assert_file_has "$f" '^acl allowed dstdomain proxy.golang.org$'
  assert_file_has "$f" '^acl allowed dstdomain auth.openai.com$'
  assert_file_has "$f" '^acl allowed dstdomain mcp.context7.com$'
  assert_file_lacks "$f" 'github.com|storage.googleapis.com|chatgpt.com'
  grep -q 'squid-allow.conf:/etc/squid/agentbox-allow.conf:ro,Z' "$STUB_DIR/calls" || fail "include not mounted"
  # The squid sidecar reads the file as another user: mode 644. A start
  # writes a new file and renames it, so squid never reads half a file.
  assert_eq "$(stat -c %a "$f")" 644 "the mode of squid-allow.conf"
  local inode; inode="$(stat -c %i "$f")"
  # chatgpt (pi's legacy provider) only when listed.
  config "AB_EGRESS=anthropic openai chatgpt"
  ab_run --
  assert_rc 0
  assert_file_has "$(cache squid-allow.conf)" '^acl allowed dstdomain chatgpt.com$'
  assert_eq "$(stat -c %a "$f")" 644 "the mode of squid-allow.conf after the second start"
  [[ "$(stat -c %i "$f")" != "$inode" ]] || fail "the second start wrote squid-allow.conf in place"
}

# If agentbox cannot write squid-allow.conf, the start stops before the
# sidecars.
test_egress_conf_write_fails() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$(cache squid-allow.conf)/x"
  ab_run --
  assert_rc 1
  assert_out "squid-allow.conf"
  if grep -q '^podman run -d' "$STUB_DIR/calls"; then fail "sidecars started after the failed write of squid-allow.conf"; fi
}

# Each shared group in egress.d/ loads, and each of its hosts reaches the
# squid list. npm is not a default group.
test_egress_each_shared_group_loads() {
  setup "${FUNCNAME[0]}"
  local f g h n groups=()
  for f in "$AB"/egress.d/*.toml; do g="${f##*/}"; groups+=("${g%.toml}"); done
  config "AB_EGRESS=${groups[*]}"
  ab_run --
  assert_rc 0
  [[ -n "$TEST_PYTHON" ]] || { skip "no Python 3.11 for the host list"; return 0; }
  for g in "${groups[@]}"; do
    n=0
    while IFS= read -r h; do
      [[ -n "$h" ]] || continue
      n=$((n + 1))
      assert_file_has "$(cache squid-allow.conf)" "dstdomain ${h//./\\.}\$"
    done < <("$TEST_PYTHON" -I -c 'import sys, tomllib; print(*tomllib.load(open(sys.argv[1], "rb"))["hosts"], sep="\n")' "$AB/egress.d/$g.toml")
    (( n )) || fail "the group $g has no hosts"
  done
  assert_file_has "$(cache squid-allow.conf)" 'dstdomain registry\.npmjs\.org$'
  : > "$CFG/config.toml"
  ab_run --
  assert_rc 0
  assert_file_lacks "$(cache squid-allow.conf)" 'npmjs|yarnpkg'
}

test_egress_listed_groups_local_override_and_ports() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/egress.local.d"
  printf '%s\n' '# test servers' 'hosts = [' '  "Data.S3.eu-central-1.amazonaws.com",' '  "minio.test:9000",  # MinIO' \
    '  ".internal.example",' ']' > "$CFG/egress.local.d/test.toml"
  printf '%s\n' 'hosts = ["mirror.example"]' > "$CFG/egress.local.d/pypi.toml"
  config "AB_EGRESS=anthropic pypi, gcs test gcs"
  ab_run --
  assert_rc 0
  local f; f="$(cache squid-allow.conf)"
  assert_file_has "$f" '^acl allowed dstdomain mirror.example$'
  assert_file_lacks "$f" 'pypi.org|golang|openai'
  assert_eq "$(grep -c 'storage.googleapis.com' "$f")" 1 "gcs listed twice"
  assert_file_has "$f" '^acl allowed dstdomain data.s3.eu-central-1.amazonaws.com$'
  assert_file_has "$f" '^acl allowed dstdomain .internal.example$'
  assert_file_has "$f" '^acl ab_host_1 dstdomain minio.test$'
  assert_file_has "$f" '^acl ab_port_1 port 9000$'
  assert_file_has "$f" '^http_access allow ab_host_1 ab_port_1$'
  assert_file_lacks "$f" 'dstdomain minio.test:9000'
}

test_egress_empty_list_mcp_hosts_only() {
  setup "${FUNCNAME[0]}"
  config "AB_EGRESS="
  ab_run AB_AGENT=pi --
  assert_rc 0
  assert_file_lacks "$(cache squid-allow.conf)" 'pypi.org|anthropic'
  assert_file_has "$(cache squid-allow.conf)" 'dstdomain mcp.context7.com$'
  # squid.conf refers to "allowed": it must be defined even with no hosts.
  manifest_module context7 'format = 1' '[[servers]]' 'name = "context7"' 'url = "http://docs-mirror:8080/mcp"'
  ab_run AB_AGENT=pi --
  assert_rc 0
  assert_eq "$(grep -c '^acl allowed ' "$(cache squid-allow.conf)")" 1 "allowed acl lines"
  assert_file_has "$(cache squid-allow.conf)" '^acl allowed dstdomain .invalid$'
}

test_egress_agent_group_required() {
  setup "${FUNCNAME[0]}"
  config "AB_EGRESS=pypi go"
  ab_run --
  assert_rc 2
  assert_out "claude needs the egress group 'anthropic'"
  grep -q '^podman run -d' "$STUB_DIR/calls" && fail "sidecars started despite the error"
  ab_run AB_AGENT=pi --
  assert_rc 0
}

test_egress_errors() {
  setup "${FUNCNAME[0]}"
  config "AB_EGRESS=nope"
  ab_run --
  assert_rc 2
  assert_out "no group 'nope'"
  : > "$CFG/config.toml"; config "AB_EGRESS=../x"
  ab_run --
  assert_rc 2
  assert_out "invalid group name"
  mkdir -p "$CFG/egress.local.d"
  printf '%s\n' '# a group' 'hosts = [' '  "ok.example",' '  "bad host; http_access allow all",' ']' > "$CFG/egress.local.d/bad.toml"
  : > "$CFG/config.toml"; config "AB_EGRESS=bad"
  ab_run --
  assert_rc 2
  assert_out "bad.toml:2: 'hosts': an item of the list cannot hold a space"
  grep -q '^podman run -d' "$STUB_DIR/calls" && fail "sidecars started despite the error"
  local h
  # $'\xe2\x84\xaa' is the Kelvin sign U+212A. Only the ASCII letters have
  # a case, as in bash in the C locale: it does not become a "k".
  for h in 'x.example:99999' 'x.example:0' 'x_y.example' '*.example' 'x.example:443/path' $'\xe2\x84\xaaexample.com'; do
    printf 'hosts = ["%s"]\n' "$h" > "$CFG/egress.local.d/bad.toml"
    ab_run --
    assert_rc 2
    assert_out "is not a host name"
  done
}

# no_python_stub <dir>: each Python that agentbox v0.5.0 looked for
# (python3, python3.13, python3.12, python3.11) is a stub in <dir>, in
# front of the real one. The stub writes its call to <dir>/calls and exits 1.
no_python_stub() {
  local p
  mkdir -p "$1"
  for p in python3 python3.13 python3.12 python3.11; do
    printf '#!/bin/sh\necho "$0 $*" >> "%s"\nexit 1\n' "$1/calls" > "$1/$p"
    chmod +x "$1/$p"
  done
}

# The Go binary reads the TOML files and converts a file of v0.1.x: a
# start needs no Python, also with a file to convert.
test_egress_start_without_python() {
  setup "${FUNCNAME[0]}"
  no_python_stub "$T/nopy"
  ab_run "PATH=$T/nopy:$T/bin:$PATH" --
  assert_rc 0
  assert_no_out "Python"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "the session did not start"
  assert_file_has "$(cache squid-allow.conf)" '^acl allowed dstdomain pypi.org$'
  old_pypi_group
  ab_run "PATH=$T/nopy:$T/bin:$PATH" --
  assert_rc 0
  assert_no_out "Python"
  assert_out "egress.local.d/pypi.conf -> pypi.toml"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "the session did not start after the conversion"
  assert_file_has "$(cache squid-allow.conf)" '^acl allowed dstdomain mirror.example$'
  [[ ! -e "$T/nopy/calls" ]] || fail "agentbox ran Python:"$'\n'"$(cat "$T/nopy/calls")"
  return 0
}

test_egress_recreated_when_groups_change() {
  setup "${FUNCNAME[0]}"
  ab_run --
  ab_run --
  grep -q '^podman run -d --replace --name ab-egress' "$STUB_DIR/calls" && fail "recreated without a change"
  config "AB_EGRESS=anthropic pypi"
  ab_run --
  grep -q '^podman run -d --replace --name ab-egress' "$STUB_DIR/calls" || fail "not recreated after AB_EGRESS changed"
}

# --- run.sh: the conversion of your files from v0.1.x ---

# A local group in the old form (one host per line) that replaces the
# shared pypi group.
old_pypi_group() {
  mkdir -p "$CFG/egress.local.d"
  printf '%s\n' '# my mirror' '' 'Mirror.example  # the index' '# files' 'files.mirror.example:8443' \
    > "$CFG/egress.local.d/pypi.conf"
}

test_convert_egress_group() {
  setup "${FUNCNAME[0]}"
  old_pypi_group
  local before; before="$(stat -c '%Y %s' "$CFG/egress.local.d/pypi.conf"; sha256sum < "$CFG/egress.local.d/pypi.conf")"
  ab_run --
  assert_rc 0
  assert_out "egress.local.d/pypi.conf -> pypi.toml"
  assert_out "converted.list"
  assert_out "remove its line"
  # Yours wins over the shared pypi.toml.
  local f; f="$(cache squid-allow.conf)"
  assert_file_has "$f" '^acl allowed dstdomain mirror.example$'
  assert_file_has "$f" '^acl ab_host_1 dstdomain files.mirror.example$'
  assert_file_lacks "$f" 'pypi.org'
  # The comments stay; the old file stays unchanged, for a rollback.
  assert_eq "$(cat "$CFG/egress.local.d/pypi.toml")" '# my mirror

hosts = [
  "Mirror.example",  # the index
  # files
  "files.mirror.example:8443",
]'
  assert_eq "$(stat -c '%Y %s' "$CFG/egress.local.d/pypi.conf"; sha256sum < "$CFG/egress.local.d/pypi.conf")" "$before" "old file"
  assert_eq "$(cat "$CFG/converted.list")" "$CFG/egress.local.d/pypi.conf"
  # The next start converts nothing.
  ab_run --
  assert_rc 0
  assert_no_out "converted"
}

test_convert_once_new_file_and_newer_old_file() {
  setup "${FUNCNAME[0]}"
  old_pypi_group
  ab_run --
  assert_rc 0
  # You remove the converted file: it is not converted again.
  rm "$CFG/egress.local.d/pypi.toml"
  printf '%s\n' 'corp.example' > "$CFG/egress.local.d/corp.conf"
  config "AB_EGRESS=anthropic pypi corp"
  ab_run --
  assert_rc 0
  [[ -e "$CFG/egress.local.d/pypi.toml" ]] && fail "pypi.conf converted a second time"
  # A new .conf is converted.
  assert_out "egress.local.d/corp.conf -> corp.toml"
  assert_no_out "pypi.conf ->"
  assert_file_has "$(cache squid-allow.conf)" '^acl allowed dstdomain corp.example$'
  assert_file_has "$(cache squid-allow.conf)" '^acl allowed dstdomain pypi.org$'
  # An old file changed after its conversion (after a rollback): a warning.
  touch -d '+1 minute' "$CFG/egress.local.d/corp.conf"
  ab_run --
  assert_rc 0
  assert_out "warning: .*egress.local.d/corp.conf is newer than .*egress.local.d/corp.toml"
  assert_no_out "converted"
  # A TOML file of yours was there first: the old file is kept, not
  # converted, and a newer old file gets no warning.
  printf '%s\n' 'hosts = ["mine.example"]' > "$CFG/egress.local.d/mine.toml"
  printf '%s\n' 'old.example' > "$CFG/egress.local.d/mine.conf"
  touch -d '+1 minute' "$CFG/egress.local.d/mine.conf"
  ab_run --
  assert_out "mine.conf: not converted, .*mine.toml is there"
  ab_run --
  assert_no_out "mine.conf is newer"
  # A converted group whose TOML file you removed: the start names the list.
  rm "$CFG/egress.local.d/corp.toml"
  ab_run --
  assert_rc 2
  assert_out "corp.conf was converted before. To convert it again, remove its line from .*converted.list"
}

test_convert_broken_old_file_warns() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/egress.local.d"
  # Broken: two hosts on one line. A group that no setting uses does not
  # stop the start.
  printf '%s\n' '# a group' 'ok.example' 'one.example two.example' > "$CFG/egress.local.d/bad.conf"
  # Not UTF-8 and a control character, both in comments only: converted.
  printf '# Z\xfcrich mirror\nz.example  # note\x1b[0m\n' > "$CFG/egress.local.d/latin.conf"
  ab_run --
  assert_rc 0
  assert_out "warning: .*bad.conf:3: one host per line"
  assert_out "did not convert .*bad.conf"
  assert_out "egress.local.d/latin.conf -> latin.toml"
  [[ -e "$CFG/egress.local.d/bad.toml" ]] && fail "a broken file converted"
  grep -q 'bad.conf' "$CFG/converted.list" && fail "a broken file listed"
  # Enabled, the group is not there: the start stops and names the old file.
  config "AB_EGRESS=bad latin"
  ab_run --
  assert_rc 2
  assert_out "bad.conf was not converted to TOML \\(see the warning above\\)"
  grep -q '^podman run' "$STUB_DIR/calls" && fail "containers started without the group"
  # agentbox setup converts too, and shows the corrected file.
  copy_command
  printf '%s\n' '# a group' 'ok.example' > "$CFG/egress.local.d/bad.conf"
  setup_run "q\n"
  assert_out "egress.local.d/bad.conf -> bad.toml"
  assert_out '\[x\] bad +\(yours\) ok.example$'
}

# The number of starts that wait in flock for <lock>, in their conversion
# of the old files. /proc/locks shows each waiter with "->", when the
# kernel shows the locks there. Else each process of
# "agentbox internal convert-old-files" with <home> in its arguments counts
# when a thread waits in flock. The system call 73 (flock on x86_64) shows
# it. Where ptrace_scope hides the system call, the wait channel shows it.
convert_waiting() {  # <home> <lock>
  local p n=0 t ino w
  ino="$(stat -c %i "$2")"
  if grep -q . /proc/locks 2>/dev/null; then
    n="$(grep -c -- "-> FLOCK .*:$ino " /proc/locks || true)"
    (( n == 0 )) || { echo "$n"; return 0; }
  fi
  for p in /proc/[0-9]*; do
    grep -qaF convert-old-files "$p/cmdline" 2>/dev/null && grep -qaF -- "$1" "$p/cmdline" 2>/dev/null || continue
    for t in "$p"/task/*; do
      w="$(cat "$t/wchan" 2>/dev/null)" || w=""
      if [[ "$(cut -d' ' -f1 "$t/syscall" 2>/dev/null)" == 73 || "$w" == locks_lock_inode_wait || "$w" == *flock* ]]; then
        n=$((n + 1))
        break
      fi
    done
  done
  echo "$n"
}

# Two starts at the same time. The test holds the lock of the conversion
# until both starts wait for it (convert_waiting), then frees it. The start
# that gets the lock second reads the list again, and finds the file in
# it.
test_convert_two_starts_one_converts() {
  setup "${FUNCNAME[0]}"
  old_pypi_group
  local lock first second i waiting=0
  exec {lock}>> "$CFG/convert.lock"
  flock "$lock"
  # The starts must not get the open lock of the test.
  ( exec {lock}>&-; ab_run -- ) &
  first=$!
  ( exec {lock}>&-
    env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
      bash "$AB/run.sh" "$REPO" > "$T/out.second" 2>&1 < /dev/null ) &
  second=$!
  for i in $(seq 100); do
    waiting="$(convert_waiting "$CFG" "$CFG/convert.lock")"
    (( waiting >= 2 )) && break
    sleep 0.1
  done
  exec {lock}>&-
  wait "$first" "$second"
  assert_eq "$waiting" 2 "starts that waited for the lock"
  assert_eq "$(cat "$T/out" "$T/out.second" | grep -c 'pypi.conf -> pypi.toml')" 1 "conversions"
  assert_eq "$(grep -c . "$CFG/converted.list")" 1 "lines in the list"
}

# The settings of v0.1.x, converted at the first start: each value by the
# type of its key in the schema, a setting of a module as a string. A value
# that the reader would refuse becomes a comment, with a warning.
test_convert_settings() {
  setup "${FUNCNAME[0]}"
  rm "$CFG/config.toml"
  mkdir -p "$CFG/myenv"
  printf '%s\n' '# my settings' 'AB_MCP=github, grafana # mine' 'AB_GO_VERSION=1.22' 'AB_CHECK_UPDATES=0' \
    'AB_UPDATE_EVERY=010' 'AB_TRIVY=' "AB_GRAPHIFY_EXTRAS=a	b" 'GH_TOOLSETS=repos,issues' 'GRAFANA_URL="https://g.example"' \
    'TYPO=1' 'AB_MCP=second' 'not a setting' "AB_ENV_DIR=$CFG/myenv" \
    "export WOODPECKER_CA='/ca dir/ca.pem'" 'TABULARIS_CMD=my\tab"x" # note' \
    "BB4_URL=https://b.example/x	# tab before the note" 'GRAYLOG_URL="https://l.example/#frag"' \
    "GH_OWNERS=a"$'\xe2\x80\x8e'"b" > "$CFG/config.env"
  # A wrong type in a repo file warned in v0.1.x: a comment, not a stop.
  printf '%s\n' 'AB_FORWARD=db=db.test.example:5432' 'AB_UPDATE_EVERY=6h' > "$CFG/myenv/repo.conf"
  # The TOML file gets the mode of the old file. Two modes: with each
  # umask, one of them is not the default mode of a new file.
  chmod 600 "$CFG/config.env"
  chmod 640 "$CFG/myenv/repo.conf"
  secrets github_pat grafana_sa
  # No AB_CHECK_UPDATES in the environment: the converted file turns the
  # update check off.
  printf '%s\n' '#!/usr/bin/env bash' "touch '$T/checked'" > "$AB/check-updates.sh"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
    bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  assert_out "config.env -> config.toml"
  assert_out "myenv/repo.conf -> repo.toml"
  assert_out "warning: .*config.env:6: empty value of 'AB_TRIVY', kept as a comment"
  assert_out "warning: .*config.env:7: the control character \\\\x09 in the value of 'AB_GRAPHIFY_EXTRAS', kept as a comment"
  # A U+200E from a copy of a web page: the same, with the visible form.
  assert_out "warning: .*config.env:18: the control character <U\\+200E> in the value of 'GH_OWNERS', kept as a comment"
  assert_out "warning: .*config.env:11: second time 'AB_MCP', kept as a comment"
  assert_out "warning: .*config.env:12: not KEY=VALUE, kept as a comment"
  assert_eq "$(cat "$CFG/config.toml")" "# my settings
AB_MCP = [\"github\", \"grafana\"]  # mine
AB_GO_VERSION = \"1.22\"
AB_CHECK_UPDATES = false
AB_UPDATE_EVERY = 10
# AB_TRIVY=
# AB_GRAPHIFY_EXTRAS=a	b
GH_TOOLSETS = \"repos,issues\"
GRAFANA_URL = \"https://g.example\"
TYPO = \"1\"
# AB_MCP=second
# not a setting
AB_ENV_DIR = \"$CFG/myenv\"
WOODPECKER_CA = \"/ca dir/ca.pem\"
TABULARIS_CMD = \"my\\\\tab\\\"x\\\"\"  # note
BB4_URL = \"https://b.example/x\"  # tab before the note
GRAYLOG_URL = \"https://l.example/#frag\"
# GH_OWNERS=a"$'\xe2\x80\x8e'"b"
  assert_out "warning: .*repo.conf:2: a value that is not a number of 'AB_UPDATE_EVERY', kept as a comment"
  assert_eq "$(cat "$CFG/myenv/repo.toml")" 'AB_FORWARD = ["db=db.test.example:5432"]
# AB_UPDATE_EVERY=6h'
  assert_eq "$(stat -c %a "$CFG/config.toml") $(stat -c %a "$CFG/myenv/repo.toml")" "600 640" "modes of the TOML files"
  # The start reads the converted files: a typo warns, as in v0.1.x.
  assert_out "config.toml:10: unknown key 'TYPO', ignored"
  [[ -e "$T/checked" ]] && fail "AB_CHECK_UPDATES=0 did not stay off"
  run_line "ab-fwd-$(fwd_key)-db" >/dev/null || fail "the forward of the repo not started"
}

# Step 1 fails: the AB_ENV_DIR of config.env is not known, so step 2
# converts no directory, also not the default one.
test_convert_settings_step_two_waits() {
  setup "${FUNCNAME[0]}"
  rm "$CFG/config.toml"
  mkdir -p "$CFG/env" "$CFG/myenv"
  printf 'AB_ENV_DIR=%s\nAB_GO_VERSION=1.2\xff\n' "$CFG/myenv" > "$CFG/config.env"
  printf '%s\n' 'AB_FORWARD=db=db.test.example:5432' > "$CFG/env/repo.conf"
  printf '%s\n' 'AB_FORWARD=db=db.test.example:5432' > "$CFG/myenv/repo.conf"
  ab_run --
  assert_rc 2
  assert_out "config.env:2: not valid UTF-8"
  [[ -e "$CFG/env/repo.toml" || -e "$CFG/myenv/repo.toml" ]] && fail "step 2 ran after step 1 failed"
  return 0
}

# AB_CONFIG that names a .env file: the TOML file next to it, and a message
# to change AB_CONFIG.
test_convert_settings_of_ab_config() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$T/dotfiles"
  printf '%s\n' 'AB_EGRESS=anthropic pypi' > "$T/dotfiles/agentbox.env"
  ab_run "AB_CONFIG=$T/dotfiles/agentbox.env" --
  assert_rc 0
  assert_out "agentbox.env -> agentbox.toml"
  assert_out "AB_CONFIG names $T/dotfiles/agentbox.env: change it to $T/dotfiles/agentbox.toml"
  assert_eq "$(cat "$T/dotfiles/agentbox.toml")" 'AB_EGRESS = ["anthropic", "pypi"]'
  assert_file_lacks "$(cache squid-allow.conf)" 'golang'
  # A file that cannot be converted stops the start: no settings is not the
  # same as your settings.
  printf 'AB_GO_VERSION=1.2\xff\n' > "$T/dotfiles/other.env"
  ab_run "AB_CONFIG=$T/dotfiles/other.env" --
  assert_rc 2
  assert_out "other.env:1: not valid UTF-8"
  assert_out "other.env was not converted to TOML"
}

# convert_old_files in a shell that sources lib/convert.sh, with the
# arguments as variables of the environment. It prints CONVERT_ENV_DIR.
convert_env_dir() {  # [<VAR=value>...]
  env "$@" SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" bash -c '
    source "$SCRIPT_DIR/lib/paths.sh"; source "$SCRIPT_DIR/lib/config.sh"; source "$SCRIPT_DIR/lib/toml.sh"
    source "$SCRIPT_DIR/lib/convert.sh"
    convert_old_files
    echo "$CONVERT_ENV_DIR"'
}

# CONVERT_ENV_DIR is the result of realpath -m, as in old_files_place: a
# link comes before "..", and a link to a missing path is followed.
test_convert_env_dir_full_path() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/a/b"
  ln -s "$CFG/a/b" "$CFG/lnk"
  ln -s "$CFG/nowhere/x" "$CFG/dangle"
  assert_eq "$(convert_env_dir AB_ENV_DIR="$CFG/lnk/../envx")" "$CFG/a/envx" "a link, then .."
  assert_eq "$(convert_env_dir AB_ENV_DIR="$CFG/dangle")" "$CFG/nowhere/x" "a link to a missing path"
}

# AB_ENV_DIR from the environment wins over the AB_ENV_DIR of config.toml:
# the conversion reads the environment directory of the environment.
test_convert_env_dir_from_environment() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/fileenv" "$CFG/myenv"
  config "AB_ENV_DIR=$CFG/fileenv"
  printf '%s\n' 'AB_FORWARD=db=db.test.example:5432' > "$CFG/fileenv/other.conf"
  printf '%s\n' 'AB_FORWARD=db=db.test.example:5432' > "$CFG/myenv/other.conf"
  ab_run "AB_ENV_DIR=$CFG/myenv" --
  assert_rc 0
  assert_out "myenv/other.conf -> other.toml"
  [[ -f "$CFG/myenv/other.toml" ]] || fail "the directory of the environment was not converted"
  [[ -e "$CFG/fileenv/other.toml" ]] && fail "the directory of config.toml was converted"
  return 0
}

# A NUL byte in converted.list does not stop the start: it goes, as with
# the read of bash.
test_convert_list_with_nul_byte() {
  setup "${FUNCNAME[0]}"
  old_pypi_group
  printf '%s\0\n' "$CFG/egress.local.d/pypi.conf" > "$CFG/converted.list"
  ab_run --
  assert_rc 0
  assert_no_out "pypi.conf -> pypi.toml"
  [[ -e "$CFG/egress.local.d/pypi.toml" ]] && fail "a listed file was converted"
  return 0
}

# When the conversion fails, the warnings before the failure still go
# through ab_warn, into AB_WARNINGS_FILE, and the start stops.
test_convert_failure_keeps_the_warnings() {
  setup "${FUNCNAME[0]}"
  rm "$CFG/config.toml"
  printf '%s\n' 'not a setting' 'AB_GO_VERSION=1.22' > "$CFG/config.env"
  # The list cannot be written: it is a directory.
  mkdir -p "$CFG/converted.list"
  local out rc=0
  out="$(env SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" WARN="$T/warnings" bash -c '
    source "$SCRIPT_DIR/lib/paths.sh"; source "$SCRIPT_DIR/lib/config.sh"; source "$SCRIPT_DIR/lib/toml.sh"
    source "$SCRIPT_DIR/lib/convert.sh"
    AB_WARNINGS_FILE="$WARN"
    convert_old_files
    echo "not stopped"' 2>&1)" || rc=$?
  assert_eq "$rc" 2 "exit status"
  [[ "$out" == *"error: the conversion of your files to TOML: "* ]] || fail "no error: $out"
  [[ "$out" == *"not stopped"* ]] && fail "the start did not stop"
  assert_eq "$(cat "$T/warnings" 2>/dev/null)" "$CFG/config.env:1: not KEY=VALUE, kept as a comment" "the warnings file"
}

# A conversion that the read-back rejects (here: a schema of the copy that
# wants a string for hosts) leaves <name>.toml.rejected. The rejected file
# has the mode of the old file, and no .new file stays.
test_convert_rejected_file_keeps_the_mode() {
  setup "${FUNCNAME[0]}"
  printf '%s\n' '[hosts]' 'type = "string"' 'required = true' > "$AB/lib/toml-schema/egress-group.toml"
  mkdir -p "$CFG/egress.local.d"
  printf '%s\n' 'a.example' > "$CFG/egress.local.d/corp.conf"
  chmod 600 "$CFG/egress.local.d/corp.conf"
  ab_run --
  assert_out "agentbox wrote .*corp.toml.rejected from .*corp.conf"
  assert_eq "$(stat -c %a "$CFG/egress.local.d/corp.toml.rejected" 2>&1)" 600 "mode of the rejected file"
  [[ -e "$CFG/egress.local.d/corp.toml.new" || -e "$CFG/egress.local.d/corp.toml" ]] && fail "a .new or .toml file stayed"
  return 0
}

# --- the old files of v0.1.x: the item o of agentbox setup ---

# The numbered lines of the menu in $T/out: the number and the name.
setup_numbers() { awk '$1 ~ /^[0-9]+$/ { print $1, $3 }' "$T/out"; }

# The item shows only when an old file can go. N counts these files, and
# the numbers of the entries do not change.
test_old_files_item_shows_with_count() {
  setup "${FUNCNAME[0]}"
  copy_command
  setup_run "o\nq\n"
  assert_no_out "Remove the old files"
  assert_no_out "o: remove"
  assert_out "^> a number, e <number>, g, s or q$"
  local before; before="$(setup_numbers)"
  old_pypi_group
  setup_run "x\nq\n"
  assert_out "pypi.conf -> pypi.toml"
  assert_out "^  o  Remove the old files of v0.1.x \(1 file\)$"
  assert_out "; o: remove the old files; s: save; q: quit$"
  assert_out "^> a number, e <number>, g, o, s or q$"
  assert_eq "$(setup_numbers)" "$before" "the numbers of the entries"
  # The items (a letter each) come after the last entry, before the
  # footer, with nothing else between them. The items are g, then o.
  assert_eq "$(awk '/^ *[0-9]+ / { items = ""; next }
                    /^number: / { print items; exit }
                    { items = items (items == "" ? "" : ",") ($0 ~ /^  [a-z]  / ? $1 : "other") }' "$T/out")" \
    "g,o" "the items between the last entry and the footer"
  printf '%s\n' 'corp.example' > "$CFG/egress.local.d/corp.conf"
  setup_run "q\n"
  assert_out "^  o  Remove the old files of v0.1.x \(2 files\)$"
  # A kept file does not count, and alone it gives no item.
  touch -d '+1 minute' "$CFG/egress.local.d/corp.conf" "$CFG/egress.local.d/pypi.conf"
  setup_run "o\nq\n"
  assert_no_out "Remove the old files"
  assert_out "^> a number, e <number>, g, s or q$"
}

# The list, the reasons in their order, and the rollback warning; the
# removal acts at once, and the lines of converted.list after it.
test_old_files_list_and_remove() {
  setup "${FUNCNAME[0]}"
  copy_command
  cd "$T" || return
  local e="$CFG/egress.local.d" env="$CFG/env" dot="$T/dotfiles"
  mkdir -p "$e" "$env" "$dot"
  printf '%s\n' 'AB_EGRESS=anthropic' > "$dot/agentbox.env"
  printf '%s\n' 'AB_FORWARD=db=db.test.example:5432' > "$env/repo.conf"
  printf '%s\n' 'DB_PASSWORD=secret' > "$env/repo.env"
  printf '%s\n' 'hosts = ["mine.example"]' > "$e/mine.toml"
  for f in mine gone new ok; do printf '%s\n' "$f.example" > "$e/$f.conf"; done
  printf '%s\n' 'one.example two.example' > "$e/bad.conf"
  AB_CONFIG="$dot/agentbox.env" setup_run "q\n"
  assert_out "ok.conf -> ok.toml"
  rm "$e/gone.toml"
  touch -d '+1 minute' "$e/new.conf"
  # A relative path, a relative path with no file in this directory, a
  # path that you added by hand (the environment file of a repo, with an
  # older TOML file next to it), and a file that is gone.
  echo rel.example > rel.conf; echo 'hosts = ["rel.example"]' > rel.toml
  printf '%s\n' rel.conf elsewhere/rel2.conf "$env/repo.env" "$T/missing.conf" >> "$CFG/converted.list"
  touch -d '-1 minute' "$env/repo.env"
  AB_CONFIG="$dot/agentbox.env" setup_run "o\nn\nq\n"
  assert_out "^  o  Remove the old files of v0.1.x \(2 files\)$"
  assert_eq "$(sed -n '/^> These old files/,/remove these files?/p' "$T/out")" "> These old files of v0.1.x can go:
  $env/repo.conf
  $e/ok.conf
Not removed:
  $dot/agentbox.env: AB_CONFIG names it: change AB_CONFIG to the .toml file first
  $e/gone.conf: no TOML file: $e/gone.toml is missing
  $e/mine.conf: kept: your TOML file was there before the conversion
  $e/new.conf: changed after the conversion: move the change to $e/new.toml
  rel.conf: relative path: remove it yourself
  $env/repo.env: not a place of old files: remove it yourself
  $e/bad.conf: did not convert: read the warning of the start
After this, agentbox rollback to v0.1.x does not find your settings.
A rollback to v0.2.x still works: it reads the TOML files.
remove these files? [y/N] " "the list"
  [[ -f "$env/repo.conf" && -f "$e/ok.conf" ]] || fail "a file is gone after no"
  # A pending change, then the removal: it acts with no "s", the change
  # stays pending, and "q" does not bring the files back.
  local trivy; trivy="$(AB_CONFIG="$dot/agentbox.env" setup_entry AB_TRIVY)"
  AB_CONFIG="$dot/agentbox.env" setup_run "$trivy\no\ny\nq\ny\n"
  assert_out "^remove these files\? \[y/N\] removed $env/repo.conf$"
  assert_out "^removed $e/ok.conf$"
  assert_out "\(changed, not saved\)"
  assert_out "quit without saving"
  [[ -e "$env/repo.conf" || -e "$e/ok.conf" ]] && fail "the files stay"
  assert_file_lacks "$dot/agentbox.toml" AB_TRIVY
  # The environment file of the repo, its TOML file and the kept files stay.
  [[ -f "$env/repo.env" && -f "$env/repo.toml" && -f "$e/ok.toml" && -f "$e/mine.conf" && -f rel.conf ]] || fail "a file that must stay is gone"
  assert_eq "$(cat "$CFG/converted.list")" "$dot/agentbox.env
$e/gone.conf
kept $e/mine.conf
$e/new.conf
rel.conf
elsewhere/rel2.conf
$env/repo.env" "converted.list"
  # No item now; a new old file with the same path converts again.
  AB_CONFIG="$dot/agentbox.env" setup_run "q\n"
  assert_no_out "Remove the old files"
  rm "$e/ok.toml"
  printf '%s\n' 'ok2.example' > "$e/ok.conf"
  AB_CONFIG="$dot/agentbox.env" setup_run "q\n"
  assert_out "ok.conf -> ok.toml"
  assert_out "^  o  Remove the old files of v0.1.x \(1 file\)$"
}

# config.toml cannot be read: the environment directory is not read, so
# its old files stay with this reason.
test_old_files_settings_file_cannot_be_read() {
  setup "${FUNCNAME[0]}"
  copy_command
  mkdir -p "$CFG/env"
  printf '%s\n' 'AB_FORWARD=db=db.test.example:5432' > "$CFG/env/repo.conf"
  old_pypi_group
  setup_run "q\n"
  assert_out "repo.conf -> repo.toml"
  echo 'AB_MCP = [' > "$CFG/config.toml"
  setup_run "o\nn\nq\n"
  assert_out "^  o  Remove the old files of v0.1.x \(1 file\)$"
  assert_out "^  $CFG/env/repo.conf: the settings file cannot be read$"
  assert_out "^  $CFG/egress.local.d/pypi.conf$"
}

# Two reasons apply: the first one in the order of the spec shows.
test_old_files_reason_order() {
  setup "${FUNCNAME[0]}"
  copy_command
  cd "$T" || return
  mkdir -p "$T/dot" "$T/rel"
  old_pypi_group
  printf '%s\n' 'AB_EGRESS=anthropic' > "$T/dot/agentbox.env"
  printf '%s\n' 'AB_EGRESS=anthropic' > "$T/rel/agentbox.env"
  AB_CONFIG="$T/dot/agentbox.env" setup_run "q\n"
  AB_CONFIG=rel/agentbox.env setup_run "q\n"
  assert_file_has "$CFG/converted.list" '^rel/agentbox.env$'
  # Reason 4 (newer) comes before reason 5 (AB_CONFIG).
  touch -d '+1 minute' "$T/dot/agentbox.env"
  AB_CONFIG="$T/dot/agentbox.env" setup_run "o\nn\nq\n"
  assert_out "^  $T/dot/agentbox.env: changed after the conversion: move the change to $T/dot/agentbox.toml$"
  # Reason 5 (AB_CONFIG) comes before reason 6 (relative path).
  AB_CONFIG=rel/agentbox.env setup_run "o\nn\nq\n"
  assert_out "^  rel/agentbox.env: AB_CONFIG names it: change AB_CONFIG to the .toml file first$"
}

# A .env file of the environment directory never goes: it has the
# passwords of a repo. Also not when it is the settings file of v0.1.x
# (AB_CONFIG names its .toml file, or AB_ENV_DIR is the settings directory).
test_old_files_env_file_of_a_repo_stays() {
  setup "${FUNCNAME[0]}"
  copy_command
  old_pypi_group
  mkdir -p "$CFG/env"
  printf '%s\n' 'AB_EGRESS=anthropic' > "$CFG/env/repo.env"
  AB_CONFIG="$CFG/env/repo.toml" setup_run "q\n"
  assert_out "repo.env -> repo.toml"
  AB_CONFIG="$CFG/env/repo.toml" setup_run "o\ny\nq\n"
  assert_out "^  $CFG/env/repo.env: not a place of old files: remove it yourself$"
  assert_out "\\] removed $CFG/egress.local.d/pypi.conf$"
  [[ -f "$CFG/env/repo.env" ]] || fail "the environment file of the repo is gone"
  # AB_ENV_DIR is the settings directory: config.env is also the
  # environment file of the repo "config".
  rm "$CFG/config.toml"
  printf '%s\n' "AB_ENV_DIR=$CFG" > "$CFG/config.env"
  old_pypi_group; rm "$CFG/egress.local.d/pypi.toml"
  sed -i '\#pypi.conf#d' "$CFG/converted.list"
  setup_run "o\ny\nq\n"
  assert_out "config.env -> config.toml"
  assert_out "^  $CFG/config.env: not a place of old files: remove it yourself$"
  assert_out "\\] removed $CFG/egress.local.d/pypi.conf$"
  [[ -f "$CFG/config.env" ]] || fail "config.env is gone"
}

# rm cannot remove the file: it stays, with its line.
test_old_files_failed_rm_keeps_the_line() {
  (( EUID )) || { skip "root can remove each file"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  old_pypi_group
  setup_run "q\n"
  chmod a-w "$CFG/egress.local.d"
  setup_run "o\ny\nq\n"
  chmod u+w "$CFG/egress.local.d"
  assert_out "kept $CFG/egress.local.d/pypi.conf: cannot remove it$"
  assert_no_out "^rm: "
  [[ -f "$CFG/egress.local.d/pypi.conf" ]] || fail "the file is gone"
  assert_eq "$(cat "$CFG/converted.list")" "$CFG/egress.local.d/pypi.conf" "converted.list"
}

# fifo_setup_start: agentbox setup with its input from the FIFO $T/in, in
# the background; its output in $T/out. A time limit stops a hang. With
# FIFO_TTY=1, the standard output and the standard error are a terminal
# (script(1)), and $T/out has no carriage returns.
# fifo_send <text>: fails the test when the menu stopped before it read
# the text. fifo_wait <ERE>: waits at most 10 seconds for the ERE in the
# output. fifo_setup_end: ends the input, waits for the menu, RC.
fifo_setup_start() {
  local cmd
  mkfifo "$T/in"
  if [[ -n "${FIFO_TTY:-}" ]]; then
    # FIFO_WRAP: a shell text around the command, with @CMD@ in its place.
    # FIFO_PTY: the input goes through the terminal too (script reads the
    # FIFO), so the menu reads a terminal on its standard input.
    cmd="$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      bash "$AB/agentbox" setup)"
    [[ -n "${FIFO_PTY:-}" ]] || cmd+=" < $(printf '%q' "$T/in")"
    [[ -z "${FIFO_WRAP:-}" ]] || cmd="${FIFO_WRAP//@CMD@/$cmd}"
    if [[ -n "${FIFO_PTY:-}" ]]; then
      timeout -k 5 60 script -qec "$cmd" /dev/null < "$T/in" > >(stdbuf -o0 tr -d '\r' > "$T/out") 2>&1 &
    else
      timeout -k 5 60 script -qec "$cmd" /dev/null < /dev/null > >(stdbuf -o0 tr -d '\r' > "$T/out") 2>&1 &
    fi
  else
    timeout -k 5 30 env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      bash "$AB/agentbox" setup < "$T/in" > "$T/out" 2>&1 &
  fi
  FIFO_PID=$!
  exec {FIFO_FD}> "$T/in"
  # A write after the menu stopped then fails, and does not stop the test
  # with SIGPIPE: run_test would count that as a pass.
  trap '' PIPE
}
fifo_send() {
  if ! { printf '%b' "$1" >&"$FIFO_FD"; } 2>/dev/null; then
    fail "the menu stopped before the input '$1'"$'\n'"$(sed 's/^/      | /' "$T/out")"
    return 1
  fi
}
fifo_wait() {
  local i
  for i in $(seq 100); do grep -qE -- "$1" "$T/out" && return 0; sleep 0.1; done
  fail "no /$1/ in the output"$'\n'"$(sed 's/^/      | /' "$T/out")"
  return 1
}
fifo_setup_end() {
  exec {FIFO_FD}>&-
  wait "$FIFO_PID"
  RC=$?
}

# old_files_race <name> <command>: the menu shows the list of the old
# file pypi.conf. A shell takes the lock, and the yes comes. The shell
# waits, runs <command> as a start could, and releases the lock. In
# <command>, $OLD is the old file and $LIST is converted.list. The menu
# output is in $T/out.
old_files_race() {
  setup "$1"
  copy_command
  old_pypi_group
  setup_run "q\n"
  local old="$CFG/egress.local.d/pypi.conf" holder i
  fifo_setup_start
  fifo_send "o\n"
  if fifo_wait "remove these files\?"; then
    OLD="$old" LIST="$CFG/converted.list" timeout 20 flock "$CFG/convert.lock" bash -c "touch '$T/locked'; sleep 1; $2" &
    holder=$!
    for i in $(seq 100); do [[ -e "$T/locked" ]] && break; sleep 0.1; done
    [[ -e "$T/locked" ]] || fail "the shell did not take the lock"
    fifo_send "y\n"
    wait "$holder" || fail "the shell that holds the lock failed"
    fifo_wait "kept $old"
  fi
  fifo_send "q\n"
  fifo_setup_end
  assert_rc 0
  [[ -f "$old" ]] || fail "the old file is gone"
}

# The start makes the old file newer: the check after the yes keeps it.
test_old_files_race_newer_file() {
  local old
  old_files_race "${FUNCNAME[0]}" 'touch -d "+1 minute" "$OLD"'
  old="$CFG/egress.local.d/pypi.conf"
  assert_out "^remove these files\? \[y/N\] kept $old: changed after the conversion: move the change to .*pypi.toml$"
  assert_eq "$(cat "$CFG/converted.list")" "$old" "converted.list"
}

# The start removes the line of the old file from converted.list: the yes
# reads the list again under the lock, and keeps the file.
test_old_files_race_line_removed() {
  local old
  old_files_race "${FUNCNAME[0]}" 'sed -i "\#pypi.conf#d" "$LIST"'
  old="$CFG/egress.local.d/pypi.conf"
  assert_out "^remove these files\? \[y/N\] kept $old: did not convert: read the warning of the start$"
  assert_eq "$(cat "$CFG/converted.list")" "" "converted.list"
}

# A path that converted.list names, but that is not a place of old files:
# it stays, also with an older TOML file next to it. The item o names it
# with its reason, and removes the others.
test_old_files_remove_foreign_path() {
  setup "${FUNCNAME[0]}"
  copy_command
  old_pypi_group
  ab_run --
  assert_rc 0
  mkdir -p "$T/data"
  echo 'hosts = ["x.example"]' > "$T/data/x.toml"
  echo x.example > "$T/data/x.conf"
  touch -d '-1 minute' "$T/data/x.conf"
  echo "$T/data/x.conf" >> "$CFG/converted.list"
  setup_run "o\ny\nq\n"
  assert_rc 0
  assert_out "^  $T/data/x.conf: not a place of old files: remove it yourself$"
  assert_out "^remove these files\? \[y/N\] removed $CFG/egress.local.d/pypi.conf$"
  assert_no_out "removed $T/data/x.conf"
  [[ -f "$T/data/x.conf" ]] || fail "the foreign file is gone"
  assert_eq "$(cat "$CFG/converted.list")" "$T/data/x.conf" "converted.list"
}

# --- the old files of v0.1.x: the reminder of the start ---

REMIND_RE='^agentbox: [0-9]+ old files? of v0\.1\.x can go: agentbox setup, item o$'

# The line comes at most one time a day, and again after one day. "file"
# for one file, "files" for two.
test_old_files_reminder_once_a_day() {
  setup "${FUNCNAME[0]}"
  old_pypi_group
  ab_run --
  assert_rc 0
  assert_out '^agentbox: 1 old file of v0\.1\.x can go: agentbox setup, item o$'
  [[ -f "$CFG/.old-files-reminded" ]] || fail "no stamp after the reminder"
  ab_run --
  assert_rc 0
  assert_no_out "$REMIND_RE"
  touch -d '25 hours ago' "$CFG/.old-files-reminded"
  printf '%s\n' 'corp.example' > "$CFG/egress.local.d/corp.conf"
  ab_run --
  assert_rc 0
  assert_out '^agentbox: 2 old files of v0\.1\.x can go: agentbox setup, item o$'
  # A stamp time in the future (a clock that was wrong) is old.
  touch -d '+30 days' "$CFG/.old-files-reminded"
  ab_run --
  assert_rc 0
  assert_out "$REMIND_RE"
  ab_run --
  assert_no_out "$REMIND_RE"
}

# The line goes to stderr, not to stdout.
test_old_files_reminder_on_stderr() {
  setup "${FUNCNAME[0]}"
  old_pypi_group
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
      bash "$AB/run.sh" "$REPO" > "$T/stdout" 2> "$T/stderr" < /dev/null
  assert_eq "$?" 0 "status"
  grep -qE -- "$REMIND_RE" "$T/stderr" || fail "no reminder on stderr"
  ! grep -qE -- "old files? of v0\.1\.x can go" "$T/stdout" || fail "the reminder is on stdout"
}

# A start that stops with an error before the session does not use up the
# reminder.
test_old_files_reminder_failed_start() {
  setup "${FUNCNAME[0]}"
  old_pypi_group
  ab_run AB_AGENT=nope --
  assert_rc 2
  assert_no_out "$REMIND_RE"
  [[ ! -e "$CFG/.old-files-reminded" ]] || fail "a failed start wrote the stamp"
  ab_run --
  assert_rc 0
  assert_out "$REMIND_RE"
}

# No line when no file can go. The stamp stays as it was.
test_old_files_reminder_none_can_go() {
  setup "${FUNCNAME[0]}"
  ab_run --
  assert_rc 0
  assert_no_out "$REMIND_RE"
  old_pypi_group
  ab_run --
  touch -d '25 hours ago' "$CFG/.old-files-reminded"
  touch -d '+1 minute' "$CFG/egress.local.d/pypi.conf"
  ab_run --
  assert_rc 0
  assert_no_out "$REMIND_RE"
  [[ -n "$(find "$CFG/.old-files-reminded" -mmin +1440)" ]] || fail "the stamp changed with no reminder"
}

# A failed touch of the stamp gives no error, and the start goes on.
test_old_files_reminder_failed_touch() {
  setup "${FUNCNAME[0]}"
  old_pypi_group
  ab_run --
  assert_rc 0
  # A link to a directory that does not exist: touch fails.
  rm -f "$CFG/.old-files-reminded"
  ln -s "$T/none/stamp" "$CFG/.old-files-reminded"
  ab_run --
  assert_rc 0
  assert_out "$REMIND_RE"
  assert_no_out "touch: "
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "the session did not start"
  ab_run --
  assert_out "$REMIND_RE"
}

# At a terminal, the line is not one of the warnings of the start.
# agentbox login shows no line.
test_old_files_reminder_terminal_and_login() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  old_pypi_group
  : > "$STUB_DIR/secrets"
  tty_run 'sk-ant-oat01-abc123\n' AB_LOGIN=1 --
  assert_rc 0
  assert_out "token stored as the podman secret claude_oauth"
  assert_no_out "old files? of v0\.1\.x can go"
  [[ ! -e "$CFG/.old-files-reminded" ]] || fail "agentbox login wrote the stamp"
  tty_run '\n' --
  assert_rc 0
  assert_out '^agentbox: 1 old file of v0\.1\.x can go: agentbox setup, item o'
  assert_out "agentbox: this start warned:"
  assert_no_out "  - .*old files? of v0\.1\.x can go"
  # A start with no warning: the line does not make it ask.
  printf '%s\n' '#!/bin/sh' '# agentbox git-guard (a stand-in of the tests)' "exec \"$WORK/realgit/git\" \"\$@\"" > "$T/bin/git"
  chmod +x "$T/bin/git"
  touch -d '25 hours ago' "$CFG/.old-files-reminded"
  tty_run '' STUB_GRAPHIFY=ok --
  assert_rc 0
  assert_out '^agentbox: 1 old file of v0\.1\.x can go: agentbox setup, item o'
  assert_no_out "this start warned:"
  assert_no_out "start the session\?"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "the session did not start"
}

# Each settings directory has its own stamp.
test_old_files_reminder_two_settings_dirs() {
  setup "${FUNCNAME[0]}"
  old_pypi_group
  local other="$T/other"
  mkdir -p "$other/egress.local.d"
  : > "$other/config.toml"
  printf '%s\n' 'other.example' > "$other/egress.local.d/other.conf"
  ab_run --
  assert_rc 0
  assert_out "$REMIND_RE"
  ab_run AB_HOME="$other" --
  assert_rc 0
  assert_out "$REMIND_RE"
  [[ -f "$CFG/.old-files-reminded" && -f "$other/.old-files-reminded" ]] || fail "not one stamp for each directory"
}

# --- run.sh: forwards ---

# The hash in tabularis_bridge_dir (mcp/tabularis/mcp.sh), for the tests.
bridge_hash() {
  cat "$AB/mcp/tabularis/bridge/package.json" "$AB/mcp/tabularis/bridge/package-lock.json" | sha256sum | cut -c1-16
}
fwd_key() { printf '%s' "$REPO" | sha256sum | cut -c1-8; }
run_line() { grep "^podman run -d --replace --name $1 " "$STUB_DIR/calls"; }

test_forward_global_and_repo() {
  setup "${FUNCNAME[0]}"
  config "AB_FORWARD=db=DB.test.example:5432"
  mkdir -p "$CFG/env"
  printf '%s\n' '# test servers of this repo' 'AB_FORWARD = ["mq=mq.test.example:5672", "web=web.test.example:80"]' > "$CFG/env/repo.toml"
  ab_run --
  assert_rc 0
  local k; k="$(fwd_key)"
  assert_out "repo config $CFG/env/repo.toml"
  assert_eq "$(started | tr ' ' '\n' | grep '^ab-fwd' | paste -sd' ' -)" \
    "$(printf '%s\n' "ab-fwd-$k-mq" "ab-fwd-$k-web" ab-fwd-db | sort | paste -sd' ' -)" "forward sidecars"
  local l; l="$(run_line ab-fwd-db)"
  [[ "$l" == *"--network ab-egress --network ab-forward:alias=db "* ]] || fail "global networks: $l"
  [[ "$l" == *"--entrypoint=socat localhost/agentbox TCP-LISTEN:5432,fork,reuseaddr TCP:db.test.example:5432" ]] || fail "socat command: $l"
  [[ "$l" == *"--label agentbox.forward=global "* ]] || fail "global label: $l"
  l="$(run_line "ab-fwd-$k-mq")"
  [[ "$l" == *"--network ab-fwd-$k:alias=mq "* ]] || fail "repo network: $l"
  [[ "$l" == *"--label agentbox.forward=repo-$k "* ]] || fail "repo label: $l"
  grep -qx "podman network exists ab-fwd-$k" "$STUB_DIR/calls" || fail "repo network not checked"
  local args; args="$(session_args)"
  grep -qx 'ab-forward' <<<"$args" || fail "session not on ab-forward"
  grep -qx "ab-fwd-$k" <<<"$args" || fail "session not on the repo network"
  grep -qx 'NO_PROXY=ab-mcp-context7,db,mq,web,ab-llm-openai\|NO_PROXY=db,mq,web,ab-llm-openai' <<<"$args" \
    || fail "NO_PROXY: $(grep NO_PROXY <<<"$args")"
}

test_forward_recreated_and_removed() {
  setup "${FUNCNAME[0]}"
  config "AB_FORWARD=db=db.test.example:5432"
  mkdir -p "$CFG/env"
  echo 'AB_FORWARD = ["mq=mq.test.example:5672"]' > "$CFG/env/repo.toml"
  ab_run --
  ab_run --
  run_line ab-fwd-db && fail "recreated without a change"
  # Another repo's sidecar: not this start's business.
  echo "ab-fwd-ffffffff-x localhost/agentbox" >> "$STUB_DIR/running"
  echo "ab-fwd-ffffffff-x agentbox.forward=repo-ffffffff" >> "$STUB_DIR/labels"
  : > "$CFG/config.toml"; config "AB_FORWARD=db=db2.test.example:5432"
  ab_run --
  run_line ab-fwd-db | grep -q 'TCP:db2.test.example:5432' || fail "not recreated after the target changed"
  ab_run STUB_IMAGE_ID=img-2 --
  run_line ab-fwd-db >/dev/null || fail "not recreated on a new agentbox image"
  rm "$CFG/env/repo.toml"; : > "$CFG/config.toml"
  ab_run --
  assert_rc 0
  assert_out "removed ab-fwd-db, no longer in AB_FORWARD"
  assert_out "removed ab-fwd-$(fwd_key)-mq, no longer in AB_FORWARD"
  assert_eq "$(started | tr ' ' '\n' | grep '^ab-fwd' | paste -sd' ' -)" "ab-fwd-ffffffff-x" "left"
  session_args | grep -q 'ab-forward\|ab-fwd-' && fail "session still on a forward network"
  grep -qx "podman network rm ab-fwd-$(fwd_key)" "$STUB_DIR/calls" || fail "repo network not removed"
}

test_forward_errors() {
  setup "${FUNCNAME[0]}"
  local e
  for e in 'db' 'Db=x.example:5432' 'ab-x=x.example:5432' 'db=x.example' 'db=.example:5432' 'db=x.example:70000' 'db=x;y:1' 'db=*:5432'; do
    : > "$CFG/config.toml"; config "AB_FORWARD=$e"
    ab_run --
    assert_rc 2
  done
  : > "$CFG/config.toml"; config "AB_FORWARD=db=x.example:5432"
  mkdir -p "$CFG/env"; echo 'AB_FORWARD = ["db=y.example:5432"]' > "$CFG/env/repo.toml"
  ab_run --
  assert_rc 2
  assert_out "the name 'db' appears more than once"
  rm "$CFG/env/repo.toml"
  : > "$CFG/config.toml"; config "AB_FORWARD=redis=x.example:6379" "AB_SERVICES=redis"
  ab_run --
  assert_rc 2
  assert_out "'redis' is also in AB_SERVICES"
  grep -q '^podman run -d' "$STUB_DIR/calls" && fail "sidecars started despite the error"
  : > "$CFG/config.toml"; config "AB_FORWARD=db=x.example:5432"
  ab_run STUB_NO_SOCAT=1 --
  assert_rc 1
  assert_out "rebuild the image: AB_UPGRADE=1"
}

# --- run.sh: a model server on the host (AB_LLM_LOCAL_PORT) ---

test_llm_local_relay() {
  setup "${FUNCNAME[0]}"
  config "AB_LLM_LOCAL_PORT=8080"
  ab_run AB_AGENT=pi --
  assert_rc 0
  local l
  l="$(run_line ab-llm-local-relay)"
  [[ "$l" == *" --network host "* ]] || fail "relay not on the host network: $l"
  [[ "$l" == *" --user=0 --cap-drop=ALL --security-opt=no-new-privileges --read-only "* ]] || fail "relay rights: $l"
  [[ "$l" == *" -v ab-llm-local-sock:/run/llm-local "* ]] || fail "relay volume: $l"
  [[ "$l" == *"--entrypoint=socat localhost/agentbox UNIX-LISTEN:/run/llm-local/llm.sock,fork,mode=666,unlink-early TCP:127.0.0.1:8080" ]] \
    || fail "relay command: $l"
  l="$(run_line ab-llm-local)"
  [[ "$l" == *" --network ab-internal "* && "$l" != *"--network ab-egress"* && "$l" != *"--network host"* ]] \
    || fail "ab-llm-local networks: $l"
  [[ "$l" == *" -e AB_LLM_LOCAL_PORT=8080 "* && "$l" == *" -v ab-llm-local-sock:/run/llm-local "* ]] \
    || fail "ab-llm-local port or volume: $l"
  [[ "$l" == *":/etc/nginx/templates/default.conf.template:ro,Z docker.io/library/nginx:alpine" ]] \
    || fail "ab-llm-local is not nginx with its template: $l"
  [[ "$l" != *"--secret"* ]] || fail "ab-llm-local got a secret: $l"
  # The session itself: not on the host network, and not at the socket.
  session_args | grep -qx 'host' && fail "the session is on the host network"
  session_args | grep -q 'ab-llm-local-sock' && fail "the session mounts the socket"
  session_args | grep -qx 'NO_PROXY=ab-llm-openai,ab-llm-local' || fail "NO_PROXY: $(session_args | grep NO_PROXY)"
  # The same settings: not recreated. Another port: both again.
  ab_run AB_AGENT=pi --
  run_line ab-llm-local && fail "recreated without a change"
  : > "$CFG/config.toml"; config "AB_LLM_LOCAL_PORT=11434"
  ab_run --
  assert_rc 0
  run_line ab-llm-local-relay | grep -q 'TCP:127.0.0.1:11434$' || fail "relay not recreated for the new port"
  run_line ab-llm-local | grep -q ' -e AB_LLM_LOCAL_PORT=11434 ' || fail "ab-llm-local not recreated for the new port"
  # The setting gone: both sidecars go, and NO_PROXY has no ab-llm-local.
  : > "$CFG/config.toml"
  ab_run --
  assert_rc 0
  assert_out "removed ab-llm-local, no longer enabled"
  assert_out "removed ab-llm-local-relay, no longer enabled"
  started | grep -q 'ab-llm-local' && fail "a sidecar of AB_LLM_LOCAL_PORT stayed: $(started)"
  session_args | grep -qx 'NO_PROXY=ab-llm-openai' || fail "NO_PROXY: $(session_args | grep NO_PROXY)"
}

# The template of ab-llm-local lets through only the API under /v1/, with
# GET and POST, and sends the Host of a client on the host.
test_llm_local_nginx_template() {
  setup "${FUNCNAME[0]}"
  local t="$ROOT/pi/llm-local.conf.template" want
  for want in 'listen ${AB_LLM_LOCAL_PORT};' 'location /v1/ {' 'limit_except GET POST { deny all; }' \
    'proxy_pass http://unix:/run/llm-local/llm.sock:/v1/;' 'proxy_set_header Host 127.0.0.1:${AB_LLM_LOCAL_PORT};' \
    'location / { return 403; }'; do
    grep -qF -- "$want" "$t" || fail "the template lacks: $want"
  done
  [[ "$(grep -c '^ *location ' "$t")" == 2 ]] || fail "more locations than /v1/ and /"
}

# No program on the port: a warning, and the sidecars start all the same.
test_llm_local_port_not_listening() {
  setup "${FUNCNAME[0]}"
  local p
  for p in 39871 41723 47119; do
    (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null || break
  done
  config "AB_LLM_LOCAL_PORT=$p"
  ab_run --
  assert_rc 0
  assert_out "no program listens on 127\\.0\\.0\\.1:$p \\(AB_LLM_LOCAL_PORT\\)"
  run_line ab-llm-local >/dev/null || fail "ab-llm-local not started"
}

test_llm_local_port_errors() {
  setup "${FUNCNAME[0]}"
  local p
  for p in 0 80 1023 65536 99999; do
    : > "$CFG/config.toml"; config "AB_LLM_LOCAL_PORT=$p"
    ab_run --
    assert_rc 2
    assert_out "AB_LLM_LOCAL_PORT must be a port from 1024 to 65535, got '$p'"
  done
  # From the environment, where a value is a string.
  : > "$CFG/config.toml"
  ab_run 'AB_LLM_LOCAL_PORT=1$(id)' --
  assert_rc 2
  assert_out "AB_LLM_LOCAL_PORT must be a port"
  grep -q '^podman run -d' "$STUB_DIR/calls" && fail "sidecars started despite the error"
  : > "$CFG/config.toml"; config "AB_LLM_LOCAL_PORT=8080"
  ab_run STUB_NO_SOCAT=1 --
  assert_rc 1
  assert_out "sidecars of AB_LLM_LOCAL_PORT; if podman says socat is not found, rebuild the image: AB_UPGRADE=1"
}

# agentbox setup asks for a port and keeps it as a number in config.toml.
test_llm_local_port_in_setup() {
  setup "${FUNCNAME[0]}"
  copy_command
  local e
  e="$(setup_entry AB_LLM_LOCAL_PORT)"
  [[ -n "$e" ]] || { fail "AB_LLM_LOCAL_PORT not in the menu"; return 0; }
  setup_run "$e\nport\n80\n65536\n8080\ns\n"
  assert_rc 0
  [[ "$(grep -c 'a port from 1024 to 65535' "$T/out")" == 3 ]] || fail "not three refusals"$'\n'"$(cat "$T/out")"
  grep -qx 'AB_LLM_LOCAL_PORT = 8080' "$CFG/config.toml" || fail "config.toml: $(cat "$CFG/config.toml")"
  ab_run --
  assert_rc 0
  run_line ab-llm-local | grep -q ' -e AB_LLM_LOCAL_PORT=8080 ' || fail "ab-llm-local not started from the saved setting"
}

# Your pi-models.json comes in place of agentbox's models.json, in both
# modes, as a copy in the cache: the session never mounts your file.
test_pi_models_from_your_files() {
  setup "${FUNCNAME[0]}"
  local m want='{ "providers": { "strata": { "baseUrl": "http://ab-llm-local:8080/v1" } } }'
  printf '%s\n' "$want" > "$CFG/pi-models.json"
  ab_run AB_AGENT=pi --
  assert_rc 0
  m="$(session_args | grep -- ':/home/node/.pi/agent/models.json:ro,z$' | cut -d: -f1)"
  assert_eq "$m" "$(cache session/pi)/models.json" "mount of models.json"
  assert_eq "$(cat "$m")" "$want" "models.json in subscription mode"
  assert_eq "$(stat -c %a "$m")" 600 "mode of the copy"
  # API-key mode: still yours, and the caller token stays for its openai
  # provider.
  secrets openai_api_key llm_openai_caller
  ab_run AB_AGENT=pi --
  assert_rc 0
  m="$(session_args | grep -- ':/home/node/.pi/agent/models.json:ro,z$' | cut -d: -f1)"
  assert_eq "$(cat "$m")" "$want" "models.json in API-key mode"
  session_args | grep -qx 'llm_openai_caller,type=env,target=OPENAI_CALLER_TOKEN' || fail "caller token not passed"
  # A change of your file reaches the next session.
  printf '%s\n' '{ "providers": {} }' > "$CFG/pi-models.json"
  ab_run AB_AGENT=pi --
  assert_eq "$(cat "$m")" '{ "providers": {} }' "models.json after a change"
  # Without your file, in subscription mode: the copy goes.
  rm "$CFG/pi-models.json"
  : > "$STUB_DIR/secrets"
  ab_run AB_AGENT=pi --
  assert_rc 0
  [[ -e "$(cache session/pi)/models.json" ]] && fail "the copy of your file stayed in the cache"
  session_args | grep -q -- "$(cache session/pi)/models.json.none:/home/node/.pi/agent/models.json:ro,z" \
    || fail "not the empty models.json"
  # Without your file, in API-key mode: agentbox's again.
  secrets openai_api_key llm_openai_caller
  ab_run AB_AGENT=pi --
  assert_rc 0
  m="$(session_args | grep -- ':/home/node/.pi/agent/models.json:ro,z$' | cut -d: -f1)"
  assert_eq "$(cat "$m")" "$(cat "$AB/pi/models.json")" "agentbox's models.json"
}

# --- review fixes (cr/2026-10-15) ---

test_worktree_git_file_read_only() {
  setup "${FUNCNAME[0]}"
  rm -rf "$REPO/.git"
  echo "gitdir: /somewhere/main/.git/worktrees/repo" > "$REPO/.git"
  ab_run --
  assert_rc 0
  assert_out "is a git worktree or submodule"
  session_args | grep -qx -- "$REPO/.git:/work/repo/.git:ro,z" || fail ".git file not read-only"
}

test_services_bypass_proxy() {
  setup "${FUNCNAME[0]}"
  config "AB_SERVICES=redis minio"
  ab_run --
  assert_rc 0
  session_args | grep -qx 'NO_PROXY=ab-mcp-context7,redis,minio,ab-llm-openai\|NO_PROXY=redis,minio,ab-llm-openai' \
    || fail "NO_PROXY: $(session_args | grep NO_PROXY)"
}

test_services_network_name_exact() {
  setup "${FUNCNAME[0]}"
  config "AB_SERVICES=redis"
  ab_run STUB_NETWORKS="podman ab-services-old" --
  assert_rc 0
  grep -qx 'podman network connect ab-services redis' "$STUB_DIR/calls" || fail "not attached: ab-services-old taken for ab-services"
  ab_run --
  if grep -q '^podman network connect' "$STUB_DIR/calls"; then fail "attached again although already on ab-services"; fi
}

# Woodpecker: the token only in nginx, the server read-only and without a
# way out, nginx letting the server read only; the URL and CA checked.
test_mcp_woodpecker() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=woodpecker" "WOODPECKER_URL=https://ci.example/api/"
  secrets woodpecker_token
  ab_run --
  assert_rc 0
  assert_eq "$(started)" "ab-egress ab-mcp-woodpecker ab-mcp-woodpecker-srv" "sidecars"
  assert_out "created secret woodpecker_bridge_key"
  local srv nginx t="$ROOT/mcp/woodpecker/nginx.conf.template"
  srv="$(run_line ab-mcp-woodpecker-srv)"; nginx="$(run_line ab-mcp-woodpecker)"
  [[ "$srv" == *"--network ab-mcp-woodpecker --dns 127.0.0.1 "* ]] || fail "server network: $srv"
  [[ "$srv" != *ab-internal* && "$srv" != *ab-egress* ]] || fail "the server sees squid or the outside: $srv"
  [[ "$srv" == *"-e WOODPECKER_MCP_READ_ONLY=true "* ]] || fail "server not read-only: $srv"
  [[ "$srv" == *"-e WOODPECKER_SERVER=http://ab-mcp-woodpecker:8081 "* ]] || fail "server not behind nginx: $srv"
  [[ "$srv" != *woodpecker_token* ]] || fail "the server has the Woodpecker token"
  [[ "$srv" == *" ghcr.io/rtuszik/woodpecker-mcp:"[0-9]* ]] || fail "server image not pinned: $srv"
  [[ "$nginx" == *"--network ab-internal --network ab-egress --network ab-mcp-woodpecker "* ]] || fail "nginx networks: $nginx"
  assert_file_has "$ROOT/mcp/woodpecker/mcp.sh" 'podman network create --internal ab-mcp-woodpecker'
  [[ "$nginx" == *"-e WOODPECKER_URL=https://ci.example "* ]] || fail "URL not normalised: $nginx"
  [[ "$nginx" == *"-e WOODPECKER_CA_FILE=/etc/ssl/certs/ca-certificates.crt "* ]] || fail "default CA: $nginx"
  [[ "$nginx" == *"woodpecker_token,type=env,target=WP_TOKEN"* ]] || fail "nginx lacks the token"
  session_args | grep -qx 'woodpecker_mcp_caller,type=env,target=AB_MCP_TOKEN_WOODPECKER' || fail "caller token not passed"
  # A renewed token (agentbox setup): nginx, which holds it, is recreated.
  ab_run --
  run_line ab-mcp-woodpecker && fail "recreated without a change"
  echo new-token > "$STUB_DIR/secret-woodpecker_token"
  ab_run --
  run_line ab-mcp-woodpecker >/dev/null || fail "nginx kept the old token"
  run_line ab-mcp-woodpecker-srv && fail "the server recreated for the token"
  # Both forms of --secret count.
  local ids
  ids="$(PATH="$T/bin:$PATH" bash -c 'source "$1/lib/sidecars.sh"; secret_ids_load; secret_ids --secret woodpecker_token,type=env --secret=woodpecker_bridge_key,type=env' _ "$ROOT")"
  assert_eq "$(cut -d' ' -f2 <<<"$ids" | paste -sd' ')" "woodpecker_token woodpecker_bridge_key" "secret_ids"
  assert_eq "$(cut -d' ' -f3 <<<"$ids" | grep -c '^id-[0-9]')" 2 "secret IDs"
  # The template: bridge key towards the server, GET and HEAD only and the token
  # towards Woodpecker, its certificate verified.
  assert_file_has "$t" 'proxy_set_header Authorization "Bearer \$\{WP_BRIDGE_KEY\}";'
  assert_file_has "$t" 'if \(\$http_authorization != "Bearer \$\{WP_BRIDGE_KEY\}"\)'
  assert_file_has "$t" 'limit_except GET \{'
  assert_file_has "$t" 'proxy_set_header Authorization "Bearer \$\{WP_TOKEN\}";'
  assert_file_has "$t" 'proxy_ssl_verify on;'
  # A CA of your own is mounted. A missing one (the file check) or a bad URL
  # (the url check) leaves the module out and removes its sidecars.
  echo "-----BEGIN CERTIFICATE-----" > "$T/ca.pem"
  : > "$CFG/config.toml"; config "AB_MCP=woodpecker" "WOODPECKER_URL=https://ci.example" "WOODPECKER_CA=$T/ca.pem"
  ab_run --
  assert_rc 0
  run_line ab-mcp-woodpecker | grep -q -- "-e WOODPECKER_CA_FILE=/etc/nginx/woodpecker-ca.pem .*:/etc/nginx/woodpecker-ca.pem:ro,Z" \
    || fail "own CA not mounted: $(run_line ab-mcp-woodpecker)"
  : > "$CFG/config.toml"; config "AB_MCP=woodpecker" "WOODPECKER_URL=https://ci.example" "WOODPECKER_CA=$T/missing.pem"
  ab_run --
  assert_skipped woodpecker
  assert_out "woodpecker' left out of this session: $CFG/config.toml:3: WOODPECKER_CA: .* \\(file\\)$"
  grep -qx 'podman rm -f -v ab-mcp-woodpecker-srv' "$STUB_DIR/calls" || fail "sidecars kept with a missing CA"
  local bad
  for bad in ci.example 'https://ci.example/;}server{' 'https://ci.example/$host' 'https://ci.example/#x' 'https://u:p@ci.example' \
      'https://ci_1.example' 'https://-ci.example' 'https://ci..example' 'https://ci.example:65536' 'https://ci.example:0443'; do
    : > "$CFG/config.toml"; config "AB_MCP=woodpecker" "WOODPECKER_URL=$bad"
    ab_run --
    assert_skipped woodpecker
    assert_out "woodpecker' left out of this session: $CFG/config.toml:2: WOODPECKER_URL: .* \\(url\\)$"
  done
  : > "$CFG/config.toml"; config "AB_MCP=woodpecker" "WOODPECKER_URL=http://ci.example"
  ab_run --
  assert_rc 0
  assert_out "WOODPECKER_URL is http://: the Woodpecker token"
  : > "$CFG/config.toml"; config "AB_MCP=woodpecker" "WOODPECKER_URL=https://ci.example//api//"
  ab_run --
  run_line ab-mcp-woodpecker | grep -q -- "-e WOODPECKER_URL=https://ci.example " || fail "slashes kept: $(run_line ab-mcp-woodpecker)"
  # A host named api keeps its name: only the path loses /api.
  : > "$CFG/config.toml"; config "AB_MCP=woodpecker" "WOODPECKER_URL=https://api/"
  ab_run --
  run_line ab-mcp-woodpecker | grep -q -- "-e WOODPECKER_URL=https://api " || fail "host api lost: $(run_line ab-mcp-woodpecker)"
  # A network of that name without --internal is not used.
  ab_run STUB_NET_INTERNAL=false --
  assert_skipped woodpecker
  assert_out "ab-mcp-woodpecker is not --internal"
  run_line ab-mcp-woodpecker-srv && fail "server started on a network with a way out"
  return 0
}

# The copy of WOODPECKER_CA has a fixed name. With the name of the user, a
# CA named .module or nginx.conf.template replaced the owner mark or the
# template, and a name with : broke the -v mount.
test_mcp_woodpecker_ca_name() {
  setup "${FUNCNAME[0]}"
  secrets woodpecker_token
  local name dir="$T/home/.cache/agentbox/sidecars/ab-mcp-woodpecker" want
  for name in .module nginx.conf.template a:b.pem; do
    mkdir -p "$T/ca"
    printf '%s\n' "-----BEGIN CERTIFICATE-----" "$name" > "$T/ca/$name"
    : > "$CFG/config.toml"; config "AB_MCP=woodpecker" "WOODPECKER_URL=https://ci.example" "WOODPECKER_CA=$T/ca/$name"
    ab_run --
    assert_rc 0
    want=" -v $dir/woodpecker-ca.pem:/etc/nginx/woodpecker-ca.pem:ro,Z "
    [[ "$(run_line ab-mcp-woodpecker)" == *"$want"* ]] || fail "$name: CA mount: $(run_line ab-mcp-woodpecker)"
    assert_eq "$(cat "$dir/woodpecker-ca.pem")" "$(cat "$T/ca/$name")" "$name: CA copy"
    assert_eq "$(cat "$dir/.module")" woodpecker "$name: owner mark"
    cmp -s "$dir/nginx.conf.template" "$ROOT/mcp/woodpecker/nginx.conf.template" || fail "$name: the template is not the template of the module"
  done
}

# sidecar_copy with [name]: a file of the user named .module keeps the owner
# mark, and a bad [name] (.module, ../x, a:b) is refused with no copy.
test_sidecar_copy_name() {
  setup "${FUNCNAME[0]}"
  local dir="$T/cache/agentbox/sidecars/ab-mcp-x" name
  mkdir -p "$T/user"; echo "the CA" > "$T/user/.module"
  sc() { XDG_CACHE_HOME="$T/cache" bash -c \
    'source "$1/lib/config.sh"; source "$1/lib/sidecars.sh"; AB_CURRENT_MODULE=x; sidecar_copy ab-mcp-x "$2" "$3"' _ "$ROOT" "$@" 2>"$T/err"; }
  assert_eq "$(sc "$T/user/.module" x-ca.pem)" "$dir/x-ca.pem" "path of the copy"
  assert_eq "$(cat "$dir/.module")" x "owner mark after a copy of .module"
  assert_eq "$(cat "$dir/x-ca.pem")" "the CA" "content of the copy"
  for name in .module ../x a:b 'a b'; do
    sc "$T/user/.module" "$name" >/dev/null && fail "$name: name accepted"
    grep -q "^error: sidecar_copy: bad name of the copy: '$name'" "$T/err" || fail "$name: no error: $(cat "$T/err")"
    assert_eq "$(cat "$dir/.module")" x "$name: owner mark"
  done
  [[ ! -e "$T/cache/agentbox/sidecars/x" && ! -e "$dir/a:b" ]] || fail "a refused name made a copy"
}

test_mcp_dbhub() {
  # config.py parses with tomllib (Python 3.11+), here as in the image.
  python3 -c 'import tomllib' 2>/dev/null || { skip "python3 has no tomllib (needs Python 3.11 or newer)"; return 0; }
  setup "${FUNCNAME[0]}"
  config "AB_MCP=dbhub"
  # No dbhub.toml: the session starts without dbhub and says where it goes.
  ab_run --
  assert_skipped dbhub
  assert_out "the dbhub module needs .*/dbhub.toml"
  cat > "$CFG/dbhub.toml" <<'TOML'
# two databases
[[sources]]
id = "billing"
dsn = "postgres://ro:p#ss@db1.lan:5432/billing?sslmode=require"

[[sources]]
id = 'crm'   # single quotes
description = "CRM"
dsn = "postgres://ro:x@db2.lan:5432/crm"
TOML
  chmod 644 "$CFG/dbhub.toml"
  ab_run --
  assert_rc 0
  assert_out "dbhub.toml holds database passwords and the group or others may read it"
  assert_eq "$(started)" "ab-egress ab-mcp-dbhub" "sidecars"
  local l f
  l="$(run_line ab-mcp-dbhub)"
  [[ "$l" == *"--network ab-internal --network ab-egress "* ]] || fail "networks: $l"
  [[ "$l" == *"dbhub_mcp_caller,type=env,target=DBHUB_AUTH_TOKEN"* ]] || fail "no caller auth: $l"
  [[ "$l" == *"-e DBHUB_ALLOWED_HOSTS=ab-mcp-dbhub "* ]] || fail "no Host allowlist: $l"
  [[ "$l" == *" docker.io/bytebase/dbhub:"[0-9]*" --transport http --port 8080 --config /etc/dbhub/dbhub.toml" ]] || fail "image or arguments: $l"
  session_args | grep -qx 'dbhub_mcp_caller,type=env,target=AB_MCP_TOKEN_DBHUB' || fail "caller token not passed"
  # The mounted config: written anew from the parse, read-only tools for
  # each source; private.
  f="$(sed -n 's/.* -v \([^ ]*\):\/etc\/dbhub\/dbhub.toml:ro,Z .*/\1/p' <<<"$l")"
  [[ -f "$f" ]] || fail "mounted config missing: $f"
  assert_eq "$(stat -c %a "$f")" 600 "config mode"
  assert_file_has "$f" '^dsn = "postgres://ro:p#ss@db1'
  assert_file_has "$f" '^id = "crm"$'
  grep -q 'two databases\|single quotes' "$f" && fail "text of dbhub.toml reached DBHub"
  assert_eq "$(grep -c '^readonly = true$' "$f")" 2 "read-only execute_sql per source"
  assert_eq "$(grep -A1 '^name = "execute_sql"$' "$f" | grep -o '"[a-z]*"$' | paste -sd' ')" '"billing" "crm"' "sources"
  assert_eq "$(grep -c '^name = "search_objects"$' "$f")" 2 "search_objects per source"
  # A changed source recreates the sidecar; an unchanged one, or a comment,
  # does not.
  chmod 600 "$CFG/dbhub.toml"
  ab_run --
  grep -q -- '--entrypoint python3' "$STUB_DIR/calls" && fail "parsed again without a change"
  echo '# a comment' >> "$CFG/dbhub.toml"
  ab_run --
  run_line ab-mcp-dbhub && fail "recreated without a change"
  grep -q "others may read it" "$T/out" && fail "warned about a private file"
  echo 'query_timeout = 30' >> "$CFG/dbhub.toml"
  ab_run --
  run_line ab-mcp-dbhub >/dev/null || fail "not recreated for a changed dbhub.toml"
  # What DBHub gets comes from the parse: an id hidden in a multi-line string
  # (review 3) is just text in a value.
  printf '[[sources]]\nid = """prod"""\ndsn = "x"\nx = %s # %s\nid = "decoy"\ny = %s#%s\n' "'''" "'" "'''" "'" > "$CFG/dbhub.toml"
  ab_run --
  assert_rc 0
  assert_eq "$(grep -A1 '^name = "execute_sql"$' "$f" | grep -o '"[a-z]*"$' | paste -sd' ')" '"prod"' "source from the parse"
  assert_eq "$(grep -c '^\[\[sources\]\]$' "$f")" 1 "one source"
  # Nothing but [[sources]]: a tool of yours could write. Each refusal stops
  # the sidecar of the last start and removes its copy.
  local bad
  for bad in '[[tools]]' "[['tools']]" '[other]' "'tools' = 1"; do
    printf '[[sources]]\nid = "a"\ndsn = "postgres://x@h/d"\n%s\nname = "purge"\n' "$bad" > "$CFG/dbhub.toml"
    [[ "$bad" == "'tools' = 1" ]] && printf "'tools' = 1\n[[sources]]\nid = \"a\"\n" > "$CFG/dbhub.toml"
    ab_run --
    assert_skipped dbhub
    assert_out "dbhub.toml: (only \[\[sources\]\] entries may be there|not valid TOML)"
    if [[ "$bad" == '[[tools]]' ]]; then
      grep -qx 'podman rm -f -v ab-mcp-dbhub' "$STUB_DIR/calls" || fail "old sidecar left serving"
      [[ -e "$(dirname "$f")" ]] && fail "old copy with the passwords left"
    fi
  done
  # The copy goes also when its container is gone already.
  printf '[[sources]]\nid = "a"\n' > "$CFG/dbhub.toml"
  ab_run --
  assert_rc 0
  sed -i '/^ab-mcp-dbhub /d' "$STUB_DIR/running"
  rm -f "$CFG/dbhub.toml"
  ab_run --
  assert_skipped dbhub
  [[ -e "$(dirname "$f")" ]] && fail "copy with the passwords left without its container"
  for bad in 'x = 1' 'x = { a = 1 }' 'x = [[1]]' 'x = 1979-05-27' '"a b" = 1'; do
    printf '[[sources]]\nid = "a"\n%s\n' "$bad" > "$CFG/dbhub.toml"
    ab_run --
    if [[ "$bad" == 'x = 1' ]]; then assert_rc 0; continue; fi
    assert_skipped dbhub
    assert_out "dbhub.toml: source 'a'"
  done
  printf '[[sources]]\nid = "a"\ndescription = "${DBHUB_AUTH_TOKEN}"\n' > "$CFG/dbhub.toml"
  ab_run --
  assert_skipped dbhub
  assert_out "source 'a', description: '\\$\{' is not supported"
  printf '[[sources]]\nid = "a"\nd = "open\n' > "$CFG/dbhub.toml"
  ab_run --
  assert_skipped dbhub
  assert_out "dbhub.toml: not valid TOML"
  # The reason is in the warning, not "see the output above".
  assert_out "dbhub' left out of this session: .*dbhub.toml: not valid TOML"
  # DBHub reads - as _ in tool names.
  printf '[[sources]]\nid = "prod-db"\n[[sources]]\nid = "prod_db"\n' > "$CFG/dbhub.toml"
  ab_run --
  assert_skipped dbhub
  assert_out "source id 'prod_db' is the same as another"
  printf '[[sources]]\nid = "a"\n[[sources]]\ndsn = "postgres://x@h/d"\n' > "$CFG/dbhub.toml"
  ab_run --
  assert_skipped dbhub
  assert_out "\[\[sources\]\] entry 2 needs an id"
  printf '[[sources]]\nid = "a b"\n' > "$CFG/dbhub.toml"
  ab_run --
  assert_skipped dbhub
  assert_out "entry 1 needs an id of letters"
  printf '# nothing yet\n' > "$CFG/dbhub.toml"
  ab_run --
  assert_skipped dbhub
  assert_out "dbhub.toml: no \[\[sources\]\] entry"
  # Turned off: the sidecar and the copy with the passwords go.
  printf '[[sources]]\nid = "a"\n' > "$CFG/dbhub.toml"
  ab_run --
  assert_rc 0
  [[ -f "$f" ]] || fail "no copy to remove"
  printf 'ab-mcp-dbhub x\n' >> "$STUB_DIR/running"
  : > "$CFG/config.toml"
  ab_run --
  assert_rc 0
  [[ -e "$(dirname "$f")" ]] && fail "the copy with the passwords stayed"
  return 0
}

test_secret_list_failure_stops_the_start() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://g.example"
  secrets grafana_sa
  ab_run STUB_SECRET_LS_FAIL=1 --
  assert_rc 1
  assert_out "cannot list the Podman secrets"
  grep -q '^podman secret create\|^podman run -d' "$STUB_DIR/calls" && fail "went on as if there were no secrets"
  return 0
}

test_secret_store_reports_a_failed_create() {
  setup "${FUNCNAME[0]}"
  local rc old
  # An existing secret, so that new podman takes the --replace branch. In an
  # if, as agentbox setup calls it: set -e does not stop it there.
  secrets mytoken
  for old in "" 1; do
    PATH="$T/bin:$PATH" STUB_SECRET_CREATE_FAIL=1 STUB_OLD_PODMAN="$old" bash -c \
      'set -euo pipefail; source "$1/lib/sidecars.sh"; if printf tok | secret_store mytoken; then exit 0; else exit 7; fi' _ "$ROOT" 2>/dev/null
    rc=$?
    assert_eq "$rc" 7 "secret_store status, old podman '$old'"
  done
  return 0
}

test_github_nginx_follows_its_server() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=github"
  secrets github_pat
  ab_run --
  # No GH_TOOLSETS: the default of module.toml.
  run_line ab-mcp-github | grep -q -- ' -e GH_TOOLSETS=context,repos,issues,pull_requests,actions ' || fail "GH_TOOLSETS: $(run_line ab-mcp-github)"
  ab_run --
  run_line ab-mcp-github && fail "nginx recreated without a change"
  # check-updates.sh removes the server for a new image; nginx must follow.
  grep -v '^ab-mcp-github-srv ' "$STUB_DIR/running" > "$STUB_DIR/r"; mv "$STUB_DIR/r" "$STUB_DIR/running"
  ab_run --
  run_line ab-mcp-github-srv >/dev/null || fail "server not recreated"
  run_line ab-mcp-github >/dev/null || fail "nginx kept the old server's address"
}

test_github_more_owners() {
  setup "${FUNCNAME[0]}"
  # A setting of a module as an array: joined with a comma.
  config "AB_MCP=github" 'GH_OWNERS = ["MyOrg", "other-org", "myorg"]' 'GH_TOOLSETS = ["repos", "issues"]'
  secrets github_pat github_pat_myorg
  # A token for each owner: without one, the module is left out.
  ab_run --
  assert_skipped github
  assert_out "missing podman secrets github_pat_other-org"
  secrets github_pat github_pat_myorg github_pat_other-org
  ab_run --
  assert_rc 0
  run_line ab-mcp-github | grep -q 'GH_TOOLSETS=repos,issues ' || fail "GH_TOOLSETS: $(run_line ab-mcp-github)"
  # A server for each owner (lowercase, once), at its own path of nginx.
  local j; j="$(cache mcp-claude.json)"
  grep -q '"github": { "type": "http", "url": "http://ab-mcp-github:8080/mcp"' "$j" || fail "main server missing"
  grep -q '"github-myorg": { "type": "http", "url": "http://ab-mcp-github:8080/o/myorg/mcp"' "$j" || fail "github-myorg missing"
  grep -q '"github-other-org": .*/o/other-org/mcp"' "$j" || fail "github-other-org missing"
  assert_eq "$(grep -c '"github' "$j")" 3 "servers"
  # The three servers share one host: it is one time in NO_PROXY.
  session_args | grep -qx 'NO_PROXY=ab-mcp-github,ab-llm-openai' || fail "NO_PROXY: $(session_args | grep NO_PROXY)"
  # nginx gets each PAT under a numbered name, and a location for each.
  run_line ab-mcp-github | grep -q -- '--secret github_pat_myorg,type=env,target=GH_PAT_1 ' || fail "PAT of myorg not GH_PAT_1"
  run_line ab-mcp-github | grep -q -- '--secret github_pat_other-org,type=env,target=GH_PAT_2 ' || fail "PAT of other-org not GH_PAT_2"
  local t; t="$(cache sidecars/ab-mcp-github/default.conf.template)"
  assert_file_has "$t" 'location = /mcp \{'
  assert_file_has "$t" 'location = /o/myorg/mcp \{'
  assert_file_has "$t" 'location = /o/other-org/mcp \{'
  assert_eq "$(grep -c 'Bearer \${GH_PAT_1}' "$t")" 1 "GH_PAT_1 uses"
  assert_eq "$(grep -c 'Bearer \${GH_PAT}"' "$t")" 1 "GH_PAT uses"
  assert_eq "$(grep -c 'location / { return 404; }' "$t")" 1 "catch-all"
  # A name that is not a GitHub name: left out, with the message of the check.
  sed -i 's/^GH_OWNERS =.*/GH_OWNERS = "bad_name"/' "$CFG/config.toml"
  ab_run --
  assert_skipped github
  assert_out "config.toml:[0-9]+: GH_OWNERS: .*\\(name\\)"
}

# A list setting from the environment: a new line (also with a carriage
# return) separates the items.
test_github_owners_new_line() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=github"
  secrets github_pat github_pat_a github_pat_b
  local j nl
  j="$(cache mcp-claude.json)"
  for nl in $'\n' $'\r\n'; do
    rm -f -- "$j"
    ab_run "GH_OWNERS=a${nl}b" --
    assert_rc 0
    grep -q '"github-a": .*/o/a/mcp"' "$j" || fail "github-a missing ($(printf %q "$nl"))"
    grep -q '"github-b": .*/o/b/mcp"' "$j" || fail "github-b missing ($(printf %q "$nl"))"
  done
}

# A core list setting from the environment: a new line (also with a
# carriage return) separates the items.
test_core_list_new_line() {
  setup "${FUNCNAME[0]}"
  config "GRAFANA_URL=https://g.example"
  secrets grafana_sa github_pat
  local j nl
  j="$(cache mcp-claude.json)"
  for nl in $'\n' $'\r\n'; do
    rm -f -- "$j"
    ab_run "AB_MCP=grafana${nl}github" --
    assert_rc 0
    grep -q '"grafana": ' "$j" || fail "grafana missing ($(printf %q "$nl"))"
    grep -q '"github": ' "$j" || fail "github missing ($(printf %q "$nl"))"
  done
}

# The same with no config.toml: the two passes split the lists also
# without a settings file.
test_core_list_new_line_no_config() {
  setup "${FUNCNAME[0]}"
  rm -f -- "$CFG/config.toml"
  secrets grafana_sa github_pat
  local j nl
  j="$(cache mcp-claude.json)"
  for nl in $'\n' $'\r\n'; do
    rm -f -- "$j"
    ab_run "AB_MCP=grafana${nl}github" GRAFANA_URL=https://g.example --
    assert_rc 0
    grep -q '"grafana": ' "$j" || fail "grafana missing ($(printf %q "$nl"))"
    grep -q '"github": ' "$j" || fail "github missing ($(printf %q "$nl"))"
  done
}

# AB_SERVICES and AB_FORWARD with no config.toml: a new line (also with a
# carriage return) separates the items, and NO_PROXY has each item.
test_services_forward_new_line_no_config() {
  setup "${FUNCNAME[0]}"
  rm -f -- "$CFG/config.toml"
  local nl np
  for nl in $'\n' $'\r\n'; do
    ab_run "AB_SERVICES=redis${nl}minio" "AB_FORWARD=db=db.test.example:5432${nl}mq=mq.test.example:5672" --
    assert_rc 0
    np="$(session_args | grep '^NO_PROXY=')"
    [[ ",${np#NO_PROXY=}," == *,redis,minio,* ]] || fail "AB_SERVICES ($(printf %q "$nl")): $np"
    [[ ",${np#NO_PROXY=}," == *,db,mq,* ]] || fail "AB_FORWARD ($(printf %q "$nl")): $np"
  done
}

# The message of a failed list item names the item, after lowercase. The
# message of a setting that is not a list has no item.
test_list_setting_names_bad_item() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=github" 'GH_OWNERS = ["ok", "Bad_X"]'
  secrets github_pat github_pat_ok
  ab_run --
  assert_skipped github
  assert_out "config\\.toml:2: GH_OWNERS: 'bad_x': not a name: .* \\(name\\)"
  # A control character of the item gets its visible form (\x1b). The
  # message shows at most 40 characters of the item.
  ab_run "GH_OWNERS=ok,b"$'\e]0;x\a' --
  assert_skipped github
  assert_out "environment: GH_OWNERS: 'b\\\\x1b]0;x\\\\x07': not a name"
  grep -q $'\e' "$T/out" && fail "an escape character in the output"
  ab_run "GH_OWNERS=ok,$(printf 'x_%.0s' {1..30})" --
  assert_skipped github
  assert_out "environment: GH_OWNERS: '(x_){20}\\.\\.\\.': not a name"
  : > "$CFG/config.toml"
  config "AB_MCP=grafana" 'GRAFANA_URL = "ftp://x"'
  secrets grafana_sa
  ab_run --
  assert_skipped grafana
  assert_out "config\\.toml:2: GRAFANA_URL: not an http:// or https:// URL"
}

# A value from the environment in a message: ESC, C1 and a bidirectional
# mark get their visible forms, and the cut at 40 characters does not split
# a UTF-8 character, also with LC_ALL=C.
test_shown_text_from_environment() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=github"
  secrets github_pat github_pat_ok
  ab_run "GH_OWNERS=ok,b"$'\e'"x"$'\xc2\x9b'"y"$'\xe2\x80\xae'"z" --
  assert_skipped github
  assert_out "environment: GH_OWNERS: 'b\\\\x1bx\\\\x9by<U\\+202E>z': not a name"
  LC_ALL=C grep -q $'\e\\|\xc2\x9b\\|\xe2\x80\xae' "$T/out" && fail "a raw control character in the output"
  # 39 characters, then a character of two bytes at the cut: the line keeps
  # it whole. A cut by bytes would keep its first byte only.
  local head
  head="$(printf 'x%.0s' {1..39})"$'\xc3\xa9'
  ab_run LC_ALL=C "GH_OWNERS=ok,$head$(printf 'x%.0s' {1..10})" --
  assert_skipped github
  grep -qF "'$head...': not a name" "$T/out" || fail "the cut item lacks its last character: $(grep 'not a name' "$T/out")"
  iconv -f UTF-8 -t UTF-8 "$T/out" > /dev/null || fail "the output is not valid UTF-8"
}

# GH_TOOLSETS goes into a header of nginx: a toolset with a character other
# than a-z and _ is refused (mcp_check). A string from the environment is a
# list: nginx gets its toolsets joined with a comma.
test_github_toolsets() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=github" 'GH_TOOLSETS = ["repos", "Issues"]'
  secrets github_pat
  printf 'ab-mcp-github x\n' >> "$STUB_DIR/running"
  ab_run --
  assert_skipped github
  assert_out "GH_TOOLSETS must hold toolset names of a-z and _ only, got 'repos,Issues'"
  grep -qx 'podman rm -f -v ab-mcp-github' "$STUB_DIR/calls" || fail "nginx of the refused toolsets kept"
  ab_run "GH_TOOLSETS=repos issues" --
  assert_rc 0
  run_line ab-mcp-github | grep -q -- ' -e GH_TOOLSETS=repos,issues ' || fail "GH_TOOLSETS: $(run_line ab-mcp-github)"
  # Only separators: no toolset is not the default.
  ab_run "GH_TOOLSETS= , " --
  assert_skipped github
  assert_out "GH_TOOLSETS has no toolset names"
}

# tab_setup <test name>: the tabularis module enabled, with stand-ins for
# node, npm, Tabularis and ss on the host. The stub systemd has no cgroups, so ss
# never shows the bridge as the one listening: the module would take any
# listener for another program. TAB_PORT and TAB_PORT2 are ports nothing
# listens on, not the default one, where a real bridge may run.
tab_setup() {
  setup "$1"
  TAB_PORT="$(free_port)"
  TAB_PORT2="$(free_port)"
  config "AB_MCP=tabularis" "TABULARIS_PORT=$TAB_PORT"
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/node"
  # npm ci: records the call and installs a stand-in supergateway, or fails
  # with STUB_NPM_FAIL.
  cat > "$T/bin/npm" <<'NPM'
#!/bin/sh
echo "npm $* (in $PWD)" >> "$STUB_DIR/npm-calls"
[ "$1" = ci ] || exit 0
[ -z "${STUB_NPM_FAIL:-}" ] || exit 1
mkdir -p node_modules/.bin && printf '#!/bin/sh\n' > node_modules/.bin/supergateway && chmod +x node_modules/.bin/supergateway
NPM
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/tabularis"
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/ss"
  chmod +x "$T/bin/node" "$T/bin/npm" "$T/bin/tabularis" "$T/bin/ss"
}
bridge_line() { grep '^systemd-run ' "$STUB_DIR/calls"; }
tab_port() {  # <port>: TABULARIS_PORT in config.toml, replacing the one there
  sed -i '/^TABULARIS_PORT =/d' "$CFG/config.toml"
  config "TABULARIS_PORT=$1"
}
port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }  # <port>: a program listens on it
# free_port: a port that nobody listens on, and that no other test of this
# run gets. The tests run at the same time, thus a counter in $WORK, under
# a lock, gives each call the next port from 29900 on. Each test that
# needs a port, also for a listener, gets it here: no test binds port 0.
free_port() {
  (
    flock 9 || exit 1
    local n p
    n="$(cat "$WORK/ports.next" 2>/dev/null)"; n="${n:-29900}"
    p="$n"
    while port_in_use "$p"; do p=$((p + 1)); done
    echo "$((p + 1))" > "$WORK/ports.next"
    echo "$p"
  ) 9>> "$WORK/ports.lock"
}
# hold_port <port>: a listener on 127.0.0.1:<port> for 30 seconds, in the
# background, with TEST_PYTHON. HOLD_PID is its pid. It returns when the
# listener is ready, or 1 after 5 seconds.
hold_port() {
  "$TEST_PYTHON" -I -c '
import socket, sys, time
s = socket.socket(); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen()
print("ready", flush=True); time.sleep(30)' "$1" > "$T/hold.$1" 2>&1 &
  HOLD_PID=$!
  local i
  for (( i = 0; i < 50; i++ )); do
    [[ "$(cat "$T/hold.$1")" == ready ]] && return 0
    sleep 0.1
  done
  return 1
}

test_tabularis_wiring() {
  tab_setup "${FUNCNAME[0]}"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_rc 0
  assert_eq "$(started)" "ab-egress ab-mcp-tabularis ab-mcp-tabularis-relay" "sidecars"
  assert_out "created the tabularis bridge key"
  assert_out "the tabularis bridge does not answer on 127.0.0.1:$TAB_PORT"
  local key; key="$(cache tabularis/bridge.key)"
  [[ -s "$key" ]] || fail "no bridge key file"
  assert_eq "$(stat -c %a "$key")" 600 "key file mode"
  assert_eq "$(cat "$STUB_DIR/secret-tabularis_bridge_key")" "$(cat "$key")" "secret and key file"
  # The bridge: supergateway, pinned, one Tabularis per session, loopback
  # only, with the key, Tabularis's stderr dropped.
  local b; b="$(bridge_line)"
  [[ "$b" == *" --unit=agentbox-mcp-tabularis "* ]] || fail "unit name: $b"
  local bridge; bridge="$(cache tabularis)/bridge-$(bridge_hash)"
  [[ "$b" == *" -- $bridge/node_modules/.bin/supergateway "* ]] || fail "supergateway not from the lock file's install: $b"
  [[ "$b" != *npx* ]] || fail "npx used: $b"
  grep -q "^npm ci --ignore-scripts --omit=dev .*(in $(cache tabularis)/\.install\." "$STUB_DIR/npm-calls" \
    || fail "not installed with npm ci --ignore-scripts: $(cat "$STUB_DIR/npm-calls" 2>/dev/null)"
  [[ "$b" == *" --stdio tabularis --mcp 2>/dev/null "* ]] || fail "stdio command: $b"
  [[ "$b" == *" --stateful --host 127.0.0.1 --port $TAB_PORT --apiKeyFile $key --logLevel none" ]] || fail "options: $b"
  [[ "$b" == *" --setenv=PATH=$T/bin:$T/bin:"* ]] || fail "PATH: $b"
  [[ "$b" == *" --property=StartLimitIntervalSec=60 --property=StartLimitBurst=3 "* ]] || fail "no start limit: $b"
  # The relay on the host network, nginx on ab-internal only.
  run_line ab-mcp-tabularis-relay | grep -q -- "--network host .*TCP:127.0.0.1:$TAB_PORT\$" || fail "relay: $(run_line ab-mcp-tabularis-relay)"
  local n; n="$(run_line ab-mcp-tabularis)"
  [[ "$n" == *"--network ab-internal "* && "$n" != *ab-egress* ]] || fail "nginx networks: $n"
  [[ "$n" == *"tabularis_bridge_key,type=env,target=TABULARIS_BRIDGE_KEY"* ]] || fail "nginx lacks the key"
  session_args | grep -qx 'tabularis_mcp_caller,type=env,target=AB_MCP_TOKEN_TABULARIS' || fail "caller token not passed"
  assert_file_has "$(cache mcp-claude.json)" '"tabularis": \{ "type": "http", "url": "http://ab-mcp-tabularis:8080/mcp"'
  # Nothing changed: nothing restarted, nothing installed again.
  : > "$STUB_DIR/npm-calls"
  ab_run AB_TABULARIS_WAIT=0 --
  bridge_line >/dev/null && fail "bridge restarted without a change"
  [[ -s "$STUB_DIR/npm-calls" ]] && fail "installed again without a change"
  run_line ab-mcp-tabularis && fail "nginx recreated without a change"
  assert_no_out "created the tabularis bridge key"
  return 0
}

# The defaults in module.toml: the command tabularis and the port 47821.
# If a program listens on 47821, the start refuses that port by its number.
test_tabularis_defaults() {
  tab_setup "${FUNCNAME[0]}"
  sed -i '/^TABULARIS_PORT =/d' "$CFG/config.toml"
  if port_in_use 47821; then
    ab_run AB_TABULARIS_WAIT=0 --
    assert_out "TABULARIS_PORT 47821 on 127.0.0.1 is in use by another program"
    skip "port 47821 is in use, so the test does not start with the default port"
    return 0
  fi
  ab_run AB_TABULARIS_WAIT=0 --
  assert_rc 0
  [[ "$(bridge_line)" == *" --stdio tabularis --mcp 2>/dev/null "*" --port 47821 "* ]] || fail "defaults: $(bridge_line)"
}

# A new lock file (or new overrides): a new install, the bridge restarted
# on it. Installs unused for 30 days go; recent ones stay, another agentbox
# copy may use them. A failed install stops the start. Leftovers of
# interrupted installs go, a half install is replaced.
test_tabularis_bridge_install() {
  tab_setup "${FUNCNAME[0]}"
  local base; base="$(cache tabularis)"
  ab_run AB_TABULARIS_WAIT=0 --
  local old; old="$(ls -d "$base"/bridge-*)"
  sed -i 's/"private": true/"private": true /' "$AB/mcp/tabularis/bridge/package.json"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_rc 0
  local new; new="$base/bridge-$(bridge_hash)"
  bridge_line | grep -qF -- "$new/node_modules" || fail "bridge not restarted on the new install: $(bridge_line)"
  [[ -e "$old" ]] || fail "a recent install removed"
  touch -d '40 days ago' "$old" "$new"
  ab_run AB_TABULARIS_WAIT=0 --
  [[ -e "$old" ]] && fail "an install unused for 40 days kept"
  [[ -e "$new" ]] || fail "the install in use removed"
  # npm ci fails: the session starts without tabularis and says why.
  echo " " >> "$AB/mcp/tabularis/bridge/package-lock.json"
  ab_run AB_TABULARIS_WAIT=0 STUB_NPM_FAIL=1 --
  assert_skipped tabularis
  assert_out "could not install the tabularis bridge: npm ci failed"
  ls -d "$base"/.install.* 2>/dev/null && fail "failed install left"
  # A leftover older than an hour goes; a half install is replaced.
  mkdir -p "$base/.install.old"; touch -d '2 hours ago' "$base/.install.old"
  local half; half="$base/bridge-$(bridge_hash)"
  mkdir -p "$half/node_modules/express"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_rc 0
  [[ -e "$base/.install.old" ]] && fail "old leftover kept"
  [[ -x "$half/node_modules/.bin/supergateway" ]] || fail "half install not replaced"
  [[ -e "$half/node_modules/express" ]] && fail "half install's files kept"
  return 0
}

# A copy of the module in mcp.local/ names the lock file of the copy.
test_tabularis_local_copy() {
  tab_setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/mcp.local"
  cp -R "$AB/mcp/tabularis" "$CFG/mcp.local/tabularis"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_rc 0
  assert_out "installing the tabularis bridge \\(supergateway, from $CFG/mcp.local/tabularis/bridge/package-lock.json\\)"
}

test_tabularis_bridge_files_missing() {
  tab_setup "${FUNCNAME[0]}"
  rm "$AB/mcp/tabularis/bridge/package-lock.json"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_skipped tabularis
  assert_out "lacks bridge/package.json or bridge/package-lock.json"
}

test_tabularis_changes_restart() {
  tab_setup "${FUNCNAME[0]}"
  ab_run AB_TABULARIS_WAIT=0 --
  # Another port: the bridge and the relay follow, nginx stays.
  tab_port "$TAB_PORT2"
  ab_run AB_TABULARIS_WAIT=0 --
  bridge_line | grep -q -- "--port $TAB_PORT2 " || fail "bridge not restarted for the port"
  run_line ab-mcp-tabularis-relay | grep -q "TCP:127.0.0.1:$TAB_PORT2\$" || fail "relay not recreated"
  run_line ab-mcp-tabularis && fail "nginx recreated for the port"
  # The key file gone (cache cleaned): a new key for both sides.
  local old; old="$(cat "$STUB_DIR/secret-tabularis_bridge_key")"
  rm "$(cache tabularis/bridge.key)"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_out "created the tabularis bridge key"
  [[ "$(cat "$STUB_DIR/secret-tabularis_bridge_key")" != "$old" ]] || fail "secret not replaced"
  bridge_line >/dev/null || fail "bridge not restarted for the new key"
  run_line ab-mcp-tabularis >/dev/null || fail "nginx not recreated for the new key"
  # AB_RESTART restarts the bridge too.
  ab_run AB_TABULARIS_WAIT=0 AB_RESTART=1 --
  bridge_line >/dev/null || fail "bridge not restarted with AB_RESTART"
}

test_tabularis_disabled_stops_bridge() {
  tab_setup "${FUNCNAME[0]}"
  ab_run AB_TABULARIS_WAIT=0 --
  echo "agentbox-mine.service my own service" >> "$STUB_DIR/units"
  : > "$CFG/config.toml"
  ab_run --
  assert_rc 0
  assert_out "stopped agentbox-mcp-tabularis.service, no longer enabled"
  assert_eq "$(awk '{ print $1 }' "$STUB_DIR/units")" "agentbox-mine.service" "units left"
  assert_eq "$(started)" "ab-egress" "sidecars"
}

# A parallel start that took the unit name first is fine; a real failure
# stops the start. A host service that will not stop does not.
test_tabularis_host_unit_failures() {
  tab_setup "${FUNCNAME[0]}"
  ab_run AB_TABULARIS_WAIT=0 STUB_RUN_RACE=1 --
  assert_rc 0
  : > "$STUB_DIR/units"
  ab_run AB_TABULARIS_WAIT=0 STUB_RUN_FAIL=1 --
  assert_skipped tabularis
  assert_out "could not start the host service agentbox-mcp-tabularis"
  ab_run AB_TABULARIS_WAIT=0 --
  : > "$CFG/config.toml"
  ab_run STUB_STOP_FAIL=1 --
  assert_rc 0
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "session did not start"
}

# A bridge that died is not waited for.
test_tabularis_dead_bridge_not_waited_for() {
  tab_setup "${FUNCNAME[0]}"
  local t0=$SECONDS
  ab_run AB_TABULARIS_WAIT=120 STUB_RUN_DIES=1 --
  assert_rc 0
  (( SECONDS - t0 < 60 )) || fail "waited $((SECONDS - t0)) s for a dead bridge"
  assert_out "the tabularis bridge does not answer"
}

# A key file that is there but empty, with a mode others can read: made anew
# with mode 600.
test_tabularis_key_file_mode() {
  tab_setup "${FUNCNAME[0]}"
  mkdir -p "$(cache tabularis)"
  : > "$(cache tabularis/bridge.key)"
  chmod 644 "$(cache tabularis/bridge.key)"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_rc 0
  [[ -s "$(cache tabularis/bridge.key)" ]] || fail "key not written"
  assert_eq "$(stat -c %a "$(cache tabularis/bridge.key)")" 600 "key file mode"
  # The secret is written only when needed: not on every start, again when
  # it is missing, and from the file with AB_RESTART=1.
  ab_run AB_TABULARIS_WAIT=0 --
  grep -q '^podman secret create .*tabularis_bridge_key' "$STUB_DIR/calls" && fail "secret rewritten without a reason"
  grep -vx tabularis_bridge_key "$STUB_DIR/secrets" > "$STUB_DIR/s"; mv "$STUB_DIR/s" "$STUB_DIR/secrets"
  ab_run AB_TABULARIS_WAIT=0 --
  grep -qx tabularis_bridge_key "$STUB_DIR/secrets" || fail "missing secret not written again"
  echo other > "$STUB_DIR/secret-tabularis_bridge_key"
  ab_run AB_TABULARIS_WAIT=0 AB_RESTART=1 --
  assert_eq "$(cat "$STUB_DIR/secret-tabularis_bridge_key")" "$(cat "$(cache tabularis/bridge.key)")" "secret after AB_RESTART=1"
}

# Another program on the port: no bridge, no sidecars, an error.
test_tabularis_port_taken() {
  [[ -n "$TEST_PYTHON" ]] || { skip "no Python 3.11 or newer to hold a port"; return 0; }
  tab_setup "${FUNCNAME[0]}"
  local port pid
  port="$(free_port)"
  hold_port "$port" || fail "no listener on port $port: $(cat "$T/hold.$port")"
  pid="$HOLD_PID"
  tab_port "$port"
  # Running from an earlier start, for open sessions.
  printf '%s\n' "ab-mcp-tabularis x" "ab-mcp-tabularis-relay y" >> "$STUB_DIR/running"
  ab_run AB_TABULARIS_WAIT=0 --
  kill "$pid" 2>/dev/null
  assert_skipped tabularis
  assert_out "TABULARIS_PORT $port on 127.0.0.1 is in use by another program"
  grep -q '^systemd-run' "$STUB_DIR/calls" && fail "bridge started on a taken port"
  grep -qx 'podman rm -f -v ab-mcp-tabularis-relay' "$STUB_DIR/calls" || fail "relay left sending to the other program"
  assert_eq "$(started)" "ab-egress" "sidecars"
}

test_tabularis_errors() {
  tab_setup "${FUNCNAME[0]}"
  config 'TABULARIS_CMD=tabularis $(touch x)'
  ab_run AB_TABULARIS_WAIT=0 --
  assert_skipped tabularis
  assert_out "TABULARIS_CMD may hold only"
  local p
  # The port check of module.toml refuses what is not a port. mcp_check
  # refuses a port below 1024.
  : > "$CFG/config.toml"; config "AB_MCP=tabularis" "TABULARIS_PORT=80"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_skipped tabularis
  assert_out "TABULARIS_PORT must be 1024 or more, got '80'"
  for p in 08080 70000; do
    : > "$CFG/config.toml"; config "AB_MCP=tabularis" "TABULARIS_PORT=$p"
    ab_run AB_TABULARIS_WAIT=0 --
    assert_skipped tabularis
    assert_out "left out of this session: $CFG/config.toml:2: TABULARIS_PORT: not a port: .* \\(port\\)$"
  done
  : > "$CFG/config.toml"; config "AB_MCP=tabularis" "TABULARIS_CMD=./bin/tabularis"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_skipped tabularis
  assert_out "give the command by name or as an absolute path, got './bin/tabularis'"
  : > "$CFG/config.toml"; config "AB_MCP=tabularis" "TABULARIS_CMD= tabularis"
  ab_run AB_TABULARIS_WAIT=0 TABULARIS_CMD=" tabularis" --
  assert_skipped tabularis
  assert_out "starts with the command"
  : > "$CFG/config.toml"; config "AB_MCP=tabularis" "TABULARIS_CMD=no-such-tabularis"
  ab_run AB_TABULARIS_WAIT=0 --
  assert_skipped tabularis
  assert_out "'no-such-tabularis' not found"
  grep -q '^systemd-run' "$STUB_DIR/calls" && fail "bridge started despite the error"
  return 0
}

# --- golden starts of the 8 shared modules (v0.2.1) -------------------------
# Each test starts one shared module with fixed settings, and compares the
# result with tests/golden/<module>. The golden file holds the MCP JSON for
# Claude and for pi, the egress hosts, the stub calls of the module and its
# session arguments (each part sorted), and each file that its sidecars mount
# (as it is). golden_dump replaces the values that change from run to run.
# If a change of a module changes its start on purpose, do these steps:
#   1. Write the golden files again: GOLDEN_UPDATE=1 bash tests/run.sh golden
#      (all 8: each start also holds context7).
#   2. Read the diff of tests/golden/<module>.
#   3. Name each change in the ticket.
#   4. Commit the golden file with the change.

# golden_setup <test name>: setup with no egress groups. With the agent pi
# (golden_check), the egress hosts are only those of the modules.
golden_setup() {
  setup "$1"
  config "AB_EGRESS="
}

# golden_check <module>: a start, then its dump against tests/golden/<module>.
golden_check() {
  local want="$ROOT/tests/golden/$1" got="$T/golden"
  ab_run AB_AGENT=pi AB_TABULARIS_WAIT=0 --
  assert_rc 0
  assert_json "$(cache mcp-claude.json)"
  assert_json "$(cache mcp-pi.json)"
  golden_dump "$1" > "$got"
  # A template that the harness could not copy (SELinux label, see setup)
  # is a placeholder: say so, and never write it into a golden file.
  if grep -qx '# placeholder' "$got"; then
    fail "a mounted file is a placeholder of the test harness: tests/golden/$1 not compared"
    return 0
  fi
  if [[ "${GOLDEN_UPDATE:-}" == 1 && "$RC" == 0 ]]; then
    cp "$got" "$want"
  elif ! diff -u "$want" "$got" > "$T/golden.diff"; then
    fail "the start differs from tests/golden/$1 (-golden, +start):"$'\n'"$(sed 's/^/      | /' "$T/golden.diff")"
  fi
}

# golden_dump <module>: what the last start gave, with the values that
# change from run to run replaced.
golden_dump() {
  local f T_RE
  # $T as a sed pattern: its . and other special characters escaped.
  T_RE="$(printf '%s' "$T" | sed 's/[][\\.*^$|/]/\\&/g')"
  {
    for f in mcp-claude.json mcp-pi.json squid-allow.conf; do
      echo "== $f"
      grep -v '^#' "$(cache "$f")" | sed 's/,$//' | LC_ALL=C sort
    done
    # The calls that name the module. A program text in one argument puts
    # more lines in the calls file: the filter drops them, but keeps the
    # "<server> <url>" lines of AB_MCP_MANAGED. The session line holds the
    # caller tokens (target=AB_MCP_TOKEN_*): the next part shows it.
    echo "== calls"
    # The home volume prep of the session holds AB_MCP_MANAGED: keep only
    # its "<server> <url>" lines, as for the other modules.
    grep -E '^(podman|systemd-run|systemctl) |^[a-z0-9-]+ https?://[^ ]+$' "$STUB_DIR/calls" \
      | sed -e 's/^podman run .* -e AB_MCP_MANAGED=//' -e "s|$T_RE|<T>|g" -e 's/ -c """.*/ -c <program>/' | grep -F -- "$1" \
      | grep -v 'target=AB_MCP_TOKEN_' | LC_ALL=C sort
    echo "== session"
    session_args | grep -E 'AB_MCP_TOKEN_|^NO_PROXY=' | LC_ALL=C sort
    # Each file that a sidecar of a module mounts: a replaced
    # agentbox.config hash must not hide a change of its content.
    while IFS= read -r f; do
      [[ -f "$f" ]] || continue
      echo "== $f"
      cat "$f"
    done < <(grep '^podman run -d --replace --name ab-mcp-' "$STUB_DIR/calls" | grep -oE ' -v /[^:]+' | cut -c5- | LC_ALL=C sort -u)
  } | # agentbox.build: the bb4 image hash changes with each update of its package-lock.json.
    sed -E -e "s|$T_RE|<T>|g" -e 's/(agentbox\.(config|bridge|build)=)[0-9a-f]+/\1<hash>/g' \
        -e 's/\[[0-9a-f]{16}\]/[<hash>]/; s/bridge-[0-9a-f]{16}/bridge-<hash>/; s/--setenv=PATH=[^ ]*/--setenv=PATH=<PATH>/' \
        ${TAB_PORT:+-e "s/\\b$TAB_PORT\\b/<port>/g"}
}

test_golden_context7() {
  golden_setup "${FUNCNAME[0]}"
  golden_check context7
}

test_golden_grafana() {
  golden_setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://grafana.example.internal//"
  secrets grafana_sa
  golden_check grafana
}

test_golden_graylog() {
  golden_setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog" "GRAYLOG_URL=https://graylog.example.internal/graylog/api//"
  secrets graylog_basic
  golden_check graylog
}

test_golden_woodpecker() {
  golden_setup "${FUNCNAME[0]}"
  printf '%s\n' "-----BEGIN CERTIFICATE-----" "golden" "-----END CERTIFICATE-----" > "$T/ca.pem"
  config "AB_MCP=woodpecker" "WOODPECKER_URL=https://ci.example.internal/api" "WOODPECKER_CA=$T/ca.pem"
  secrets woodpecker_token
  golden_check woodpecker
}

test_golden_bb4() {
  golden_setup "${FUNCNAME[0]}"
  config "AB_MCP=bb4" "BB4_URL=http://browser.example.internal:5101/" "BB4_USER=octo-cat" "BB4_DEVTOOLS_PORT=6100"
  golden_check bb4
}

test_golden_github() {
  golden_setup "${FUNCNAME[0]}"
  config "AB_MCP=github" 'GH_OWNERS = ["MyOrg", "other-org"]' "GH_TOOLSETS=repos,issues"
  secrets github_pat github_pat_myorg github_pat_other-org
  golden_check github
}

test_golden_dbhub() {
  # The stub runs config.py with the python3 of the host (tomllib: 3.11+).
  python3 -c 'import tomllib' 2>/dev/null || { skip "python3 has no tomllib (needs Python 3.11 or newer)"; return 0; }
  golden_setup "${FUNCNAME[0]}"
  config "AB_MCP=dbhub"
  printf '%s\n' '[[sources]]' 'id = "billing"' 'dsn = "postgres://ro:secret@db.example.internal:5432/billing"' > "$CFG/dbhub.toml"
  chmod 600 "$CFG/dbhub.toml"
  golden_check dbhub
}

test_golden_tabularis() {
  tab_setup "${FUNCNAME[0]}"
  config "AB_EGRESS=" "TABULARIS_CMD=$T/bin/tabularis --flag"
  golden_check tabularis
}

test_skill_sources_same_repository() {
  ss_setup "${FUNCNAME[0]}"
  src_conf skills.d a "url = '$SRC'" "only = ['tdd']"
  src_conf skills.d b "url = '$SRC'" "only = ['review']"
  config "AB_SKILLS=a b"
  ab_run --
  assert_rc 2
  assert_out "sources 'a' and 'b' both use"
}

test_sync_refuses_symlinks() {
  ss_setup "${FUNCNAME[0]}"
  echo "HOST-SECRET" > "$T/secret.txt"
  ln -s ../../../../secret.txt "$SRC/eng/tdd/notes.md"
  git -C "$SRC" add -A
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m link
  ss_run
  assert_rc 1
  assert_out "skill 'tdd' in .* contains symlinks"
  grep -rqs HOST-SECRET "$CFG/skills" && fail "a host file reached the skills"
  if [[ -e "$CFG/skills/acme-tdd" ]]; then fail "skill installed anyway"; fi
}

test_updates_image_references() {
  cu_setup "${FUNCNAME[0]}"
  printf '%s\n' "ab-mcp-a ghcr.io/org/mcp" "ab-mcp-b localhost:5000/team/mcp:v2" \
    "ab-mcp-c nginx" "ab-mcp-d ghcr.io/org/pinned@sha256:abc" > "$STUB_DIR/running"
  cu_run
  grep -qx 'https://ghcr.io/v2/org/mcp/manifests/latest' "$T/urls" || fail "untagged: $(cat "$T/urls")"
  grep -qx 'https://localhost:5000/v2/team/mcp/manifests/v2' "$T/urls" || fail "registry port: $(cat "$T/urls")"
  grep -qx 'https://registry-1.docker.io/v2/library/nginx/manifests/latest' "$T/urls" || fail "short name: $(cat "$T/urls")"
  grep -q pinned "$T/urls" && fail "a digest reference was checked"
  assert_no_out "could not check ghcr.io/org/pinned"
}

# --- git-guard: real git, real attacks ---------------------------------------

# A repository at $R, recorded as mounted; $T/gbin/git is the wrapper.
# MARK is the file an attack's command would create.
gg_setup() {
  setup "$1"
  mkdir -p "$T/gbin"
  cp "$ROOT/git-guard" "$T/gbin/git"
  chmod +x "$T/gbin/git"
  R="$T/proj"
  git init -q -b main "$R"
  git -C "$R" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  echo "$R" > "$CFG/mounted-repos"
  MARK="$T/pwned"
}
# gg <dir> <git args...>: the wrapper, from <dir>.
gg() {
  local d="$1"; shift
  (cd "$d" && env HOME="$T/home" PATH="$T/gbin:$PATH" git "$@") > "$T/out" 2>&1
  RC=$?
}
# bare_git <dir> <git args...>: the real git, as without the wrapper.
bare_git() {
  local d="$1"; shift
  (cd "$d" && env HOME="$T/home" git "$@") > "$T/out.bare" 2>&1
}
# A directory with the agent's config: core.fsmonitor creates MARK.
evil_common_dir() {  # <dir>
  mkdir -p "$1"
  cp -R "$R/.git/objects" "$R/.git/refs" "$R/.git/HEAD" "$1/"
  printf '[core]\n\trepositoryformatversion = 0\n\tfsmonitor = "touch %s; false"\n' "$MARK" > "$1/config"
}

test_guard_clean_and_unlisted_repos_pass() {
  gg_setup "${FUNCNAME[0]}"
  gg "$R" status --short
  assert_rc 0
  git init -q "$T/other"
  gg "$T/other" status --short
  assert_rc 0
  gg "$T" --version
  assert_rc 0
}

# Two copies in PATH (one installed, one in a test or an older place): each
# skips the other instead of calling it forever.
test_guard_two_copies_in_path() {
  gg_setup "${FUNCNAME[0]}"
  mkdir -p "$T/gbin2"
  cp "$ROOT/git-guard" "$T/gbin2/git"
  chmod +x "$T/gbin2/git"
  (cd "$R" && env HOME="$T/home" PATH="$T/gbin:$T/gbin2:$PATH" timeout 20 git status --short) > "$T/out" 2>&1
  RC=$?
  assert_rc 0
  evil_common_dir "$R/evil"
  echo ../evil > "$R/.git/commondir"
  (cd "$R" && env HOME="$T/home" PATH="$T/gbin:$T/gbin2:$PATH" timeout 20 git status --short) > "$T/out" 2>&1
  RC=$?
  assert_rc 1
  assert_out "commondir exists"
  assert_out "this check is the wrapper $T/gbin/git"
}

test_guard_stops_commondir() {
  gg_setup "${FUNCNAME[0]}"
  evil_common_dir "$R/evil"
  echo ../evil > "$R/.git/commondir"
  bare_git "$R" status --short
  [[ -e "$MARK" ]] || fail "control: the attack did not work on plain git"
  rm -f "$MARK"
  gg "$R" status --short
  assert_rc 1
  assert_out "commondir exists"
  [[ -e "$MARK" ]] && fail "the agent's command ran"
  # The same through -C, from outside the repository.
  gg "$T" -C proj status --short
  assert_rc 1
  if [[ -e "$MARK" ]]; then fail "the agent's command ran (-C)"; fi
}

test_guard_worktrees() {
  gg_setup "${FUNCNAME[0]}"
  git -C "$R" worktree add -q "$R/.claude/worktrees/a" 2>/dev/null
  gg "$R/.claude/worktrees/a" status --short
  assert_rc 0
  # The agent builds a fake repository inside the tree and points the
  # worktree's .git file at it.
  git init -q -b main "$R/fake"
  git -C "$R/fake" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x
  git -C "$R/fake" worktree add -q "$T/fake-wt" 2>/dev/null
  printf '[core]\n\trepositoryformatversion = 0\n\tfsmonitor = "touch %s; false"\n' "$MARK" >> "$R/fake/.git/config"
  cp "$T/fake-wt/.git" "$R/.claude/worktrees/a/.git"
  bare_git "$R/.claude/worktrees/a" status --short
  [[ -e "$MARK" ]] || fail "control: the attack did not work on plain git"
  rm -f "$MARK"
  gg "$R/.claude/worktrees/a" status --short
  assert_rc 1
  assert_out "instead of $R/.git"
  if [[ -e "$MARK" ]]; then fail "the agent's command ran"; fi
}

test_guard_rebase_exec_lines() {
  gg_setup "${FUNCNAME[0]}"
  mkdir -p "$R/.git/rebase-merge"
  printf 'pick 0000000 x\nexec touch %s\n' "$MARK" > "$R/.git/rebase-merge/git-rebase-todo"
  gg "$R" rebase --continue
  assert_rc 1
  assert_out "exec lines"
  if [[ -e "$MARK" ]]; then fail "the exec line ran"; fi
}

test_guard_submodule_passes() {
  gg_setup "${FUNCNAME[0]}"
  git init -q -b main "$T/lib"
  git -C "$T/lib" -c user.name=t -c user.email=t@t commit -q --allow-empty -m lib
  git -C "$R" -c protocol.file.allow=always submodule add -q "$T/lib" sub 2>/dev/null
  gg "$R/sub" status --short
  assert_rc 0
}

test_guard_repo_appearing_in_plain_dir() {
  gg_setup "${FUNCNAME[0]}"
  mkdir -p "$T/plain"
  printf '%s\t%s\n' "$T/plain" none >> "$CFG/mounted-repos"
  gg "$T/plain" --version
  assert_rc 0
  # The agent makes the mounted directory a repository with its own config.
  git init -q "$T/plain"
  printf '[core]\n\tfsmonitor = "touch %s; false"\n' "$MARK" >> "$T/plain/.git/config"
  bare_git "$T/plain" status --short
  [[ -e "$MARK" ]] || fail "control: the attack did not work on plain git"
  rm -f "$MARK"
  gg "$T/plain" status --short
  assert_rc 1
  assert_out "had none when it was mounted"
  if [[ -e "$MARK" ]]; then fail "the agent's command ran"; fi
}

test_guard_subdirectory_of_repo() {
  gg_setup "${FUNCNAME[0]}"
  mkdir -p "$R/sub"
  # Only the subdirectory was mounted.
  printf '%s\t%s\n' "$R/sub" "$R/.git" > "$CFG/mounted-repos"
  gg "$R/sub" status --short
  assert_rc 0
  git init -q "$R/sub"
  printf '[core]\n\tfsmonitor = "touch %s; false"\n' "$MARK" >> "$R/sub/.git/config"
  gg "$R/sub" status --short
  assert_rc 1
  if [[ -e "$MARK" ]]; then fail "the agent's command ran"; fi
}

test_guard_worktree_config() {
  gg_setup "${FUNCNAME[0]}"
  git -C "$R" sparse-checkout init --cone >/dev/null 2>&1
  [[ "$(git -C "$R" config --get extensions.worktreeConfig)" == true ]] || fail "setup: sparse-checkout did not enable worktreeConfig"
  gg "$R" status --short
  assert_rc 0
  printf '[core]\n\tfsmonitor = "touch %s; false"\n' "$MARK" >> "$R/.git/config.worktree"
  bare_git "$R" status --short
  [[ -e "$MARK" ]] || fail "control: the attack did not work on plain git"
  rm -f "$MARK"
  gg "$R" status --short
  assert_rc 1
  assert_out "sets core.fsmonitor; only sparse-checkout settings"
  if [[ -e "$MARK" ]]; then fail "the agent's command ran"; fi
}

test_session_records_git_dir_by_kind() {
  setup "${FUNCNAME[0]}"
  local main="$T/main" k
  git init -q -b main "$main"
  git -C "$main" -c user.name=t -c user.email=t@t commit -q --allow-empty -m i
  git -C "$main" worktree add -q "$T/wt" 2>/dev/null
  mkdir -p "$main/sub" "$T/plain"
  for k in "$REPO" "$T/wt" "$main/sub" "$T/plain"; do
    REPO="$k"; ab_run --
    assert_rc 0
  done
  REPO="$T/repo"; ab_run --
  local list="$CFG/mounted-repos"
  assert_file_has "$list" "^$T/repo	$T/repo/.git\$"
  assert_file_has "$list" "^$T/wt	$main/.git\$"
  assert_file_has "$list" "^$main/sub	$main/.git\$"
  assert_file_has "$list" "^$T/plain	none\$"
  assert_eq "$(grep -c "^$T/repo	" "$list")" 1 "recorded once"
}

test_session_protects_git_dir() {
  setup "${FUNCNAME[0]}"
  ab_run --
  assert_rc 0
  local args; args="$(session_args)"
  grep -qx -- "$REPO/.git:/work/repo/.git:z" <<<"$args" || fail ".git not a mount of its own"
  grep -qx -- "$REPO/.git/modules:/work/repo/.git/modules:ro,z" <<<"$args" || fail "modules not read-only"
  assert_file_has "$CFG/mounted-repos" "^$REPO	$REPO/.git\$"
  assert_out "git on this host is not git-guard"
  ab_run --
  assert_eq "$(grep -c . "$CFG/mounted-repos")" 1 "repo recorded once"
}

# The start records the repository before it checks the modules: a start
# that stops at the check of AB_MCP has the record.
test_session_records_repo_before_module_check() {
  setup "${FUNCNAME[0]}"
  config 'AB_MCP = ["bad!"]'
  ab_run --
  assert_rc 2
  assert_out "invalid module name 'bad!'"
  assert_file_has "$CFG/mounted-repos" "^$REPO	$REPO/.git\$"
}

# A list that the start cannot read stays as it is, and the start stops:
# a write would lose the other lines.
test_session_records_unreadable_list() {
  setup "${FUNCNAME[0]}"
  local list="$CFG/mounted-repos"
  printf '%s\t%s\n' "$T/other" none > "$list"
  chmod 000 "$list"
  if cat "$list" >/dev/null 2>&1; then chmod 600 "$list"; skip "root reads a file with mode 000"; return 0; fi
  ab_run --
  chmod 600 "$list"
  assert_rc 1
  assert_out "cannot record $REPO in $list"
  assert_eq "$(cat "$list")" "$T/other	none" "the list"
  assert_eq "$(find "$CFG" -maxdepth 1 -name 'mounted-repos.*' ! -name '*.lock')" "" "temporary files"
  if grep -q '^podman run --rm -i' "$STUB_DIR/calls"; then fail "the session started"; fi
}

# A start that refuses the repository does not record it.
test_session_records_no_refused_repo() {
  setup "${FUNCNAME[0]}"
  REPO="$CFG"; ab_run --
  assert_rc 2
  assert_out "refusing to mount $CFG"
  [[ ! -e "$CFG/mounted-repos" ]] || fail "the refused repository is in the list: $(cat "$CFG/mounted-repos")"
}

# records_pause_awk: a wrapper awk in $T/bin. For a start with
# TEST_ROLE=a, the awk that reads the list of mounted repositories reads it,
# writes the PID of its caller to $T/paused, and waits for $T/go. Then it
# gives what it read.
records_pause_awk() {
  local real_awk
  real_awk="$(command -v awk)"
  printf '%s\n' '#!/bin/bash' \
    "if [[ \"\${TEST_ROLE:-}\" == a && \"\$*\" == *mounted-repos* ]]; then" \
    "  out=\"\$('$real_awk' \"\$@\")\"; rc=\$?" \
    "  echo \"\$PPID\" > '$T/paused.new'; mv '$T/paused.new' '$T/paused'" \
    "  while [[ ! -e '$T/go' ]]; do sleep 0.1; done" \
    "  [[ -n \"\$out\" ]] && printf '%s\n' \"\$out\"; exit \$rc" \
    "fi" \
    "exec '$real_awk' \"\$@\"" > "$T/bin/awk"
  chmod +x "$T/bin/awk"
}

# records_start <role> <repo>: run.sh for <repo> in the background, with
# TEST_ROLE=<role>. The output goes to $T/out-<role>, the status to
# $T/rc-<role>. Sets REC_PID.
records_start() {
  ( env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 TEST_ROLE="$1" \
      timeout 60 bash "$AB/run.sh" "$2" > "$T/out-$1" 2>&1 < /dev/null
    echo "$?" > "$T/rc-$1" ) &
  REC_PID=$!
}

# records_wait_paused: waits until start A reads the list (records_pause_awk).
records_wait_paused() {
  local i
  for i in $(seq 300); do [[ -e "$T/paused" ]] && break; sleep 0.1; done
  [[ -e "$T/paused" ]] && return 0
  fail "start A did not read the list"$'\n'"$(sed 's/^/      | /' "$T/out-a")"
  return 1
}

# Two starts at the same time both add their repository to the list of
# mounted repositories. Start A reads the list under the lock and waits.
# Then start B comes to the lock, or, with no lock, writes the list. When
# A writes, B reads the list again or loses its line. The bad module name
# stops both starts after the record, before podman: the two starts do not
# share the state of the podman stand-in.
test_session_records_two_starts() {
  setup "${FUNCNAME[0]}"
  local list="$CFG/mounted-repos" r2="$T/repo2" real_flock a b i
  mkdir -p "$r2/.git/hooks"
  touch "$r2/.git/config"
  config 'AB_MCP = ["bad!"]'
  # The list has a line of another directory and an old line of $REPO.
  printf '%s\t%s\n' "$T/other" none "$REPO" none > "$list"
  records_pause_awk
  real_flock="$(command -v flock)"
  printf '%s\n' '#!/bin/bash' \
    "if [[ \"\${TEST_ROLE:-}\" == b && \"\$(readlink \"/proc/\$\$/fd/\${*: -1}\" 2>/dev/null)\" == */mounted-repos.lock ]]; then touch '$T/b-waits'; fi" \
    "exec '$real_flock' \"\$@\"" > "$T/bin/flock"
  chmod +x "$T/bin/flock"
  records_start a "$REPO"; a=$REC_PID
  records_wait_paused || { touch "$T/go"; wait "$a"; return 0; }
  records_start b "$r2"; b=$REC_PID
  for i in $(seq 300); do [[ -e "$T/b-waits" || -e "$T/rc-b" ]] && break; sleep 0.1; done
  [[ -e "$T/b-waits" || -e "$T/rc-b" ]] || fail "start B did not come to the lock"$'\n'"$(sed 's/^/      | /' "$T/out-b")"
  touch "$T/go"
  wait "$a" "$b"
  assert_eq "$(cat "$T/rc-a" 2>/dev/null)" 2 "the status of start A"$'\n'"$(sed 's/^/      | /' "$T/out-a")"
  assert_eq "$(cat "$T/rc-b" 2>/dev/null)" 2 "the status of start B"$'\n'"$(sed 's/^/      | /' "$T/out-b")"
  grep -q "invalid module name 'bad!'" "$T/out-b" || fail "start B did not stop at the module name"$'\n'"$(sed 's/^/      | /' "$T/out-b")"
  assert_eq "$(sort "$list")" "$(printf '%s\t%s\n' "$T/other" none "$REPO" "$REPO/.git" "$r2" "$r2/.git" | sort)" "the list"
}

# A signal while the start holds the lock stops the start. The list stays
# as it was, and the temporary file goes.
test_session_records_signal_leaves_no_temp_file() {
  setup "${FUNCNAME[0]}"
  local list="$CFG/mounted-repos" a
  printf '%s\t%s\n' "$T/other" none > "$list"
  records_pause_awk
  records_start a "$REPO"; a=$REC_PID
  records_wait_paused || { touch "$T/go"; wait "$a"; return 0; }
  [[ -n "$(find "$CFG" -maxdepth 1 -name 'mounted-repos.??????')" ]] || fail "setup: no temporary file while the start holds the lock"
  kill -TERM "$(cat "$T/paused")"
  touch "$T/go"
  wait "$a"
  assert_eq "$(cat "$T/rc-a" 2>/dev/null)" 1 "the status of the start"$'\n'"$(sed 's/^/      | /' "$T/out-a")"
  grep -q "cannot record $REPO in $list" "$T/out-a" || fail "no error about the record"$'\n'"$(sed 's/^/      | /' "$T/out-a")"
  assert_eq "$(cat "$list")" "$T/other	none" "the list"
  assert_eq "$(find "$CFG" -maxdepth 1 -name 'mounted-repos.*' ! -name '*.lock')" "" "temporary files"
}

# The start records the repository before the sync of the modules from git:
# each git command of the sync sees the line of the repository.
test_session_records_repo_before_git_sync() {
  setup "${FUNCNAME[0]}"
  local real_git
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config 'AB_MCP = ["bad!"]'
  real_git="$(command -v git)"
  printf '%s\n' '#!/bin/bash' \
    "if [[ \"\$*\" == *git.test* ]]; then" \
    "  if grep -qs \"^$REPO	\" '$CFG/mounted-repos'; then r=yes; else r=no; fi" \
    "  echo \"\$r \$*\" >> '$T/git-calls'" \
    "fi" \
    "exec '$real_git' \"\$@\"" > "$T/bin/git"
  chmod +x "$T/bin/git"
  ab_run --
  assert_rc 2
  assert_out "invalid module name 'bad!'"
  [[ -s "$T/git-calls" ]] || fail "setup: the sync ran no git command for git.test"$'\n'"$(sed 's/^/      | /' "$T/out")"
  grep -q '^no ' "$T/git-calls" && fail "a git command of the sync ran before the record:"$'\n'"$(sed 's/^/      | /' "$T/git-calls")"
  assert_file_has "$CFG/mounted-repos" "^$REPO	$REPO/.git\$"
}

# --- review 2: smaller fixes ---

test_config_trailing_comments() {
  setup "${FUNCNAME[0]}"
  config 'AB_MCP = ["grafana"] # dashboards' 'GRAFANA_URL = "https://g.example/#frag"  # quoted, then a comment' \
         'AB_EGRESS = ["anthropic", "pypi"]	# tab before the comment'
  secrets grafana_sa
  ab_run --
  assert_rc 0
  assert_no_out "invalid"
  # The url check (v0.2.1) refuses the fragment. A value with no # passes the
  # check. test_setup_edits_config checks that the quoted # stays in the value.
  assert_skipped grafana
  assert_out "grafana' left out of this session: $CFG/config.toml:2: GRAFANA_URL: .* \\(url\\)$"
  assert_file_lacks "$(cache squid-allow.conf)" 'golang'
}

# A list from the environment is a string with spaces or commas, and wins
# over the file. Floats in a list are refused, with a hint.
test_config_lists() {
  setup "${FUNCNAME[0]}"
  config "AB_EGRESS=anthropic"
  ab_run AB_EGRESS="anthropic,pypi go" --
  assert_rc 0
  assert_file_has "$(cache squid-allow.conf)" 'dstdomain pypi.org$'
  assert_file_has "$(cache squid-allow.conf)" 'golang'
  # With no settings file, a list from the environment splits at new
  # lines and carriage returns too.
  mv "$CFG/config.toml" "$CFG/config.saved"
  ab_run AB_EGRESS=$'anthropic\r\npypi' --
  assert_rc 0
  assert_file_has "$(cache squid-allow.conf)" 'dstdomain pypi.org$'
  mv "$CFG/config.saved" "$CFG/config.toml"
  config 'AB_PYTHON_VERSIONS = [3.12, 3.13]'
  ab_run --
  assert_rc 2
  assert_out "config.toml:2: 'AB_PYTHON_VERSIONS': a float is not allowed; use quotes"
}

test_update_every_must_be_a_number() {
  setup "${FUNCNAME[0]}"
  local v
  # In config.toml, the reader refuses a value that is not an integer.
  config "AB_UPDATE_EVERY=6h"
  ab_run --
  assert_rc 2
  assert_out "config.toml:1: 'AB_UPDATE_EVERY' must be an integer"
  : > "$CFG/config.toml"
  for v in "x[\$(touch $T/pwned)]" 6h; do
    ab_run "AB_UPDATE_EVERY=$v" --
    assert_rc 2
    assert_out "AB_UPDATE_EVERY must be a number of seconds"
  done
  [[ -e "$T/pwned" ]] && fail "the expression ran"
  if grep -q '^podman' "$STUB_DIR/calls"; then fail "podman called despite the error"; fi
}

test_updates_every_must_be_a_number() {
  cu_setup "${FUNCNAME[0]}"
  touch "$T/home/.cache/agentbox.updates.checked" 2>/dev/null || { mkdir -p "$T/home/.cache"; touch "$T/home/.cache/agentbox.updates.checked"; }
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_UPDATE_EVERY="x[\$(touch $T/pwned)]" \
      bash "$AB/check-updates.sh" --if-due > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 2
  if [[ -e "$T/pwned" ]]; then fail "the expression ran"; fi
}

test_sync_refuses_odd_skill_names() {
  ss_setup "${FUNCNAME[0]}"
  mkdir -p "$SRC/eng/my skill"
  printf -- '---\nname: x\n---\n' > "$SRC/eng/my skill/SKILL.md"
  git -C "$SRC" add -A
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m odd
  ss_run
  assert_rc 1
  assert_out "the name must be letters, digits"
}

test_updates_read_records_like_run_sh() {
  cu_setup "${FUNCNAME[0]}"
  local old new
  old="$(printf 'a%.0s' {1..40})"; new="$(printf 'b%.0s' {1..40})"
  # A key twice, as after a manual edit: the last one counts, as in run.sh.
  printf '%s\n' "URL=https://github.com/acme/skills" "COMMIT=$old" "COMMIT=$new" \
    "SKILLS_ONLY=" "SKILLS_PREFIX=acme" "SOURCE=acme" "REF=" > "$CFG/skills/.sources/acme__skills"
  echo "$new" > "$T/remote_head"
  cu_run
  assert_no_out "update available: skills"
}

# --- the agentbox command: the launcher, the Go binary, lib/command.sh ---

# fake_run_sh: a run.sh that shows what it got: its process id, the
# arguments, the settings that the command gives, an exported variable,
# stdin, and a line on stderr. It ends with exit status 7.
fake_run_sh() {
  cat > "$AB/run.sh" <<'EOF'
#!/usr/bin/env bash
echo "pid $$"
printf 'arg <%s>\n' "$@"
echo "agent ${AB_AGENT:-none} login ${AB_LOGIN:-none} probe ${PROBE_VAR:-none}"
echo "stdin $(cat)"
echo "on stderr" >&2
exit 7
EOF
  chmod +x "$AB/run.sh"
}

# The command gives each start to run.sh with exec, through the launcher,
# the binary and lib/command.sh: run.sh has the process of the command
# (thus also its signals), the arguments, the environment, stdin, stdout
# and stderr, and its exit status is the status of the command.
test_command_gives_all_to_run_sh() {
  setup "${FUNCNAME[0]}"
  copy_command
  fake_run_sh
  local word agent login pid
  for word in "" pi shell login; do
    case "$word" in
      pi|shell) agent="$word" login=none ;;
      login) agent=none login=1 ;;
      *) agent=none login=none ;;
    esac
    env HOME="$T/home" PATH="$T/bin:$PATH" PROBE_VAR='a  b' \
      "$AB/agentbox" ${word:+"$word"} "$REPO" "x y" "" $'l1\nl2' <<< "in data" > "$T/out" 2> "$T/err" &
    pid=$!
    wait "$pid"
    RC=$?
    assert_rc 7
    assert_eq "$(sed -n 1p "$T/out")" "pid $pid" "the process of '$word' (exec, not a child)"
    assert_eq "$(sed -n '2,6p' "$T/out")" "arg <$REPO>"$'\n'"arg <x y>"$'\n'"arg <>"$'\n'"arg <l1"$'\n'"l2>" "the arguments of '$word'"
    assert_out "^agent $agent login $login probe a  b$"
    assert_out "^stdin in data$"
    assert_eq "$(cat "$T/err")" "on stderr" "stderr of '$word'"
    assert_no_out AGENTBOX_LAUNCHER_SIGIGN
  done
  # The variables of the launcher do not reach bash. Bash gets the path of
  # the binary, not a value from the caller.
  printf '%s\n' '#!/usr/bin/env bash' 'env' > "$AB/run.sh"
  printf '%s\n' 'echo "the run.sh of AB"' >> "$AB/run.sh"
  env HOME="$T/home" PATH="$T/bin:$PATH" AGENTBOX_BINARY=/wrong AGENTBOX_LAUNCHER_ROOT=/wrong "$AB/agentbox" > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  assert_no_out '^AGENTBOX_LAUNCHER_'
  assert_out '^the run.sh of AB$'
  assert_eq "$(grep '^AGENTBOX_BINARY=' "$T/out")" "AGENTBOX_BINARY=$AB/bin/agentbox-linux-amd64" "the binary for bash"
}

# The other commands of today, through the binary, in a copy with the
# VERSION of a clone.
test_command_version_update_rollback_in_a_copy() {
  setup "${FUNCNAME[0]}"
  copy_command
  cp "$ROOT/VERSION" "$AB/"
  ab_cmd "$AB/agentbox" version
  assert_rc 0
  assert_eq "$(cat "$T/out")" dev "version"
  ab_cmd "$AB/agentbox" update --yes
  assert_rc 2
  assert_out "is a clone \\($AB\\), not an installed version"
  # With no file "previous", the rollback stops with status 1. The bash
  # code of v0.6.0 gave no message.
  ab_cmd "$AB/agentbox" rollback
  assert_rc 1
  assert_out "^error: no previous version to go back to$"
  # bash on the launcher, as tests and old notes do it.
  ab_cmd bash "$AB/agentbox" version
  assert_eq "$(cat "$T/out")" dev "version with bash"
}

# A signal to the command reaches run.sh. A signal that the caller ignores
# stays ignored in run.sh, as with no binary between them. The Go runtime
# would catch it, and execve would set it back to the default.
test_command_passes_signals() {
  setup "${FUNCNAME[0]}"
  copy_command
  cat > "$AB/run.sh" <<EOF
#!/usr/bin/env bash
sed -n 's/^SigIgn:[[:space:]]*//p' /proc/\$\$/status
trap 'echo "got TERM"; exit 0' TERM
touch "$T/ready"
while :; do sleep 0.1; done
EOF
  local pid i direct
  # USR2 and QUIT ignored by the caller.
  ( trap '' USR2 QUIT; exec env HOME="$T/home" PATH="$T/bin:$PATH" "$AB/agentbox" ) > "$T/out" 2>&1 < /dev/null &
  pid=$!
  for (( i = 0; i < 200; i++ )); do [[ -e "$T/ready" ]] && break; sleep 0.05; done
  [[ -e "$T/ready" ]] || fail "run.sh did not start"
  kill -TERM "$pid"
  wait "$pid"
  RC=$?
  assert_rc 0
  assert_out "^got TERM$"
  # The same mask as run.sh started directly in the same way.
  rm -f "$T/ready"
  ( trap '' USR2 QUIT; exec bash "$AB/run.sh" ) > "$T/direct" 2>&1 < /dev/null &
  pid=$!
  for (( i = 0; i < 200; i++ )); do [[ -e "$T/ready" ]] && break; sleep 0.05; done
  kill -TERM "$pid"
  wait "$pid"
  direct="$(head -n1 "$T/direct")"
  assert_eq "$(head -n1 "$T/out")" "$direct" "the ignored signals (SigIgn)"
  (( 16#$direct & (1 << 11) )) || fail "USR2 not ignored in the check itself: $direct"
}

# agentbox internal: a dispatcher for the commands that bash calls. An
# unknown command fails with its name and the list of commands.
test_command_internal_dispatcher() {
  setup "${FUNCNAME[0]}"
  copy_command
  ab_cmd "$AB/agentbox" internal nosuch
  assert_rc 2
  assert_out "^agentbox internal: unknown command 'nosuch'; the commands are: binary, convert-old-files, echo, egress-conf, egress-hosts, git-sync, manifest-case, manifest-load, module-apply, module-index, pi-extensions-sources, settings-read, skills-sources, toml-read$"
  assert_out "^To open a directory with the name internal, give it as a path: agentbox \\./internal$"
  ab_cmd "$AB/agentbox" internal
  assert_rc 2
  assert_out "agentbox internal: no command"
  assert_out "give it as a path: agentbox \\./internal$"
  ab_cmd "$AB/agentbox" internal echo a "b c"
  assert_rc 0
  assert_eq "$(tr '\0' '|' < "$T/out")" "a|b c|" "the record stream"
  ab_cmd "$AB/agentbox" internal binary
  assert_rc 0
  assert_eq "$(cat "$T/out")" "$AB/bin/agentbox-linux-amd64" "the path of the binary"
  # The TOML reader: the records of a good file, a failure for a file that
  # it cannot read, and the usage.
  printf '%s\n' 'hosts = ["a.example", "b.example"]' > "$T/g.toml"
  ab_cmd "$AB/agentbox" internal toml-read "$AB/lib/toml-schema/egress-group.toml" egress-group "$T/g.toml"
  assert_rc 0
  assert_eq "$(tr '\0' '|' < "$T/out")" "value|hosts|1|1|a.example b.example|" "the records of the TOML reader"
  ab_cmd "$AB/agentbox" internal toml-read "$AB/lib/toml-schema/egress-group.toml" egress-group "$T/none.toml"
  assert_rc 1
  assert_out "^agentbox internal toml-read: open .*none\\.toml: no such file or directory$"
  ab_cmd "$AB/agentbox" internal toml-read egress-group
  assert_rc 2
  assert_out "usage: toml-read <schema file> <kind> <file>"
}

# internal_records (lib/internal.sh) reads the records of a Go internal
# command in the form of the TOML reader: fields that end with a NUL.
test_command_internal_records() {
  setup "${FUNCNAME[0]}"
  copy_command
  local out
  export AGENTBOX_BINARY="$AB/bin/agentbox-linux-amd64"
  out="$( SCRIPT_DIR="$AB"
    set -euo pipefail
    source "$AB/lib/internal.sh"
    show() { printf '[%s]' "$@"; echo; }
    internal_records 3 show echo value 'a b' $'line 1\nline 2' error "" 'é \ $x'
    echo "end"
  )"
  assert_eq "$out" "[value][a b][line 1"$'\n'"line 2]"$'\n'"[error][][é \\ \$x]"$'\n'"end" "the records"
  # A byte that is not UTF-8, in a UTF-8 locale: the NUL after it still
  # ends the field. The tests of CI run in C.UTF-8.
  if locale -a 2>/dev/null | grep -qix 'c\.utf-\?8'; then
    out="$( SCRIPT_DIR="$AB"
      export LC_ALL=C.UTF-8
      source "$AB/lib/internal.sh"
      show() { printf '[%s]' "$@"; echo; }
      internal_records 2 show echo $'caf\xe9' b $'\xc3' d
    )"
    assert_eq "$out" "[caf"$'\xe9'"][b]"$'\n'"["$'\xc3'"][d]" "bytes that are not UTF-8 in a UTF-8 locale"
  fi
  # The handler keeps the stdin of the caller.
  out="$( SCRIPT_DIR="$AB"
    source "$AB/lib/internal.sh"
    show() { local line; read -r line; echo "$1 $line"; }
    internal_records 1 show echo a b c <<< $'in 1\nin 2\nin 3'
  )"
  assert_eq "$out" "a in 1"$'\n'"b in 2"$'\n'"c in 3" "stdin in the handler"
  # The output ends inside a record.
  out="$( SCRIPT_DIR="$AB"
    source "$AB/lib/internal.sh"
    show() { printf '[%s]' "$@"; echo; }
    internal_records 2 show echo a b c 2>&1
    echo "rc $?"
  )"
  assert_eq "$out" "[a][b]"$'\n'"error: agentbox internal echo: the output ends inside a record (1 of 2 fields)"$'\n'"rc 2" "a part of a record"
  # A failed command: its status, and no record.
  out="$( SCRIPT_DIR="$AB"
    source "$AB/lib/internal.sh"
    show() { echo "record $*"; }
    internal_records 1 show nosuch 2>/dev/null
    echo "rc $?"
  )"
  assert_eq "$out" "rc 2" "a failed command"
  # A failed handler stops the reading, with its status.
  out="$( SCRIPT_DIR="$AB"
    source "$AB/lib/internal.sh"
    show() { echo "record $*"; [[ "$1" != b ]] || return 5; }
    internal_records 1 show echo a b c
    echo "rc $?"
  )"
  assert_eq "$out" "record a"$'\n'"record b"$'\n'"rc 5" "a failed handler"
  # A handler that exits, and a finished read, leave no file.
  mkdir -p "$T/tmp"
  out="$( SCRIPT_DIR="$AB"; export TMPDIR="$T/tmp"
    source "$AB/lib/internal.sh"
    show() { echo "record $*"; }
    internal_records 1 show echo a
    stop() { exit 3; }
    internal_records 1 stop echo b
    echo "not here"
  )"
  assert_eq "$out" "record a" "the exit of a handler"
  assert_eq "$(ls -A "$T/tmp")" "" "files of the records"
  # With no binary from the command (./check-updates.sh started directly):
  # the launcher next to the scripts gives its binary, one time.
  out="$( SCRIPT_DIR="$AB"; unset AGENTBOX_BINARY
    source "$AB/lib/internal.sh"
    show() { echo "record $*"; }
    internal_records 1 show echo a 2>&1
    echo "rc $? binary $AGENTBOX_BINARY"
  )"
  assert_eq "$out" "record a"$'\n'"rc 0 binary $AB/bin/agentbox-linux-amd64" "the binary of the launcher"
  # A clone: the launcher builds its binary outside the scripts, and gives
  # that path. internal_binary uses it, not a bin/ next to the scripts.
  mkdir -p "$T/clone/bin" "$T/built"
  cp "$AB/bin/agentbox-linux-amd64" "$T/built/agentbox-build"
  printf '#!/bin/sh\necho bad\n' > "$T/clone/bin/agentbox-linux-amd64"
  printf '%s\n' '#!/bin/sh' "echo launcher >> '$T/launcher.log'" "exec '$T/built/agentbox-build' \"\$@\"" > "$T/clone/agentbox"
  chmod +x "$T/clone/agentbox" "$T/clone/bin/agentbox-linux-amd64"
  out="$( SCRIPT_DIR="$T/clone"; unset AGENTBOX_BINARY
    source "$AB/lib/internal.sh"
    show() { echo "record $*"; }
    internal_binary
    internal_records 1 show echo a 2>&1
    ( internal_records 1 show echo b 2>&1 )
    echo "rc $? binary $AGENTBOX_BINARY"
  )"
  assert_eq "$out" "record a"$'\n'"record b"$'\n'"rc 0 binary $T/built/agentbox-build" "the binary of a clone"
  assert_eq "$(grep -c launcher "$T/launcher.log")" 1 "runs of the launcher"
  # No launcher either.
  mkdir -p "$T/scripts"
  out="$( SCRIPT_DIR="$T/scripts"; unset AGENTBOX_BINARY
    source "$AB/lib/internal.sh"
    show() { echo "record $*"; }
    internal_records 1 show echo a 2>&1
    echo "rc $?"
  )"
  assert_eq "$out" "error: no agentbox binary (AGENTBOX_BINARY=''); start this through the agentbox command"$'\n'"rc 2" "no binary"
}

# On another system, the launcher stops and names the system.
test_command_other_system() {
  setup "${FUNCNAME[0]}"
  copy_command
  mkdir -p "$T/uname"
  printf '%s\n' '#!/bin/sh' 'case "$1" in -s) echo Darwin ;; -m) echo arm64 ;; esac' > "$T/uname/uname"
  chmod +x "$T/uname/uname"
  # Only uname in PATH: the check comes before the other commands.
  ab_cmd env PATH="$T/uname" "$AB/agentbox" version
  assert_rc 2
  assert_out "^agentbox: error: no build for this system \\(Darwin arm64\\)\\. agentbox runs only on Linux on x86_64 \\(amd64\\)\\.$"
  # A release with no binary.
  rm -f "$AB/bin/agentbox-linux-amd64"
  ab_cmd "$AB/agentbox" version
  assert_rc 2
  assert_out "agentbox-linux-amd64 is missing\\. Install the release again"
}

# clone_copy: a clone in C ($T/clone) with the Go sources, the bash
# scripts, and a run.sh that reads records from the binary.
clone_copy() {
  C="$T/clone"
  mkdir -p "$C"
  cp -R "$ROOT/agentbox" "$ROOT/build.sh" "$ROOT/go.mod" "$ROOT/cmd" "$ROOT/internal" "$ROOT/lib" "$ROOT/VERSION" "$C/"
  cp "$ROOT/go.sum" "$C/"
  cat > "$C/run.sh" <<'EOF'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/internal.sh"
show() { echo "record $1"; }
internal_records 1 show echo from-go
echo "binary $AGENTBOX_BINARY"
EOF
  chmod +x "$C/run.sh"
}

# A clone: at each start, the launcher builds the binary outside the clone
# (in the cache, with owner-only modes), and runs that build. It never
# runs a binary in the clone, also a newer one. With no Go, it stops and
# says what to do.
test_command_clone_builds_the_binary() {
  setup "${FUNCNAME[0]}"
  clone_copy
  local build hash ino bin1 bin2
  hash="$(printf '%s' "$C" | sha256sum)"
  build="$T/home/.cache/agentbox/build/${hash%% *}"
  # A planted binary in the clone, with a time in the future.
  mkdir -p "$C/bin"
  printf '%s\n' '#!/bin/sh' "touch '$T/planted'" > "$C/bin/agentbox-linux-amd64"
  chmod +x "$C/bin/agentbox-linux-amd64"
  touch -d '+1 day' "$C/bin/agentbox-linux-amd64"
  ab_cmd env GOCACHE="$GO_CACHE" "$C/agentbox" version
  assert_rc 0
  assert_eq "$(cat "$T/out")" dev "version"
  [[ -e "$T/planted" ]] && fail "the binary in the clone ran"
  # The build has the sha256 of the binary in its name.
  bin1="$(compgen -G "$build/agentbox-linux-amd64.*")"
  hash="$(sha256sum < "$bin1")"
  assert_eq "$bin1" "$build/agentbox-linux-amd64.${hash%% *}" "the name of the build"
  assert_eq "$(stat -c %a "$build")" 700 "the mode of the build directory"
  assert_eq "$(stat -c %a "$bin1")" 700 "the mode of the binary"
  # Bash finds the bash scripts of the clone and the binary of the build.
  ab_cmd env GOCACHE="$GO_CACHE" "$C/agentbox" .
  assert_rc 0
  assert_eq "$(cat "$T/out")" "record from-go"$'\n'"binary $bin1" "the run.sh of the clone"
  # Each start builds: a new file, with no change of a source.
  ino="$(stat -c %i "$bin1")"
  ab_cmd env GOCACHE="$GO_CACHE" "$C/agentbox" version
  assert_rc 0
  [[ "$(stat -c %i "$bin1")" != "$ino" ]] || fail "no build at the second start"
  [[ -e "$T/planted" ]] && fail "the binary in the clone ran"
  # A change of the Go sources gives a new build under a new name. The
  # build of a running session stays.
  printf '%s\n' 'package main' '' 'func init() { internalCommands["probe"] = internalEcho }' > "$C/cmd/agentbox/probe.go"
  ab_cmd env GOCACHE="$GO_CACHE" "$C/agentbox" .
  assert_rc 0
  bin2="$(sed -n 's/^binary //p' "$T/out")"
  [[ "$bin2" != "$bin1" && -x "$bin2" ]] || fail "no new build: $bin2"
  [[ -x "$bin1" ]] || fail "the build of the running session went"
  # A build that no start used for 7 days goes; the current one stays.
  touch -d '-8 days' "$bin1"
  ab_cmd env GOCACHE="$GO_CACHE" "$C/agentbox" version
  assert_rc 0
  [[ -e "$bin1" ]] && fail "the old build stays"
  [[ -x "$bin2" ]] || fail "the current build went"
  assert_eq "$(ls "$build")" "${bin2##*/}" "the files of the build directory"
  # With no go in PATH.
  local d p=""
  local -a dirs
  IFS=: read -ra dirs <<< "$PATH"
  for d in "${dirs[@]}"; do
    [[ -x "$d/go" ]] || p+="${p:+:}$d"
  done
  if [[ -x "$(PATH="$p" command -v bash)" && -z "$(PATH="$p" command -v go)" ]]; then
    ab_cmd env PATH="$p" "$C/agentbox" version
    assert_rc 2
    assert_out "builds its Go binary at each start, and there is no go command"
    assert_out "Install Go 1\\.[0-9]+ or newer"
    assert_no_out "^dev$"
    [[ -e "$T/planted" ]] && fail "the binary in the clone ran"
  else
    skip "go is in a directory of PATH with bash: no test with no go"
  fi
  return 0
}

# A release never builds: also with Go sources newer than its binary, and
# a build.sh that would fail.
test_command_release_never_builds() {
  setup "${FUNCNAME[0]}"
  copy_command
  echo v1.2.3 > "$AB/VERSION"
  cp "$ROOT/go.mod" "$AB/"
  printf '%s\n' '#!/bin/sh' "touch '$T/built'" 'exit 1' > "$AB/build.sh"
  chmod +x "$AB/build.sh"
  touch -d '+1 day' "$AB/go.mod"
  ab_cmd "$AB/agentbox" version
  assert_rc 0
  assert_eq "$(cat "$T/out")" v1.2.3 "version"
  [[ -e "$T/built" ]] && fail "the release ran build.sh"
  return 0
}

# --- releases: install, update with real SSH signatures, rollback --------

# KEY signs releases; $T/rel holds them; $T/api is a fake GitHub API.
rel_setup() {
  setup "$1"
  KEY="$T/key"
  ssh-keygen -q -t ed25519 -N '' -C test -f "$KEY"
  mkdir -p "$T/rel" "$T/home/.local/bin"
}
# make_release <version> [allowed key]: the current code as a release tree
# $T/rel/agentbox-<version>/, trusting KEY (or the given public key file).
make_release() {
  local v="$1" pubkey="${2:-$KEY.pub}" d="$T/rel/agentbox-$1"
  mkdir -p "$d"
  (cd "$ROOT" && git ls-files -co --exclude-standard -z | xargs -0 cp --parents -t "$d")
  # The binary is not in git: the build of this run, as the release
  # archive has it.
  mkdir -p "$d/bin"
  cp "$BIN" "$d/bin/"
  echo "$v" > "$d/VERSION"
  printf 'test namespaces="agentbox-release" %s\n' "$(cut -d' ' -f1,2 "$pubkey")" > "$d/release/allowed_signers"
  printf '## %s\n\n- changes of %s\n\n' "$v" "$v" > "$d/CHANGELOG.md"
}
# make_bash_release <version> [allowed key]: as make_release, but bash
# runs update and rollback, as in v0.6.0 and older: the files of
# tests/bash-release go into the tree.
make_bash_release() {
  make_release "$@"
  local d="$T/rel/agentbox-$1"
  mv "$d/agentbox" "$d/agentbox.launcher"
  cp "$ROOT/tests/bash-release/agentbox" "$d/agentbox"
  cp "$ROOT/tests/bash-release/lib/release.sh" "$ROOT/tests/bash-release/lib/command.sh" "$d/lib/"
}
# tree_modes <dir>: the type, the mode and the path of each entry, sorted.
tree_modes() { (cd "$1" && find . -printf '%y %m %p\n' | LC_ALL=C sort -k3); }
# pack <version> [key]: archive and signature, and the API naming it latest.
pack() {
  local v="$1" key="${2:-$KEY}"
  tar -czf "$T/rel/agentbox-$v.tar.gz" -C "$T/rel" "agentbox-$v"
  rm -f "$T/rel/agentbox-$v.tar.gz.sig"
  ssh-keygen -q -Y sign -f "$key" -n agentbox-release "$T/rel/agentbox-$v.tar.gz"
  mkdir -p "$T/api/repos/kuza/agentbox/releases"
  printf '{"tag_name": "%s", "assets": [{"browser_download_url": "file://%s"}, {"browser_download_url": "file://%s"}]}\n' \
    "$v" "$T/rel/agentbox-$v.tar.gz" "$T/rel/agentbox-$v.tar.gz.sig" > "$T/api/repos/kuza/agentbox/releases/latest"
}
# ab_cmd <command> <args...>: with HOME in the scratch directory.
ab_cmd() {
  env HOME="$T/home" AB_RELEASE_API="file://$T/api" PATH="$T/home/.local/bin:$T/sysbin:$PATH" "$@" > "$T/out" 2>&1 < /dev/null
  RC=$?
}
current_version() { basename "$(readlink "$T/home/.local/share/agentbox/current")"; }

# archive_repo <version> [notag]: R, a git repository with one commit on
# main. The commit has the files of this clone that git tracks or could
# track, with KEY in release/allowed_signers. The commit has the tag
# <version>, except with notag.
archive_repo() {
  R="$T/repo-$1"
  mkdir -p "$R"
  (cd "$ROOT" && git ls-files -co --exclude-standard -z | xargs -0 cp --parents -t "$R")
  # Not a binary of a clone from an older build.sh.
  rm -rf -- "$R/bin"
  printf 'test namespaces="agentbox-release" %s\n' "$(cut -d' ' -f1,2 "$KEY.pub")" > "$R/release/allowed_signers"
  printf '## %s\n\n- changes of %s\n\n' "$1" "$1" > "$R/CHANGELOG.md"
  git -C "$R" init -q -b main
  git -C "$R" add -A
  git -C "$R" -c user.name=t -c user.email=t@t commit -q -m all
  [[ "${2:-}" == notag ]] || git -C "$R" tag "$1"
}
# build_archive <args...>: release/build-archive.sh of R, with the podman
# stand-in. The stand-in builds the binary with the Go of the host.
build_archive() {
  : > "$STUB_DIR/calls"
  env HOME="$T/home" PATH="$T/bin:$PATH" GOCACHE="$GO_CACHE" bash "$R/release/build-archive.sh" "$@" > "$T/out" 2>&1 < /dev/null
  RC=$?
}

# Two builds of one commit give the same bytes, also with another umask,
# time zone and temporary directory. The archive has the files that older
# versions read, the binary, and a fixed form.
test_release_archive_same_bytes() {
  rel_setup "${FUNCNAME[0]}"
  archive_repo v1.1.0
  local a="$T/a/agentbox-v1.1.0.tar.gz" b="$T/b/agentbox-v1.1.0.tar.gz" list mtime pin
  build_archive v1.1.0 "$a"
  assert_rc 0
  assert_eq "$(tail -n1 "$T/out")" "$(sha256sum < "$a" | cut -d' ' -f1)" "the printed checksum"
  pin="$(sed -n 's/^GO_IMAGE=//p' "$R/release/build-archive.sh")"
  # Check the read-only tree, the Go proxy, the user, the cache and the pinned image.
  local stage call
  stage="$(sed -n 's#^podman run .* -v \([^ ]*\)/tree:/src:ro,Z .*#\1#p' "$STUB_DIR/calls")"
  call="podman run --rm --userns=host --user 0:0 -e GOPROXY=https://proxy.golang.org -e GOCACHE=/tmp/go-build"
  call+=" -v $stage/tree:/src:ro,Z -v $stage/out:/out:Z --entrypoint /src/agentbox-v1.1.0/release/build-archive.sh"
  call+=" $pin --in-container /src/agentbox-v1.1.0 /out $(git -C "$R" log -1 --format=%ct)"
  [[ -n "$stage" ]] || fail "no read-only /src mount in the podman call"
  assert_eq "$(cat "$STUB_DIR/calls")" "$call" "the podman call"
  mkdir -p "$T/tmp2"
  : > "$STUB_DIR/calls"
  # The second build: another umask, time zone, temporary directory and
  # locale, and a git config that converts line ends.
  git -C "$R" config core.autocrlf true
  git -C "$R" config core.eol crlf
  # And a global attributes file that removes a file and converts line ends.
  mkdir -p "$T/home/.config/git"
  printf '%s\n' 'README.md export-ignore' '* text eol=crlf' > "$T/home/.config/git/attributes"
  env HOME="$T/home" PATH="$T/bin:$PATH" GOCACHE="$GO_CACHE" TZ=Pacific/Kiritimati TMPDIR="$T/tmp2" LC_ALL=C.UTF-8 \
    bash -c 'umask 077; exec bash "$@"' _ "$R/release/build-archive.sh" v1.1.0 "$b" > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  cmp -s "$a" "$b" || fail "two builds differ"
  # The form of the entries.
  mtime="$(TZ=UTC date -d "@$(git -C "$R" log -1 --format=%ct)" '+%Y-%m-%d %H:%M')"
  list="$(TZ=UTC tar -tvzf "$a")"
  # Into a variable first: with pipefail, a pipe into head can hide a fail.
  local bad names
  bad="$(grep -vE "^[-d]rw[-x]r-[-x]r-[-x] 0/0 +[0-9]+ $mtime agentbox-v1\\.1\\.0/" <<<"$list" || true)"
  [[ -z "$bad" ]] || fail "entries with another form: $(head -n3 <<<"$bad")"
  # Name order in each directory: the order of the full names when "/"
  # comes before each other character.
  names="$(tar -tzf "$a" | sed 's#/$##')"
  assert_eq "$names" "$(tr '/' '\001' <<<"$names" | LC_ALL=C sort | tr '\001' '/')" "the order of the entries"
  assert_eq "$(sed -n 's/.* \(agentbox-v1\.1\.0\/bin\/.*\)/\1/p' <<<"$list" | paste -sd' ')" \
    "agentbox-v1.1.0/bin/ agentbox-v1.1.0/bin/agentbox-linux-amd64" "bin/"
  grep -qE '^-rwxr-xr-x .* agentbox-v1\.1\.0/bin/agentbox-linux-amd64$' <<<"$list" || fail "the binary is not executable"
  grep -qE '^-rwxr-xr-x .* agentbox-v1\.1\.0/agentbox$' <<<"$list" || fail "the launcher is not executable"
  grep -qE '^-rw-r--r-- .* agentbox-v1\.1\.0/VERSION$' <<<"$list" || fail "VERSION"
  # The tree of git archive: each file that git tracks, and no other.
  assert_eq "$(sed -n 's/^-.* agentbox-v1\.1\.0\///p' <<<"$list" | grep -vx 'bin/agentbox-linux-amd64' | LC_ALL=C sort)" \
    "$(git -C "$R" ls-files | LC_ALL=C sort)" "the files"
  assert_eq "$(tar -xzOf "$a" agentbox-v1.1.0/VERSION)" v1.1.0 "VERSION (export-subst)"
  # The binary of the archive is the build of its tree.
  "$ROOT/build.sh" "$T/ref" > /dev/null 2>&1
  tar -xzOf "$a" agentbox-v1.1.0/bin/agentbox-linux-amd64 | cmp -s - "$T/ref" || fail "the binary is not the build of the tree"
  # gzip: no file name (FLG 0) and no time (MTIME 0).
  assert_eq "$(head -c8 "$a" | od -An -tx1 | tr -d ' \n')" 1f8b080000000000 "the gzip header"
}

# An older bash version updates to the new archive, starts its binary,
# and the binary rolls back.
test_release_archive_update_and_rollback() {
  rel_setup "${FUNCNAME[0]}"
  make_bash_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  assert_rc 0
  archive_repo v1.1.0
  build_archive v1.1.0 "$T/rel/agentbox-v1.1.0.tar.gz"
  assert_rc 0
  ssh-keygen -q -Y sign -f "$KEY" -n agentbox-release "$T/rel/agentbox-v1.1.0.tar.gz"
  mkdir -p "$T/api/repos/kuza/agentbox/releases"
  printf '{"tag_name": "%s", "assets": [{"browser_download_url": "file://%s"}, {"browser_download_url": "file://%s"}]}\n' \
    v1.1.0 "$T/rel/agentbox-v1.1.0.tar.gz" "$T/rel/agentbox-v1.1.0.tar.gz.sig" > "$T/api/repos/kuza/agentbox/releases/latest"
  ab_cmd agentbox update --yes
  assert_rc 0
  assert_out "v1.0.0 -> v1.1.0 \(signature verified\)"
  ab_cmd agentbox version
  assert_rc 0
  assert_eq "$(cat "$T/out")" v1.1.0 "version after the update"
  [[ -x "$T/home/.local/share/agentbox/versions/v1.1.0/bin/agentbox-linux-amd64" ]] || fail "no binary in the installed version"
  ab_cmd agentbox rollback
  assert_rc 0
  assert_out "^agentbox: now v1\\.0\\.0$"
  ab_cmd agentbox version
  assert_eq "$(cat "$T/out")" v1.0.0 "version after the rollback"
}

# transition [env...]: tests/transition.sh of R (the transition job of
# box.yml), with $T/work and REPO. The podman stand-in builds the archive
# and runs the sessions. $T/api is the API with the previous release.
transition() {
  : > "$STUB_DIR/calls"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" GOCACHE="$GO_CACHE" \
    AB_CHECK_UPDATES=0 AB_RELEASE_API="file://$T/api" STUB_SESSION_RC=0 "$@" \
    bash "$R/tests/transition.sh" "$T/work" "$REPO" > "$T/out" 2>&1 < /dev/null
  RC=$?
}

# The transition job: the previous release from the API, the update by its
# code to the archive of HEAD, the rollback, and a start after each step.
# The throwaway key is in the trusted keys of the previous release only
# for the update.
test_release_transition() {
  rel_setup "${FUNCNAME[0]}"
  make_bash_release v1.0.0
  # Each command of the previous release writes the token that it gets.
  printf '%s\n' 'echo "${GH_TOKEN-unset}" >> "$HOME/token.seen"' >> "$T/rel/agentbox-v1.0.0/lib/release.sh"
  pack v1.0.0
  archive_repo v1.0.1 notag
  transition GH_TOKEN=secret-token
  assert_rc 0
  # install.sh, version, update, rollback and the starts of the previous
  # release: none gets the token.
  [[ -s "$T/home/token.seen" ]] || fail "the previous release wrote no token.seen"
  assert_eq "$(sort -u "$T/home/token.seen")" unset "the token in the previous release"
  assert_out "^transition: previous release: v1\\.0\\.0$"
  assert_out "v1\\.0\\.0 -> v1\\.0\\.1 \\(signature verified\\)"
  assert_out "^agentbox: now v1\\.0\\.1$"
  assert_out "^agentbox: now v1\\.0\\.0$"
  # The second rollback of v1.0.0 goes forward to v1.0.1, and v1.0.1 goes
  # back.
  assert_out "transition: roll forward v1\\.0\\.0 -> v1\\.0\\.1 with agentbox rollback of v1\\.0\\.0$"
  assert_eq "$(grep -c '^agentbox: now v1\.0\.1$' "$T/out")" 2 "the switches to v1.0.1"
  assert_out "^transition: passed: install v1\\.0\\.0, update to v1\\.0\\.1, rollback to v1\\.0\\.0, a start after each; rollback by v1\\.0\\.0 to v1\\.0\\.1 and back$"
  # Three sessions: after the install, the update and the rollback.
  assert_eq "$(grep -o 'STUB-SESSION-END' "$T/out" | wc -l)" 3 "the sessions"
  assert_eq "$(current_version)" v1.0.0 "current"
  local d="$T/home/.local/share/agentbox/versions"
  [[ -x "$d/v1.0.1/bin/agentbox-linux-amd64" ]] || fail "no binary in the new version"
  assert_eq "$(tar -xzOf "$T/work/new/agentbox-v1.0.1.tar.gz" agentbox-v1.0.1/VERSION)" v1.0.1 "VERSION of the new archive"
  # The trusted keys of the previous release: the same content and mode.
  cmp -s "$d/v1.0.0/release/allowed_signers" "$T/rel/agentbox-v1.0.0/release/allowed_signers" \
    || fail "the trusted keys of v1.0.0 changed"
  assert_eq "$(stat -c %a "$d/v1.0.0/release/allowed_signers")" 444 "the mode of the trusted keys"
  assert_eq "$(git -C "$R" tag -l)" "" "the tags of R"
  grep -q secret-token "$T/out" "$STUB_DIR/calls" && fail "the token is in the output or a podman call"
  return 0
}

# A missing previous release is a failure, not a skip.
test_release_transition_needs_previous_release() {
  rel_setup "${FUNCNAME[0]}"
  archive_repo v1.0.1 notag
  transition
  assert_rc 1
  assert_out "^transition: error: no previous release: the API gives no latest release of kuza/agentbox$"
  [[ -e "$T/home/.local/bin/agentbox" ]] && fail "agentbox installed"
  # An answer with no archive.
  mkdir -p "$T/api/repos/kuza/agentbox/releases"
  echo '{"tag_name": "v1.0.0", "assets": []}' > "$T/api/repos/kuza/agentbox/releases/latest"
  rm -rf -- "$T/work"
  transition
  assert_rc 1
  assert_out "^transition: error: no previous release: the latest release of kuza/agentbox has no version tag, archive or signature$"
  [[ -e "$T/home/.local/bin/agentbox" ]] && fail "agentbox installed"
  return 0
}

# A previous release that the trusted keys of the clone did not sign is
# not installed.
test_release_transition_verifies_previous_release() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ssh-keygen -q -t ed25519 -N '' -C other -f "$T/other"
  pack v1.0.0 "$T/other"
  archive_repo v1.0.1 notag
  transition
  assert_rc 1
  assert_out "^transition: error: the signature of v1\\.0\\.0 does not verify against $R/release/allowed_signers$"
  [[ -e "$T/home/.local/bin/agentbox" ]] && fail "agentbox installed"
  return 0
}

# An update that fails still puts back the trusted keys and their mode,
# and deletes the local tag.
test_release_transition_failed_update_restores() {
  rel_setup "${FUNCNAME[0]}"
  make_bash_release v1.0.0
  pack v1.0.0
  archive_repo v1.0.1 notag
  # The previous release (bash) has an update that always fails.
  local u="$T/rel/agentbox-v1.0.0/lib/release.sh"
  printf '%s\n' 'release_update() { echo "update fails" >&2; return 1; }' >> "$u"
  pack v1.0.0
  transition
  assert_rc 1
  assert_out "^update fails$"
  local d="$T/home/.local/share/agentbox/versions"
  cmp -s "$d/v1.0.0/release/allowed_signers" "$T/rel/agentbox-v1.0.0/release/allowed_signers" \
    || fail "the trusted keys of v1.0.0 changed"
  assert_eq "$(stat -c %a "$d/v1.0.0/release/allowed_signers")" 444 "the mode of the trusted keys"
  assert_eq "$(git -C "$R" tag -l)" "" "the tags of R"
  assert_eq "$(current_version)" v1.0.0 "current"
}

# release.sh makes the archive with build-archive.sh, checks the binary in
# it, signs it, and publishes it. The archive is the one that another
# build of the tag gives (CI, archive.yml).
# release_sh_repo: R for release.sh, with no tag, pushed to a bare origin,
# and with tests that must not run. A gh stand-in writes its calls into
# $T/gh.calls. Its answer to call N of "gh run list" is the file
# $T/gh.runs.N, else $T/gh.runs: one CI run that passed. With the
# file $T/gh.fail, "gh run list" fails. Call 11 and each later call of
# "gh run list" fails: a gate that does not stop gives a failed test, not
# a hang. A program in $T/gh.hook runs one time, at the next call of
# "gh run list".
release_sh_repo() {
  archive_repo v1.1.0 notag
  printf '%s\n' '#!/bin/sh' 'exit 1' > "$R/tests/run.sh"
  git -C "$R" -c user.name=t -c user.email=t@t commit -q -am "fail if the release runs local tests"
  git init -q --bare "$T/origin.git"
  git -C "$R" remote add origin "$T/origin.git"
  git -C "$R" push -q origin main
  printf '%s\n' '#!/bin/sh' \
    "echo \"gh \$*\" >> '$T/gh.calls'" \
    '[ "$1 $2" = "run list" ] || exit 0' \
    "[ ! -e '$T/gh.fail' ] || { echo 'gh: not logged in' >&2; exit 1; }" \
    "n=\$(grep -c '^gh run list ' '$T/gh.calls')" \
    "[ \"\$n\" -le 10 ] || { echo 'gh stand-in: too many calls of gh run list' >&2; exit 1; }" \
    "[ ! -f '$T/gh.hook' ] || { sh '$T/gh.hook'; rm -f '$T/gh.hook'; }" \
    "if [ -f '$T/gh.runs.'\$n ]; then cat '$T/gh.runs.'\$n; else cat '$T/gh.runs'; fi" > "$T/bin/gh"
  chmod +x "$T/bin/gh"
  echo "completed/success https://ci.example/runs/1" > "$T/gh.runs"
}
# gh_run_list_call: the gh call of the release gate for HEAD of R, as the
# stand-in writes it.
gh_run_list_call() {
  printf 'gh run list --workflow %s --branch main --commit %s --limit 20 --json status,conclusion,url --jq %s\n' "${1:-box.yml}" \
    "$(git -C "$R" rev-parse HEAD)" '.[] | "\(.status)/\(.conclusion) \(.url)"'
}
# release_sh <version> [answers] [AB_RELEASE_YES]: confirm CI by default. Limit the wait for CI.
release_sh() {
  timeout 300 env HOME="$T/home" PATH="$T/bin:$PATH" GOCACHE="$GO_CACHE" AB_RELEASE_KEY="$KEY" AB_RELEASE_YES="${3:-1}" AB_RELEASE_POLL=0 \
    GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t bash "$R/release.sh" "$1" <<< "${2-y}" > "$T/out" 2>&1
  RC=$?
}

test_release_sh_publishes_the_archive() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  release_sh v1.1.0
  assert_rc 0
  assert_out "^release: v1\\.1\\.0 published$"
  local tarball="$R/dist/agentbox-v1.1.0.tar.gz"
  assert_out "^release: $tarball, sha256 $(sha256sum < "$tarball" | cut -d' ' -f1) "
  assert_out "^release: box\\.yml passed for $(git -C "$R" rev-parse HEAD): https://ci\\.example/runs/1$"
  assert_out "^release: checks\.yml passed for $(git -C "$R" rev-parse HEAD): https://ci\.example/runs/1$"
  assert_out "^release: archive\.yml passed for $(git -C "$R" rev-parse HEAD): https://ci\.example/runs/1$"
  assert_out "^Confirm that you reviewed the CI results\.$"
  assert_eq "$(cat "$T/gh.calls")" \
    "$(gh_run_list_call; gh_run_list_call checks.yml; gh_run_list_call archive.yml)"$'\n'"gh release create v1.1.0 $tarball $tarball.sig --title agentbox v1.1.0 --notes-file $R/dist/notes-v1.1.0.md" "gh"
  ssh-keygen -Y verify -f "$R/release/allowed_signers" -I test -n agentbox-release -s "$tarball.sig" < "$tarball" > /dev/null 2>&1 \
    || fail "the signature does not verify"
  git -C "$T/origin.git" rev-parse -q --verify refs/tags/v1.1.0 > /dev/null || fail "the tag is not pushed"
  grep -qE '^-rwxr-xr-x .* agentbox-v1\.1\.0/bin/agentbox-linux-amd64$' <<<"$(tar -tvzf "$tarball")" || fail "no binary"
  # Another build of the tag gives the same bytes.
  build_archive v1.1.0 "$T/again.tar.gz"
  assert_rc 0
  cmp -s "$tarball" "$T/again.tar.gz" || fail "another build of the tag differs"
}

# A failed build after the tag: release.sh deletes the tag again, and
# leaves no archive. Thus a second run can make the tag.
test_release_sh_failed_build_deletes_the_tag() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  printf '%s\n' '#!/bin/sh' 'echo "build fails" >&2' 'exit 1' > "$R/build.sh"
  git -C "$R" -c user.name=t -c user.email=t@t commit -q -am "a build that fails"
  git -C "$R" push -q origin main
  release_sh v1.1.0
  assert_rc 1
  assert_out "build fails"
  assert_out "^error: the build in .* failed$"
  assert_out "^release: tag v1\\.1\\.0 deleted again$"
  assert_eq "$(git -C "$R" tag -l v1.1.0)" "" "the tag"
  assert_eq "$(ls -A "$R/dist" 2>/dev/null | grep -v '^notes-' || true)" "" "files in dist/"
  grep -qs '^gh release' "$T/gh.calls" && fail "gh made a release"
  git -C "$T/origin.git" rev-parse -q --verify refs/tags/v1.1.0 > /dev/null && fail "the tag is pushed"
  return 0
}

# AB_RELEASE_YES skips only the publication prompt. EOF must not create a tag.
test_release_sh_requires_ci_confirmation() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  release_sh v1.1.0 n
  assert_rc 0
  assert_out "create signed tag v1\.1\.0\?"
  assert_out "^release: stopped$"
  assert_eq "$(git -C "$R" tag -l)" "" "the tags after a no"
  ab_cmd env PATH="$T/bin:$PATH" AB_RELEASE_KEY="$KEY" AB_RELEASE_YES=1 bash "$R/release.sh" v1.1.0
  assert_rc 0
  assert_out "release: stopped"
  assert_eq "$(git -C "$R" tag -l)" "" "the tags after EOF"
  [[ ! -e "$R/dist/agentbox-v1.1.0.tar.gz" ]] || fail "an archive before confirmation"
  release_sh v1.1.0 $'yes\nn' 0
  assert_rc 0
  assert_out "signed and verified"
  assert_out "release: stopped"
  assert_eq "$(git -C "$R" tag -l)" "" "the tags after a publication refusal"
  grep -q '^gh release' "$T/gh.calls" && fail "gh made a release"
  return 0
}

# The release gate: release.sh waits while a box.yml run for the commit is
# not complete, and then the newest run decides.
test_release_sh_waits_for_box_run() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  printf '%s\n' "in_progress/ https://ci.example/runs/2" "completed/failure https://ci.example/runs/1" > "$T/gh.runs.1"
  printf '%s\n' "queued/ https://ci.example/runs/3" "completed/success https://ci.example/runs/2" > "$T/gh.runs.2"
  printf '%s\n' "completed/success https://ci.example/runs/3" "completed/success https://ci.example/runs/2" > "$T/gh.runs"
  release_sh v1.1.0
  assert_rc 0
  assert_eq "$(grep -c 'is not complete; the script waits' "$T/out")" 1 "the message about the wait"
  assert_out "^release: box\\.yml passed for $(git -C "$R" rev-parse HEAD): https://ci\\.example/runs/3$"
  assert_eq "$(grep -c '^gh run list ' "$T/gh.calls")" 5 "the queries of the runs"
  assert_out "^release: v1\\.1\\.0 published$"
}

# A newest run that failed or was cancelled stops the release before the
# tag, also when an older run passed.
test_release_sh_refuses_failed_box_run() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  local result
  for result in failure cancelled timed_out; do
    printf '%s\n' "completed/$result https://ci.example/runs/2" "completed/success https://ci.example/runs/1" > "$T/gh.runs"
    : > "$T/gh.calls"
    release_sh v1.1.0
    assert_rc 1
    assert_out "^error: the newest box\\.yml run for $(git -C "$R" rev-parse HEAD) did not pass \\($result\\): https://ci\\.example/runs/2$"
    assert_eq "$(git -C "$R" tag -l v1.1.0)" "" "the tag after $result"
    grep -q '^gh release' "$T/gh.calls" && fail "gh made a release after $result"
  done
  [[ -e "$R/dist/agentbox-v1.1.0.tar.gz" ]] && fail "an archive"
  return 0
}

# release.sh --box-runs: the query of the release gate alone, as CI runs
# it with the real gh. It prints what gh prints, and fails when gh fails.
test_release_sh_box_runs() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  printf '%s\n' "in_progress/ https://ci.example/runs/2" "completed/success https://ci.example/runs/1" > "$T/gh.runs"
  ab_cmd env PATH="$T/bin:$PATH" bash "$R/release.sh" --box-runs "$(git -C "$R" rev-parse HEAD)"
  assert_rc 0
  assert_eq "$(cat "$T/out")" "$(cat "$T/gh.runs")" "the output"
  assert_eq "$(cat "$T/gh.calls")" "$(gh_run_list_call)" "gh"
  : > "$T/gh.runs"
  ab_cmd env PATH="$T/bin:$PATH" bash "$R/release.sh" --box-runs "$(git -C "$R" rev-parse HEAD)"
  assert_rc 0
  assert_eq "$(cat "$T/out")" "" "the output with no run"
  touch "$T/gh.fail"
  ab_cmd env PATH="$T/bin:$PATH" bash "$R/release.sh" --box-runs "$(git -C "$R" rev-parse HEAD)"
  assert_rc 1
  assert_out "^gh: not logged in$"
  ab_cmd env PATH="$T/bin:$PATH" bash "$R/release.sh" --box-runs main
  assert_rc 1
  assert_out "^error: usage: .* --box-runs <commit: 40 hex digits>$"
  assert_eq "$(git -C "$R" tag -l)" "" "the tags"
}

# After confirmation, release.sh checks the commit again. HEAD
# must be the commit that the gate accepted, on main, and the same as
# origin/main. The tree must be clean, and the tag must not exist. The gh
# stand-in changes the clone or origin during the gate.
test_release_sh_commit_changes_during_gate() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  local sha parent case
  sha="$(git -C "$R" rev-parse HEAD)"
  parent="$(git -C "$R" rev-parse HEAD~1)"
  git clone -q -b main "$T/origin.git" "$T/other"
  # The case origin moves origin/main forward: it must stay the last case.
  for case in commit branch dirty tag origin; do
    case "$case" in
      commit) echo "git -C '$R' -c user.name=t -c user.email=t@t commit -q --allow-empty -m new" > "$T/gh.hook" ;;
      branch) echo "git -C '$R' checkout -q -b other" > "$T/gh.hook" ;;
      dirty) echo "echo x > '$R/new-file'" > "$T/gh.hook" ;;
      tag) echo "git -C '$T/other' tag v1.1.0 '$parent' && git -C '$T/other' push -q origin v1.1.0" > "$T/gh.hook" ;;
      origin) echo "git -C '$T/other' -c user.name=t -c user.email=t@t commit -q --allow-empty -m new && git -C '$T/other' push -q origin main" > "$T/gh.hook" ;;
    esac
    : > "$T/gh.calls"
    release_sh v1.1.0
    assert_rc 1
    case "$case" in
      commit) assert_out "^error: HEAD is not $sha any more, the commit that the gate accepted; run release\.sh again$" ;;
      branch) assert_out "^error: not on main any more; run release\.sh again$" ;;
      dirty) assert_out "^error: the working tree is not clean any more; run release\.sh again$" ;;
      tag) assert_out "^error: tag v1\.1\.0 exists now; run release\.sh with another version$" ;;
      origin) assert_out "^error: origin/main is not $sha any more; run release\.sh again$" ;;
    esac
    if [[ "$case" == tag ]]; then
      # Only the tag of the other clone, on the parent commit.
      assert_eq "$(git -C "$R" rev-parse -q --verify 'refs/tags/v1.1.0^{commit}')" "$parent" "the tag in R after '$case'"
      assert_eq "$(git -C "$T/origin.git" rev-parse -q --verify 'refs/tags/v1.1.0^{commit}')" "$parent" "the tag in origin after '$case'"
    else
      assert_eq "$(git -C "$R" tag -l)" "" "the tags after the change '$case'"
      git -C "$T/origin.git" rev-parse -q --verify refs/tags/v1.1.0 > /dev/null && fail "the tag is pushed after '$case'"
    fi
    grep -q '^gh release' "$T/gh.calls" && fail "gh made a release after the change '$case'"
    # Back to the start for the next case. A tag v1.1.0 goes, also one of
    # a failed case: thus the next case stops for its own reason.
    git -C "$R" checkout -q main
    git -C "$R" reset -q --hard "$sha"
    rm -f "$R/new-file" "$T/gh.hook"
    git -C "$R" tag -d v1.1.0 > /dev/null 2>&1
    git -C "$T/origin.git" tag -d v1.1.0 > /dev/null 2>&1
    git -C "$T/other" tag -d v1.1.0 > /dev/null 2>&1
  done
  return 0
}

# Move HEAD at the end of the last network request or just after the tag.
test_release_sh_head_moves_after_ci() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  local sha point
  sha="$(git -C "$R" rev-parse HEAD)"
  for point in ls-remote tag; do
    cat > "$T/bin/git" <<EOF
#!/bin/bash
set -e
real="$(command -v git)"
"\$real" "\$@"
if [[ "\$1" == ls-remote && "$point" == ls-remote || " \$* " == *" tag -s "* && "$point" == tag ]]; then
  "\$real" checkout -q --detach HEAD~1
fi
EOF
    chmod +x "$T/bin/git"
    : > "$T/gh.calls"
    release_sh v1.1.0
    assert_rc 1
    assert_out "HEAD is not $sha"
    assert_eq "$(git -C "$R" tag -l)" "" "the tags after $point"
    [[ ! -e "$R/dist/agentbox-v1.1.0.tar.gz" ]] || fail "an archive after $point"
    grep -q '^gh release' "$T/gh.calls" && fail "gh made a release after $point"
    rm "$T/bin/git"
    git -C "$R" checkout -q main
  done
}

test_release_sh_requires_checks_and_archive() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  echo "completed/failure https://ci.example/runs/2" > "$T/gh.runs.2"
  release_sh v1.1.0
  assert_rc 1
  assert_out "^error: the newest checks\.yml run .* did not pass"
  rm "$T/gh.runs.2"
  : > "$T/gh.calls"
  : > "$T/gh.runs.3"
  release_sh v1.1.0
  assert_rc 1
  assert_out "^error: no archive\.yml run on main"
  assert_eq "$(git -C "$R" tag -l)" "" "the tags"
  grep -q '^gh release' "$T/gh.calls" && fail "gh made a release"
  return 0
}

# No box.yml run for the commit, or no answer of gh, stops the release.
test_release_sh_refuses_missing_box_run() {
  rel_setup "${FUNCNAME[0]}"
  release_sh_repo
  : > "$T/gh.runs"
  release_sh v1.1.0
  assert_rc 1
  assert_out "^error: no box\\.yml run on main for $(git -C "$R" rev-parse HEAD); start one with 'gh workflow run box\\.yml --ref main'"
  assert_eq "$(cat "$T/gh.calls")" "$(gh_run_list_call)" "gh"
  assert_eq "$(git -C "$R" tag -l v1.1.0)" "" "the tag"
  touch "$T/gh.fail"
  release_sh v1.1.0
  assert_rc 1
  assert_out "^error: gh cannot list the box\\.yml runs of "
  assert_eq "$(git -C "$R" tag -l v1.1.0)" "" "the tag after a gh failure"
}

# Local attributes of git (.git/info/attributes) can change the archive:
# the build stops.
test_release_archive_refuses_local_attributes() {
  rel_setup "${FUNCNAME[0]}"
  archive_repo v1.1.0
  echo 'README.md export-ignore' > "$R/.git/info/attributes"
  build_archive v1.1.0 "$T/a.tar.gz"
  assert_rc 1
  assert_out "^error: $R/\\.git/info/attributes exists: it changes the archive"
  [[ -e "$T/a.tar.gz" ]] && fail "an archive"
  grep -q '^podman' "$STUB_DIR/calls" && fail "podman ran"
  return 0
}

# A pin that is not a digest, or not the Go of the toolchain line, stops
# the build and release.sh, before release.sh makes a tag.
test_release_archive_refuses_bad_pin() {
  rel_setup "${FUNCNAME[0]}"
  archive_repo v1.1.0
  build_archive --check
  assert_rc 0
  sed -i 's/^GO_IMAGE=.*/GO_IMAGE=docker.io\/library\/golang:1.26.12@sha256:REPLACE-ME/' "$R/release/build-archive.sh"
  git -C "$R" -c user.name=t -c user.email=t@t commit -q -am placeholder
  build_archive v1.1.0 "$T/a.tar.gz"
  assert_rc 1
  assert_out "^error: GO_IMAGE in release/build-archive.sh is not a pin of the form"
  [[ -e "$T/a.tar.gz" ]] && fail "an archive with a bad pin"
  grep -q '^podman' "$STUB_DIR/calls" && fail "podman ran with a bad pin"
  ab_cmd env PATH="$T/bin:$PATH" AB_RELEASE_KEY="$T/no-key" bash "$R/release.sh" v9.9.9
  assert_rc 1
  assert_out "^error: GO_IMAGE in release/build-archive.sh is not a pin"
  [[ -z "$(git -C "$R" tag -l v9.9.9)" ]] || fail "a tag was made"
  # Another Go than the toolchain line of go.mod.
  git -C "$R" checkout -q HEAD~1 -- release/build-archive.sh
  sed -i 's/^toolchain go.*/toolchain go1.26.99/' "$R/go.mod"
  git -C "$R" -c user.name=t -c user.email=t@t commit -q -am toolchain
  build_archive --check
  assert_rc 1
  assert_out "^error: GO_IMAGE in release/build-archive.sh has Go 1\\.26\\.[0-9]+, but the toolchain line of go.mod has go1\\.26\\.99$"
}

test_release_install() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh" --git-guard
  assert_rc 0
  assert_eq "$(current_version)" v1.0.0 "current"
  [[ -w "$T/home/.local/share/agentbox/versions/v1.0.0/run.sh" ]] && fail "installed version writable"
  [[ "$(readlink "$T/home/.local/bin/agentbox")" == "$T/home/.local/share/agentbox/current/agentbox" ]] || fail "command not linked"
  grep -q 'agentbox git-guard' "$T/home/.local/bin/git" || fail "git-guard not installed"
  local envf="$T/home/.config/environment.d/agentbox.conf"
  grep -qx 'PATH=$HOME/.local/bin:$PATH' "$envf" || fail "environment.d file not written"
  grep -qx 'GIT_CONFIG_KEY_0=core.fsmonitor' "$envf" || fail "fsmonitor not switched off"
  assert_out "log out and back in"
  [[ -f "$CFG/config.toml" ]] || fail "config.toml not created"
  local comp="$T/home/.local/share/bash-completion/completions/agentbox"
  [[ "$(readlink "$comp")" == "$T/home/.local/share/agentbox/current/completions/agentbox.bash" ]] || fail "completion not linked"
  [[ -f "$comp" ]] || fail "completion link broken"
  ab_cmd agentbox version
  assert_eq "$(cat "$T/out")" v1.0.0 "version"
  # A clone is no release.
  make_release v1.0.1; echo '$Format:%(describe:tags)$' > "$T/rel/agentbox-v1.0.1/VERSION"
  ab_cmd bash "$T/rel/agentbox-v1.0.1/install.sh"
  assert_rc 2
  assert_out "is a clone, not a release"
}

# An update from a version without the completion links it; a file of your
# own in its place stays.
test_release_completion_link() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  local comp="$T/home/.local/share/bash-completion/completions/agentbox"
  rm "$comp"
  make_release v1.1.0
  pack v1.1.0
  ab_cmd agentbox update --yes
  assert_rc 0
  [[ -f "$comp" ]] || fail "completion not linked by the update"
  # An update by an older version leaves no link: the new command makes it.
  rm "$comp"
  ab_cmd agentbox version
  [[ -f "$comp" ]] || fail "completion not linked by the command"
  rm "$comp"; echo "# mine" > "$comp"
  ab_cmd agentbox rollback
  ab_cmd agentbox version
  assert_eq "$(cat "$comp")" "# mine" "your completion file"
}

# Without git-guard no environment.d file; with it, an installed agentbox
# writes one at its next start, once: deleted, it stays deleted. A file or
# link that is there is never changed; uninstall removes only its own.
test_release_environment_file() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  local envf="$T/home/.config/environment.d/agentbox.conf"
  [[ -e "$envf" ]] && fail "written without git-guard"
  install -m 755 "$ROOT/git-guard" "$T/home/.local/bin/git"
  # Always ~/.config, whatever XDG_CONFIG_HOME a shell sets.
  ab_cmd env XDG_CONFIG_HOME="$T/elsewhere" agentbox version
  [[ -f "$envf" ]] || fail "not written by the command with git-guard there"
  [[ -e "$T/elsewhere/environment.d" ]] && fail "written under XDG_CONFIG_HOME"
  assert_out "log out and back in"
  # Deleted: not written again.
  rm "$envf"
  ab_cmd agentbox version
  [[ -e "$envf" ]] && fail "written again after you deleted it"
  # Its own file goes with uninstall.
  bash -c "source '$ROOT/lib/release.sh'; release_environment_content" > "$envf"
  ab_cmd agentbox uninstall --yes
  [[ -e "$envf" ]] && fail "agentbox's file left by uninstall"
  return 0
}

test_release_environment_file_yours() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  local envf="$T/home/.config/environment.d/agentbox.conf"
  mkdir -p "$(dirname "$envf")"
  # A dangling link is left alone, not followed.
  ln -s "$T/target" "$envf"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh" --git-guard
  [[ -e "$T/target" ]] && fail "dangling link followed"
  rm "$envf"
  # A file of your own: kept, also by uninstall, which writes nothing first.
  echo "# mine" > "$envf"
  ab_cmd agentbox version
  assert_eq "$(cat "$envf")" "# mine" "your environment.d file"
  rm -f "$T/home/.local/share/agentbox/environment-written"; rm "$envf"
  ab_cmd agentbox uninstall --yes
  assert_no_out "log out and back in"
  [[ -e "$envf" ]] && fail "uninstall wrote the file first"
  echo "# mine" > "$envf"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  ab_cmd agentbox uninstall --yes
  assert_eq "$(cat "$envf")" "# mine" "your file after uninstall"
  assert_out "kept .*not as agentbox wrote it"
}

# A file of yours there once: deleting it later does not bring agentbox's.
# agentbox's file with lines of yours added stays at uninstall.
test_release_environment_file_settled() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  local envf="$T/home/.config/environment.d/agentbox.conf"
  mkdir -p "$(dirname "$envf")"
  echo "# mine" > "$envf"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh" --git-guard
  rm "$envf"
  ab_cmd agentbox version
  [[ -e "$envf" ]] && fail "written after you deleted your own"
  { bash -c "source '$ROOT/lib/release.sh'; release_environment_content"; echo "GIT_CONFIG_KEY_1=x"; } > "$envf"
  ab_cmd agentbox uninstall --yes
  grep -qx 'GIT_CONFIG_KEY_1=x' "$envf" || fail "your lines removed by uninstall"
  assert_out "kept .*not as agentbox wrote it"
}

# The Go command writes the same environment.d file as bash, once, and
# uninstall knows it as its own.
test_release_environment_file_by_go() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  local envf="$T/home/.config/environment.d/agentbox.conf"
  [[ -e "$envf" ]] && fail "written without git-guard"
  install -m 755 "$ROOT/git-guard" "$T/home/.local/bin/git"
  ab_cmd agentbox rollback
  assert_rc 1
  assert_out "^error: no previous version to go back to$"
  assert_out "log out and back in"
  assert_eq "$(cat "$envf")" "$(bash -c "source '$ROOT/lib/release.sh'; release_environment_content")" "the file of Go"
  [[ -e "$T/home/.local/share/agentbox/environment-written" ]] || fail "no stamp"
  rm "$envf"
  ab_cmd agentbox update --yes
  [[ -e "$envf" ]] && fail "written again after you deleted it"
  ab_cmd agentbox version
  rm "$T/home/.local/share/agentbox/environment-written"
  ab_cmd agentbox rollback
  ab_cmd agentbox uninstall --yes
  [[ -e "$envf" ]] && fail "the file of Go left by uninstall"
  return 0
}

# The README shows exactly what agentbox writes.
test_environment_file_in_readme() {
  local readme
  readme="$(awk '/^`~\/.local\/bin` must be first/ { on = 1 } on && /^```$/ { n++; next } on && n == 1 { print } n == 2 { exit }' "$ROOT/README.md")"
  assert_eq "$readme" "$(bash -c "source '$ROOT/lib/release.sh'; release_environment_content")" "README block"
}

test_release_install_keeps_your_git() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  printf '#!/bin/sh\n# my own git\n' > "$T/home/.local/bin/git"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh" --git-guard
  assert_rc 0
  assert_out "is not git-guard; left as it is"
  grep -q 'my own git' "$T/home/.local/bin/git" || fail "your git replaced"
}

# GitHub's "latest" older than what runs: no downgrade, no nagging.
test_release_older_latest_not_offered() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.1.0
  ab_cmd bash "$T/rel/agentbox-v1.1.0/install.sh"
  make_release v1.0.0
  pack v1.0.0
  ab_cmd agentbox update --yes
  assert_rc 0
  assert_out "v1.1.0 is the latest release"
  assert_eq "$(current_version)" v1.1.0 "after update"
}

# No session mounts a file of agentbox's code itself: an installed version's
# files are read-only, podman cannot relabel them, and the agent could not
# read them (pi stopped on models.json). Copies from the cache instead.
test_session_mounts_no_code_files() {
  setup "${FUNCNAME[0]}"
  local agent src
  secrets openai_api_key llm_openai_caller
  for agent in claude pi; do
    ab_run AB_AGENT=$agent --
    assert_rc 0
    while IFS= read -r src; do
      [[ "$src" == "$AB"/* ]] && fail "$agent mounts $src from the code"
    done < <(session_args | awk 'prev == "-v" { split($0, a, ":"); print a[1] } { prev = $0 }')
  done
  session_args | grep -q "^$(cache session/pi)/models.json:/home/node/.pi/agent/models.json:ro,z\$" \
    || fail "pi's models.json not a copy from the cache"
  ab_run --
  session_args | grep -q "^$(cache session/claude)/statusline.py:/home/node/.claude/statusline.py:ro,z\$" \
    || fail "the status line not mounted from a copy"
  # A file of the code missing: the start stops and says so.
  rm "$AB/pi/models.json"
  ab_run AB_AGENT=pi --
  assert_rc 1
  assert_out "pi/models.json is missing"
}

# The single files a session may get are always mounted, a neutral one when
# there is nothing to put there: a mount leaves an empty, root-owned mount
# point in the home volume, which a session without it found in place of the
# file (pi without an API key stopped on models.json with EACCES).
test_session_optional_files_always_mounted() {
  setup "${FUNCNAME[0]}"
  local m
  optional_mount_of() { session_args | grep -- ":$1:ro,z\$" | cut -d: -f1; }
  ab_run AB_AGENT=pi --
  assert_rc 0
  m="$(optional_mount_of /home/node/.pi/agent/models.json)"
  [[ -n "$m" ]] || fail "models.json not mounted in subscription mode"
  assert_eq "$(cat "$m")" '{ "providers": {} }' "models.json without overrides"
  m="$(optional_mount_of /home/node/.pi/agent/AGENTS.md)"
  [[ -n "$m" && ! -s "$m" ]] || fail "AGENTS.md not mounted empty: '$m'"
  # A real file of the agent's under those mounts: a warning, as the home
  # is prepared (non-empty, not root's; the file stays).
  local calls; calls="$(tr '\n' ' ' < "$STUB_DIR/calls")"
  [[ "$calls" == *"-e AB_COVERED=.pi/agent/models.json .pi/agent/AGENTS.md "* ]] || fail "covered files not checked"
  [[ "$calls" == *'[ -s "$f" ] && [ "$(stat -c %u "$f")" != 0 ]'* ]] || fail "not limited to real files"
  ab_run --
  assert_rc 0
  m="$(optional_mount_of /home/node/.claude/CLAUDE.md)"
  [[ -n "$m" && ! -s "$m" ]] || fail "CLAUDE.md not mounted empty: '$m'"
  m="$(optional_mount_of /home/node/.claude/statusline.py)"
  cmp -s "$m" "$AB/claude/statusline.py" || fail "status line mount is not a copy of claude/statusline.py: '$m'"
  # With your AGENTS.md and an API key: those.
  echo "# rules" > "$CFG/AGENTS.md"
  secrets openai_api_key llm_openai_caller
  ab_run AB_AGENT=pi --
  assert_rc 0
  assert_eq "$(optional_mount_of /home/node/.pi/agent/AGENTS.md)" "$CFG/AGENTS.md" "your AGENTS.md"
  assert_eq "$(cat "$(optional_mount_of /home/node/.pi/agent/models.json)")" "$(cat "$AB/pi/models.json")" "models.json of API-key mode"
}

test_banner_of_a_release() {
  setup "${FUNCNAME[0]}"
  echo v1.0.0 > "$AB/VERSION"
  ab_run --
  assert_rc 0
  assert_eq "$(head -n1 "$T/out")" "agentbox v1.0.0" "banner of a release"
}

# An update over skipped releases shows each one's changes, not the
# installed one's.
test_release_update_shows_skipped() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  make_release v1.2.0
  # Out of order, one with a date after the version, one twice.
  printf '%s\n' '# Changelog' '' '## v1.1.0 (2026-11-01)' '' '- changes of v1.1.0' '' '## v1.2.0' '' '- changes of v1.2.0' '' \
    '## v1.0.0' '' '- changes of v1.0.0' '' '## v1.1.0' '' '- the same again' > "$T/rel/agentbox-v1.2.0/CHANGELOG.md"
  pack v1.2.0
  ab_cmd agentbox update --yes
  assert_rc 0
  assert_out "changes of v1.2.0"
  assert_out "changes of v1.1.0"
  assert_no_out "changes of v1.0.0"
  assert_no_out "the same again"
  [[ "$(grep -n 'changes of v1.2.0' "$T/out" | cut -d: -f1)" -lt "$(grep -n 'changes of v1.1.0' "$T/out" | cut -d: -f1)" ]] \
    || fail "not newest first"
  # No section in the range: the new release's own, as before.
  ab_cmd agentbox rollback
  printf '%s\n' '## v9.9.9' '' '- something else' > "$T/rel/agentbox-v1.2.0/CHANGELOG.md"
  pack v1.2.0
  ab_cmd agentbox update --yes
  assert_rc 0
  assert_out "v1.0.0 -> v1.2.0"
}

test_release_missing_asset() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  make_release v1.1.0
  pack v1.1.0
  sed -i 's#, {"browser_download_url": "[^"]*\.sig"}##' "$T/api/repos/kuza/agentbox/releases/latest"
  ab_cmd agentbox update --yes
  assert_rc 1
  assert_out "could not find the latest release"
}

# An interrupted install leaves versions/<v>.tmp: the next one still works.
test_release_install_after_interrupted_one() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  mkdir -p "$T/home/.local/share/agentbox/versions/v1.0.0.tmp/half"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  assert_rc 0
  ab_cmd agentbox version
  assert_eq "$(cat "$T/out")" v1.0.0 "version"
  [[ -e "$T/home/.local/share/agentbox/versions/v1.0.0/half" ]] && fail "the leftover went into the version"
  return 0
}

# What Tab offers, word by word.
test_completion() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$T/cwd/proj" "$T/cwd/pics"
  comp() {  # <words...>: COMPREPLY for the last word, sorted, on one line
    (cd "$T/cwd" && bash -c '
      source "$1"; shift
      COMP_WORDS=("$@"); COMP_CWORD=$(( $# - 1 ))
      _agentbox; printf "%s\n" "${COMPREPLY[@]}" | sort | paste -sd" "' _ "$ROOT/completions/agentbox.bash" "$@")
  }
  assert_eq "$(comp agentbox "")" "login pi pics proj rollback setup shell sync-pi-extension sync-skills uninstall update version" "first word"
  assert_eq "$(comp agentbox p)" "pi pics proj" "first word, p"
  assert_eq "$(comp agentbox pi "")" "pics proj" "after pi"
  assert_eq "$(comp agentbox uninstall --)" "--all --yes" "after uninstall"
  assert_eq "$(comp agentbox update "")" "--yes" "after update"
  assert_eq "$(comp agentbox version "")" "" "after version"
  assert_eq "$(comp agentbox sync-skills -)" "--remove" "after sync-skills"
  assert_eq "$(comp agentbox sync-pi-extension --remove "")" "" "after sync-pi-extension --remove"
}

test_release_update_and_rollback() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  make_release v1.1.0
  pack v1.1.0
  ab_cmd agentbox update --yes
  assert_rc 0
  assert_out "v1.0.0 -> v1.1.0 \(signature verified\)"
  assert_out "changes of v1.1.0"
  assert_eq "$(current_version)" v1.1.0 "after update"
  assert_eq "$(cat "$T/home/.local/share/agentbox/previous")" v1.0.0 "previous"
  ab_cmd agentbox update --yes
  assert_out "v1.1.0 is the latest release"
  ab_cmd agentbox rollback
  assert_rc 0
  assert_eq "$(current_version)" v1.0.0 "after rollback"
  # Without a terminal and without --yes nothing is installed.
  ab_cmd agentbox update
  assert_out "not installed"
  assert_eq "$(current_version)" v1.0.0 "update without confirmation"
}

# An older bash version (v0.6.0 and older) and this version update and
# roll back to each other, in each direction: they keep the same current
# link, previous file, read-only versions and copy of git-guard.
test_release_bash_version_forward_and_back() {
  rel_setup "${FUNCNAME[0]}"
  local inst="$T/home/.local/share/agentbox" guard="$T/home/.local/bin/git"
  make_bash_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh" --git-guard
  assert_rc 0
  make_release v1.1.0
  echo "# git-guard of v1.1.0" >> "$T/rel/agentbox-v1.1.0/git-guard"
  pack v1.1.0
  # The update by bash.
  ab_cmd agentbox update --yes
  assert_rc 0
  assert_out "^agentbox: v1\\.0\\.0 -> v1\\.1\\.0 \\(signature verified\\)$"
  assert_eq "$(current_version)" v1.1.0 "after the update by bash"
  assert_eq "$(readlink "$inst/current")" versions/v1.1.0 "the current link"
  assert_eq "$(cat "$inst/previous")" v1.0.0 "previous"
  cmp -s "$guard" "$T/rel/agentbox-v1.1.0/git-guard" || fail "git-guard of v1.1.0 not installed"
  local bash_placed; bash_placed="$(tree_modes "$inst/versions/v1.1.0")"
  # The rollback by Go.
  ab_cmd agentbox rollback
  assert_rc 0
  assert_out "^agentbox: now v1\\.0\\.0$"
  assert_out "^agentbox: updated git-guard in $guard$"
  assert_eq "$(current_version)" v1.0.0 "after the rollback by Go"
  assert_eq "$(readlink "$inst/current")" versions/v1.0.0 "the current link"
  assert_eq "$(cat "$inst/previous")" v1.1.0 "previous"
  cmp -s "$guard" "$T/rel/agentbox-v1.0.0/git-guard" || fail "git-guard of v1.0.0 not back"
  assert_eq "$(stat -c %a "$guard")" 755 "the mode of git-guard"
  # The rollback by bash goes forward again, and Go goes back.
  ab_cmd agentbox rollback
  assert_rc 0
  assert_out "^agentbox: now v1\\.1\\.0$"
  assert_eq "$(current_version)" v1.1.0 "after the rollback by bash"
  assert_eq "$(cat "$inst/previous")" v1.0.0 "previous"
  ab_cmd agentbox rollback
  assert_rc 0
  assert_eq "$(current_version)" v1.0.0 "after the second rollback by Go"
  ab_cmd agentbox version
  assert_eq "$(cat "$T/out")" v1.0.0 "version"
  # Go places a version with the same files and modes as bash: an
  # installation of v1.0.0 (Go) in another directory, updated by Go.
  rm -rf "$T/rel/agentbox-v1.0.0"
  make_release v1.0.0
  local inst2="$T/inst2"
  ab_cmd env AB_INSTALL_DIR="$inst2" bash "$T/rel/agentbox-v1.0.0/install.sh"
  assert_rc 0
  ab_cmd env AB_INSTALL_DIR="$inst2" agentbox update --yes
  assert_rc 0
  assert_out "^agentbox: v1\\.0\\.0 -> v1\\.1\\.0 \\(signature verified\\)$"
  assert_eq "$(readlink "$inst2/current")" versions/v1.1.0 "the current link of Go"
  assert_eq "$(cat "$inst2/previous")" v1.0.0 "previous of Go"
  assert_out "^agentbox: updated git-guard in $guard$"
  cmp -s "$guard" "$T/rel/agentbox-v1.1.0/git-guard" || fail "git-guard of v1.1.0 not installed by Go"
  assert_eq "$(tree_modes "$inst2/versions/v1.1.0")" "$bash_placed" "the files and modes of the version that Go placed"
  ls "$inst2/versions" | grep -q tmp && fail "a temporary directory stays in versions/"
  return 0
}

# At a terminal, update asks, and installs only after a yes.
test_release_update_asks_at_a_terminal() {
  rel_setup "${FUNCNAME[0]}"
  if ! command -v script > /dev/null; then
    skip "no script command (util-linux) for a terminal"
    return 0
  fi
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  make_release v1.1.0
  pack v1.1.0
  local answer
  for answer in n " y"; do
    printf '%s\n' "$answer" | env HOME="$T/home" AB_RELEASE_API="file://$T/api" PATH="$T/home/.local/bin:$T/sysbin:$PATH" \
      script -qec "agentbox update" /dev/null > "$T/out" 2>&1
    RC=$?
    assert_rc 0
    assert_out "agentbox: install v1\\.1\\.0\\? \\[y/N\\] "
    if [[ "$answer" == n ]]; then
      assert_out "agentbox: not installed"
      assert_eq "$(current_version)" v1.0.0 "after no"
    else
      assert_out "agentbox: now v1\\.1\\.0"
      assert_eq "$(current_version)" v1.1.0 "after yes"
    fi
  done
}

# The Go update and rollback keep a git of yours in ~/.local/bin/git (no
# git-guard there) and an environment.d file or link of yours, also with
# git-guard there.
test_release_keeps_your_git_and_environment_file() {
  rel_setup "${FUNCNAME[0]}"
  local guard="$T/home/.local/bin/git" envf="$T/home/.config/environment.d/agentbox.conf"
  local stamp="$T/home/.local/share/agentbox/environment-written"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  printf '#!/bin/sh\n# my own git\n' > "$guard"
  chmod 700 "$guard"
  cp -p "$guard" "$T/mygit"
  mkdir -p "$(dirname "$envf")"
  echo "# mine" > "$envf"
  cp "$envf" "$T/myenv"
  make_release v1.1.0
  pack v1.1.0
  ab_cmd agentbox update --yes
  assert_rc 0
  ab_cmd agentbox rollback
  assert_rc 0
  assert_no_out "updated git-guard"
  cmp -s "$guard" "$T/mygit" || fail "your git changed"
  assert_eq "$(stat -c %a "$guard")" 700 "the mode of your git"
  cmp -s "$envf" "$T/myenv" || fail "your environment.d file changed"
  # With git-guard there: your file, and your dangling link, stay.
  install -m 755 "$ROOT/git-guard" "$guard"
  rm -f "$stamp"
  ab_cmd agentbox rollback
  assert_rc 0
  assert_no_out "log out and back in"
  cmp -s "$envf" "$T/myenv" || fail "your environment.d file changed with git-guard there"
  rm "$envf"; ln -s "$T/target" "$envf"; rm -f "$stamp"
  ab_cmd agentbox rollback
  assert_rc 0
  [[ -L "$envf" && ! -e "$T/target" ]] || fail "your link changed or was followed"
  return 0
}

# Each update removes its temporary directory: after no, after a wrong
# archive, after a rejected signature, and after --yes.
test_release_update_removes_its_temporary_directory() {
  rel_setup "${FUNCNAME[0]}"
  mkdir -p "$T/tmp"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  make_release v1.1.0
  pack v1.1.0
  ab_cmd env TMPDIR="$T/tmp" agentbox update
  assert_out "agentbox: not installed"
  assert_eq "$(ls -A "$T/tmp")" "" "the temporary directory after no"
  # A wrong version in the archive: refused.
  echo v1.0.9 > "$T/rel/agentbox-v1.1.0/VERSION"
  pack v1.1.0
  ab_cmd env TMPDIR="$T/tmp" agentbox update --yes
  assert_rc 1
  assert_out "^error: the archive of v1\\.1\\.0 does not contain agentbox-v1\\.1\\.0/ with that version$"
  assert_eq "$(current_version)" v1.0.0 "after a wrong archive"
  [[ -e "$T/home/.local/share/agentbox/versions/v1.1.0" ]] && fail "a wrong archive went into versions/"
  assert_eq "$(ls -A "$T/tmp")" "" "the temporary directory after a wrong archive"
  echo v1.1.0 > "$T/rel/agentbox-v1.1.0/VERSION"
  pack v1.1.0
  # A rejected signature.
  echo 'echo changed' >> "$T/rel/agentbox-v1.1.0/run.sh"
  tar -czf "$T/rel/agentbox-v1.1.0.tar.gz" -C "$T/rel" agentbox-v1.1.0
  ab_cmd env TMPDIR="$T/tmp" agentbox update --yes
  assert_rc 1
  assert_out "does not verify"
  assert_eq "$(ls -A "$T/tmp")" "" "the temporary directory after a rejected signature"
  pack v1.1.0
  ab_cmd env TMPDIR="$T/tmp" agentbox update --yes
  assert_rc 0
  assert_eq "$(current_version)" v1.1.0 "after --yes"
  assert_eq "$(ls -A "$T/tmp")" "" "the temporary directory after --yes"
}

# An archive that tar cannot unpack: a message, and the exit status of
# tar, as in bash.
test_release_update_bad_archive() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  make_release v1.1.0
  pack v1.1.0
  echo "not an archive" > "$T/rel/agentbox-v1.1.0.tar.gz"
  rm -f "$T/rel/agentbox-v1.1.0.tar.gz.sig"
  ssh-keygen -q -Y sign -f "$KEY" -n agentbox-release "$T/rel/agentbox-v1.1.0.tar.gz"
  local want
  mkdir -p "$T/x"
  tar -xzf "$T/rel/agentbox-v1.1.0.tar.gz" -C "$T/x" 2>/dev/null
  want=$?
  (( want != 0 )) || fail "tar unpacked the bad archive"
  ab_cmd agentbox update --yes
  assert_rc "$want"
  assert_out "^error: cannot unpack the archive of v1\\.1\\.0$"
  assert_eq "$(current_version)" v1.0.0 "after a bad archive"
}

# A signal during the download stops curl, waits for it, removes the
# temporary directory, and ends with 128 + the number of the signal.
test_release_update_stopped_by_a_signal() {
  rel_setup "${FUNCNAME[0]}"
  mkdir -p "$T/tmp" "$T/curlbin"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  make_release v1.1.0
  pack v1.1.0
  # curl waits in each download, after a handshake file. On TERM, it
  # writes a file after a short delay: an agentbox that does not wait for
  # curl ends before the file is there.
  cat > "$T/curlbin/curl" <<CURL
#!/usr/bin/env bash
case " \$* " in
  *" -o "*)
    sleep 60 & s=\$!
    trap 'kill \$s 2>/dev/null; sleep 0.5; echo stopped > "$T/curl.stopped"; exit 143' TERM
    touch "$T/curl.started"
    wait \$s ;;
esac
exec "$(command -v curl)" "\$@"
CURL
  chmod +x "$T/curlbin/curl"
  local pid i
  env HOME="$T/home" AB_RELEASE_API="file://$T/api" TMPDIR="$T/tmp" PATH="$T/curlbin:$T/home/.local/bin:$T/sysbin:$PATH" \
    agentbox update --yes > "$T/out" 2>&1 < /dev/null &
  pid=$!
  for (( i = 0; i < 200; i++ )); do [[ -e "$T/curl.started" ]] && break; sleep 0.05; done
  [[ -e "$T/curl.started" ]] || fail "curl did not start"
  kill -TERM "$pid"
  wait "$pid"
  RC=$?
  assert_rc 143
  [[ -e "$T/curl.stopped" ]] || fail "agentbox did not stop curl and wait for it"
  assert_eq "$(ls -A "$T/tmp")" "" "the temporary directory after the signal"
  assert_eq "$(current_version)" v1.0.0 "after the signal"
}

# A file previous with a path, with no version, or with a version that is
# not installed: no rollback.
test_release_rollback_refuses_bad_previous() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  local inst="$T/home/.local/share/agentbox" p
  for p in ../v1.0.0 versions/v1.0.0 v1.0 "" v0.9.0; do
    echo "$p" > "$inst/previous"
    ab_cmd agentbox rollback
    assert_rc 1
    assert_out "^error: no previous version to go back to$"
    assert_eq "$(readlink "$inst/current")" versions/v1.0.0 "the current link after previous '$p'"
  done
}

# On Linux that is not x86_64, an update from an older bash release can
# install a Go release. The launcher then gives rollback to bash, with no
# binary, and refuses each other command.
test_release_rollback_on_other_system() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  make_release v1.1.0
  pack v1.1.0
  ab_cmd agentbox update --yes
  assert_eq "$(current_version)" v1.1.0 "after update"
  mkdir -p "$T/uname"
  printf '%s\n' '#!/bin/sh' 'case "$1" in -s) echo Linux ;; -m) echo aarch64 ;; esac' > "$T/uname/uname"
  chmod +x "$T/uname/uname"
  # A binary that cannot start: the launcher must not use it.
  chmod a-x "$T/home/.local/share/agentbox/versions/v1.1.0/bin/agentbox-linux-amd64"
  ab_cmd env PATH="$T/uname:$PATH" "$T/home/.local/bin/agentbox" version
  assert_rc 2
  assert_out "^agentbox: error: no build for this system \\(Linux aarch64\\)\\. agentbox runs only on Linux on x86_64 \\(amd64\\)\\.$"
  assert_out "^agentbox: if an update installed this version, run: agentbox rollback$"
  assert_out "^agentbox: after the rollback, do not update: the next releases also run only on Linux on x86_64\\.$"
  ab_cmd env PATH="$T/uname:$PATH" "$T/home/.local/bin/agentbox" update --yes
  assert_rc 2
  ab_cmd env PATH="$T/uname:$PATH" "$T/home/.local/bin/agentbox" rollback
  assert_rc 0
  assert_out "agentbox: now v1.0.0"
  assert_eq "$(current_version)" v1.0.0 "after rollback"
}

test_release_update_rejects_tampered_archive() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  make_release v1.1.0
  pack v1.1.0
  # Changed after signing: the signature no longer matches.
  echo 'echo pwned' >> "$T/rel/agentbox-v1.1.0/run.sh"
  tar -czf "$T/rel/agentbox-v1.1.0.tar.gz" -C "$T/rel" agentbox-v1.1.0
  ab_cmd agentbox update --yes
  assert_rc 1
  assert_out "does not verify"
  assert_eq "$(current_version)" v1.0.0 "current after a rejected update"
  if [[ -e "$T/home/.local/share/agentbox/versions/v1.1.0" ]]; then fail "rejected release unpacked into versions/"; fi
}

test_release_update_rejects_unknown_key() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  ssh-keygen -q -t ed25519 -N '' -C other -f "$T/other"
  # The new release even names the other key as trusted: that counts only
  # once a release signed by a trusted key brings it.
  make_release v1.1.0 "$T/other.pub"
  pack v1.1.0 "$T/other"
  ab_cmd agentbox update --yes
  assert_rc 1
  assert_out "does not verify"
  assert_eq "$(current_version)" v1.0.0 "current"
}

test_release_update_needs_installed_copy() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/agentbox" update --yes
  assert_rc 2
  assert_out "not an installed version"
}

test_uninstall() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh" --git-guard
  echo 'AB_SERVICES = ["redis"]' >> "$CFG/config.toml"
  echo 'GH_OWNERS = ["MyOrg"]' >> "$CFG/config.toml"
  printf '%s\n' "ab-mcp-grafana x" "ab-claude-7 localhost/agentbox" "redis docker.io/library/redis:7" > "$STUB_DIR/running"
  printf '%s\n' "ab-mcp-grafana agentbox.config=1" "ab-mcp-grafana agentbox.module=grafana" "ab-claude-7 agentbox.repo=/r" > "$STUB_DIR/labels"
  printf '%s\n' ab-claude-home ab-cache mydata > "$STUB_DIR/volumes"
  printf '%s\n' ab-internal ab-services podman > "$STUB_DIR/networks"
  printf '%s\n' "ab-services redis" "ab-services ab-claude-7" > "$STUB_DIR/netconns"
  printf '%s\n' claude_oauth grafana_sa grafana_mcp_caller tabularis_bridge_key github_pat_myorg github_pat_ci mine > "$STUB_DIR/secrets"
  printf '%s\n' "agentbox-mcp-tabularis.service agentbox host service [abc]" "agentbox-mine.service my own" > "$STUB_DIR/units"
  # A module of yours that replaces a shared one: the images of both go.
  manifest_module grafana 'format = 1' '[images]' 'app = "ghcr.io/me/grafana:1"' '[[servers]]' 'name = "grafana"' 'url = "https://g.example/mcp"'
  mkdir -p "$T/home/.cache/agentbox"
  echo "localhost/agentbox old-image-id" > "$T/home/.cache/agentbox/retired-images"
  : > "$STUB_DIR/calls"
  env HOME="$T/home" PATH="$T/bin:$PATH" "$T/home/.local/bin/agentbox" uninstall --yes > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  assert_eq "$(started)" "redis" "containers left"
  assert_eq "$(paste -sd' ' "$STUB_DIR/volumes")" "mydata" "volumes left"
  assert_eq "$(paste -sd' ' "$STUB_DIR/networks")" "podman" "networks left"
  grep -qx 'podman network disconnect ab-services redis' "$STUB_DIR/calls" || fail "redis not disconnected"
  grep -q '^podman network rm -f' "$STUB_DIR/calls" && fail "network rm -f would remove your containers"
  grep -qx 'podman rmi old-image-id' "$STUB_DIR/calls" || fail "replaced image left behind"
  local img
  for img in docker.io/grafana/mcp-grafana:latest docker.io/bytebase/dbhub:1.5.0 ghcr.io/rtuszik/woodpecker-mcp:0.5.3 \
             ghcr.io/me/grafana:1; do
    grep -qx "podman rmi $img" "$STUB_DIR/calls" || fail "module image $img left behind"
  done
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "claude_oauth grafana_sa grafana_mcp_caller tabularis_bridge_key github_pat_myorg github_pat_ci mine" "secrets kept"
  assert_eq "$(awk '{ print $1 }' "$STUB_DIR/units")" "agentbox-mine.service" "host services left"
  [[ -e "$T/home/.local/share/agentbox" ]] && fail "installed versions left"
  [[ -e "$T/home/.local/bin/agentbox" || -e "$T/home/.local/bin/git" ]] && fail "command or git-guard left"
  [[ -L "$T/home/.local/share/bash-completion/completions/agentbox" ]] && fail "completion left"
  [[ -e "$T/home/.cache/agentbox" ]] && fail "cache left"
  [[ -f "$CFG/config.toml" ]] || fail "your files removed without --all"
  # --all: the secrets agentbox and its modules use, and your files.
  : > "$STUB_DIR/calls"
  env HOME="$T/home" PATH="$T/bin:$PATH" bash "$T/rel/agentbox-v1.0.0/agentbox" uninstall --yes --all > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  # The secret of an owner in GH_OWNERS goes; one of the same prefix that
  # agentbox does not use stays.
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_ci mine" "secrets after --all"
  assert_eq "$(sed -n '/^kept these Podman secrets, /,/^[^ k]/p' "$T/out" | grep '^  ' | paste -sd' ' -)" "  github_pat_ci   mine" "the list of the secrets that stay"
  if [[ -e "$CFG" ]]; then fail "your files left after --all"; fi
}

# Without Python: install, update, rollback, setup and uninstall work, and
# no Python runs.
test_without_python() {
  rel_setup "${FUNCNAME[0]}"
  no_python_stub "$T/sysbin"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  assert_rc 0
  assert_no_out "needs Python"
  make_release v1.1.0
  pack v1.1.0
  ab_cmd agentbox update --yes
  assert_rc 0
  assert_eq "$(current_version)" v1.1.0 "after update"
  ab_cmd agentbox rollback
  assert_rc 0
  assert_eq "$(current_version)" v1.0.0 "after rollback"
  ab_cmd agentbox setup
  assert_rc 0
  assert_no_out "needs Python"
  # A save of agentbox setup, with the Python stubs first in PATH.
  local trivy
  trivy="$(printf 'q\n' | env HOME="$T/home" PATH="$T/sysbin:$T/home/.local/bin:$PATH" agentbox setup 2>/dev/null \
    | awk '$1 ~ /^[0-9]+$/ && / AB_TRIVY:/ { print $1; exit }')"
  [[ -n "$trivy" ]] || fail "no AB_TRIVY item in the menu"
  printf '%s\ns\n' "$trivy" | env HOME="$T/home" PATH="$T/sysbin:$T/home/.local/bin:$PATH" agentbox setup > "$T/out" 2>&1
  RC=$?
  assert_rc 0
  grep -qx 'AB_TRIVY = true' "$CFG/config.toml" || fail "the save did not set AB_TRIVY:"$'\n'"$(cat "$T/out")"
  echo 'GH_OWNERS = ["MyOrg"]' >> "$CFG/config.toml"
  printf '%s\n' claude_oauth grafana_sa github_pat_myorg > "$STUB_DIR/secrets"
  ab_cmd env PATH="$T/bin:$T/sysbin:$PATH" "$T/home/.local/bin/agentbox" uninstall --yes --all
  assert_rc 0
  assert_no_out "needs Python"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "" "secrets after --all"
  [[ -e "$CFG" || -e "$T/home/.local/share/agentbox" ]] && fail "files left after --all"
  [[ ! -e "$T/sysbin/calls" ]] || fail "agentbox ran Python:"$'\n'"$(cat "$T/sysbin/calls")"
  return 0
}

# Before the first start of v0.2.0, config.env is not converted: uninstall
# reads GH_OWNERS there, with no Python.
test_uninstall_reads_unconverted_config_env() {
  rel_setup "${FUNCNAME[0]}"
  no_python_stub "$T/sysbin"
  make_release v1.0.0
  rm -f "$CFG/config.toml"
  echo 'GH_OWNERS="MyOrg, other"' > "$CFG/config.env"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  assert_rc 0
  printf '%s\n' github_pat_myorg github_pat_other github_pat_ci > "$STUB_DIR/secrets"
  ab_cmd env PATH="$T/bin:$T/sysbin:$PATH" "$T/home/.local/bin/agentbox" uninstall --yes --all
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_ci" "secrets after --all"
  [[ ! -e "$T/sysbin/calls" ]] || fail "agentbox ran Python:"$'\n'"$(cat "$T/sysbin/calls")"
}

# A bad GH_OWNERS item in an unconverted config.env: the message names
# config.env without a line, because the lines of the converted copy are not
# the lines of the file. The secrets of the owners stay. At a terminal,
# uninstall can remove the secrets and keep the files: config.env does not
# change.
test_uninstall_bad_owner_in_unconverted_config_env() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  rm -f "$CFG/config.toml"
  echo 'GH_OWNERS="MyOrg, bad_x"' > "$CFG/config.env"
  cp -- "$CFG/config.env" "$T/config.env.before"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  assert_rc 0
  printf '%s\n' github_pat_myorg github_pat_ci > "$STUB_DIR/secrets"
  ab_cmd env PATH="$T/bin:$T/sysbin:$PATH" "$T/home/.local/bin/agentbox" uninstall --yes --all
  assert_rc 0
  assert_out "config\\.env: GH_OWNERS: .*\\(name\\), so it removes only the secrets"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_myorg github_pat_ci" "secrets after --all"
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  mkdir -p "$CFG"
  cp -- "$T/config.env.before" "$CFG/config.env"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  assert_rc 0
  printf '%s\n' github_pat_myorg github_pat_ci > "$STUB_DIR/secrets"
  # Remove all this: yes. Also the secrets: yes. Also your files: no.
  printf 'y\ny\nn\n' | timeout 60 script -qec "$(printf '%q ' env HOME="$T/home" PATH="$T/bin:$T/sysbin:$PATH" \
      "$T/home/.local/bin/agentbox" uninstall)" /dev/null > "$T/out" 2>&1
  RC=$?
  assert_rc 0
  assert_out "config\\.env: GH_OWNERS: .*\\(name\\), so it removes only the secrets"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_myorg github_pat_ci" "secrets at a terminal"
  cmp -s -- "$T/config.env.before" "$CFG/config.env" || fail "config.env changed"
  [[ -e "$CFG/config.toml" ]] && fail "uninstall wrote config.toml"
  return 0
}

# A config.env that the writer cannot convert: the secrets stay, and the
# line is named.
test_uninstall_broken_unconverted_config_env() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  rm -f "$CFG/config.toml"
  printf 'GH_OWNERS=myorg\nAB_GO_VERSION=1.2\xff\n' > "$CFG/config.env"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  printf '%s\n' github_pat_myorg > "$STUB_DIR/secrets"
  ab_cmd env PATH="$T/bin:$T/sysbin:$PATH" "$T/home/.local/bin/agentbox" uninstall --yes --all
  assert_rc 0
  assert_out "config.env:2: not valid UTF-8"
  assert_out "cannot read .*config.env, so it removes only the secrets of the list settings of MCP module 'github' that its index has"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_myorg" "secrets after --all"
}

test_uninstall_asks() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  echo "ab-mcp-grafana x" > "$STUB_DIR/running"
  # No terminal, no --yes: nothing goes.
  env HOME="$T/home" PATH="$T/bin:$PATH" "$T/home/.local/bin/agentbox" uninstall > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  assert_out "nothing removed"
  assert_eq "$(started)" "ab-mcp-grafana" "containers"
  [[ -e "$T/home/.local/share/agentbox/current" ]] || fail "removed without confirmation"
}

# --- agentbox login: a real terminal through script(1) ---

# tty_run <input> <env...> -- <run.sh args...>: run.sh with $REPO on a
# pseudo-terminal, as ab_run does, and <input> typed into it. A "\p" in
# <input> waits a second before the rest, as a person would (agent_login
# reads on what comes right after a token). TTY_PRE is shell code that
# runs on the terminal before run.sh, for example "stty tostop; ".
# TTY_POST is shell code that runs on the terminal after run.sh. RC stays
# the status of run.sh. TTY_FEED is the name of a function that types the input in place of
# <input>: it can wait for a question with tty_wait, and change files
# before it answers.
tty_run() {
  local input="$1"; shift
  local envs=()
  while (( $# )) && [[ "$1" != -- ]]; do envs+=("$1"); shift; done
  [[ "${1:-}" == -- ]] && shift
  : > "$STUB_DIR/calls"
  : > "$T/out"
  # timeout: a question the input does not answer fails the test, not the run.
  local part
  { if [[ -n "${TTY_FEED:-}" ]]; then "$TTY_FEED"; fi
    while [[ "$input" == *'\p'* ]]; do
      part="${input%%\\p*}"; printf '%b' "$part"; sleep 1; input="${input#*\\p}"
    done
    printf '%b' "$input"; } | timeout 60 script -qec "${TTY_PRE:-}$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" \
      PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" AB_CHECK_UPDATES=0 ${envs[@]+"${envs[@]}"} bash "$AB/run.sh" "$REPO" "$@")${TTY_POST:+; rc=\$?; $TTY_POST; exit \$rc}" /dev/null \
      > "$T/out" 2>&1
  RC=$?
}

# tty_wait <regex>: waits until the output of tty_run has <regex>, at most
# 30 seconds. For a TTY_FEED function.
tty_wait() {
  local i
  for i in $(seq 300); do
    grep -qE -- "$1" "$T/out" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}

test_login() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  : > "$STUB_DIR/secrets"
  tty_run 'sk-ant-oat01-abc123\n' AB_LOGIN=1 --
  assert_rc 0
  assert_out "token stored as the podman secret claude_oauth"
  grep -q 'podman run --rm -it .* localhost/agentbox setup-token' "$STUB_DIR/calls" || fail "setup-token not run"
  grep -qF -- "$TEST_TERM_RESET" "$T/out" || fail "no reset after setup-token"
  assert_eq "$(cat "$STUB_DIR/secret-claude_oauth")" sk-ant-oat01-abc123 "stored token"
  grep -q '^podman run --rm -i .*--name ab-claude' "$STUB_DIR/calls" && fail "a session started"
  # The browser's code is not the token: nothing stored.
  tty_run 'Xy7_browser-code\n' AB_LOGIN=1 --
  assert_rc 1
  assert_out "that is not the token"
  assert_eq "$(cat "$STUB_DIR/secret-claude_oauth")" sk-ant-oat01-abc123 "token after a wrong paste"
  # A token wrapped over two lines arrives in one paste: all of it is kept.
  tty_run 'sk-ant-oat01-abc\ndef456\n' AB_LOGIN=1 --
  assert_rc 0
  assert_eq "$(cat "$STUB_DIR/secret-claude_oauth")" sk-ant-oat01-abcdef456 "token over two lines"
  # Another agent: the message names it.
  ab_run AB_LOGIN=1 AB_AGENT=shell --
  assert_rc 2
  assert_out "but AB_AGENT is shell"
  # podman before 4.7 has no secret create --replace.
  tty_run 'sk-ant-oat01-new\n' AB_LOGIN=1 STUB_OLD_PODMAN=1 --
  assert_rc 0
  assert_eq "$(cat "$STUB_DIR/secret-claude_oauth")" sk-ant-oat01-new "token replaced on old podman"
  # Login needs no squid image, so it does not build one.
  echo "localhost/agentbox-squid old" >> "$STUB_DIR/image_labels"
  tty_run 'sk-ant-oat01-new\n' AB_LOGIN=1 --
  grep -q '^podman build.*agentbox-squid' "$STUB_DIR/calls" && fail "login built squid"
  return 0
}

# The reset of the terminal modes after a container stops (lib/session.sh,
# TERM_RESET). A copy here, so that a change to the string fails the test.
TEST_TERM_RESET=$'\e[?1000l\e[?1002l\e[?1003l\e[?1006l\e[?1004l\e[?2004l\e[?1047l\e[?1l\e>\e[<u\e[>4;0m\e(B\e[0m\e[?25h'

# The session keeps the exit status of podman. At a terminal, the output
# ends with the mark of the stub and then the reset, so the reset comes
# after podman stops. Without a terminal, the output has no reset.
test_session_resets_terminal() {
  setup "${FUNCNAME[0]}"
  ab_run STUB_SESSION_RC=3 --
  assert_rc 3
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "the session did not start"
  grep -qF -- "$TEST_TERM_RESET" "$T/out" && fail "a reset without a terminal"
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  tty_run '' AB_WARNINGS_ASK=0 STUB_SESSION_RC=3 --
  assert_rc 3
  local end="STUB-SESSION-END$TEST_TERM_RESET"
  [[ "$(tail -c "${#end}" "$T/out")" == "$end" ]] || fail "the output does not end with the reset after podman"
  return 0
}

# The end of a session (lib/session.sh, session_end): one line in
# sessions.log, a message on stderr after a crash or a SIGKILL, and the
# repository as a label of the container. The exit status does not change.
test_session_log() {
  setup "${FUNCNAME[0]}"
  local log="$T/home/.cache/agentbox/sessions.log" line rc
  local ts='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}[+-][0-9]{2}:[0-9]{2}'
  local since='--since "[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}"'
  ab_run STUB_SESSION_RC=0 --
  assert_rc 0
  grep -qF -- "--label agentbox.repo=$REPO " "$STUB_DIR/calls" || fail "no repo label in the podman run call"
  [[ "$(wc -l < "$log")" == 1 ]] || fail "not one line in sessions.log"
  line="$(tail -n1 "$log")"
  [[ "$line" =~ ^$ts\ $ts\ ab-claude-[0-9]+\ claude\ exit=0\ "$REPO"$ ]] || fail "bad log line: $line"
  grep -q 'crashed\|SIGKILL' "$T/out" && fail "a message for exit 0"

  ab_run STUB_SESSION_RC=139 --
  assert_rc 139
  [[ "$(tail -n1 "$log")" == *" exit=139 (SIGSEGV) $REPO" ]] || fail "bad log line for 139: $(tail -n1 "$log")"
  assert_out "agentbox: the agent crashed \\(exit 139, SIGSEGV\\)"
  assert_out "coredumpctl list $since\$"

  ab_run STUB_SESSION_RC=134 --
  assert_rc 134
  [[ "$(tail -n1 "$log")" == *" exit=134 (SIGABRT) $REPO" ]] || fail "bad log line for 134"
  assert_out "agentbox: the agent crashed \\(exit 134, SIGABRT\\)"
  assert_out "coredumpctl list $since\$"

  ab_run STUB_SESSION_RC=137 --
  assert_rc 137
  [[ "$(tail -n1 "$log")" == *" exit=137 (SIGKILL) $REPO" ]] || fail "bad log line for 137"
  assert_out "SIGKILL stopped the agent"
  assert_out "podman stop"
  assert_out "journalctl -k $since \\| grep -i oom\$"

  for rc in 130 143; do
    ab_run STUB_SESSION_RC=$rc --
    assert_rc "$rc"
    grep -q 'crashed\|SIGKILL\|--since' "$T/out" && fail "a message for exit $rc"
  done
  [[ "$(tail -n1 "$log")" == *" exit=143 (SIGTERM) $REPO" ]] || fail "bad log line for 143"
  [[ "$(wc -l < "$log")" == 6 ]] || fail "not six lines in sessions.log"

  # The message goes to stderr, not to stdout.
  : > "$STUB_DIR/calls"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
      STUB_SESSION_RC=139 bash "$AB/run.sh" "$REPO" > "$T/out" 2> "$T/err" < /dev/null
  grep -q 'crashed\|coredumpctl' "$T/out" && fail "the message is on stdout"
  grep -q 'coredumpctl' "$T/err" || fail "no message on stderr"

  # The log keeps the last 1000 lines.
  seq 1 1500 > "$log"
  ab_run STUB_SESSION_RC=0 --
  [[ "$(wc -l < "$log")" == 1000 ]] || fail "sessions.log has $(wc -l < "$log") lines, not 1000"
  [[ "$(head -n1 "$log")" == 502 ]] || fail "the cut kept the wrong lines"

  # A log that agentbox cannot write does not change the exit status.
  rm -f "$log"; mkdir "$log"
  ab_run STUB_SESSION_RC=139 --
  assert_rc 139
  assert_out "the agent crashed"
  rm -rf "$log"

  # The repository path is the last field, as it is: with a space, and
  # with Cyrillic letters when no locale is set.
  REPO="$T/my repo/Проект"; mkdir -p "$REPO/.git/hooks"; touch "$REPO/.git/config"
  ab_run LANG= LC_ALL= STUB_SESSION_RC=0 --
  assert_rc 0
  [[ "$(wc -l < "$log")" == 1 ]] || fail "the path gave more than one line"
  [[ "$(cat "$log")" == *" exit=0 $REPO" ]] || fail "the path is not the last field as it is: $(cat "$log")"
  # A newline in the path becomes "?", so that the session stays one line.
  rm -f "$log"
  REPO="$T/a"$'\n'"b"; mkdir -p "$REPO/.git/hooks"; touch "$REPO/.git/config"
  ab_run STUB_SESSION_RC=0 --
  assert_rc 0
  [[ "$(cat "$log")" == *" exit=0 $T/a?b" ]] || fail "a newline in the path is not ?: $(cat "$log")"

  # At a terminal, the message comes after the reset of the terminal.
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  # The plain test repo: script(1) gives the command to a shell, and not
  # each shell reads the quotes that printf %q makes for a newline.
  REPO="$T/repo"
  tty_run '' AB_WARNINGS_ASK=0 STUB_SESSION_RC=139 --
  assert_rc 139
  [[ "$(cat "$T/out")" == *"STUB-SESSION-END$TEST_TERM_RESET"*"the agent crashed"* ]] ||
    fail "the message does not come after the reset"
  return 0
}

test_first_start_offers_login() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  : > "$STUB_DIR/secrets"
  # No question before the session (AB_WARNINGS_ASK=0): a line within 0.5 s
  # of the token is part of the token (lib/agent.sh), so a later Enter for
  # that question would depend on the speed of the start.
  tty_run 'y\nsk-ant-oat01-first\n' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "no Claude Code token yet"
  assert_eq "$(cat "$STUB_DIR/secret-claude_oauth" 2>/dev/null)" sk-ant-oat01-first "stored token"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "the session did not start after the sign-in"
  # Saying no stops with the usual error.
  : > "$STUB_DIR/secrets"
  tty_run 'n\n' --
  assert_rc 1
  assert_out "missing podman secrets: claude_oauth"
}

# --- Trivy ---

test_trivy() {
  setup "${FUNCNAME[0]}"
  ab_run --
  grep -qE 'entrypoint trivy|ab-trivy|WITH_TRIVY' "$STUB_DIR/calls" && fail "Trivy used without AB_TRIVY"
  config "AB_TRIVY=true"
  ab_run AB_UPGRADE=1 --
  assert_rc 0
  grep -q '^podman build .*--build-arg WITH_TRIVY=1' "$STUB_DIR/calls" || fail "image built without Trivy"
  grep -q '^podman run --rm --network ab-egress .* -v ab-trivy:/home/node/.cache/trivy --entrypoint trivy localhost/agentbox image --download-db-only' "$STUB_DIR/calls" \
    || fail "database not updated outside the session"
  local args; args="$(session_args)"
  grep -qx 'ab-trivy:/home/node/.cache/trivy:ro' <<<"$args" || fail "database not read-only in the session"
  grep -qx 'TRIVY_SKIP_DB_UPDATE=true' <<<"$args" || fail "session may download"
  grep -qx 'TRIVY_SKIP_JAVA_DB_UPDATE=true' <<<"$args" || fail "Java database not switched off"
  grep -qx 'TRIVY_DISABLE_TELEMETRY=true' <<<"$args" || fail "telemetry not switched off in the session"
  grep -q 'download-db-only .*--disable-telemetry' "$STUB_DIR/calls" || fail "telemetry not switched off for the update"
  # Within UPDATE_EVERY: no new download.
  ab_run --
  grep -q 'download-db-only' "$STUB_DIR/calls" && fail "database downloaded again within the interval"
  # A removed volume holds no database, however fresh the stamp.
  echo ab-trivy > "$STUB_DIR/volumes_absent"
  ab_run --
  grep -q 'download-db-only' "$STUB_DIR/calls" || fail "database not fetched into a removed volume"
  : > "$STUB_DIR/volumes_absent"
  # An image without Trivy: a clear error.
  ab_run AB_UPDATE=1 STUB_NO_TRIVY=1 --
  assert_rc 1
  assert_out "has no Trivy; rebuild it"
}

# --- squid built here ---

# An image from before the label agentbox.pulled: a rebuild for a setting
# takes its build date as the pull date.
test_image_pulled_date_from_older_image() {
  setup "${FUNCNAME[0]}"
  echo "localhost/agentbox older-fingerprint" > "$STUB_DIR/image_labels"
  ab_run STUB_IMAGE_CREATED=1700000000 --
  assert_rc 0
  grep -q '^podman build.*--label agentbox.pulled=1700000000 -t localhost/agentbox ' "$STUB_DIR/calls" \
    || fail "build date not carried over: $(grep 'podman build' "$STUB_DIR/calls")"
}

test_squid_built_here() {
  setup "${FUNCNAME[0]}"
  ab_run --
  assert_rc 0
  run_line ab-egress | grep -q ' localhost/agentbox-squid$' || fail "egress not on the local squid image: $(run_line ab-egress)"
  grep -q 'pull .*squid' "$STUB_DIR/calls" && fail "squid pulled from a registry"
  ab_run AB_UPGRADE=1 --
  assert_rc 0
  grep -q '^podman build --layers=false --pull --no-cache --label agentbox.build=[0-9a-f]* --label agentbox.pulled=[0-9]* -t localhost/agentbox-squid -f .*/Containerfile.squid ' "$STUB_DIR/calls" \
    || fail "squid not rebuilt on AB_UPGRADE: $(grep 'podman build' "$STUB_DIR/calls")"
}

# The ubuntu/squid image goes only when agentbox's own ab-egress moves off
# it; one that is just there may be yours.
test_old_squid_image_removed() {
  setup "${FUNCNAME[0]}"
  touch "$STUB_DIR/old_squid"
  ab_run --
  assert_rc 0
  grep -q 'rmi .*ubuntu/squid' "$STUB_DIR/calls" && fail "an ubuntu/squid not used by agentbox removed"
  # An ab-egress from before agentbox built its own squid.
  sed -i 's#^ab-egress .*#ab-egress docker.io/ubuntu/squid:latest#' "$STUB_DIR/running"
  ab_run --
  assert_rc 0
  assert_out "docker.io/ubuntu/squid:latest is no longer used"
  run_line ab-egress | grep -q ' localhost/agentbox-squid$' || fail "ab-egress not moved to the local squid"
  grep -qx 'podman rmi docker.io/ubuntu/squid:latest' "$STUB_DIR/calls" || fail "old squid image not removed by name"
  ab_run --
  assert_no_out "ubuntu/squid"
}

test_updates_local_images_age() {
  cu_setup "${FUNCNAME[0]}"
  echo "ab-egress localhost/agentbox-squid" >> "$STUB_DIR/running"
  # Built 40 days ago: a reminder; no registry is asked for a local image.
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      STUB_IMAGE_CREATED="$(( $(date +%s) - 40 * 86400 ))" bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  assert_out "image localhost/agentbox-squid was built on a base pulled 40 days ago"
  assert_out "image localhost/agentbox was built on a base pulled 40 days ago"
  grep -q 'localhost' "$T/urls" 2>/dev/null && fail "registry asked about a local image"
  # An image a module built here (mcp/bb4): reminded too.
  echo "localhost/agentbox-bb4-devtools abc" >> "$STUB_DIR/image_labels"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      STUB_IMAGE_CREATED="$(( $(date +%s) - 40 * 86400 ))" bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  assert_out "image localhost/agentbox-bb4-devtools was built on a base pulled 40 days ago"
  sed -i '/agentbox-bb4-devtools/d' "$STUB_DIR/image_labels"
  # Rebuilt today for a setting, on a base pulled 40 days ago: still reminded.
  echo "localhost/agentbox $(( $(date +%s) - 40 * 86400 ))" > "$STUB_DIR/image_pulled"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      STUB_IMAGE_CREATED="$(date +%s)" bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  assert_out "image localhost/agentbox was built on a base pulled 40 days ago"
  assert_no_out "localhost/agentbox-squid was built"
  assert_no_out "could not check localhost"
}

test_image_rebuilt_when_its_build_changes() {
  setup "${FUNCNAME[0]}"
  ab_run AB_UPGRADE=1 --
  : > "$STUB_DIR/calls"
  ab_run --
  assert_rc 0
  grep -q '^podman build' "$STUB_DIR/calls" && fail "rebuilt without a change"
  # A build setting: only the agentbox image, a cached build, the old one retired.
  config "AB_TRIVY=true"
  ab_run STUB_BUILT_ID=img-2 --
  assert_rc 0
  assert_out "localhost/agentbox was built from another Containerfile or build settings; rebuilding"
  grep -q '^podman build --layers=false .*--build-arg WITH_TRIVY=1 --label agentbox.build=[0-9a-f]* .*-t localhost/agentbox ' "$STUB_DIR/calls" \
    || fail "not rebuilt with Trivy: $(grep 'podman build' "$STUB_DIR/calls")"
  grep -q '^podman build.*--pull' "$STUB_DIR/calls" && fail "a settings rebuild pulled"
  # It keeps the date the base image was pulled, for the age reminder.
  local pulled; pulled="$(awk '$1 == "localhost/agentbox" { print $2 }' "$STUB_DIR/image_pulled")"
  grep -q "^podman build.*--label agentbox.pulled=$pulled -t localhost/agentbox " "$STUB_DIR/calls" \
    || fail "pull date not kept: $(grep 'podman build' "$STUB_DIR/calls")"
  grep -q '^podman build.*agentbox-squid' "$STUB_DIR/calls" && fail "squid rebuilt for an agentbox setting"
  grep -q '^podman rmi img-1$' "$STUB_DIR/calls" || fail "old image not removed"
  : > "$STUB_DIR/calls"
  ab_run --
  grep -q '^podman build' "$STUB_DIR/calls" && fail "rebuilt again without a change"
  # A changed Containerfile.squid: only squid.
  echo "# changed" >> "$AB/Containerfile.squid"
  ab_run --
  grep -q '^podman build.*-t localhost/agentbox-squid ' "$STUB_DIR/calls" || fail "squid not rebuilt after its Containerfile changed"
  grep -q '^podman build.*-t localhost/agentbox ' "$STUB_DIR/calls" && fail "agentbox rebuilt for a squid change"
  return 0
}

# --- agentbox setup ---

# setup_run <input>: agentbox setup with <input> on stdin; output in $T/out.
setup_run() {
  printf '%b' "$1" | env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
    bash "$AB/agentbox" setup > "$T/out" 2>&1
  RC=$?
}
# setup_run_tty <input>: as setup_run, with the standard output and the
# standard error on a terminal (script(1)). The input comes from a file.
# $T/out has no carriage returns.
setup_run_tty() {
  printf '%b' "$1" > "$T/input"
  timeout 60 script -qec "$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
    bash "$AB/agentbox" setup) < $(printf '%q' "$T/input")" /dev/null < /dev/null | sed 's/\r$//' > "$T/out"
  RC=${PIPESTATUS[0]}
}
setup_entry() {  # <name>: its number in the menu
  printf 'q\n' | env HOME="$T/home" PATH="$T/bin:$PATH" bash "$AB/agentbox" setup 2>/dev/null \
    | awk -v n="$1" '$1 ~ /^[0-9]+$/ { for (i = 2; i <= NF; i++) if ($i == n || index($i, n ":") == 1 || index($i, n "=") == 1) { print $1; exit } }'
}

test_setup_edits_config() {
  setup "${FUNCNAME[0]}"
  copy_command
  printf '%s\n' '# mine' 'AB_MCP = ["graylog"] # my note' 'GRAYLOG_URL = "https://g.example/#x"  # a # note' '#AB_TRIVY = true' > "$CFG/config.toml"
  # Under a module: its settings and secrets, and how to change them.
  mkdir -p "$CFG/egress.local.d"; echo 'hosts = ["corp.example"]  # mine' > "$CFG/egress.local.d/corp.toml"
  echo 'hostz = ["x.example"]' > "$CFG/egress.local.d/typo.toml"
  mkdir -p "$CFG/skills.local.d"; echo "url = 'https://example.com/me/skills'" > "$CFG/skills.local.d/mine.toml"
  setup_run "q\n"
  # A skill source by its URL, from the shared .toml files and yours.
  assert_out '\[ \] mattpocock +https://github.com/mattpocock/skills$'
  assert_out '\[ \] mine +\(yours\) https://example.com/me/skills$'
  # An egress group by its hosts, from the shared .toml files and yours; a
  # bad group by its first error.
  assert_out '\[x\] pypi +pypi.org files.pythonhosted.org$'
  assert_out '\[ \] corp +\(yours\) corp.example$'
  assert_out "\\[ \\] typo +\\(yours\\) \\(typo.toml:1: unknown key 'hostz'"
  # The url check (v0.2.1) refuses the fragment, and names the line.
  assert_out "GRAYLOG_URL=https://g.example/#x · secret graylog_basic: MISSING · NOT USABLE: .*config.toml:3: GRAYLOG_URL: .* \\(url\\) · e [0-9]"
  assert_out "GRAFANA_URL NEEDED · GRAFANA_IMAGE \\(default\\) · secret grafana_sa: MISSING · e [0-9]"
  assert_out "TABULARIS_CMD \\(default\\) · TABULARIS_PORT \\(default\\) · e [0-9]"
  secrets graylog_basic
  local grafana graylog trivy services
  grafana="$(setup_entry grafana)"; graylog="$(setup_entry graylog)"; trivy="$(setup_entry AB_TRIVY)"; services="$(setup_entry AB_SERVICES)"
  [[ -n "$grafana" && -n "$graylog" && -n "$trivy" && -n "$services" ]] || fail "entries not found: '$grafana' '$graylog' '$trivy' '$services'"
  # grafana on: its URL (required) and its token; Trivy on from the
  # commented line; a list; a new URL keeps the comment after the value.
  setup_run "$grafana\n\nhttps://grafana.example\nsa-token\n$trivy\n$services\nredis, postgres\ne $graylog\nhttps://g2.example\n\ns\n"
  assert_rc 0
  assert_out "GRAFANA_URL is needed"
  assert_out "stored the Podman secret grafana_sa"
  assert_eq "$(cat "$STUB_DIR/secret-grafana_sa")" sa-token "token"
  assert_eq "$(sed -n 1,4p "$CFG/config.toml")" '# mine
AB_MCP = ["graylog", "grafana"] # my note
GRAYLOG_URL = "https://g2.example"  # a # note
AB_TRIVY = true' "config.toml"
  assert_eq "$(sed -n '5,$p' "$CFG/config.toml" | sort)" 'AB_SERVICES = ["redis", "postgres"]
GRAFANA_URL = "https://grafana.example"' "the new lines"
  assert_eq "$(sed -n 2p "$CFG/config.toml.bak")" 'AB_MCP = ["graylog"] # my note' "backup"
  # run.sh reads it as written: grafana with its URL and secret, Trivy.
  ab_run --
  assert_rc 0
  run_line ab-mcp-grafana | grep -q 'https://grafana.example' || fail "grafana not started from the saved settings"
  session_args | grep -qx 'TRIVY_SKIP_DB_UPDATE=true' || fail "Trivy setting not read"
  # Off again: the line stays, without grafana; Trivy commented out.
  setup_run "$grafana\n$trivy\ns\n"
  grep -qx 'AB_MCP = \["graylog"\] # my note' "$CFG/config.toml" || fail "grafana not removed: $(grep AB_MCP "$CFG/config.toml")"
  assert_eq "$(sed -n 4p "$CFG/config.toml")" '#AB_TRIVY = true' "Trivy off"
  return 0
}

# Values of each type; a value on more lines and a file with an error are
# not changed, and setup says why; the one-time note about config.env.
test_setup_toml_values() {
  setup "${FUNCNAME[0]}"
  copy_command
  echo "AB_MCP=" > "$CFG/config.env"
  printf '%s\n' 'AB_UPDATE_EVERY = 100' 'AB_EGRESS = [' '  "anthropic",' ']' > "$CFG/config.toml"
  local tabularis checks every openai
  tabularis="$(setup_entry tabularis)"; checks="$(setup_entry AB_CHECK_UPDATES)"; every="$(setup_entry AB_UPDATE_EVERY)"; openai="$(setup_entry openai)"
  # A command with quotes and a backslash, a flag that is on by default
  # turned off, a number.
  setup_run "e $tabularis\nmy \"tab\" c:\\\\x\n\n$checks\n$every\n200\ns\n"
  assert_rc 0
  assert_out "setup now saves your settings only in .*config.toml"
  assert_eq "$(sed -n 1,4p "$CFG/config.toml")" 'AB_UPDATE_EVERY = 200
AB_EGRESS = [
  "anthropic",
]' "config.toml"
  assert_eq "$(sed -n '5,$p' "$CFG/config.toml" | sort)" 'AB_CHECK_UPDATES = false
TABULARIS_CMD = "my \"tab\" c:\\x"' "the new lines"
  assert_eq "$(cat "$CFG/config.env")" "AB_MCP=" "config.env"
  # It reads back as typed.
  assert_eq "$(SCRIPT_DIR="$AB" XDG_CACHE_HOME="$T/home/.cache"; source "$AB/lib/toml.sh"
    declare -A v=(); toml_load config "$CFG/config.toml" v; echo "${v[TABULARIS_CMD]}")" 'my "tab" c:\x' "read back"
  # Back on: true. The note comes once.
  setup_run "$checks\ns\n"
  grep -qx 'AB_CHECK_UPDATES = true' "$CFG/config.toml" || fail "flag not on: $(grep AB_CHECK "$CFG/config.toml")"
  assert_no_out "setup now saves your settings only"
  # A value on more lines: not changed, and setup says why.
  setup_run "$openai\ns\nq\ny\n"
  assert_out "config.toml:2: the value of AB_EGRESS is on more than one line"
  assert_out "could not write"
  grep -q openai "$CFG/config.toml" && fail "AB_EGRESS changed"
  # A file with an error: shown, and the menu continues.
  echo 'AB_TRIVY = yes' >> "$CFG/config.toml"
  setup_run "$every\n300\ns\nq\ny\n"
  assert_out "config.toml:7: "
  assert_out "Other settings"
  assert_out "could not write"
  grep -q 300 "$CFG/config.toml" && fail "a file with an error changed"
  return 0
}

# The save of the menu: the word "unset" as a value, and a setting of a
# module that keeps the form of its line (an array, a number). A comment
# in words that starts like a key stays.
test_setup_save_forms() {
  setup "${FUNCNAME[0]}"
  copy_command
  printf '%s\n' '#GH_TOOLSETS = ["repos"]' '#TABULARIS_PORT = 47821' 'GRAFANA_URL = "x"' \
    '# AB_SERVICES = names of containers' > "$CFG/config.toml"
  local gh tab graf svc trivy inode
  gh="$(setup_entry github)"; tab="$(setup_entry tabularis)"; graf="$(setup_entry grafana)"
  svc="$(setup_entry AB_SERVICES)"; trivy="$(setup_entry AB_TRIVY)"
  setup_run "e $gh\nrepos, issues\n\n\ne $tab\n\n5000\ne $graf\nunset\n\n$svc\nredis\ns\n"
  assert_rc 0
  assert_eq "$(cat "$CFG/config.toml")" 'GH_TOOLSETS = ["repos", "issues"]
TABULARIS_PORT = 5000
GRAFANA_URL = "unset"
# AB_SERVICES = names of containers
AB_SERVICES = ["redis"]' "config.toml"
  # A key without a value: its line becomes a comment. A change keeps the
  # mode of the file, and a new file takes its place: the inode changes.
  chmod 640 "$CFG/config.toml"
  inode="$(stat -c %i "$CFG/config.toml")"
  setup_run "e $gh\n-\n\n\ns\n"
  assert_rc 0
  assert_eq "$(sed -n 1p "$CFG/config.toml")" '#GH_TOOLSETS = ["repos", "issues"]' "the key without a value"
  assert_eq "$(stat -c %a "$CFG/config.toml")" 640 "the mode after a change"
  [[ "$(stat -c %i "$CFG/config.toml")" != "$inode" ]] || fail "the save wrote the file in place, not through a new file"
  # A change and its undo: nothing to save, and no work copy, also in a
  # directory that agentbox cannot write.
  cp -p "$CFG/config.toml" "$T/c.before"
  chmod 555 "$CFG"
  setup_run "$trivy\n$trivy\ns\n"
  chmod 755 "$CFG"
  assert_rc 0
  assert_out "agentbox: nothing to save"
  cmp -s "$T/c.before" "$CFG/config.toml" || fail "a change and its undo changed the file"
  if compgen -G "$CFG/config.toml.*" | grep -v '\.bak$' >/dev/null; then fail "a work copy is left: $(compgen -G "$CFG/config.toml.*")"; fi
}

# A save that cannot write config.toml says so, keeps the changes, and
# the menu goes on: q asks about the changes.
test_setup_save_write_fails() {
  setup "${FUNCNAME[0]}"
  copy_command
  local svc
  svc="$(setup_entry AB_SERVICES)"
  chmod 555 "$CFG"
  setup_run "$svc\nredis\ns\nq\ny\n"
  chmod 755 "$CFG"
  assert_rc 0
  assert_out "^> error: could not write $CFG/config.toml; nothing saved$"
  assert_out "quit without saving the changes\? \[y/N\] $"
  if grep -q redis "$CFG/config.toml"; then fail "config.toml changed"; fi
}

# A Podman secret that cannot be stored stays a change: the save says so,
# and q asks about it. The settings are saved.
test_setup_save_secret_fails() {
  setup "${FUNCNAME[0]}"
  copy_command
  local graf
  graf="$(setup_entry grafana)"
  STUB_SECRET_CREATE_FAIL=1 setup_run "e $graf\nhttps://g.example\nsa-tok\ns\nq\ny\n"
  assert_rc 0
  assert_out "^error: could not store the Podman secret grafana_sa$"
  assert_no_out "stored the Podman secret grafana_sa"
  assert_no_out "the next agentbox start applies it"
  assert_out "secret grafana_sa: new"
  assert_out "quit without saving the changes\? \[y/N\] $"
  grep -q 'GRAFANA_URL = "https://g.example"' "$CFG/config.toml" || fail "the setting is not saved"
}

# A new value of a Secret that exists replaces it: podman secret create
# --replace, and on podman before 4.7 podman secret rm, then create.
test_setup_save_secret_replace() {
  setup "${FUNCNAME[0]}"
  copy_command
  local graf old
  graf="$(setup_entry grafana)"
  config 'GRAFANA_URL=https://g.example'
  for old in "" 1; do
    secrets grafana_sa
    printf 'old' > "$STUB_DIR/secret-grafana_sa"
    : > "$STUB_DIR/calls"
    STUB_OLD_PODMAN="$old" setup_run "e $graf\n\nnew-$old\ns\n"
    assert_rc 0
    assert_out "agentbox: stored the Podman secret grafana_sa$"
    assert_eq "$(cat "$STUB_DIR/secret-grafana_sa")" "new-$old" "the new value (STUB_OLD_PODMAN='$old')"
    if [[ -z "$old" ]]; then
      grep -qx 'podman secret create --replace grafana_sa -' "$STUB_DIR/calls" || fail "no create --replace:"$'\n'"$(cat "$STUB_DIR/calls")"
    else
      assert_eq "$(grep -E '^podman secret (rm|create) grafana_sa' "$STUB_DIR/calls")" 'podman secret rm grafana_sa
podman secret create grafana_sa -' "rm, then create (podman before 4.7)"
    fi
  done
}

# A change that the file has already when the save comes (another process
# wrote it): no new file, no .bak and no "saved".
test_setup_save_no_byte_change() {
  setup "${FUNCNAME[0]}"
  copy_command
  local svc
  config 'AB_SERVICES=postgres'
  svc="$(setup_entry AB_SERVICES)"
  fifo_setup_start
  fifo_send "$svc\nredis\n"
  fifo_wait "AB_SERVICES=redis " || { fifo_setup_end; return 0; }
  printf '%s\n' 'AB_SERVICES = ["redis"]' > "$CFG/config.toml"
  fifo_send "s\n"
  fifo_setup_end
  assert_rc 0
  assert_out "the next agentbox start applies it"
  assert_no_out "agentbox: saved"
  if [[ -e "$CFG/config.toml.bak" ]]; then fail "a .bak came"; fi
}

# The .bak file keeps the time of the old file, as cp -p did.
test_setup_save_bak_time() {
  setup "${FUNCNAME[0]}"
  copy_command
  local svc
  config 'AB_SERVICES=postgres'
  touch -d '2020-01-02 03:04:05' "$CFG/config.toml"
  svc="$(setup_entry AB_SERVICES)"
  setup_run "$svc\nredis\ns\n"
  assert_rc 0
  assert_eq "$(stat -c %Y "$CFG/config.toml.bak")" "$(date -d '2020-01-02 03:04:05' +%s)" "the time of the .bak"
}

# A SIGTERM during the save removes the work copy, and the status is 130.
# The example of config.toml is a FIFO: the save waits in its read, with
# the work copy made.
test_setup_save_signal() {
  setup "${FUNCNAME[0]}"
  copy_command
  local svc i pid
  svc="$(setup_entry AB_SERVICES)"
  rm -f "$CFG/config.toml" "$AB/config.toml.example"
  mkfifo "$AB/config.toml.example"
  fifo_setup_start
  fifo_send "$svc\nredis\ns\n"
  for i in $(seq 100); do compgen -G "$CFG/config.toml.*" >/dev/null && break; sleep 0.1; done
  compgen -G "$CFG/config.toml.*" >/dev/null || fail "no work copy"
  pid="$(setup_main_pid)"
  kill -TERM "$pid"
  fifo_setup_end
  assert_eq "$RC" 130 "the exit status"
  if compgen -G "$CFG/config.toml*" >/dev/null; then fail "files are left: $(compgen -G "$CFG/config.toml*")"; fi
}

# The hidden prompt of a Secret: the terminal shows no echo of the value,
# also when it comes at once after the prompt. A SIGTERM at the prompt
# puts the echo back before the menu stops.
test_setup_secret_prompt_echo() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local graf
  graf="$(setup_entry grafana)"
  FIFO_TTY=1 FIFO_PTY=1 FIFO_WRAP='@CMD@; echo "status $?"; stty -a' fifo_setup_start
  fifo_send "e $graf\nhttps://g.example\n"
  fifo_wait "secret grafana_sa for grafana .*hidden; Enter: later\): $" || { fifo_setup_end; return 0; }
  fifo_send "topsecret-xyz\n"
  fifo_wait "secret grafana_sa: new" || { fifo_setup_end; return 0; }
  fifo_send "e $graf\n\n"
  fifo_wait "secret grafana_sa is entered, not saved yet; .*Enter keeps it\): $" || { fifo_setup_end; return 0; }
  kill -TERM "$(setup_main_pid)"
  fifo_wait "^status 143$" || { fifo_setup_end; return 0; }
  fifo_wait " echo " || { fifo_setup_end; return 0; }
  fifo_setup_end
  assert_no_out "topsecret-xyz"
  assert_no_out " -echo "
}

# A SIGTERM that the caller ignored stays ignored: at the hidden prompt,
# at the prompt of the menu after it, and after a save that fails.
test_setup_ignored_signal_stays_ignored() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local graf
  graf="$(setup_entry grafana)"
  FIFO_TTY=1 FIFO_PTY=1 FIFO_WRAP="trap '' TERM; @CMD@; echo \"status \$?\"" fifo_setup_start
  fifo_send "e $graf\nhttps://g.example\n"
  fifo_wait "secret grafana_sa for grafana .*hidden; Enter: later\): $" || { fifo_setup_end; return 0; }
  kill -TERM "$(setup_main_pid)"
  sleep 0.5
  fifo_send "\n"
  fifo_wait_n 2 "; s: save; q: quit$" || { fifo_setup_end; return 0; }
  kill -TERM "$(setup_main_pid)"
  sleep 0.5
  chmod 555 "$CFG"
  fifo_send "s\n"
  fifo_wait "nothing saved$" || { chmod 755 "$CFG"; fifo_setup_end; return 0; }
  chmod 755 "$CFG"
  fifo_wait_n 3 "; s: save; q: quit$" || { fifo_setup_end; return 0; }
  kill -TERM "$(setup_main_pid)"
  sleep 0.5
  fifo_send "q\ny\n"
  # The pty can show the reply y and the status on the line of the prompt.
  fifo_wait "status 0$" || { fifo_setup_end; return 0; }
  fifo_setup_end
  assert_out "quit without saving the changes\? \[y/N\]"
}

# The value of mcp_secret_value loses the new lines at its end, as $(...)
# of bash did.
test_setup_script_secret_value_newline() {
  setup "${FUNCNAME[0]}"
  copy_command
  local sv
  manifest_module sv 'format = 1' '[secrets.tok]' '[[servers]]' 'name = "sv"' 'url = "https://sv.example/mcp"'
  printf '%s\n' 'mcp_secret_value() { echo "v-$2"; echo; }' > "$CFG/mcp.local/sv/mcp.sh"
  sv="$(setup_entry sv)"
  setup_run "e $sv\nx\ns\n"
  assert_rc 0
  assert_out "agentbox: stored the Podman secret sv_tok$"
  printf 'v-x' | cmp -s - "$STUB_DIR/secret-sv_tok" || fail "the stored value: $(od -c "$STUB_DIR/secret-sv_tok")"
}

test_setup_quit_and_new_config() {
  setup "${FUNCNAME[0]}"
  copy_command
  cp "$ROOT/config.toml.example" "$AB/"
  config "AB_MCP="
  local grafana; grafana="$(setup_entry grafana)"
  # Changes, then q and yes: nothing written, no secret.
  setup_run "$grafana\nhttps://grafana.example\nsa-token\nq\ny\n"
  assert_eq "$(cat "$CFG/config.toml")" "AB_MCP = []" "config.toml after quitting"
  [[ -e "$STUB_DIR/secret-grafana_sa" ]] && fail "secret created without saving"
  # No config.toml yet: made from the example, its commented lines used.
  rm "$CFG/config.toml"
  setup_run "$grafana\nhttps://grafana.example\n\ns\n"
  assert_rc 0
  assert_eq "$(diff "$AB/config.toml.example" "$CFG/config.toml" | grep '^[<>]')" '< #AB_MCP = ["grafana", "graylog", "github", "woodpecker", "tabularis", "dbhub", "bb4"]
> AB_MCP = ["grafana"]
< #GRAFANA_URL = "https://grafana.example.internal"
> GRAFANA_URL = "https://grafana.example"' "the new config.toml"
  assert_eq "$(stat -c %a "$CFG/config.toml")" 600 "mode of the new config.toml"
}

# Secrets through the menu: a module makes the value from what you type
# (graylog: base64 of <token>:token); e replaces one that exists, Enter
# keeps it; spaces inside stay.
test_setup_secrets() {
  setup "${FUNCNAME[0]}"
  copy_command
  local graylog grafana
  graylog="$(setup_entry graylog)"; grafana="$(setup_entry grafana)"
  setup_run "$graylog\nhttps://g.example\n glt_abc \ns\n"
  assert_rc 0
  assert_out "a Graylog API token of a read-only user"
  assert_eq "$(cat "$STUB_DIR/secret-graylog_basic")" "$(printf 'glt_abc:token' | base64 -w0)" "graylog secret"
  # e: the stored secret is replaced only for a new value.
  setup_run "e $graylog\n\n\ns\n"
  assert_out "secret graylog_basic is stored; a new value replaces it"
  assert_out "nothing to save"
  setup_run "e $graylog\n\nglt new\ns\n"
  assert_eq "$(cat "$STUB_DIR/secret-graylog_basic")" "$(printf 'glt new:token' | base64 -w0)" "replaced secret"
  # On, settings and token typed, off again: none of it is saved.
  setup_run "$grafana\nhttps://grafana.example\nsa-token\n$grafana\ns\n"
  [[ -e "$STUB_DIR/secret-grafana_sa" ]] && fail "secret of a module turned off stored"
  grep -q GRAFANA_URL "$CFG/config.toml" && fail "setting of a module turned off saved"
  # github: the secret of an owner typed into GH_OWNERS is asked for at once.
  local github; github="$(setup_entry github)"
  setup_run "$github\n\nacme\nghp_main\nghp_acme\ns\n"
  assert_out "secret github_pat_acme for github \(a fine-grained personal access token with resource owner acme"
  # A list setting: setup writes an array.
  grep -qxF 'GH_OWNERS = ["acme"]' "$CFG/config.toml" || fail "GH_OWNERS not saved: $(grep GH_OWNERS "$CFG/config.toml")"
  assert_eq "$(cat "$STUB_DIR/secret-github_pat_acme")" "ghp_acme" "owner secret"
  # The token of an owner in config.toml shows as MISSING at once, before
  # any change in the menu.
  rm -f "$STUB_DIR/secret-github_pat_acme"; sed -i '/^github_pat_acme$/d' "$STUB_DIR/secrets"
  setup_run "q\n"
  assert_out "secret github_pat_acme: MISSING"
  # An owner typed, its token typed, then the owner changed: that token is
  # not stored, and the save says so.
  rm -f "$STUB_DIR/secret-github_pat_old"
  setup_run "e $github\n\nold\n\nghp_old\ne $github\n\nacme\n\n\ns\n"
  [[ -e "$STUB_DIR/secret-github_pat_old" ]] && fail "the token of a dropped owner stored"
  assert_out "not storing the Podman secret github_pat_old"
  # e on an entry that is not a module changes nothing.
  local anthropic; anthropic="$(setup_entry anthropic)"
  setup_run "e $anthropic\ns\n"
  assert_out "e is for MCP modules"
  assert_out "nothing to save"
  # The mcp_secret_value of a manifest module runs through mcp_bind. It
  # gets the name of the module and the values of its settings.
  manifest_module sv 'format = 1' '[settings.SV_SITE]' '[secrets.tok]' 'help = "The token"' \
    '[[servers]]' 'name = "sv"' 'url = "https://sv.example/mcp"'
  printf '%s\n' 'echo "sv is sourced"' 'mcp_secret_value() { printf "made:%s:%s:%s" "$2" "$MCP_NAME" "$SV_SITE"; }' > "$CFG/mcp.local/sv/mcp.sh"
  echo 'SV_SITE = "acme"' >> "$CFG/config.toml"
  local sv; sv="$(setup_entry sv)"
  setup_run "$sv\n\nabc\ns\n"
  assert_eq "$(cat "$STUB_DIR/secret-sv_tok" 2>/dev/null)" "made:abc:sv:acme" "secret of a manifest module"
  return 0
}

# A manifest module whose mcp.sh does not parse cannot make a secret: the
# menu says so, and stores nothing.
test_setup_secret_of_broken_module() {
  setup "${FUNCNAME[0]}"
  copy_command
  manifest_module bad 'format = 1' '[secrets.tok]' 'help = "The token"' \
    '[[servers]]' 'name = "bad"' 'url = "https://bad.example/mcp"'
  printf '%s\n' 'mcp_secret_value() { printf "made:%s" "$2"; }' 'if then' > "$CFG/mcp.local/bad/mcp.sh"
  local bad; bad="$(setup_entry bad)"
  [[ -n "$bad" ]] || { fail "module bad not in the menu"; return 0; }
  setup_run "$bad\nabc\ns\n"
  assert_out "secret bad_tok for bad"
  assert_out "module bad cannot make the secret from that; not stored"
  [[ -e "$STUB_DIR/secret-bad_tok" ]] && fail "the secret of a module whose mcp.sh does not parse stored"
  return 0
}

# A config.toml that is a link stays one; a module setting in the
# environment counts, and is named.
test_setup_link_and_environment() {
  setup "${FUNCNAME[0]}"
  copy_command
  mkdir -p "$T/dotfiles"
  echo "AB_MCP = []" > "$T/dotfiles/agentbox.toml"
  ln -sf "$T/dotfiles/agentbox.toml" "$CFG/config.toml"
  local grafana; grafana="$(setup_entry grafana)"
  printf '%b' "$grafana\n\n\ns\n" | env HOME="$T/home" PATH="$T/bin:$PATH" GRAFANA_URL=https://env.example \
    bash "$AB/agentbox" setup > "$T/out" 2>&1
  assert_out "GRAFANA_URL=https://env.example \\(environment\\)"
  assert_out "Note: set in your environment, which wins over config.toml: GRAFANA_URL"
  assert_no_out "GRAFANA_URL is needed"
  [[ -L "$CFG/config.toml" ]] || fail "the link became a file"
  grep -qx 'AB_MCP = \["grafana"\]' "$T/dotfiles/agentbox.toml" || fail "the linked file not edited"
}

# Values trimmed; a name run.sh would reject cannot be turned on; loose
# input is read right; a first save that fails leaves no config.toml.
test_setup_values_names_input() {
  setup "${FUNCNAME[0]}"
  copy_command
  mkdir -p "$CFG/egress.local.d"; echo 'hosts = ["corp.example"]' > "$CFG/egress.local.d/corp.net.toml"
  local services forward corp graylog
  services="$(setup_entry AB_SERVICES)"; forward="$(setup_entry AB_FORWARD)"
  corp="$(setup_entry corp.net)"; graylog="$(setup_entry graylog)"
  setup_run " $services \n  redis  \n$forward\ndb=x:1,mq=y:2\n$corp\ne 1 2\ns\n"
  assert_out "corp.net .*cannot be used"
  assert_out "'corp.net' cannot be used"
  assert_out "a number, e <number>, g, s or q"
  grep -qx 'AB_SERVICES = \["redis"\]' "$CFG/config.toml" || fail "value not trimmed: $(grep AB_SERVICES "$CFG/config.toml")"
  grep -qx 'AB_FORWARD = \["db=x:1", "mq=y:2"\]' "$CFG/config.toml" || fail "list: $(grep AB_FORWARD "$CFG/config.toml")"
  grep -q corp "$CFG/config.toml" && fail "a rejected name saved"
  # Only a secret typed: the menu says so, and calls it not saved yet.
  setup_run "e $graylog\nhttps://g.example\ntok\ne $graylog\n\n\nq\ny\n"
  assert_out "(changed, not saved)"
  assert_out "secret graylog_basic is entered, not saved yet"
  # An unset AB_EGRESS toggled off and on again stays unset.
  local openai; openai="$(setup_entry openai)"
  setup_run "$openai\n$openai\ns\n"
  assert_out "nothing to save"
  grep -q '^AB_EGRESS' "$CFG/config.toml" && fail "AB_EGRESS pinned"
  # A file name with a space is one name, and cannot be used; a module that
  # cannot be read cannot be turned on.
  echo 'hosts = ["x"]' > "$CFG/egress.local.d/my group.toml"
  manifest_module broken 'format = 1' 'colour = "red"' '[[servers]]' 'name = "broken"' 'url = "https://broken.example/mcp"'
  local broken; broken="$(setup_entry broken)"
  setup_run "$broken\ns\n"
  assert_out "my group .*cannot be used"
  assert_out "module broken: .*colour.*; not turned on"
  assert_out "nothing to save"
  # A module run.sh would leave out for its own check (mcp_check): shown
  # in the menu and when it is turned on.
  rm -r "$CFG/mcp.local/broken"
  manifest_module odd 'format = 1' '[settings.ODD_PORT]' '[[servers]]' 'name = "odd"' 'url = "https://odd.example/mcp"'
  printf '%s\n' 'mcp_check() { [[ "${ODD_PORT:-1}" == 1 ]] || echo "ODD_PORT must be 1"; }' > "$CFG/mcp.local/odd/mcp.sh"
  local odd; odd="$(setup_entry odd)"
  setup_run "$odd\n2\nq\ny\n"
  assert_out "note: agentbox leaves odd out of the start until this is fixed: ODD_PORT must be 1"
  assert_out "NOT USABLE: ODD_PORT must be 1"
  rm -r "$CFG/mcp.local/odd"
  # The mcp_check of a manifest module runs through mcp_bind.
  manifest_module chk 'format = 1' '[[servers]]' 'name = "chk"' 'url = "https://chk.example/mcp"'
  printf '%s\n' 'echo "chk is sourced"' 'mcp_check() { echo "CHK is bad"; }' > "$CFG/mcp.local/chk/mcp.sh"
  setup_run "q\n"
  assert_out "NOT USABLE: CHK is bad"
  rm -r "$CFG/mcp.local/chk"
  # No config.toml and the directory not writable: nothing left behind.
  cp "$ROOT/config.toml.example" "$AB/"
  rm "$CFG/config.toml"*
  chmod a-w "$CFG"
  setup_run "$services\nredis\ns\nq\ny\n"
  chmod u+w "$CFG"
  assert_out "could not write"
  [[ -e "$CFG/config.toml" ]] && fail "config.toml left by a failed save"
  return 0
}

# A module that cannot be read (mcp_load gives status 2): the menu shows
# the reason of the start in its line, at e <number> and at the toggle. It
# shows no note of setup_module_warn for it.
test_setup_unreadable_module_reason() {
  setup "${FUNCNAME[0]}"
  copy_command
  local case why n value=()
  # A bad format (not TOML), an unknown key, an empty server URL, and a bad
  # value of a setting. The menu reads the bad value only at its second
  # mcp_load, with the settings of config.toml: a file name with a space
  # (bad-value).
  printf 'ca\n' > "$T/a b"
  for case in format key url value; do
    rm -rf "$CFG/mcp.local/bad"
    value=()
    case "$case" in
      format) manifest_module bad 'format = 1' 'description = "Bad' '[[servers]]' 'name = "bad"' 'url = "https://bad.example/mcp"' ;;
      key) manifest_module bad 'format = 1' 'colour = "red"' '[[servers]]' 'name = "bad"' 'url = "https://bad.example/mcp"' ;;
      url) manifest_module bad 'format = 1' '[[servers]]' 'name = "bad"' 'url = ""' ;;
      value) manifest_module bad 'format = 1' '[settings.BAD_CA]' 'check = "file"' \
               '[[servers]]' 'name = "bad"' 'url = "https://bad.example/{BAD_CA}"'
             value=("BAD_CA = \"$T/a b\"") ;;
    esac
    # The reason of the start.
    : > "$CFG/config.toml"; config "AB_MCP=bad" ${value[@]+"${value[@]}"}
    ab_run --
    why="$(sed -n "s/.*MCP module 'bad' left out of this session: //p" "$T/out" | head -1)"
    [[ -n "$why" ]] || { fail "$case: the start gives no reason"; continue; }
    [[ "$case" == key ]] && [[ "$why" != *colour* ]] && fail "$case: the reason does not name the key: $why"
    [[ "$case" == url ]] && [[ "$why" != *"servers.0.url: the URL is empty (empty-url)" ]] && fail "$case: the reason is not empty-url: $why"
    [[ "$case" == value ]] && [[ "$why" != *bad-value* ]] && fail "$case: the reason is not bad-value: $why"
    # The menu shows the same reason, with the module turned off.
    : > "$CFG/config.toml"; config ${value[@]+"${value[@]}"}
    n="$(setup_entry bad)"
    setup_run "e $n
$n
s
"
    grep -qF -- "$(printf '%3d [ ] %-14s (%s)' "$n" bad "$why")" "$T/out" || fail "$case: the line lacks the reason: $why"
    grep -F -- "module bad: $why" "$T/out" | grep -qvF "not turned on" || fail "$case: e $n lacks the reason: $why"
    grep -qF -- "module bad: $why; not turned on" "$T/out" || fail "$case: the toggle lacks the reason: $why"
    assert_no_out "cannot be read|note: agentbox leaves bad out"
    assert_out "nothing to save"
  done
  return 0
}

# A set value whose field gives an empty server URL (empty-field): the
# module is NOT USABLE with the reason of the start, and e <number> asks
# for the setting, so that you can correct it.
test_setup_empty_field() {
  setup "${FUNCNAME[0]}"
  copy_command
  manifest_module c 'format = 1' '[settings.C_URL]' 'check = "url"' '[[servers]]' 'name = "c"' 'url = "{C_URL.port}"'
  config "AB_MCP=c" "C_URL=https://c.example/mcp"
  local n; n="$(setup_entry c)"
  [[ -n "$n" ]] || { fail "no entry of c"; return 0; }
  setup_run "q\n"
  assert_out "C_URL=https://c.example/mcp · NOT USABLE: $CFG/config.toml:[0-9]+: C_URL: the value gives no port for servers.0.url \\(empty-field\\) · e $n"
  setup_run "e $n\nhttps://c.example:8080/mcp\ns\n"
  assert_rc 0
  assert_out "C_URL \\(setting of c, optional"
  grep -qx 'C_URL = "https://c.example:8080/mcp"' "$CFG/config.toml" || fail "the corrected URL not saved: $(grep C_URL "$CFG/config.toml")"
  setup_run "q\n"
  assert_no_out "NOT USABLE"
}

# A module.toml with a terminal control character in a quoted key: the
# warning of the start and the lines of the menu show its visible form, and
# none of these lines has a raw control character.
test_control_character_in_module_text() {
  setup "${FUNCNAME[0]}"
  copy_command
  manifest_module c 'format = 1' '[[servers]]' 'name = "c"' 'url = "https://c.example/mcp"' \
    '"\u001b]0;x\u0007\u009b\u202e" = 1'
  config "AB_MCP=c"
  local raw=$'[\x01-\x08\x0b-\x1f\x7f]\\|\xc2[\x80-\x9f]\\|\xe2\x80[\x8e\x8f\xaa-\xae]\\|\xe2\x81[\xa6-\xa9]\\|\xd8\x9c'
  ab_run --
  assert_skipped c
  assert_out "unknown key 'servers\\.0\\.\\\\x1b]0;x\\\\x07\\\\x9b<U\\+202E>'"
  LC_ALL=C grep -q "$raw" "$T/out" && fail "start: a raw control character in the output"
  setup_run "q\n"
  assert_out "unknown key 'servers\\.0\\.\\\\x1b]0;x\\\\x07\\\\x9b<U\\+202E>'"
  LC_ALL=C grep -q "$raw" "$T/out" && fail "setup: a raw control character in the menu"
  return 0
}

# agentbox setup: a typed value with a terminal control character (a
# pasted U+200E) is refused at once, and the prompt asks again. A value
# from the environment shows its visible form in the status line.
test_setup_value_control_character() {
  setup "${FUNCNAME[0]}"
  copy_command
  manifest_module c 'format = 1' '[settings.C_URL]' 'check = "url"' '[[servers]]' 'name = "c"' 'url = "{C_URL}"'
  config "AB_MCP=c" "C_URL=https://c.example/mcp"
  local n; n="$(setup_entry c)"
  [[ -n "$n" ]] || { fail "no entry of c"; return 0; }
  setup_run "e $n\nhttps://c.example/x\xe2\x80\x8e\nhttps://c.example/caf\xe9\nhttps://c.example/y\ns\n"
  assert_rc 0
  assert_out "a value without control characters"
  # A byte that is not UTF-8 (a terminal in Latin-1) has its own reason.
  assert_out "a value in UTF-8: this value has bytes that are not UTF-8"
  assert_no_out "could not set"
  grep -qx 'C_URL = "https://c.example/y"' "$CFG/config.toml" || fail "the second value not saved: $(grep C_URL "$CFG/config.toml")"
  C_URL=$'https://c\e]0;x\a\xe2\x80\xae' setup_run "q\n"
  assert_out "C_URL=https://c\\\\x1b]0;x\\\\x07<U\\+202E> \\(environment\\)"
  LC_ALL=C grep -q $'\e\\|\a\\|\xe2\x80\xae' "$T/out" && fail "a raw control character in the status line"
  return 0
}

# --- The line menu byte by byte ----------------------------------------------
# The sections of agentbox setup that are not about Modules (skill sources,
# pi extensions, egress groups, other settings) keep their text byte by
# byte. The golden files came from the menu in bash, before the move of
# these sections to Go (ticket 22). One change is on purpose: a number
# that is no entry, such as 0, gives no message of sed. If a change of the
# menu is on purpose, do these steps:
#   1. Write the golden files again:
#      GOLDEN_UPDATE=1 bash tests/run.sh setup_golden
#   2. Read the diff of tests/golden/setup-*.
#   3. Name each change in the ticket.

# setup_golden_check <case>: the output of the last setup_run, and then
# config.toml, against tests/golden/setup-<case>. $T becomes <T>.
setup_golden_check() {
  local want="$ROOT/tests/golden/setup-$1" got="$T/setup-$1" v
  v="$(printf '%s' "$T" | sed 's/[][\\.*^$|/]/\\&/g')"
  { cat "$T/out"; echo "--- config.toml (exit status $RC)"; cat "$CFG/config.toml"; } | sed "s/$v/<T>/g" > "$got"
  if [[ "${GOLDEN_UPDATE:-}" == 1 ]]; then
    cp "$got" "$want"
  elif ! diff -u "$want" "$got" > "$T/setup.diff"; then
    fail "the menu differs from tests/golden/setup-$1 (-golden, +menu):"$'\n'"$(sed 's/^/      | /' "$T/setup.diff")"
  fi
}

# setup_golden_files: fixed shared files and files of yours, so that the
# golden files do not change when agentbox adds a shared Module, group or
# source. One Module of yours comes before the sections of the test.
setup_golden_files() {
  local d
  find "$AB/mcp" -mindepth 1 -maxdepth 1 ! -name context7 -exec rm -rf {} +
  for d in egress.d skills.d pi-extensions.d; do rm -f "$AB/$d"/*.toml; done
  manifest_module mod 'format = 1' 'description = "My module"' '[[servers]]' 'name = "mod"' 'url = "https://mod.example/mcp"'
  printf '%s\n' 'hosts = ["api.anthropic.com"]' > "$AB/egress.d/anthropic.toml"
  printf '%s\n' 'hosts = ["proxy.golang.org", "sum.golang.org"]' > "$AB/egress.d/go.toml"
  printf '%s\n' 'hosts = ["pypi.org"]' > "$AB/egress.d/pypi.toml"
  printf 'hosts = [%s]\n' "$(printf '"h%s.example.com", ' {1..9})\"last.example.com\"" > "$AB/egress.d/many.toml"
  printf '%s\n' 'hosts = ["shared.example"]' > "$AB/egress.d/corp.toml"
  mkdir -p "$CFG/egress.local.d" "$CFG/skills.local.d" "$CFG/pi-extensions.local.d"
  printf '%s\n' 'hosts = ["corp.example"]' > "$CFG/egress.local.d/corp.toml"
  printf '%s\n' 'hostz = ["x.example"]' > "$CFG/egress.local.d/typo.toml"
  printf '%s\n' 'hosts = ["x.example"]' > "$CFG/egress.local.d/my group.toml"
  printf '%s\n' 'hosts = ["caf'$'\xc3\xa9''.example"]' > "$CFG/egress.local.d/Upper.toml"
  # An old file that the conversion refuses: it stays, and hides the
  # shared file of its name.
  printf '%s\n' 'not a host line =' > "$CFG/egress.local.d/pypi.conf"
  printf '%s\n' 'not a host line =' > "$CFG/egress.local.d/legacy.conf"
  printf '%s\n' "url = 'https://example.com/one/skills'" > "$AB/skills.d/one.toml"
  printf '%s\n' "url = 'https://example.com/me/skills'" > "$CFG/skills.local.d/mine.toml"
  printf '%s\n' "url = 'https://example.com/ext'" > "$AB/pi-extensions.d/ext.toml"
  printf '%s\n' "uri = 'https://example.com/bad'" > "$CFG/pi-extensions.local.d/bad.toml"
}

# The menu with no change, then a visit that uses each kind of entry and
# each check of a value, and a save.
test_setup_golden_visit() {
  setup "${FUNCNAME[0]}"
  copy_command
  setup_golden_files
  config "AB_SKILLS=mine" "AB_UPDATE_EVERY=100" 'AB_TRIVY = false'
  setup_run "q\n"
  setup_golden_check menu
  local skill ext anthropic many group llm every forward trivy checks services python gover
  skill="$(setup_entry one)"; ext="$(setup_entry ext)"; anthropic="$(setup_entry anthropic)"
  many="$(setup_entry many)"; group="$(setup_entry 'my')"; llm="$(setup_entry AB_LLM_LOCAL_PORT)"
  every="$(setup_entry AB_UPDATE_EVERY)"; forward="$(setup_entry AB_FORWARD)"; trivy="$(setup_entry AB_TRIVY)"
  checks="$(setup_entry AB_CHECK_UPDATES)"; services="$(setup_entry AB_SERVICES)"; python="$(setup_entry AB_PYTHON_VERSIONS)"
  gover="$(setup_entry AB_GO_VERSION)"
  # The port: the bounds 1024 and 65535. The seconds: no 0 first. A NUL
  # byte in a reply goes, as read of bash drops it.
  setup_run "e $skill\na$ext\ne 1\n999\n0\n$group\n$anthropic\n$many\n$skill\n$ext\n$trivy\n$checks\n$trivy\n$services\n redis, postgres \n$llm\n80\n1023\n65536\n99999\n0800\n65535\n$llm\n1024\n$every\n007\n1x\n-\n$forward\na\x01b\nx\xe9\n\n$gover\n1.2\x003\n$python\n-\nhelp\n\ns\n"
  setup_golden_check visit
  setup_run "q\n"
  setup_golden_check saved
}

# In a UTF-8 locale, the trim of a reply also removes the other spaces of
# the C library (U+3000, U+2003), as [:space:] of bash does, but not U+00A0.
test_setup_golden_spaces() {
  setup "${FUNCNAME[0]}"
  copy_command
  setup_golden_files
  local extras
  extras="$(setup_entry AB_GRAPHIFY_EXTRAS)"
  LC_ALL=C.UTF-8 setup_run "$extras\n\xe3\x80\x80\xe2\x80\x83[x]\xc2\xa0\xe3\x80\x80\ns\n"
  setup_golden_check spaces
}

# Changes and q: the question, a no, and a yes. A toggle back to the value
# of the file is no change.
test_setup_golden_quit() {
  setup "${FUNCNAME[0]}"
  copy_command
  setup_golden_files
  local go skill checks
  go="$(setup_entry go)"; skill="$(setup_entry mine)"; checks="$(setup_entry AB_CHECK_UPDATES)"
  setup_run "$go\n$go\n$checks\n$checks\n$skill\nq\nn\nq\ny\n"
  setup_golden_check quit
}

# The section of the Modules and the items a, g and o, byte by byte: the
# golden files came from the menu in bash, before the move of the whole
# menu to Go (ticket 23). The Modules: a shared Module, Modules of yours
# (a Script module with mcp_check and mcp_secret_value, a broken Module,
# an old-format Module, a reserved name), and Modules from git in their
# states. The visit uses each kind of question of a Module, and a save
# with Secrets.
test_setup_golden_modules() {
  setup "${FUNCNAME[0]}"
  copy_command
  setup_golden_files
  local d="$CFG/mcp.git.d"
  mkdir -p "$AB/mcp/shr"
  printf '%s\n' 'format = 1' 'description = "Shared one"' '[settings.SHR_URL]' 'required = true' 'check = "url"' \
    'help = "The URL of shr"' '[settings.SHR_MODE]' 'default = "fast"' '[secrets.tok]' 'help = "The shr token"' \
    '[[servers]]' 'name = "shr"' 'url = "{SHR_URL}"' > "$AB/mcp/shr/module.toml"
  manifest_module tr 'format = 1' 'description = "Tracker"' \
    '[settings.TR_URL]' 'check = "url"' 'help = "The URL of the tracker"' \
    '[settings.TR_TEAMS]' 'list = true' 'check = "name"' 'help = "Your teams"' \
    '[secrets.tok]' 'help = "A tracker token"' \
    '[secrets."team_{item}"]' 'for_each = "TR_TEAMS"' 'help = "The token of team {item}"' \
    '[[servers]]' 'name = "tr"' 'url = "{TR_URL.base}/mcp"'
  printf '%s\n' 'mcp_check() { [[ "${TR_URL:-}" != *bad* ]] || echo "TR_URL must not have bad"; }' \
    'mcp_secret_value() { printf "made:%s:%s" "$2" "$TR_TEAMS"; }' > "$CFG/mcp.local/tr/mcp.sh"
  manifest_module broken 'format = 1' 'colour = "red"' '[[servers]]' 'name = "broken"' 'url = "https://b.example/mcp"'
  mkdir -p "$CFG/mcp.local/old"
  printf '%s\n' 'MCP_URL="https://o.example/mcp"' > "$CFG/mcp.local/old/mcp.sh"
  manifest_module res 'format = 1' '[settings.PATH]' '[secrets.tok]' '[[servers]]' 'name = "res"' 'url = "https://r.example/mcp"'
  git_source newmod 'url = "https://git.test/newmod"'
  git_source waits 'url = "https://git.test/waits"'
  git_pending waits
  printf '%s\n' 'format = 1' 'description = "Pending one"' '[settings.KEY]' 'required = true' 'check = "name"' \
    '[secrets.tok]' 'help = "The waits token"' '[[servers]]' 'url = "https://p.example/{KEY}"' > "$d/pending/waits/module.toml"
  git_module inst 'format = 1' 'description = "Installed"' '[secrets.tok]' '[[servers]]' 'url = "https://i.example/mcp"'
  printf '%s\n' 'mcp_check() { echo "inst is bad"; }' > "$GIT_VDIR/mcp.sh"
  git_version "$CFG" gone https://git.test/gone
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://g.example/mcp"' > "$GIT_VDIR/module.toml"
  git_source clash 'url = "file:///tmp/x"'
  config "AB_MCP=inst,tr" "TR_URL=https://tr.example/bad" "AB_SKILLS=mine"
  secrets git_inst_tok
  SHR_MODE=slow setup_run "q\n"
  setup_golden_check modules-menu
  local shr tr broken old res newmod waits inst mod
  shr="$(setup_entry shr)"; tr="$(setup_entry tr)"; broken="$(setup_entry broken)"; old="$(setup_entry old)"
  res="$(setup_entry res)"; newmod="$(setup_entry newmod)"; waits="$(setup_entry waits)"; inst="$(setup_entry inst)"
  mod="$(setup_entry mod)"
  setup_run "a $inst\na $mod\na $newmod\na 0\n$broken\ne $old\ne $res\n$res\n$res\n$newmod\n$waits\nred\nwt\ne $waits\n\n\n$shr\n\n-\nhttps://shr.example/mcp\n\nshr-tok\ne $tr\nhttps://tr.example/ok\nred blue\nt-main\nt-red\n\n$tr\n$tr\n\n\nt2\n\n\nx\ne x\n0\ne 99\ns\n"
  setup_golden_check modules-visit
  setup_run "q\n"
  setup_golden_check modules-saved
}

# A SIGTERM to agentbox setup at a question: the menu ends, and no
# process reads the next line of the input.
test_setup_go_ends_with_the_menu() {
  setup "${FUNCNAME[0]}"
  copy_command
  local fd pid services line="" i
  services="$(setup_entry AB_SERVICES)"
  mkfifo "$T/in"
  exec {fd}<> "$T/in"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
    bash "$AB/agentbox" setup < "$T/in" > "$T/out" 2>&1 &
  pid=$!
  printf '%s\n' "$services" >&"$fd"
  for i in $(seq 300); do
    grep -q 'AB_SERVICES (' "$T/out" && break
    sleep 0.1
  done
  if ! grep -q 'AB_SERVICES (' "$T/out"; then
    fail "no question of AB_SERVICES"$'\n'"$(sed 's/^/      | /' "$T/out")"
    kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    exec {fd}>&-
    return 0
  fi
  kill -TERM "$pid"
  wait "$pid" 2>/dev/null
  printf 'hello\n' >&"$fd"
  read -r -t 2 -u "$fd" line || true
  exec {fd}>&-
  if setup_main_pid >/dev/null; then
    fail "the process of the menu stays after the SIGTERM: $(setup_main_pid)"
    kill -KILL "$(setup_main_pid)" 2>/dev/null
  fi
  if [[ "$line" != hello ]]; then fail "a process read the input after the end of the menu: '$line'"; fi
}

# The text of an entry in the menu (the hosts of an egress group) is cut at
# 60 characters. With LC_ALL=C, the cut does not split a UTF-8 character.
test_setup_describe_cut_keeps_utf8() {
  setup "${FUNCNAME[0]}"
  copy_command
  mkdir -p "$CFG/egress.local.d"
  local head
  head="$(printf 'a%.0s' {1..59})"$'\xc3\xa9'
  printf 'hosts = ["%s", "b.example"]\n' "$head" > "$CFG/egress.local.d/long.toml"
  LC_ALL=C setup_run "q\n"
  grep -qF "(yours) $head ..." "$T/out" || fail "the cut text lacks its last character: $(grep long "$T/out")"
  iconv -f UTF-8 -t UTF-8 "$T/out" > /dev/null || fail "the menu is not valid UTF-8"
}

# An old-format module in the menu: the old-format text in its line, at
# e <number> and at the toggle, and no note of setup_module_warn.
test_setup_old_format_module_reason() {
  setup "${FUNCNAME[0]}"
  copy_command
  local why="old format: see README, Converting a module" n
  mkdir -p "$CFG/mcp.local/old"
  printf '%s\n' 'MCP_URL="https://o.example/mcp"' "touch '$T/sourced'" > "$CFG/mcp.local/old/mcp.sh"
  n="$(setup_entry old)"
  [[ -n "$n" ]] || { fail "no entry of old"; return 0; }
  setup_run "e $n
$n
s
"
  grep -qF -- "$(printf '%3d [ ] %-14s (%s)' "$n" old "$why")" "$T/out" || fail "the line lacks the old-format text"
  grep -F -- "module old: $why" "$T/out" | grep -qvF "not turned on" || fail "e $n lacks the old-format text"
  grep -qF -- "module old: $why; not turned on" "$T/out" || fail "the toggle lacks the old-format text"
  assert_no_out "cannot be read|note: agentbox leaves old out"
  assert_out "nothing to save"
  [[ ! -e "$T/sourced" ]] || fail "the menu sourced the mcp.sh of an old-format module"
  return 0
}

# A manifest module in the menu: the help of its settings and secrets,
# NEEDED from a missing setting, the for_each secrets of the items that you
# type, its mcp_secret_value before the URL is saved, a list setting written
# as an array, and NOT USABLE with the place of the value.
test_setup_manifest_module() {
  setup "${FUNCNAME[0]}"
  copy_command
  manifest_module tr 'format = 1' 'description = "Tracker"' \
    '[settings.TR_URL]' 'check = "url"' 'help = "The URL of the tracker"' \
    '[settings.TR_TEAMS]' 'list = true' 'check = "name"' 'help = "Your teams"' \
    '[secrets.tok]' 'help = "A tracker token"' \
    '[secrets."team_{item}"]' 'for_each = "TR_TEAMS"' 'help = "The token of team {item}"' \
    '[[servers]]' 'name = "tr"' 'url = "{TR_URL.base}/mcp"'
  printf '%s\n' 'mcp_secret_value() { printf "made:%s:%s" "$2" "$TR_TEAMS"; }' > "$CFG/mcp.local/tr/mcp.sh"
  local tr; tr="$(setup_entry tr)"
  setup_run "q\n"
  assert_out "TR_URL NEEDED · TR_TEAMS \\(default\\) · secret tr_tok: MISSING · e $tr"
  assert_no_out "NOT USABLE"
  # On, with no URL: the token is made at status 1, before the URL is saved.
  # Its mcp_secret_value sees the teams that you type, not saved yet.
  setup_run "$tr\n\nred blue\nabc\nt1\nt2\ns\n"
  assert_rc 0
  assert_out "TR_URL \\(setting of tr, needed: The URL of the tracker\\)"
  assert_out "TR_TEAMS \\(setting of tr, optional: Your teams\\)"
  assert_out "secret tr_tok for tr \\(A tracker token;"
  assert_out "secret tr_team_red for tr \\(The token of team red;"
  assert_out "secret tr_team_blue for tr \\(The token of team blue;"
  grep -qx 'TR_TEAMS = \["red", "blue"\]' "$CFG/config.toml" || fail "list setting: $(grep TR_TEAMS "$CFG/config.toml")"
  grep -q TR_URL "$CFG/config.toml" && fail "an empty URL saved"
  assert_eq "$(cat "$STUB_DIR/secret-tr_tok" "$STUB_DIR/secret-tr_team_red" "$STUB_DIR/secret-tr_team_blue" 2>/dev/null)" \
    "made:abc:red,bluemade:t1:red,bluemade:t2:red,blue" "the secrets of the manifest module, with the typed teams"
  # The same teams in another form are no change.
  setup_run "e $tr\n\nblue, red\n\n\n\ns\n"
  assert_out "nothing to save"
  # A value that fails its check: NOT USABLE, with its line in config.toml,
  # or with "setup" for a value that is not saved.
  echo 'TR_URL = "ftp://x"' >> "$CFG/config.toml"
  local at; at="$(grep -n '^TR_URL' "$CFG/config.toml" | cut -d: -f1)"
  setup_run "e $tr\nnope\n\n\n\n\nq\ny\n"
  assert_out "NOT USABLE: $CFG/config.toml:$at: TR_URL: not an http:// or https:// URL"
  assert_out "note: agentbox leaves tr out of the start until this is fixed: setup \\(not saved\\): TR_URL: not an http"
  # Teams that fail their check do not hide the URL that the server needs.
  sed -i -e '/^TR_URL/d' -e 's/^TR_TEAMS = .*/TR_TEAMS = ["Bad!"]/' "$CFG/config.toml"
  setup_run "q\n"
  assert_out "TR_URL NEEDED · TR_TEAMS=Bad!"
}

# A module of yours with rules = "git" in the menu (story 31): "(yours)",
# and the full names of its settings in the status line, in the questions,
# in config.toml and in the reason of NOT USABLE.
test_setup_git_rules_module() {
  setup "${FUNCNAME[0]}"
  copy_command
  manifest_module jc 'format = 1' 'description = "Jira"' 'rules = "git"' \
    '[settings.URL]' 'check = "url"' 'help = "The URL of Jira"' \
    '[settings.TEAMS]' 'list = true' 'check = "name"' \
    '[secrets."team_{item}"]' 'for_each = "TEAMS"' 'help = "The token of team {item}"' \
    '[[servers]]' 'url = "{URL.base}/mcp"'
  local jc; jc="$(setup_entry jc)"
  setup_run "q\n"
  assert_rc 0
  assert_out "^ +$jc \\[ \\] jc +\\(yours\\) Jira$"
  assert_out "GITMOD_JC__URL NEEDED · GITMOD_JC__TEAMS \\(default\\) · e $jc"
  assert_no_out "NOT USABLE|reserved"
  # On and off again before the save: the menu forgets the values and the
  # secret.
  setup_run "$jc\nhttps://jira.example\nred\nt1\n$jc\ns\n"
  assert_rc 0
  grep -q 'GITMOD_JC__' "$CFG/config.toml" && fail "a forgotten setting saved: $(cat "$CFG/config.toml")"
  [[ -e "$STUB_DIR/secret-git_jc_team_red" ]] && fail "a forgotten secret stored"
  # mcp_secret_value gets the values of the menu by the short names, and
  # no variable by the full name.
  printf '%s\n' 'mcp_secret_value() { printf "%s" "$2@${MCP_FIELD[URL.host]}@${MCP_VALUE[TEAMS]}@${GITMOD_JC__URL-none}"; }' \
    > "$CFG/mcp.local/jc/mcp.sh"
  setup_run "$jc\nhttps://jira.example\nred\nt1\ns\n"
  assert_rc 0
  assert_out "GITMOD_JC__URL \\(setting of jc, needed: The URL of Jira\\)"
  assert_out "secret git_jc_team_red for jc \\(The token of team red;"
  grep -qx 'GITMOD_JC__URL = "https://jira.example"' "$CFG/config.toml" || fail "URL not saved: $(cat "$CFG/config.toml")"
  grep -qx 'GITMOD_JC__TEAMS = \["red"\]' "$CFG/config.toml" || fail "TEAMS not saved: $(cat "$CFG/config.toml")"
  assert_eq "$(cat "$STUB_DIR/secret-git_jc_team_red" 2>/dev/null)" "t1@jira.example@red@none" "the secret of the team"
  setup_run "q\n"
  assert_out "GITMOD_JC__URL=https://jira.example · GITMOD_JC__TEAMS=red · secret git_jc_team_red: stored · e $jc"
  # A value from the environment, by the full name, wins and is named.
  printf 'q\n' | env HOME="$T/home" PATH="$T/bin:$PATH" GITMOD_JC__URL=https://env.example \
    bash "$AB/agentbox" setup > "$T/out" 2>&1
  assert_out "GITMOD_JC__URL=https://env.example \\(environment\\)"
  assert_out "Note: set in your environment, which wins over config.toml: GITMOD_JC__URL"
  sed -i 's|^GITMOD_JC__URL = .*|GITMOD_JC__URL = "ftp://x"|' "$CFG/config.toml"
  setup_run "q\n"
  assert_out "NOT USABLE: $CFG/config.toml:[0-9]+: GITMOD_JC__URL: not an http"
  # The for_each of the secret names the short name: a list that fails its
  # check gives no secrets.
  sed -i 's|^GITMOD_JC__TEAMS = .*|GITMOD_JC__TEAMS = ["red", "Bad!"]|' "$CFG/config.toml"
  setup_run "q\n"
  assert_out "GITMOD_JC__TEAMS=red,Bad! · NOT USABLE"
  assert_no_out "jc_team_red"
}

# setup_lines <name>: the line of entry <name> in the menu output, and the
# lines under it, up to the next entry.
setup_lines() {
  awk -v n="$1" '$1 ~ /^[0-9]+$/ { on = 0; for (i = 2; i <= 4; i++) if ($i == n) on = 1 } on' "$T/out"
}

# fifo_wait_n <count> <ERE>: as fifo_wait, until <count> lines of the
# output have the ERE.
fifo_wait_n() {
  local i
  for i in $(seq 100); do (( $(grep -cE -- "$2" "$T/out") >= $1 )) && return 0; sleep 0.1; done
  fail "not $1 lines with /$2/ in the output"$'\n'"$(sed 's/^/      | /' "$T/out")"
  return 1
}

# The states of the modules from git in the menu (the state table of the
# spec). Each state shows its text, its origin text and its item. Each name
# shows once: from its source file, from mcp.git/ or from its records. The
# menu reads a pending version, and a version with no consent, from its
# module.toml only. It runs no code of it, also no mcp_check. In "update
# waits", the menu reads the installed version, with its code. A bad
# source with the name of a shared module shows both reasons. A removed
# module with the name of a shared module shows the shared module and the
# clash.
test_setup_git_states() {
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d" src="$CFG/mcp-modules.local.d" n out
  local code=("touch '$T/ran.top'" "mcp_check() { touch '$T/ran.check'; echo bad; }")
  git_source bad 'url = "file:///tmp/x"'
  git_source grafana 'url = "file:///tmp/x"'
  git_source github 'url = "https://git.test/github"'
  manifest_module mine 'format = 1' '[[servers]]' 'name = "mine"' 'url = "https://mine.example/mcp"'
  git_source mine 'url = "https://git.test/mine"'
  git_source context7 'url = "https://git.test/context7"'
  git_source newmod 'url = "https://git.test/newmod"'
  git_source waits 'url = "https://git.test/waits"'
  git_pending waits
  printf '%s\n' 'format = 1' 'description = "Pending one"' '[settings.KEY]' 'required = true' 'check = "name"' \
    '[[servers]]' 'url = "https://p.example/{KEY}"' > "$d/pending/waits/module.toml"
  printf '%s\n' "${code[@]}" > "$d/pending/waits/mcp.sh"
  git_module nocon 'format = 1' 'description = "No consent"' '[[servers]]' 'url = "https://nc.example/mcp"'
  printf '%s\n' "${code[@]}" > "$GIT_VDIR/mcp.sh"
  rm -f -- "$d/records/nocon.$GIT_TREE.consent"
  git_module inst 'format = 1' 'description = "Installed"' '[[servers]]' 'url = "https://i.example/mcp"'
  printf '%s\n' "${code[@]//ran./inst.}" > "$GIT_VDIR/mcp.sh"
  git_module upd 'format = 1' 'description = "Old one"' '[settings.OLDKEY]' 'required = true' 'check = "name"' \
    '[[servers]]' 'url = "https://u.example/{OLDKEY}"'
  printf '%s\n' "${code[@]//ran./upd.}" > "$GIT_VDIR/mcp.sh"
  git_pending upd
  printf '%s\n' 'format = 1' 'description = "New one"' '[settings.NEWKEY]' 'required = true' 'check = "name"' \
    '[[servers]]' 'url = "https://u.example/{NEWKEY}"' > "$d/pending/upd/module.toml"
  printf '%s\n' "${code[@]}" > "$d/pending/upd/mcp.sh"
  printf '%s\n' "COMMIT=fedcba9876543210fedcba9876543210fedcba98" >> "$d/records/upd.pending"
  # A removed module from git with the name of a shared module.
  git_version "$CFG" graylog https://git.test/graylog
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://gl.example/mcp"' > "$GIT_VDIR/module.toml"
  git_version "$CFG" gone https://git.test/gone
  printf '%s\n' 'format = 1' '[[servers]]' 'url = "https://g.example/mcp"' > "$GIT_VDIR/module.toml"
  # Only records: the name shows too.
  mkdir -p "$d/records"
  printf '%s\n' "URL=https://git.test/rec" > "$d/records/rec.$GIT_TREE.install"
  config "AB_MCP=inst"
  setup_run "q\n"
  assert_rc 0
  for n in bad grafana github mine context7 newmod waits nocon inst upd gone rec; do
    assert_eq "$(setup_lines "$n" | grep -c '^ *[0-9]')" 1 "the entries of $n"
  done
  setup_lines bad > "$T/lines"
  assert_file_has "$T/lines" "bad +$src/bad\\.toml:1: url: 'file:///tmp/x' is not a URL that agentbox accepts"
  assert_file_has "$T/lines" "^ +from git, file:///tmp/x$"
  setup_lines grafana > "$T/lines"
  assert_file_has "$T/lines" "grafana +$src/grafana\\.toml:1: url: 'file:///tmp/x' is not a URL"
  assert_file_has "$T/lines" "^ +from git, file:///tmp/x · NOT USABLE: name clash with the shared module 'grafana'; rename $src/grafana\\.toml$"
  setup_lines github > "$T/lines"
  assert_file_has "$T/lines" "github +NOT USABLE: name clash with the shared module 'github'; rename $src/github\\.toml$"
  assert_file_has "$T/lines" "^ +from git, https://git\\.test/github$"
  setup_lines mine > "$T/lines"
  assert_file_has "$T/lines" "mine +NOT USABLE: name clash with your module 'mine' in $CFG/mcp\\.local; rename $src/mine\\.toml$"
  setup_lines context7 > "$T/lines"
  assert_file_has "$T/lines" "context7 +NOT USABLE: name clash with the shared module 'context7'"
  n="$(setup_entry newmod)"
  setup_lines newmod > "$T/lines"
  assert_file_has "$T/lines" "newmod +not installed$"
  assert_file_has "$T/lines" "^ +from git, https://git\\.test/newmod · a $n: Install and allow$"
  n="$(setup_entry waits)"
  setup_lines waits > "$T/lines"
  assert_file_has "$T/lines" "waits +\\(not allowed yet\\) Pending one$"
  assert_file_has "$T/lines" "^ +from git, https://git\\.test/waits, commit 89abcde · a $n: Allow this module$"
  assert_file_has "$T/lines" "^ +GITMOD_WAITS__KEY NEEDED · e $n$"
  n="$(setup_entry nocon)"
  setup_lines nocon > "$T/lines"
  assert_file_has "$T/lines" "nocon +\\(not allowed yet\\) No consent$"
  assert_file_has "$T/lines" "^ +from git, https://git\\.test/nocon, commit 89abcde · a $n: Allow this module$"
  setup_lines inst > "$T/lines"
  assert_file_has "$T/lines" "\\[x\\] inst +Installed$"
  assert_file_has "$T/lines" "^ +from git, https://git\\.test/inst, commit 89abcde$"
  # The installed version runs its mcp_check: the code has a consent.
  assert_file_has "$T/lines" "NOT USABLE: bad"
  [[ -e "$T/inst.check" ]] || fail "the mcp_check of the installed version did not run"
  # The update that waits: the installed version, the one that the start
  # uses. The pending version shows only in the line under the entry.
  n="$(setup_entry upd)"
  setup_lines upd > "$T/lines"
  assert_file_has "$T/lines" "upd +\\(update waits\\) Old one$"
  assert_file_has "$T/lines" "^ +from git, https://git\\.test/upd, commit 89abcde · the update: commit fedcba9 · a $n: Allow the update$"
  assert_file_has "$T/lines" "^ +GITMOD_UPD__OLDKEY NEEDED · e $n$"
  assert_file_lacks "$T/lines" "NEWKEY"
  # The removed module does not hide the shared module graylog.
  n="$(setup_entry graylog)"
  setup_lines graylog > "$T/lines"
  assert_file_has "$T/lines" "graylog +Search and analyse logs in Graylog"
  assert_file_has "$T/lines" "^ +from git, https://git\\.test/graylog, commit 89abcde · removed: the next start removes it · NOT USABLE until then: the start leaves out both modules 'graylog'$"
  assert_file_has "$T/lines" "^ +GRAYLOG_URL NEEDED · secret graylog_basic: MISSING · e $n$"
  setup_lines gone > "$T/lines"
  assert_file_has "$T/lines" "gone +removed: the next start removes it$"
  assert_file_has "$T/lines" "^ +from git, https://git\\.test/gone, commit 89abcde$"
  setup_lines rec > "$T/lines"
  assert_file_has "$T/lines" "rec +removed: the next start removes it$"
  assert_file_has "$T/lines" "^ +from git$"
  # A dangling source link: the start keeps the files, and the menu says so.
  ln -s "$T/not-mounted/gone.toml" "$CFG/mcp-modules.local.d/gone.toml"
  setup_run "q\n"
  setup_lines gone > "$T/lines"
  assert_file_has "$T/lines" "gone +removed: its source file is not a file that agentbox can read; the files stay$"
  rm -f -- "$CFG/mcp-modules.local.d/gone.toml"
  assert_out "a <number>: install or allow a module from git"
  # No code of a version with no consent ran, and no mcp_check.
  setup_run "e $(setup_entry waits)\nv\nq\ny\n"
  setup_run "e $(setup_entry nocon)\nq\ny\n"
  setup_run "e $(setup_entry upd)\nv\nq\ny\n"
  assert_out "GITMOD_UPD__OLDKEY \\(setting of upd"
  compgen -G "$T/ran.*" >/dev/null && fail "code of the module ran: $(ls "$T"/ran.*)"
  # A wrong command names the item a.
  setup_run "x\nq\n"
  assert_out "a number, e <number>, a <number>, g, s or q$"
  # "a" for a module with no item, for a module that is not from git, and
  # for a skill source. The entry of context7 does not toggle it.
  setup_run "a $(setup_entry inst)\na $(setup_entry grafana)\na $(setup_entry dbhub)\na $(setup_entry mattpocock)\n$(setup_entry context7)\nq\n"
  assert_out "module inst: nothing to install or allow now"
  assert_out "module grafana: nothing to install or allow now"
  assert_out "a is for the modules from git; dbhub is not one"
  assert_out "a is for the modules from git; $(setup_entry mattpocock) is not one"
  assert_out "context7 is always on; rename the source file of the name clash"
  assert_no_out "changed, not saved"
  # The installed version of the update runs its mcp_check, with a value.
  rm -f -- "$T"/upd.*
  config "GITMOD_UPD__OLDKEY=x"
  setup_run "q\n"
  setup_lines upd > "$T/lines"
  assert_file_has "$T/lines" "GITMOD_UPD__OLDKEY=x · NOT USABLE: bad · e "
  [[ -e "$T/upd.check" ]] || fail "the mcp_check of the installed version of upd did not run"
  return 0
}

# Turning on a module from git with no consent: the note says that the
# start leaves it out until you allow it, with its item. A module that is
# not installed comes on too, with no questions. So does a module whose
# link has no version directory ("no consent"). A module with a bad source
# does not come on.
test_setup_git_turn_on() {
  setup "${FUNCNAME[0]}"
  copy_command
  local n w g
  git_source newmod 'url = "https://git.test/newmod"'
  git_source waits 'url = "https://git.test/waits"'
  git_pending waits
  git_source bad 'url = "file:///tmp/x"'
  git_module gone 'format = 1' '[[servers]]' 'url = "https://g.example/mcp"'
  rm -rf -- "$GIT_VDIR"
  n="$(setup_entry newmod)"
  w="$(setup_entry waits)"
  g="$(setup_entry gone)"
  setup_run "q\n"
  setup_lines gone > "$T/lines"
  assert_file_has "$T/lines" "gone +\\(not allowed yet\\) the files of its version are gone$"
  assert_file_has "$T/lines" "^ +from git, https://git\\.test/gone · a $g: Allow this module$"
  assert_file_lacks "$T/lines" "no such module"
  setup_run "$n\n$w\n$g\n$(setup_entry bad)\ns\n"
  assert_rc 0
  assert_out "note: agentbox leaves newmod out of the start until you allow it: a $n \\(Install and allow\\)"
  assert_out "note: agentbox leaves waits out of the start until you allow it: a $w \\(Allow this module\\)"
  assert_out "note: agentbox leaves gone out of the start until you allow it: a $g \\(Allow this module\\)"
  assert_out "module bad: .*is not a URL that agentbox accepts.*; not turned on"
  grep -qx 'AB_MCP = \["newmod", "waits", "gone"\]' "$CFG/config.toml" || fail "AB_MCP: $(grep AB_MCP "$CFG/config.toml")"
}

# The secret prompt of a module from git adds the fixed sentence when the
# module gives a help text. A module from git with no consent: with no
# mcp.sh, the menu stores the secret as you type it. With an mcp.sh, the
# menu does not ask: the code can make the secret, and it does not run. A
# for_each secret of a pending version goes into the cache index of the
# module from git (modules/git/).
test_setup_git_secret_prompt() {
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d"
  git_module inst 'format = 1' '[secrets.tok]' 'help = "Paste the token"' '[secrets.other]' \
    '[[servers]]' 'url = "https://i.example/mcp"'
  git_source waits 'url = "https://git.test/waits"'
  git_pending waits
  printf '%s\n' 'format = 1' '[settings.TEAMS]' 'list = true' 'check = "name"' \
    '[secrets.tok]' 'help = "The token of waits"' '[secrets."team_{item}"]' 'for_each = "TEAMS"' \
    '[[servers]]' 'url = "https://w.example/mcp"' > "$d/pending/waits/module.toml"
  git_source coded 'url = "https://git.test/coded"'
  git_pending coded
  printf '%s\n' 'format = 1' '[secrets.tok]' '[[servers]]' 'url = "https://c.example/mcp"' > "$d/pending/coded/module.toml"
  printf '%s\n' "touch '$T/ran'" > "$d/pending/coded/mcp.sh"
  setup_run "e $(setup_entry inst)\nt1\n\ne $(setup_entry waits)\nred\nt2\nt3\ne $(setup_entry coded)\ns\n"
  assert_rc 0
  assert_out "  The author of module inst \\(https://git\\.test/inst\\) wrote this help, not agentbox\\.$"
  assert_out "secret git_inst_tok for inst \\(Paste the token; hidden"
  assert_eq "$(grep -c 'wrote this help' "$T/out")" 2 "the sentences (not for a secret with no help)"
  assert_out "  The author of module waits \\(https://git\\.test/waits\\) wrote this help, not agentbox\\.$"
  assert_out "the secrets of coded: allow it first \\(a $(setup_entry coded)\\), then use e $(setup_entry coded)\\."
  assert_no_out "secret git_coded_tok for"
  assert_eq "$(cat "$STUB_DIR/secret-git_inst_tok" 2>/dev/null)" t1 "the secret of inst"
  assert_eq "$(cat "$STUB_DIR/secret-git_waits_tok" 2>/dev/null)" t2 "the secret of waits"
  assert_eq "$(cat "$STUB_DIR/secret-git_waits_team_red" 2>/dev/null)" t3 "the for_each secret of waits"
  grep -aq git_waits_team_red "$(cache modules/git/waits)" 2>/dev/null || fail "no for_each name in modules/git/waits"
  [[ ! -e "$(cache modules/waits)" ]] || fail "an index of waits outside modules/git/"
  [[ ! -e "$T/ran" ]] || fail "the code of a module with no consent ran"
}

# setup_git_remote_install <name>: the fake remote of module <name>
# (git_remote) and its source file. The item of the menu installs it,
# with a yes on piped input and the screen on a terminal.
setup_git_remote_install() {
  git_remote "$1"
  git_source "$1" "url = \"https://git.test/$1\""
  setup_run_tty "a $(setup_entry "$1")\ny\nq\n"
}

# The install message of the item "a" names AB_MCP of the environment,
# which wins over the menu: with AB_MCP=jira in the environment, it says
# no "add it to AB_MCP".
test_setup_git_install_env_ab_mcp() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local n
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  n="$(setup_entry jira)"
  AB_MCP=jira FIFO_TTY=1 fifo_setup_start
  fifo_send "a $n\n"
  fifo_wait "allow module 'jira'\\? \\[y/N/s\\]" || { fifo_setup_end; return 0; }
  fifo_send "y\n"
  fifo_wait "MCP module 'jira' \\(from git, .*\\) is installed" || { fifo_setup_end; return 0; }
  fifo_send "q\n"
  fifo_setup_end
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit [0-9a-f]{7}\\) is installed$"
  assert_no_out "add it to AB_MCP"
}

# "Install and allow" (FIFO): the item clones the module and shows the
# consent screen. A no keeps the pending version: the module is "not
# allowed yet", and the message does not send you to agentbox setup.
# "Allow this module" shows the screen again with no clone, and a yes
# installs at once. Then the entry shows the origin text, and no item.
test_setup_git_install_and_allow() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d" n commit tree
  git_remote jira
  commit="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  tree="$(git -C "$GIT_REMOTE" rev-parse HEAD:)"
  git_source jira 'url = "https://git.test/jira"'
  n="$(setup_entry jira)"
  FIFO_TTY=1 fifo_setup_start
  fifo_send "a $n\n"
  fifo_wait "allow module 'jira'\\? \\[y/N/s\\]" || { fifo_setup_end; return 0; }
  [[ ! -e "$T/ran-jira" ]] || fail "the code of the module ran before the yes"
  assert_out "agentbox: MCP module 'jira': git clone https://git\\.test/jira"
  assert_out "agentbox: MCP module 'jira' from git asks for your consent:"
  assert_out "  origin: +https://git\\.test/jira, commit ${commit:0:7}"
  fifo_send "n\n"
  fifo_wait "^ +from git, https://git\\.test/jira, commit ${commit:0:7} · a $n: Allow this module$" || { fifo_setup_end; return 0; }
  assert_out "agentbox: MCP module 'jira' waits for your consent$"
  assert_no_out "nothing to install"
  [[ -f "$d/records/jira.pending" ]] || fail "no pending version after a no"
  fifo_send "a $n\n"
  fifo_wait_n 2 "allow module 'jira'\\? \\[y/N/s\\]" || { fifo_setup_end; return 0; }
  assert_eq "$(grep -c 'git clone' "$T/out")" 1 "the clones"
  fifo_send "y\n"
  fifo_wait "^ +from git, https://git\\.test/jira, commit ${commit:0:7}$" || { fifo_setup_end; return 0; }
  assert_out "agentbox: MCP module 'jira' \\(from git, https://git\\.test/jira, commit ${commit:0:7}\\) is installed; add it to AB_MCP to use it"
  fifo_send "q\n"
  fifo_setup_end
  assert_rc 0
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$tree" "the link"
  [[ -f "$d/records/jira.$tree.consent" && ! -e "$d/records/jira.pending" ]] || fail "the records"
  rm -rf -- "$CFG/mcp.git" "$d"
  git_source jira 'url = "https://git.test/jira"'
  # With no terminal on the standard error, the item asks nothing, and
  # says why on the standard output.
  setup_run "a $n\ny\nq\n"
  assert_out "agentbox: MCP module 'jira' waits: the consent screen needs a terminal on the standard error of agentbox setup"
  assert_no_out "git clone|asks for your consent|is installed"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed with no terminal on the standard error"
  # With the module in AB_MCP, the message says only that it is installed.
  config "AB_MCP=jira"
  setup_run_tty "a $n\ny\nq\n"
  assert_out "\\(from git, https://git\\.test/jira, commit ${commit:0:7}\\) is installed$"
}

# "Allow this module" in the state "no consent" (FIFO). The item clones
# the recorded commit into the pending directory, not the head of the
# branch. Then it shows the consent screen. A yes installs the checked
# files of the pending version. They replace the version directory that
# had no consent.
test_setup_git_allow_no_consent() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d" n commit tree
  setup_git_remote_install jira
  commit="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  tree="$(git -C "$GIT_REMOTE" rev-parse HEAD:)"
  [[ -f "$d/records/jira.$tree.consent" ]] || { fail "no install"$'\n'"$(sed 's/^/      | /' "$T/out")"; return 0; }
  echo new > "$GIT_REMOTE/new.txt"
  remote_commit "$GIT_REMOTE"
  rm -f -- "$d/records/jira.$tree.consent"
  echo extra > "$d/versions/jira.$tree/extra.txt"
  n="$(setup_entry jira)"
  FIFO_TTY=1 fifo_setup_start
  fifo_wait "^ +from git, https://git\\.test/jira, commit ${commit:0:7} · a $n: Allow this module$" || { fifo_setup_end; return 0; }
  fifo_send "a $n\n"
  fifo_wait "allow module 'jira'\\? \\[y/N\\]" || { fifo_setup_end; return 0; }
  assert_out "agentbox fetches its recorded commit ${commit:0:7} for your consent"
  # "no consent": no start shows this screen, so the prompt has no "s".
  assert_no_out "s skips this version"
  assert_out "  origin: +https://git\\.test/jira, commit ${commit:0:7}$"
  assert_out "a yes replaces the installed version now"
  fifo_send "y\n"
  fifo_wait "^ +from git, https://git\\.test/jira, commit ${commit:0:7}$" || { fifo_setup_end; return 0; }
  fifo_send "q\n"
  fifo_setup_end
  assert_rc 0
  [[ -f "$d/records/jira.$tree.consent" ]] || fail "no consent record"
  [[ ! -e "$d/versions/jira.$tree/extra.txt" ]] || fail "the version directory with no consent stays"
  [[ ! -e "$d/versions/jira.$tree/new.txt" && -f "$d/versions/jira.$tree/mcp.sh" ]] || fail "the files of the version"
}

# "Allow the update" (FIFO): a changed source gives an update that waits
# (a start with no terminal). The item shows the update screen, and a yes
# installs the new version.
test_setup_git_allow_update() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d" n old commit tree
  setup_git_remote_install jira
  old="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  [[ -L "$CFG/mcp.git/jira" ]] || { fail "no install"$'\n'"$(sed 's/^/      | /' "$T/out")"; return 0; }
  printf '%s\n' 'format = 1' 'egress = ["api.jira.example"]' '[[servers]]' 'url = "https://jira.example/mcp"' \
    > "$GIT_REMOTE/module.toml"
  remote_commit "$GIT_REMOTE"
  commit="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  tree="$(git -C "$GIT_REMOTE" rev-parse HEAD:)"
  git_source jira 'url = "https://git.test/jira"' 'ref = "main"'
  config "AB_MCP=jira"
  ab_run --
  assert_out "an update of MCP module 'jira' waits for your consent"
  n="$(setup_entry jira)"
  FIFO_TTY=1 fifo_setup_start
  fifo_wait "^ +from git, https://git\\.test/jira, commit ${old:0:7} · the update: commit ${commit:0:7} · a $n: Allow the update$" \
    || { fifo_setup_end; return 0; }
  fifo_send "a $n\n"
  fifo_wait "allow the update of module 'jira'\\? \\[y/N/s\\]" || { fifo_setup_end; return 0; }
  assert_out "an update of MCP module 'jira' from git asks for your consent"
  assert_out "^    \\+ egress host api\\.jira\\.example"
  fifo_send "y\n"
  fifo_wait "^ +from git, https://git\\.test/jira, commit ${commit:0:7}$" || { fifo_setup_end; return 0; }
  fifo_send "q\n"
  fifo_setup_end
  assert_rc 0
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$tree" "the link"
  [[ ! -e "$d/records/jira.pending" ]] || fail "the pending version stays"
}

# A signal during the clone of the item stops agentbox setup with the
# status of the signal, as at a start. No fetch goes on, tmp/ is empty,
# and the write lock is free.
test_setup_git_allow_signal() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local n start i
  slow_ssh
  n="$(setup_entry jira)"
  start=$SECONDS
  FIFO_TTY=1 fifo_setup_start
  fifo_send "a $n\n"
  for i in $(seq 100); do [[ -s "$T/ssh.pid" ]] && break; sleep 0.1; done
  # The process of agentbox setup: script(1) does not pass SIGTERM on.
  kill -TERM "$(setup_main_pid)"
  fifo_setup_end
  assert_fetch_stopped 143 $(( SECONDS - start ))
}

# setup_main_pid: the pid of agentbox setup: the Go binary with the
# argument setup. The launcher starts it with exec and gives it
# AGENTBOX_LAUNCHER_ROOT=$AB, so the pid is the one of this test. No ps or
# pgrep is needed: it reads /proc.
setup_main_pid() {
  local f p
  for f in /proc/[0-9]*/cmdline; do
    [[ "$(tr '\0' ' ' 2>/dev/null < "$f")" =~ ^[^\ ]*/agentbox-linux-amd64[^\ /]*\ setup\ $ ]] || continue
    p="${f#/proc/}"
    p="${p%/cmdline}"
    # No pipe into grep -q: grep stops at the match, tr can then get SIGPIPE,
    # and pipefail makes a failure of it.
    grep -qzxF "AGENTBOX_LAUNCHER_ROOT=$AB" "/proc/$p/environ" 2>/dev/null || continue
    echo "$p"
    return 0
  done
  return 1
}

# An item runs no update check, also when the check is due (an https://
# URL, no ref, no stamp). The cleanup of the module runs first: a version
# directory of another tree goes. A no keeps the update.
test_setup_git_item_no_check() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d" other=fedcba9876543210fedcba9876543210fedcba98
  git_module upd 'format = 1' '[[servers]]' 'url = "https://u.example/mcp"'
  git_pending upd
  sed -i "s/^TREE=.*/TREE=$other/" "$d/records/upd.pending"
  mkdir -p "$d/versions/upd.$other"
  setup_run_tty "a $(setup_entry upd)\nn\nq\n"
  assert_rc 0
  assert_out "an update of MCP module 'upd' from git asks for your consent"
  assert_out "the update of MCP module 'upd' waits for your consent; the installed version stays in use"
  assert_no_out "looks for a new version|git clone"
  [[ ! -e "$d/versions/upd.$other" ]] || fail "the cleanup did not run before the item"
  [[ -f "$d/records/upd.pending" ]] || fail "the update is gone after a no"
}

# The item ends with a message also when it has nothing to do. Here the
# update that the menu showed is gone (a start in another terminal).
test_setup_git_item_state_changed() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d" n
  git_module upd 'format = 1' '[[servers]]' 'url = "https://u.example/mcp"'
  git_pending upd
  sed -i "s/^TREE=.*/TREE=fedcba9876543210fedcba9876543210fedcba98/" "$d/records/upd.pending"
  n="$(setup_entry upd)"
  FIFO_TTY=1 fifo_setup_start
  fifo_wait "a $n: Allow the update$" || { fifo_setup_end; return 0; }
  rm -rf -- "$d/pending/upd" "$d/records/upd.pending"
  fifo_send "a $n\n"
  fifo_wait "agentbox: MCP module 'upd': nothing to install or allow now \\(state: installed\\)" || { fifo_setup_end; return 0; }
  fifo_send "q\n"
  fifo_setup_end
  assert_rc 0
}

# A clone that fails in an item gives its warning. The item then does not
# also say "nothing to install or allow now".
test_setup_git_item_clone_fails() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  git_source jira 'url = "https://git.test/jira"'
  setup_run_tty "a $(setup_entry jira)\nq\n"
  assert_rc 0
  assert_out "git cannot clone https://git\\.test/jira"
  assert_no_out "nothing to install"
  assert_out "a [0-9]+: Install and allow$"
}

# The item "g" (Add a module from git) refuses each bad value before the
# write, with the reason. These rules refuse a value:
#   - the URL rules;
#   - the name rule ("--", "-" at the end, "git");
#   - a source file that exists;
#   - a shared module (also context7), or a module in mcp.local/;
#   - the data of an earlier module from git, with the paths;
#   - a subdir with "..".
# The item does not ask for a ref. An empty URL adds nothing. A control
# character from the keyboard fails at the URL. A byte that is not UTF-8
# fails at the TOML read. A skip record alone does not refuse a name: the
# item removes it. A start removes the temporary files .add-* that a stop
# left.
test_setup_git_add_refusals() {
  setup "${FUNCNAME[0]}"
  copy_command
  local src="$CFG/mcp-modules.local.d" u=https://git.test/x
  git_source taken 'url = "https://git.test/taken"'
  manifest_module mine 'format = 1' '[[servers]]' 'name = "mine"' 'url = "https://mine.example/mcp"'
  git_version "$CFG" old https://git.test/old
  setup_run "g\n\ng\nfile:///tmp/x\ng\n/tmp/x\ng\nhttps://me@git.test/x\ng\nssh://u:pw@git.test/x\ng\n-x\nq\n"
  assert_rc 0
  assert_out "URL of the git repository \\(https://, ssh:// or user@host:path; empty: cancel\\): +nothing added$"
  assert_out "not added: url: 'file:///tmp/x' is not a URL that agentbox accepts"
  assert_out "not added: url: '/tmp/x' is not a URL that agentbox accepts"
  assert_out "not added: url: the URL has a user name, a password or a token before '@'"
  assert_out "not added: url: the URL has a password or a token \\(user:password@\\)"
  assert_no_out "pw@|me@git"
  assert_out "not added: url: '-x' is not a URL that agentbox accepts"
  setup_run "g\n$u\nBad\ng\n$u\njira--x\ng\n$u\njira-\ng\n$u\ngit\ng\n$u\ntaken\ng\n$u\ngrafana\ng\n$u\ncontext7\ng\n$u\nmine\ng\n$u\nold\nq\n"
  assert_rc 0
  assert_out "not added: the name 'Bad' must have only a-z, 0-9 and single '-' characters, with no '-' at the end$"
  assert_out "not added: the name 'jira--x' must have only"
  assert_out "not added: the name 'jira-' must have only"
  assert_out "not added: the name 'git' is not allowed for a module$"
  assert_out "not added: the source file $src/taken\\.toml exists already$"
  assert_out "not added: 'grafana' is the name of a shared module of agentbox$"
  assert_out "not added: 'context7' is the name of a shared module of agentbox$"
  assert_out "not added: 'mine' is the name of your module in $CFG/mcp\\.local$"
  assert_out "not added: the data of an earlier module from git 'old' is still in $CFG: mcp\\.git/old mcp\\.git\\.d/versions/old\\.$GIT_TREE and 2 more\\. The next start of agentbox removes it\\. Then you can use the name, or use another name now\\.$"
  setup_run "g\n$u\njira\nmcp/../x\ng\n$u\njira\n/\nq\n"
  assert_rc 0
  assert_out "not added: subdir 'mcp/\\.\\./x' must not have a '\\.\\.' part$"
  assert_out "not added: subdir '/' must be a plain path in the repository$"
  assert_no_out "[^a-z]ref[^a-z]|git clone|asks for your consent"
  assert_eq "$(ls -A "$src" | paste -sd' ')" "taken.toml" "the source files"
  assert_eq "$(cat "$src/taken.toml")" 'url = "https://git.test/taken"' "the source file that exists"
  assert_no_out "changed, not saved"
  assert_out "  g  Add a module from git$"
  assert_out "; g: add a module from git; s: save; q: quit$"
  # A control character (DEL) from the keyboard: refused at the URL.
  setup_run "g\nhttps://git.test/a\x7fb\nq\n"
  assert_out "not added: url: '.*' is not a URL that agentbox accepts"
  assert_no_out "name of the module"
  # A byte that is not UTF-8, in the C locale: the TOML read refuses it.
  printf 'g\nhttps://git.test/a\xffb\nlatin\n\nq\n' | env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
    LC_ALL=C bash "$AB/agentbox" setup > "$T/out" 2>&1
  assert_out "not added: url: the TOML reader refuses the value: not valid UTF-8"
  [[ ! -e "$src/latin.toml" ]] || fail "a source file that is not UTF-8"
  assert_eq "$(ls -A "$src" | paste -sd' ')" "taken.toml" "the source files after the refusals"
  # A skip record alone: the item removes it and adds the module.
  printf '%s\n' MODULE=lone URL=https://git.test/lone SUBDIR= "TREE=$GIT_TREE" "COMMIT=$GIT_COMMIT" \
    > "$CFG/mcp.git.d/records/lone.skip"
  setup_run "g\n$u\nlone\n\nq\n"
  assert_out "agentbox: wrote $src/lone\\.toml$"
  [[ ! -e "$CFG/mcp.git.d/records/lone.skip" ]] || fail "the skip record of lone stays"
  # A start removes the temporary files of the item, and only these.
  : > "$src/.add-x.AbC123"
  mkdir -p "$src/.add-dir"
  ab_run --
  [[ ! -e "$src/.add-x.AbC123" ]] || fail "the temporary file stays"
  [[ -d "$src/.add-dir" ]] || fail "a directory .add-dir went"
  # Also with no source file: only a temporary file.
  rm -f -- "$src"/*.toml
  : > "$src/.add-y.AbC123"
  ab_run --
  assert_rc 0
  assert_no_out "unbound variable"
  [[ ! -e "$src/.add-y.AbC123" ]] || fail "the temporary file stays with no source file"
  # A format character (U+202E) from the keyboard: the reason of the TOML
  # reader.
  setup_run "g\nhttps://git.test/a\xe2\x80\xaeb\nbidi\n\nq\n"
  assert_out "not added: url: the TOML reader refuses the value: the control character <U\\+202E> in a value is not allowed"
  [[ ! -e "$src/bidi.toml" ]] || fail "a source file with U+202E"
  return 0
}

# The item "g" with a yes (FIFO): it asks for the URL, the name and the
# subdir, writes the source file, clones the module and shows the consent
# screen. A yes installs at once. A URL with a '"' and a '\' gives a
# source file that the start reads.
test_setup_git_add_yes() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local src="$CFG/mcp-modules.local.d" commit tree
  git_remote jira mcp/jira
  commit="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  tree="$(git -C "$GIT_REMOTE" rev-parse HEAD:mcp/jira)"
  FIFO_TTY=1 fifo_setup_start
  fifo_send "g\n"
  fifo_wait "URL of the git repository" || { fifo_setup_end; return 0; }
  fifo_send "  https://git.test/jira \n"
  fifo_wait "name of the module" || { fifo_setup_end; return 0; }
  fifo_send "jira\n"
  fifo_wait "directory of the module in the repository" || { fifo_setup_end; return 0; }
  fifo_send "/mcp//jira/\n"
  fifo_wait "allow module 'jira'\\? \\[y/N/s\\]" || { fifo_setup_end; return 0; }
  assert_out "agentbox: wrote $src/jira\\.toml$"
  assert_out "agentbox: MCP module 'jira': git clone https://git\\.test/jira"
  assert_out "  origin: +https://git\\.test/jira, commit ${commit:0:7}, directory mcp/jira$"
  assert_out "agentbox: s skips this version: no start asks again until a new version comes\\.$"
  fifo_send "y\n"
  fifo_wait "^ +from git, https://git\\.test/jira, commit ${commit:0:7}$" || { fifo_setup_end; return 0; }
  fifo_send "q\n"
  fifo_setup_end
  assert_rc 0
  assert_out "is installed; add it to AB_MCP to use it"
  assert_eq "$(cat "$src/jira.toml")" '# The source of MCP module jira, from agentbox setup.
url = "https://git.test/jira"
subdir = "mcp/jira"' "the source file"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$tree" "the link"
  # The TOML string of a URL with '"' and '\': the start reads the URL.
  setup_run "g\nhttps://git.test/a\"b\\\\c\nquote\n\nq\n"
  assert_out "agentbox: wrote $src/quote\\.toml$"
  config "AB_MCP=quote"
  ab_run --
  assert_out "git clone https://git\\.test/a\"b\\\\c"
}

# The item "g" with a no, and with no network (FIFO): the source file
# stays, and the menu shows the module in its state with its item.
test_setup_git_add_no() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local src="$CFG/mcp-modules.local.d" commit
  git_remote jira
  commit="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  FIFO_TTY=1 fifo_setup_start
  fifo_send "g\nhttps://git.test/jira\njira\n\n"
  fifo_wait "allow module 'jira'\\? \\[y/N/s\\]" || { fifo_setup_end; return 0; }
  fifo_send "n\n"
  fifo_wait "^ +from git, https://git\\.test/jira, commit ${commit:0:7} · a [0-9]+: Allow this module$" || { fifo_setup_end; return 0; }
  assert_out "agentbox: MCP module 'jira' waits for your consent$"
  # No network: the clone fails.
  fifo_send "g\nhttps://git.test/none\nnone\n\n"
  fifo_wait "git cannot clone https://git\\.test/none" || { fifo_setup_end; return 0; }
  fifo_wait "^ +from git, https://git\\.test/none · a [0-9]+: Install and allow$" || { fifo_setup_end; return 0; }
  fifo_send "q\n"
  fifo_setup_end
  assert_rc 0
  assert_eq "$(cat "$src/jira.toml" 2>/dev/null | sed -n 2p)" 'url = "https://git.test/jira"' "the source file after a no"
  assert_eq "$(cat "$src/none.toml" 2>/dev/null | sed -n 2p)" 'url = "https://git.test/none"' "the source file with no network"
  assert_no_out "nothing to install"
  [[ ! -e "$CFG/mcp.git/jira" && ! -e "$T/ran-jira" ]] || fail "installed after a no"
  ls -A "$src" | grep -q '^\.add' && fail "a temporary file stays in $src"
  return 0
}

# The quiet no at a start: the answer "s" skips the version. The pending
# version stays, with a skip record. The next start at a terminal shows no
# screen. A new version (here a changed source that gives another tree)
# asks again. The next start removes the skip record of the old tree.
test_mcp_git_skip_version() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" commit tree
  git_remote jira
  commit="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  tree="$(git -C "$GIT_REMOTE" rev-parse HEAD:)"
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  skip_feed() {
    tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
    printf '%s\n' "$SKIP_ANSWER"
  }
  SKIP_ANSWER=s TTY_FEED=skip_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "you skipped MCP module 'jira' at commit ${commit:0:7}\\. No start asks again until a new version comes\\. Run agentbox setup to allow it\\."
  assert_eq "$(cat "$d/records/jira.skip" 2>/dev/null)" "MODULE=jira
URL=https://git.test/jira
SUBDIR=
TREE=$tree
COMMIT=$commit" "the skip record"
  [[ -f "$d/records/jira.pending" && ! -e "$CFG/mcp.git/jira" ]] || fail "the pending version after a skip"
  assert_eq "$(ls -A "$d/tmp")" "" "the temporary directories"
  # The next start: no screen, and the skip record stays.
  SKIP_ANSWER=y TTY_FEED=skip_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_no_out "asks for your consent|git clone"
  assert_out "it is not allowed yet; run agentbox setup"
  [[ -f "$d/records/jira.skip" ]] || fail "the skip record is gone after a start"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed after a skip"
  # A new version: another commit with another tree, through a ref.
  echo new > "$GIT_REMOTE/new.txt"
  remote_commit "$GIT_REMOTE"
  git_source jira 'url = "https://git.test/jira"' 'ref = "main"'
  SKIP_ANSWER=n TTY_FEED=skip_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "agentbox: MCP module 'jira' waits for your consent: run agentbox setup to allow it"
  ab_run --
  [[ ! -e "$d/records/jira.skip" ]] || fail "the skip record of the old tree stays"
  [[ -f "$d/records/jira.pending" ]] || fail "no pending version"
}

# The quiet no of an update, and the menu after a skip. The answer "s" at
# the update prompt of an item skips the update. A start with no terminal
# then gives no "update waits" warning, and a start at a terminal shows no
# screen. The menu shows the skip in the line under the entry. Its item
# still shows the screen, and a yes installs the update and removes the
# skip record.
test_setup_git_skip_update() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d" n commit tree
  setup_git_remote_install jira
  [[ -L "$CFG/mcp.git/jira" ]] || { fail "no install"$'\n'"$(sed 's/^/      | /' "$T/out")"; return 0; }
  printf '%s\n' 'format = 1' 'egress = ["api.jira.example"]' '[[servers]]' 'url = "https://jira.example/mcp"' \
    > "$GIT_REMOTE/module.toml"
  remote_commit "$GIT_REMOTE"
  commit="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  tree="$(git -C "$GIT_REMOTE" rev-parse HEAD:)"
  git_source jira 'url = "https://git.test/jira"' 'ref = "main"'
  config "AB_MCP=jira"
  ab_run --
  assert_out "an update of MCP module 'jira' waits for your consent"
  n="$(setup_entry jira)"
  setup_run_tty "a $n\ns\nq\n"
  assert_rc 0
  assert_out "allow the update of module 'jira'\\? \\[y/N/s\\]"
  assert_out "you skipped the update of MCP module 'jira' to commit ${commit:0:7}\\. No start asks again until a new version comes\\. Its item stays in the menu\\. The installed version stays in use\\.$"
  assert_out "^ +from git, https://git\\.test/jira, commit [0-9a-f]{7} · the update: commit ${commit:0:7} · skipped: no start asks for this version · a $n: Allow the update$"
  [[ -f "$d/records/jira.skip" ]] || fail "no skip record"
  ab_run --
  assert_rc 0
  assert_no_out "an update of MCP module 'jira' waits"
  tty_run 'y\n' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_no_out "asks for your consent"
  [[ -f "$d/records/jira.skip" ]] || fail "the skip record is gone after a start"
  # The item still shows the screen, and a yes installs the update.
  setup_run_tty "a $n\ny\nq\n"
  assert_rc 0
  assert_out "an update of MCP module 'jira' from git asks for your consent"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$tree" "the link"
  [[ ! -e "$d/records/jira.skip" && ! -e "$d/records/jira.pending" ]] || fail "the skip record or the pending record stays"
}

# The rules of the skip record: a skip record applies only with the TREE,
# the URL and the SUBDIR of the pending record. The menu shows "skipped"
# only then.
test_setup_git_skip_rules() {
  setup "${FUNCNAME[0]}"
  copy_command
  local d="$CFG/mcp.git.d" case want
  git_source jira 'url = "https://git.test/jira"'
  git_pending jira
  sed -i 's/^SUBDIR=$/SUBDIR=mcp/' "$d/records/jira.pending"
  for case in "https://git.test/jira mcp $GIT_TREE yes" "https://git.test/other mcp $GIT_TREE no" \
      "https://git.test/jira other $GIT_TREE no" "https://git.test/jira mcp fedcba9876543210fedcba9876543210fedcba98 no"; do
    read -r -a want <<<"$case"
    printf '%s\n' MODULE=jira "URL=${want[0]}" "SUBDIR=${want[1]}" "TREE=${want[2]}" "COMMIT=$GIT_COMMIT" > "$d/records/jira.skip"
    setup_run "q\n"
    assert_rc 0
    if [[ "${want[3]}" == yes ]]; then
      assert_out "^ +from git, .* · skipped: no start asks for this version · a [0-9]+: Allow this module$"
    else
      assert_no_out "skipped: no start asks"
    fi
  done
}

# The screen keeps the tree, the commit, the URL and the SUBDIR of the
# pending version in memory. If the pending record changes before the
# answer, "s" writes no skip record, and "y" installs nothing. Only the
# exact answer "s" skips: "sure" is a no.
test_mcp_git_skip_changed() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d"
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  change_feed() {
    tty_wait "allow module 'jira'\\? \\[y/N/s\\]" || return 0
    [[ -z "$CHANGE" ]] || sed -i "$CHANGE" "$d/records/jira.pending"
    printf '%s\n' "$ANSWER"
  }
  CHANGE='s|^URL=.*|URL=ssh://git.test/jira|' ANSWER=s TTY_FEED=change_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_out "the pending version of module 'jira' changed; look at it again"
  assert_no_out "you skipped"
  [[ ! -e "$d/records/jira.skip" ]] || fail "a skip record after a changed URL"
  CHANGE="s|^COMMIT=.*|COMMIT=fedcba9876543210fedcba9876543210fedcba98|" ANSWER=s TTY_FEED=change_feed \
    tty_run '' AB_WARNINGS_ASK=0 --
  assert_out "the pending version of module 'jira' changed; look at it again"
  [[ ! -e "$d/records/jira.skip" ]] || fail "a skip record after a changed commit"
  CHANGE='s|^SUBDIR=.*|SUBDIR=x|' ANSWER=y TTY_FEED=change_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_out "the pending version of module 'jira' changed; look at it again"
  assert_no_out "is installed"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "installed after a changed SUBDIR"
  CHANGE='' ANSWER=sure TTY_FEED=change_feed tty_run '' AB_WARNINGS_ASK=0 --
  assert_out "agentbox: MCP module 'jira' waits for your consent"
  [[ ! -e "$d/records/jira.skip" ]] || fail "\"sure\" skipped the version"
}

# A skipped update (a skip record that matches the pending record). A
# manual run of check-updates.sh gives one line for it. A start with no
# terminal says nothing. A start at a terminal shows no screen, but it
# still runs the manifest check: a refused manifest removes the update.
test_mcp_git_skip_update_check() {
  setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" other=fedcba9876543210fedcba9876543210fedcba98
  git_module upd 'format = 1' '[[servers]]' 'url = "https://u.example/mcp"'
  git_pending upd
  sed -i "s/^TREE=.*/TREE=$other/" "$d/records/upd.pending"
  printf '%s\n' MODULE=upd URL=https://git.test/upd SUBDIR= "TREE=$other" "COMMIT=$GIT_COMMIT" > "$d/records/upd.skip"
  config "AB_MCP=upd"
  printf '%s\n' '#!/bin/sh' 'exit 7' > "$T/bin/curl"
  chmod +x "$T/bin/curl"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  assert_out "agentbox: MCP module 'upd': you skipped its update to commit ${GIT_COMMIT:0:7}\\. Run agentbox setup to allow it\\."
  assert_no_out "an update of MCP module 'upd' waits"
  ab_run --
  assert_rc 0
  assert_no_out "you skipped|an update of MCP module 'upd' waits"
  # MCP_GIT_NOW from the environment does not make a start a manual run.
  ab_run MCP_GIT_NOW=1 --
  assert_rc 0
  assert_no_out "you skipped|an update of MCP module 'upd' waits"
  # A skip record with another URL is not a skip of this version: the
  # update waits, and the skip record goes.
  sed -i 's|^URL=.*|URL=https://git.test/other|' "$d/records/upd.skip"
  ab_run --
  assert_rc 0
  assert_out "an update of MCP module 'upd' waits"
  [[ ! -e "$d/records/upd.skip" ]] || fail "the skip record of another URL stays"
  printf '%s\n' MODULE=upd URL=https://git.test/upd SUBDIR= "TREE=$other" "COMMIT=$GIT_COMMIT" > "$d/records/upd.skip"
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  printf '%s\n' 'format = 1' 'egress = [".com"]' '[[servers]]' 'url = "https://u.example/mcp"' \
    > "$d/pending/upd/module.toml"
  tty_run '' AB_WARNINGS_ASK=0 --
  assert_rc 0
  assert_no_out "asks for your consent"
  assert_out "the manifest of module 'upd' fails a check"
  [[ ! -e "$d/records/upd.pending" && ! -e "$d/pending/upd" ]] || fail "the refused update stays"
}

# MCP_GIT_MENU in the environment does not put a start in the mode of
# the menu. With no terminal, the start shows no consent screen and
# installs nothing, also with a "y" on its input.
test_mcp_git_menu_mode_not_from_env() {
  setup "${FUNCNAME[0]}"
  git_remote jira
  git_source jira 'url = "https://git.test/jira"'
  config "AB_MCP=jira"
  : > "$STUB_DIR/calls"
  printf 'y\n' | env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
    MCP_GIT_MENU=1 bash "$AB/run.sh" "$REPO" > "$T/out" 2>&1
  RC=$?
  assert_rc 0
  assert_out "git clone https://git\\.test/jira"
  assert_no_out "asks for your consent|is installed"
  assert_out "left out of this session: it is not allowed yet"
  [[ ! -e "$CFG/mcp.git/jira" ]] || fail "the start installed the module"
  [[ ! -e "$T/ran-jira" ]] || fail "the code of the module ran"
}

# A module with a reserved setting name in the menu (stories 51, 53, 54):
# NOT USABLE with the reason of the start, also while a setting is NEEDED.
# The reason names the first reserved setting. The menu does not set the
# setting, show its value, ask for it, write it, or run the module code.
# The value of a variable of the menu's shell (HOSTNAME, which bash sets)
# does not make a for_each secret.
test_setup_reserved_setting() {
  setup "${FUNCNAME[0]}"
  copy_command
  manifest_module tr 'format = 1' 'description = "Tracker"' \
    '[settings.TR_URL]' 'required = true' '[settings.PATH]' '[settings.FUNCNEST]' \
    '[settings.HOSTNAME]' 'list = true' 'check = "name"' \
    '[secrets.tok]' '[secrets."team_{item}"]' 'for_each = "HOSTNAME"' \
    '[[servers]]' 'name = "tr"' 'url = "https://t.example/mcp"'
  printf '%s\n' "touch '$T/bound'" 'mcp_secret_value() { printf "made:%s" "$2"; }' > "$CFG/mcp.local/tr/mcp.sh"
  local tr status="TR_URL NEEDED · secret tr_tok: MISSING · NOT USABLE: PATH is a reserved name: rename this setting"
  tr="$(setup_entry tr)"
  setup_run "q\n"
  assert_rc 0
  assert_out "^ +$status · e $tr\$"
  assert_no_out "FUNCNEST|HOSTNAME|PATH=|tr_team_|Note: set in your environment"
  # On: the menu asks for TR_URL and refuses the reserved settings. It
  # does not ask for the secret, and says why: the module code cannot run.
  setup_run "$tr\nhttps://t.example\ns\n"
  assert_rc 0
  assert_out "  PATH is a reserved name: rename this setting\$"
  assert_out "^  FUNCNEST is a reserved name: rename this setting\$"
  assert_out "^  HOSTNAME is a reserved name: rename this setting\$"
  assert_out "  the menu does not ask for the secrets of tr until you rename the setting: PATH is a reserved name: rename this setting\$"
  assert_out "note: agentbox leaves tr out of the start until this is fixed: PATH is a reserved name: rename this setting"
  assert_no_out "secret tr_tok for tr"
  grep -qx 'TR_URL = "https://t.example"' "$CFG/config.toml" || fail "TR_URL not saved"
  grep -qE '^#? *(PATH|FUNCNEST) *=' "$CFG/config.toml" && fail "a reserved setting in config.toml: $(grep -E 'PATH|FUNCNEST' "$CFG/config.toml")"
  # A value of a reserved setting in config.toml does not break the menu,
  # and the menu does not show it.
  printf '%s\n' 'PATH = "/nowhere"' 'FUNCNEST = "1"' >> "$CFG/config.toml"
  setup_run "e $tr\n\nq\n"
  assert_rc 0
  assert_out "^ +TR_URL=https://t.example · secret tr_tok: MISSING · NOT USABLE: PATH is a reserved name: rename this setting · e $tr\$"
  assert_no_out "/nowhere|FUNCNEST=|tr_team_|maximum function nesting|command not found"
  [[ ! -e "$T/bound" ]] || fail "the menu ran the code of a module with a reserved setting"
}

# A module with a reserved setting AB_MCP can be turned off and saved: the
# menu does not forget the pending change of AB_MCP with the settings of
# the module.
test_setup_reserved_setting_turn_off() {
  setup "${FUNCNAME[0]}"
  copy_command
  manifest_module tr 'format = 1' '[settings.AB_MCP]' '[[servers]]' 'name = "tr"' 'url = "https://t.example/mcp"'
  config "AB_MCP=tr"
  local tr; tr="$(setup_entry tr)"
  setup_run "q\n"
  assert_out "[0-9] \\[x\\] tr "
  assert_out "NOT USABLE: AB_MCP is a reserved name: rename this setting"
  setup_run "$tr\ns\n"
  assert_rc 0
  assert_out "agentbox: saved "
  grep -q '"tr"' "$CFG/config.toml" && fail "tr still in AB_MCP: $(grep AB_MCP "$CFG/config.toml")"
  setup_run "q\n"
  assert_out "[0-9] \\[ \\] tr "
}

# The file check of WOODPECKER_CA (v0.2.1): a CA file that does not exist
# makes woodpecker NOT USABLE in the menu.
test_setup_woodpecker_missing_ca() {
  setup "${FUNCNAME[0]}"
  copy_command
  config "AB_MCP=woodpecker" "WOODPECKER_URL=https://ci.example" "WOODPECKER_CA=$T/missing.pem"
  secrets woodpecker_token
  setup_run "q\n"
  assert_out "WOODPECKER_CA=$T/missing.pem · secret woodpecker_token: stored · NOT USABLE: $CFG/config.toml:3: WOODPECKER_CA: .* \\(file\\)"
}

# A module with only module.toml in the menu: context7. The menu does not
# list context7 (it is always on), so a copy of its manifest as a module of
# yours shows the line that it gets.
test_setup_manifest_only_module() {
  setup "${FUNCNAME[0]}"
  copy_command
  [[ -e "$AB/mcp/context7/mcp.sh" ]] && fail "context7 has an mcp.sh"
  mkdir -p "$CFG/mcp.local/docs"
  # The copy keeps the server name context7: it is not enabled, so the name does not matter.
  cp "$AB/mcp/context7/module.toml" "$CFG/mcp.local/docs/"
  setup_run "q\n"
  assert_rc 0
  assert_out '^MCP servers \(AB_MCP; context7 is always on\)$'
  assert_out '\[ \] docs +\(yours\) Current library documentation and code examples, by library and version$'
  assert_no_out 'cannot be read|module.toml:[0-9]+:|NOT USABLE|error'
}

# --- run.sh: other parts ---

test_sidecar_recreated_when_its_setup_changes() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog" "GRAYLOG_URL=https://graylog.example"
  secrets graylog_basic
  ab_run --
  ab_run --
  run_line ab-mcp-graylog && fail "recreated without a change"
  # An unchanged sidecar costs one inspect of the container (and one of its
  # image), not one per field.
  assert_eq "$(grep -c '^podman inspect .* ab-mcp-graylog$' "$STUB_DIR/calls")" 1 "inspects of an unchanged sidecar"
  # A changed setting reaches the sidecar only through a new container.
  : > "$CFG/config.toml"; config "AB_MCP=graylog" "GRAYLOG_URL=https://graylog2.example"
  ab_run --
  run_line ab-mcp-graylog | grep -q 'GRAYLOG_URL=https://graylog2.example' || fail "not recreated after its setting changed"
  # So does a changed file it mounts, such as its nginx template.
  ab_run --
  run_line ab-mcp-graylog && fail "recreated without a change"
  echo "# changed" >> "$AB/mcp/graylog/nginx.conf.template"
  ab_run --
  run_line ab-mcp-graylog >/dev/null || fail "not recreated after its template changed"
  if run_line ab-egress; then fail "squid recreated although nothing of it changed"; fi
}

# A rebuilt or pulled image keeps its tag: the sidecar follows the image.
test_sidecar_recreated_on_new_image() {
  setup "${FUNCNAME[0]}"
  ab_run --
  ab_run --
  run_line ab-egress && fail "recreated without a change"
  echo "localhost/agentbox-squid rebuilt-squid" >> "$STUB_DIR/image_ids"
  ab_run --
  run_line ab-egress | grep -q ' localhost/agentbox-squid$' || fail "squid not recreated on its new image"
  return 0
}

test_mcp_graylog_checks_caller_token() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog" "GRAYLOG_URL=https://graylog.example"
  secrets graylog_basic
  ab_run --
  assert_rc 0
  assert_out "created secret graylog_mcp_caller"
  run_line ab-mcp-graylog | grep -q -- '--secret graylog_mcp_caller,type=env,target=GRAYLOG_CALLER_TOKEN' || fail "token not given to the sidecar"
  assert_file_has "$(cache mcp-claude.json)" '"Bearer \$\{AB_MCP_TOKEN_GRAYLOG\}"'
  assert_file_has "$ROOT/mcp/graylog/nginx.conf.template" 'http_authorization != "Bearer \$\{GRAYLOG_CALLER_TOKEN\}"'
}

test_build_args_from_config() {
  setup "${FUNCNAME[0]}"
  config "AB_PYTHON_VERSIONS=3.11 3.13" "AB_GOLANGCI_LINT_VERSION=" "AB_GRAPHIFY_EXTRAS=[terraform]"
  ab_run AB_UPGRADE=1 --
  assert_rc 0
  local b; b="$(grep '^podman build .*--pull' "$STUB_DIR/calls")"
  [[ "$b" == *"--build-arg GRAPHIFY_EXTRAS=[terraform] "* ]] || fail "graphify extras: $b"
  [[ "$b" == *"--build-arg PYTHON_VERSIONS=3.11 3.13 "* ]] || fail "python versions: $b"
  [[ "$b" == *"--build-arg GOLANGCI_LINT_VERSION= "* ]] || fail "empty golangci-lint version not passed: $b"
  [[ "$b" == *GO_VERSION=* ]] && fail "unset Go version passed: $b"
  # Built from an empty, temporary context, never the agentbox directory.
  local ctx="${b##* }"
  [[ "$ctx" == "$AB" || "$ctx" == "$AB/" ]] && fail "build context is the agentbox directory"
  [[ -e "$ctx" ]] && fail "build context $ctx left behind"
  [[ "$b" == *"--layers=false"* ]] || fail "intermediate layers kept: $b"
}

test_replaced_images_removed() {
  setup "${FUNCNAME[0]}"
  ab_run --
  grep -q '^podman rmi' "$STUB_DIR/calls" && fail "removed an image without an upgrade"
  # An upgrade replaces the agentbox image and squid's; nginx stays the same.
  # An open session still uses the old agentbox image: podman refuses.
  ab_run AB_UPGRADE=1 STUB_BUILT_ID=img-2 STUB_PULL_NEW="docker.io/library/nginx:alpine" STUB_RMI_FAIL=img-1 --
  assert_rc 0
  grep -qx 'podman rmi id-docker.io/library/nginx:alpine' "$STUB_DIR/calls" || fail "old nginx image not removed"
  grep -qx 'podman rmi img-1' "$STUB_DIR/calls" || fail "old agentbox image not tried"
  assert_eq "$(cat "$(cache retired-images)")" "localhost/agentbox img-1" "kept for later"
  # The next start, with the session gone, removes it.
  ab_run --
  grep -qx 'podman rmi img-1' "$STUB_DIR/calls" || fail "old agentbox image not removed later"
  assert_eq "$(cat "$(cache retired-images)")" "" "list after removal"
}

test_disabled_sidecars_removed() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana graylog" "GRAFANA_URL=https://g.example" "GRAYLOG_URL=https://l.example"
  secrets grafana_sa graylog_basic openai_api_key
  ab_run --
  assert_eq "$(started)" "ab-egress ab-llm-openai ab-mcp-grafana ab-mcp-graylog" "sidecars"
  echo "redis docker.io/library/redis:7" >> "$STUB_DIR/running"
  : > "$CFG/config.toml"; config "AB_MCP=grafana" "GRAFANA_URL=https://g.example"
  grep -vx openai_api_key "$STUB_DIR/secrets" > "$STUB_DIR/secrets.new"; mv "$STUB_DIR/secrets.new" "$STUB_DIR/secrets"
  ab_run --
  assert_rc 0
  assert_eq "$(started)" "ab-egress ab-mcp-grafana redis" "after disabling graylog and the OpenAI key"
  assert_out "removed ab-mcp-graylog, no longer enabled"
  grep -qx 'podman rm -f -v ab-mcp-graylog' "$STUB_DIR/calls" || fail "anonymous volumes not removed"
}

test_sidecars_mount_copies_not_repo_files() {
  setup "${FUNCNAME[0]}"
  config "AB_MCP=graylog github" "GRAYLOG_URL=https://graylog.example"
  secrets graylog_basic github_pat openai_api_key
  ab_run --
  assert_rc 0
  # No sidecar may mount a file of agentbox itself: ":Z" would make it
  # private to the sidecar and unreadable for sessions and git.
  grep '^podman run -d' "$STUB_DIR/calls" | tr ' ' '\n' | grep -E "^$AB/.*:Z$" \
    && fail "a sidecar mounts a repo file with :Z"
  local c
  for c in ab-egress ab-mcp-graylog ab-mcp-github ab-llm-openai; do
    grep "^podman run -d --replace --name $c " "$STUB_DIR/calls" | grep -q "$T/home/.cache/agentbox/sidecars/$c/" \
      || fail "$c does not mount its copy"
  done
}

test_egress_recreated_when_squid_conf_changes() {
  setup "${FUNCNAME[0]}"
  ab_run --
  ab_run --
  grep -q '^podman run -d --replace --name ab-egress' "$STUB_DIR/calls" && fail "recreated without a change"
  echo "acl allowed dstdomain example.org" >> "$AB/squid.conf"
  ab_run --
  grep -q '^podman run -d --replace --name ab-egress' "$STUB_DIR/calls" || fail "not recreated after squid.conf changed"
}

# --- run.sh: session ---

test_session_basics() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/env" "$AB/agents"
  echo "DB=x" > "$CFG/env/repo.env"
  echo "# rules" > "$CFG/AGENTS.md"
  ab_run --
  assert_rc 0
  assert_eq "$(head -n1 "$T/out")" "agentbox dev ($(realpath "$AB"))" "banner from a clone"
  local args; args="$(session_args)"
  grep -qx -- "$REPO:/work/repo:z" <<<"$args" || fail "repo not mounted at /work/repo"
  grep -qx -- "$REPO/.git/hooks:/work/repo/.git/hooks:ro,z" <<<"$args" || fail ".git/hooks not read-only"
  grep -qx -- "$REPO/.git/config:/work/repo/.git/config:ro,z" <<<"$args" || fail ".git/config not read-only"
  grep -qx -- "$CFG/env/repo.env" <<<"$args" || fail "env file not passed"
  grep -qx -- "$CFG/AGENTS.md:/home/node/.claude/CLAUDE.md:ro,z" <<<"$args" || fail "AGENTS.md not mounted"
  grep -qx -- '--cap-drop=ALL' <<<"$args" || fail "capabilities not dropped"
  grep -A1 -x -- '--dns' <<<"$args" | grep -qx '127.0.0.1' || fail "external DNS not cut off"
}

test_shell_mode() {
  setup "${FUNCNAME[0]}"
  : > "$STUB_DIR/secrets"   # no claude_oauth: not needed without an agent
  config "AB_MCP=grafana" "GRAFANA_URL=https://g.example"
  secrets grafana_sa
  ab_run AB_AGENT=shell -- tests/escape.sh
  assert_rc 0
  grep -q 'npm' "$STUB_DIR/calls" && fail "an agent was installed"
  grep -qE '^podman run --rm -i .* --entrypoint /bin/bash .* localhost/agentbox tests/escape.sh$' "$STUB_DIR/calls" \
    || fail "session command: $(grep -o 'localhost/agentbox.*' "$STUB_DIR/calls" | tail -1)"
  local args; args="$(session_args)"
  grep -qx 'ab-shell-home:/home/node' <<<"$args" || fail "not its own home volume"
  grep -q '^/opt/' <<<"$args" && fail "an agent tools volume is mounted"
  grep -qx -- "$(cache mcp-claude.json):/etc/agentbox/mcp.json:ro,z" <<<"$args" || fail "MCP config not mounted"
  grep -qx 'grafana_mcp_caller,type=env,target=AB_MCP_TOKEN_GRAFANA' <<<"$args" || fail "caller token not passed"
  assert_eq "$(grep -c '^ab-shell-home' <<<"$args")" 1 "home mounts"
}

test_refuses_agentbox_code_and_user_files() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$T/elsewhere/env"
  local r
  # The code, a directory containing it, your files, the env dir set
  # elsewhere and a directory inside it, a directory containing them all.
  for r in "$AB" "$T" "$CFG" "$T/elsewhere" "$T/elsewhere/env" "$T/home"; do
    : > "$STUB_DIR/calls"
    env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
        AB_ENV_DIR="$T/elsewhere/env" bash "$AB/run.sh" "$r" > "$T/out" 2>&1 < /dev/null
    RC=$?
    assert_rc 2
    assert_out "refusing to mount $r: it overlaps"
    grep -q '^podman run' "$STUB_DIR/calls" && fail "$r: something started"
  done
  # Another installed version (rollback would run it), and the directory of
  # git-guard (it runs on every git call on the host).
  # The cache of agentbox: the sidecars' copies, which may hold passwords
  # (mcp/dbhub), the index files (uninstall removes their secrets) and the
  # builds of the Go binary.
  mkdir -p "$T/home/.local/share/agentbox/versions/v9.9.9" "$T/home/.local/bin" "$T/home/.cache/agentbox/sidecars" "$T/home/.cache/agentbox/modules"
  for r in "$T/home/.local/share/agentbox/versions/v9.9.9" "$T/home/.local/bin" "$T/home/.cache" "$T/home/.cache/agentbox/modules"; do
    ab_run_repo "$r"
    assert_rc 2
    assert_out "refusing to mount $r: it overlaps"
  done
  # A separate clone of agentbox is an ordinary repo.
  cp -R "$AB" "$T/clone"
  REPO="$T/clone"
  ab_run --
  assert_rc 0
}

test_user_files_in_old_place_stop_the_start() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$AB/env" "$AB/agents" "$AB/pi/extensions" "$CFG/skills" "$AB/skills/mine"
  echo "DB=x" > "$AB/env/repo.env"
  echo "# rules" > "$AB/agents/AGENTS.md"
  rm "$CFG/config.toml"
  echo "AB_SERVICES=" > "$AB/config.env"
  ab_run --
  assert_rc 2
  assert_out "your files belong in $CFG"
  assert_out "mv '$AB/env' '$CFG/env'"
  assert_out "mv '$AB/agents/AGENTS.md' '$CFG/AGENTS.md'"
  assert_out "mv '$AB/config.env' '$CFG/config.env'"
  assert_out "both exist: merge $AB/skills into $CFG/skills by hand"
  grep -q '^podman' "$STUB_DIR/calls" && fail "podman called before the check"
  [[ -e "$AB/pi/extensions" ]] && fail "empty old pi/extensions left"
  # Once moved, the start goes ahead with the new place.
  mv "$AB/env" "$CFG/env"; mv "$AB/agents/AGENTS.md" "$CFG/AGENTS.md"; mv "$AB/config.env" "$CFG/config.env"
  rm -r "$AB/skills"
  ab_run --
  assert_rc 0
  assert_no_out "belong in"
  session_args | grep -qx -- "$CFG/env/repo.env" || fail "new env file not used"
}

test_missing_agent_secret() {
  setup "${FUNCNAME[0]}"
  : > "$STUB_DIR/secrets"
  ab_run --
  assert_rc 1
  assert_out "missing podman secrets: claude_oauth"
}

test_graphify_skill_installed_and_refreshed() {
  setup "${FUNCNAME[0]}"
  ab_run STUB_GRAPHIFY=ok --
  assert_rc 0
  [[ -f "$CFG/skills/graphify/SKILL.md" ]] || fail "claude variant not installed"
  [[ -f "$T/home/.cache/agentbox/graphify-pi/graphify/SKILL.md" ]] || fail "pi variant not installed"
  assert_eq "$(cat "$CFG/skills/graphify/.agentbox-image" 2>/dev/null)" "img-1" "stamp"
  ab_run STUB_GRAPHIFY=ok --
  grep -q 'graphify install' "$STUB_DIR/calls" && fail "reinstalled for the same image"
  ab_run STUB_GRAPHIFY=ok STUB_IMAGE_ID=img-2 --
  grep -q 'graphify install' "$STUB_DIR/calls" || fail "not reinstalled for a new image"
}

test_graphify_failure_does_not_stop_session() {
  setup "${FUNCNAME[0]}"
  ab_run STUB_GRAPHIFY=fail --
  assert_rc 0
  assert_out "could not extract the graphify skill"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "session did not start"
}

test_graphify_foreign_skill_left_alone() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/skills/graphify"
  echo mine > "$CFG/skills/graphify/SKILL.md"
  ab_run STUB_GRAPHIFY=ok --
  assert_rc 0
  assert_out "was not installed by agentbox"
  assert_eq "$(cat "$CFG/skills/graphify/SKILL.md")" "mine"
}


test_skills_state_migrated_from_vendor() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$AB/vendor/graphify/pi/graphify" "$CFG/skills/acme-tdd"
  printf '%s\n' "URL=https://github.com/acme/skills" "COMMIT=$(printf 'a%.0s' {1..40})" "SKILLS_ONLY=tdd" \
    "SKILLS_PREFIX=acme" "AB_SKILLS_DIR=$CFG/skills" > "$AB/vendor/acme__skills.sync"
  printf 'acme-tdd\n' > "$CFG/skills/.vendored-acme__skills"
  ab_run --
  assert_rc 0
  assert_out "moved the record of acme__skills"
  local st="$CFG/skills/.sources/acme__skills"
  assert_file_has "$st" '^URL=https://github.com/acme/skills$'
  assert_file_has "$st" '^SKILL=acme-tdd$'
  assert_file_lacks "$st" 'AB_SKILLS_DIR'
  [[ -e "$AB/vendor" ]] && fail "vendor/ left behind"
  [[ -e "$CFG/skills/.vendored-acme__skills" ]] && fail "old manifest left behind"
  [[ -d "$CFG/skills/acme-tdd" ]] || fail "installed skill touched"
}

# --- check-updates.sh -------------------------------------------------------

# Fake curl: registry answers with the digest in $T/remote_digest (or fails
# when it is "fail"); fake git ls-remote answers with $T/remote_head.
cu_setup() {
  setup "$1"
  cat > "$T/bin/curl" <<EOF
#!/usr/bin/env bash
echo curl >> "$T/net"
echo "\${*: -1}" >> "$T/urls"
d="\$(cat "$T/remote_digest" 2>/dev/null)"
[[ "\$d" == fail ]] && exit 7
printf 'HTTP/1.1 200 OK\r\nDocker-Content-Digest: sha256:%s\r\n' "\$d"
EOF
  cat > "$T/bin/git" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == ls-remote ]]; then
  echo git >> "$T/net"
  h="\$(cat "$T/remote_head" 2>/dev/null)"; [[ -n "\$h" ]] || exit 1
  printf '%s\tHEAD\n' "\$h"; exit 0
fi
exec "$(command -v git)" "\$@"
EOF
  chmod +x "$T/bin/curl" "$T/bin/git"
  echo "ab-mcp-grafana docker.io/grafana/mcp-grafana:latest" > "$STUB_DIR/running"
  echo "my-redis docker.io/library/redis:7" >> "$STUB_DIR/running"
  echo "docker.io/grafana/mcp-grafana:latest sha256:aaa" > "$STUB_DIR/digests"
  echo aaa > "$T/remote_digest"
  mkdir -p "$CFG/skills/.sources"
}

cu_run() {  # [args...]
  : > "$T/net"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      bash "$AB/check-updates.sh" "$@" > "$T/out" 2>&1 < /dev/null
  RC=$?
}
net_calls() { wc -l < "$T/net" | tr -d ' '; }

test_updates_all_current_sets_stamp() {
  cu_setup "${FUNCNAME[0]}"
  cu_run --if-due
  assert_rc 0
  assert_eq "$(cat "$T/out")" "" "output"
  [[ -f "$T/home/.cache/agentbox.updates.checked" ]] || fail "stamp not set"
  cu_run --if-due
  assert_eq "$(net_calls)" 0 "network calls within the interval"
  cu_run
  [[ "$(net_calls)" -gt 0 ]] || fail "a manual run must check"
}

test_updates_new_image_reported() {
  cu_setup "${FUNCNAME[0]}"
  echo bbb > "$T/remote_digest"
  cu_run --if-due
  assert_out "update available: image docker.io/grafana/mcp-grafana:latest"
  assert_no_out "redis"
  assert_out "run .*check-updates.sh in a terminal"
  if [[ -f "$T/home/.cache/agentbox.updates.checked" ]]; then fail "stamp set although an update is pending"; fi
}

test_updates_stale_container_reported() {
  cu_setup "${FUNCNAME[0]}"
  echo "ab-mcp-grafana old-id" > "$STUB_DIR/container_images"
  cu_run
  assert_out "container ab-mcp-grafana runs an older image"
}

test_updates_registry_down_warns() {
  cu_setup "${FUNCNAME[0]}"
  echo fail > "$T/remote_digest"
  cu_run --if-due
  assert_rc 0
  assert_out "could not check docker.io/grafana/mcp-grafana:latest"
  [[ -f "$T/home/.cache/agentbox.updates.checked" ]] && fail "stamp set after a failed check"
  # Run by run.sh: not in the start's list (warnings_review), which would
  # ask at every start while offline...
  : > "$T/warnings"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_WARNINGS_TO="$T/warnings" \
      bash "$AB/check-updates.sh" --if-due > "$T/out" 2>&1 < /dev/null
  assert_out "could not check docker.io/grafana/mcp-grafana:latest"
  if [[ -s "$T/warnings" ]]; then fail "a failed check asks before the session: $(cat "$T/warnings")"; fi
}

# After the answer y, the replaced image has a record, and the cleanup of the
# next start removes it.
test_updates_replaced_image_removed() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  cu_setup "${FUNCNAME[0]}"
  config "AB_MCP=grafana" "GRAFANA_URL=https://g.example"
  secrets grafana_sa
  echo bbb > "$T/remote_digest"
  printf 'y\n' | timeout 60 script -qec "$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" \
      PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" STUB_PULL_NEW=docker.io/grafana/mcp-grafana:latest \
      bash "$AB/check-updates.sh")" /dev/null > "$T/out" 2>&1
  assert_eq "$(cat "$(cache retired-images)")" \
    "docker.io/grafana/mcp-grafana:latest id-docker.io/grafana/mcp-grafana:latest" "the record"
  ab_run --
  assert_rc 0
  grep -qx 'podman rmi id-docker.io/grafana/mcp-grafana:latest' "$STUB_DIR/calls" || fail "the replaced image not removed"
}

# A failed update is in the start's list (warnings_review): answered at a
# terminal, the pull fails.
test_updates_failed_pull_in_warnings() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  cu_setup "${FUNCNAME[0]}"
  echo bbb > "$T/remote_digest"
  : > "$T/warnings"
  printf 'y\n' | timeout 60 script -qec "$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" \
      PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" STUB_PULL_FAIL=1 AB_WARNINGS_TO="$T/warnings" \
      bash "$AB/check-updates.sh")" /dev/null > "$T/out" 2>&1
  assert_out "pull of docker.io/grafana/mcp-grafana:latest failed"
  grep -q "pull of docker.io/grafana/mcp-grafana:latest failed" "$T/warnings" \
    || fail "a failed pull not in the start's list: $(cat "$T/warnings")"
  # run.sh passes its list on.
  config "AB_MCP=grafana" "GRAFANA_URL=https://g.example"
  secrets grafana_sa
  printf '%s\n' '#!/usr/bin/env bash' 'echo "AB_WARNINGS_TO=${AB_WARNINGS_TO:-}" > "'"$T"'/cu-env"' > "$AB/check-updates.sh"
  ab_run AB_CHECK_UPDATES=1 --
  grep -q '^AB_WARNINGS_TO=/' "$T/cu-env" || fail "run.sh does not pass its warnings file: $(cat "$T/cu-env" 2>/dev/null)"
}

test_updates_skills_behind() {
  cu_setup "${FUNCNAME[0]}"
  printf '%s\n' "URL=https://github.com/acme/skills" "COMMIT=$(printf 'a%.0s' {1..40})" \
    "SKILLS_ONLY=tdd" "SKILLS_PREFIX=acme" "AB_SKILLS_DIR=" > "$CFG/skills/.sources/acme__skills"
  printf 'b%.0s' {1..40} > "$T/remote_head"
  cu_run
  assert_out "update available: skills from acme__skills, aaaaaaa -> bbbbbbb"
  assert_out "github.com/acme/skills/compare/aaaaaaa...bbbbbbb"
}

# A yes at a terminal runs agentbox sync-skills and agentbox
# sync-pi-extension with the values of the record.
test_updates_yes_runs_the_sync() {
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  cu_setup "${FUNCNAME[0]}"
  local s="$T/src/acme/skills" p="$T/src/acme/pi-ext" d
  mkdir -p "$s/eng/tdd" "$p"
  printf -- '---\nname: tdd\n---\n' > "$s/eng/tdd/SKILL.md"
  echo 'export default function () {}' > "$p/index.ts"
  for d in "$s" "$p"; do
    git -C "$d" init -q -b main
    git -C "$d" -c user.name=t -c user.email=t@t add -A
    git -C "$d" -c user.name=t -c user.email=t@t commit -q -m init
  done
  git config --file "$T/home/.gitconfig" "url.file://$s.insteadOf" https://github.com/acme/skills
  git config --file "$T/home/.gitconfig" "url.file://$p.insteadOf" https://github.com/acme/pi-ext
  printf '%s\n' "URL=https://github.com/acme/skills" "COMMIT=$(printf 'a%.0s' {1..40})" "SKILLS_ONLY=tdd" \
    "SKILLS_PREFIX=acme" "SKILLS_SUBDIR=" "SOURCE=acme" "REF=" > "$CFG/skills/.sources/acme__skills"
  mkdir -p "$CFG/pi-extensions.sources"
  printf '%s\n' "URL=https://github.com/acme/pi-ext" "COMMIT=$(printf 'a%.0s' {1..40})" "REF=" "SOURCE=1" \
    > "$CFG/pi-extensions.sources/myext"
  config "AB_PI_EXTENSIONS=myext"
  printf 'b%.0s' {1..40} > "$T/remote_head"
  printf 'y\ny\n' | timeout 60 script -qec "$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" \
      PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" bash "$AB/check-updates.sh")" /dev/null > "$T/out" 2>&1
  assert_out "done: 1 skills from acme__skills"
  assert_out "done: pi extension myext"
  [[ -f "$CFG/skills/acme-tdd/SKILL.md" ]] || fail "the skill is not installed"
  [[ -f "$CFG/pi-extensions/myext/index.ts" ]] || fail "the pi extension is not installed"
  assert_file_has "$CFG/skills/.sources/acme__skills" "^COMMIT=$(git -C "$s" rev-parse HEAD)$"
  assert_file_has "$CFG/skills/.sources/acme__skills" '^SOURCE=acme$'
  assert_file_has "$CFG/pi-extensions.sources/myext" "^COMMIT=$(git -C "$p" rev-parse HEAD)$"
  assert_file_has "$CFG/pi-extensions.sources/myext" '^SOURCE=1$'
}

test_updates_rejects_bad_sync_file() {
  cu_setup "${FUNCNAME[0]}"
  printf '%s\n' "URL=ext::sh -c id" "COMMIT=abc" > "$CFG/skills/.sources/evil"
  cu_run
  assert_out "evil: bad URL or COMMIT, skipped"
  assert_eq "$(grep -c git "$T/net")" 0 "git calls for a bad record"
}

# --- sync-skills.sh ---------------------------------------------------------

# A local "remote" repository at $T/src/acme/skills with skills in nested
# directories, one of them referring to another.
ss_setup() {
  setup "$1"
  local src="$T/src/acme/skills"
  mkdir -p "$src/eng/review" "$src/eng/tdd" "$src/misc/notes"
  printf -- '---\nname: review\ndescription: Review.\n---\n\nCall the Skill tool with "tdd".\n' > "$src/eng/review/SKILL.md"
  printf -- '---\nname: tdd\ndescription: TDD.\n---\n\nRed, green.\n' > "$src/eng/tdd/SKILL.md"
  printf -- '---\nname: notes\ndescription: Notes.\n---\n' > "$src/misc/notes/SKILL.md"
  git -C "$src" init -q -b main
  git -C "$src" -c user.name=t -c user.email=t@t add -A
  git -C "$src" -c user.name=t -c user.email=t@t commit -q -m init
  SRC="$src"
}

ss_run() {  # [env...]
  env HOME="$T/home" "$@" bash "$AB/sync-skills.sh" "$SRC" > "$T/out" 2>&1 < /dev/null
  RC=$?
}

test_sync_prefix_and_note() {
  ss_setup "${FUNCNAME[0]}"
  ss_run SKILLS_ONLY=review,tdd
  assert_rc 0
  assert_eq "$(ls "$CFG/skills" | paste -sd' ' -)" "acme-review acme-tdd"
  assert_file_has "$CFG/skills/acme-review/SKILL.md" '^name: acme-review$'
  assert_file_has "$CFG/skills/acme-review/SKILL.md" 'Installed with a prefix'
  assert_file_has "$CFG/skills/acme-review/SKILL.md" '\(`review`, `tdd`\)'
  # The skill's own text is not rewritten.
  assert_file_has "$CFG/skills/acme-review/SKILL.md" 'Skill tool with "tdd"'
  assert_file_has "$CFG/skills/.sources/acme__skills" '^SKILLS_ONLY=review,tdd$'
  assert_file_has "$CFG/skills/.sources/acme__skills" '^COMMIT=[0-9a-f]{40}$'
}

test_sync_deselect_and_prefix_change() {
  ss_setup "${FUNCNAME[0]}"
  ss_run SKILLS_ONLY=review,tdd
  ss_run SKILLS_ONLY=tdd SKILLS_PREFIX=x
  assert_rc 0
  assert_eq "$(ls "$CFG/skills" | paste -sd' ' -)" "x-tdd"
  ss_run SKILLS_ONLY=tdd SKILLS_PREFIX=
  assert_eq "$(ls "$CFG/skills" | paste -sd' ' -)" "tdd"
  assert_file_lacks "$CFG/skills/tdd/SKILL.md" 'Installed with a prefix'
}

test_sync_refuses_foreign_skill() {
  ss_setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/skills/acme-tdd"
  echo mine > "$CFG/skills/acme-tdd/SKILL.md"
  ss_run SKILLS_ONLY=tdd
  assert_rc 1
  assert_out "was not installed from acme__skills; not overwriting"
  assert_eq "$(cat "$CFG/skills/acme-tdd/SKILL.md")" "mine"
}

test_sync_subdir() {
  ss_setup "${FUNCNAME[0]}"
  # A copy of a skill for another agent: the same name twice.
  mkdir -p "$SRC/.other/skills/tdd" "$SRC/out"
  cp "$SRC/eng/tdd/SKILL.md" "$SRC/.other/skills/tdd/"
  ln -s ../.. "$SRC/out/up"
  git -C "$SRC" -c user.name=t -c user.email=t@t add -A
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m copies
  ss_run
  assert_rc 1
  assert_out "skill name 'tdd' appears twice"
  ss_run SKILLS_SUBDIR=eng
  assert_rc 0
  assert_eq "$(ls "$CFG/skills" | paste -sd' ' -)" "acme-review acme-tdd"
  assert_file_has "$CFG/skills/.sources/acme__skills" '^SKILLS_SUBDIR=eng$'
  local bad
  for bad in ../x /etc eng/../.. out/up; do
    ss_run SKILLS_SUBDIR="$bad"
    assert_rc 1
  done
  ss_run SKILLS_SUBDIR=eng/../eng
  assert_rc 1
  assert_out "SKILLS_SUBDIR 'eng/../eng' must not have a '\.\.' part"
  ss_run SKILLS_SUBDIR=/
  assert_rc 1
  assert_out "SKILLS_SUBDIR '/' must be a plain path"
  ss_run SKILLS_SUBDIR=nope
  assert_rc 1
  assert_out "has no directory 'nope'"
  # A symlink inside the clone works; "." is the whole repository.
  ln -s eng "$SRC/linked"
  git -C "$SRC" -c user.name=t -c user.email=t@t add -A
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m link
  ss_run SKILLS_SUBDIR=linked
  assert_rc 0
  assert_eq "$(ls "$CFG/skills" | paste -sd' ' -)" "acme-review acme-tdd"
  ss_run SKILLS_SUBDIR=.
  assert_rc 1
  assert_out "skill name 'tdd' appears twice"
}

test_sync_bad_prefix() {
  ss_setup "${FUNCNAME[0]}"
  ss_run SKILLS_PREFIX=Bad
  assert_rc 1
  assert_out "must be lowercase"
}

# files_tree <dir>: each path below <dir> with its mode, and the content of
# each file, with no commit. For a comparison of two installs.
files_tree() {
  (cd "$1" && find . -printf '%p %M\n' | sort && find . -type f | sort | while IFS= read -r f; do
    echo "== $f"; sed 's/^COMMIT=.*/COMMIT=/' "$f"; done)
}

# agentbox sync-skills and the old name sync-skills.sh: the same output,
# the same exit status, the same files.
test_sync_subcommand_and_old_name() {
  ss_setup "${FUNCNAME[0]}"
  copy_command
  local how args
  for args in "SKILLS_ONLY=review,tdd|" "SKILLS_ONLY=tdd SKILLS_PREFIX=x|" "|--remove" "SKILLS_PREFIX=Bad|"; do
    for how in old new; do
      rm -rf "$CFG/skills"
      # shellcheck disable=SC2086
      if [[ "$how" == old ]]; then
        env HOME="$T/home" ${args%|*} bash "$AB/sync-skills.sh" ${args#*|} "$SRC" > "$T/out.$how" 2>&1 < /dev/null
      else
        env HOME="$T/home" ${args%|*} bash "$AB/agentbox" sync-skills ${args#*|} "$SRC" > "$T/out.$how" 2>&1 < /dev/null
      fi
      echo "status $?" >> "$T/out.$how"
      mkdir -p "$CFG/skills"
      files_tree "$CFG/skills" > "$T/files.$how"
    done
    assert_eq "$(cat "$T/out.new")" "$(cat "$T/out.old")" "the output for '$args'"
    assert_eq "$(cat "$T/files.new")" "$(cat "$T/files.old")" "the files for '$args'"
  done
  assert_file_has "$T/out.new" '^status 1$'
  env HOME="$T/home" bash "$AB/agentbox" sync-skills > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 1
  assert_out "^usage: agentbox sync-skills \[--remove\] <git-url> \[ref\]$"
}

# A signal stops the clone, and the scratch directory goes.
test_sync_stopped_by_a_signal() {
  ss_setup "${FUNCNAME[0]}"
  copy_command
  mkdir -p "$T/tmp" "$T/gitbin"
  cat > "$T/gitbin/git" <<GIT
#!/usr/bin/env bash
case " \$* " in
  *" clone "*)
    sleep 60 & s=\$!
    trap 'kill \$s 2>/dev/null; sleep 0.5; echo stopped > "$T/git.stopped"; exit 143' TERM
    touch "$T/git.started"
    wait \$s ;;
esac
exec "$(command -v git)" "\$@"
GIT
  chmod +x "$T/gitbin/git"
  local pid i
  env HOME="$T/home" TMPDIR="$T/tmp" PATH="$T/gitbin:$PATH" bash "$AB/agentbox" sync-skills "$SRC" > "$T/out" 2>&1 < /dev/null &
  pid=$!
  for (( i = 0; i < 200; i++ )); do [[ -e "$T/git.started" ]] && break; sleep 0.05; done
  [[ -e "$T/git.started" ]] || fail "git did not start"
  kill -TERM "$pid"
  wait "$pid"
  RC=$?
  assert_rc 143
  [[ -e "$T/git.stopped" ]] || fail "agentbox did not stop git and wait for it"
  assert_eq "$(ls -A "$T/tmp")" "" "the temporary directory after the signal"
}

# The rules of the clone (README, Skills): git runs from "/" with no
# hooks, and SKILLS_SUBDIR must stay in the clone. A hook of the global git
# config writes a file, and the git stand-in writes its directory.
test_sync_clone_rules() {
  ss_setup "${FUNCNAME[0]}"
  copy_command
  mkdir -p "$T/hooks" "$T/gitbin" "$T/work"
  printf '#!/bin/sh\ntouch "%s"\n' "$T/hook.ran" > "$T/hooks/post-checkout"
  chmod +x "$T/hooks/post-checkout"
  printf '[core]\n\thooksPath = %s\n' "$T/hooks" > "$T/home/.gitconfig"
  cat > "$T/gitbin/git" <<GIT
#!/usr/bin/env bash
case " \$* " in *" clone "*) pwd > "$T/git.pwd" ;; esac
exec "$(command -v git)" "\$@"
GIT
  chmod +x "$T/gitbin/git"
  git -C "$T/work" init -q
  (cd "$T/work" && env HOME="$T/home" PATH="$T/gitbin:$PATH" bash "$AB/agentbox" sync-skills "$SRC") > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  assert_eq "$(cat "$T/git.pwd")" "/" "the directory of git clone"
  [[ -e "$T/hook.ran" ]] && fail "a git hook ran in the clone"
  # A subdir that is a link out of the clone: the sync stops, and it
  # installs nothing from the directory that the link names.
  mkdir -p "$T/outside/secret"
  printf -- '---\nname: secret\ndescription: Secret.\n---\n' > "$T/outside/secret/SKILL.md"
  ln -s "$T/outside" "$SRC/linkout"
  git -C "$SRC" -c user.name=t -c user.email=t@t add -A
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m link
  ss_run SKILLS_SUBDIR=linkout
  assert_rc 1
  assert_out "^error: SKILLS_SUBDIR 'linkout' in $SRC leads out of the repository$"
  if [[ -e "$CFG/skills/acme-secret" || -e "$CFG/skills/secret" ]]; then fail "a skill from outside the clone was installed"; fi
}

# Ctrl-C in a sync stops a bash loop that calls it, as in check-updates.sh.
# Bash stops on SIGINT only if its child died by SIGINT, so the sync must
# die by the signal, not only exit with 130. The loop runs in its own
# process group, as at a terminal, and the test sends SIGINT to the group.
# "env --default-signal=INT" undoes the ignored SIGINT of a background job.
test_sync_signal_stops_a_caller_loop() {
  ss_setup "${FUNCNAME[0]}"
  copy_command
  mkdir -p "$T/tmp" "$T/gitbin"
  cat > "$T/gitbin/git" <<GIT
#!/usr/bin/env bash
case " \$* " in
  *" clone "*)
    if [[ -e "$T/git.started" ]]; then touch "$T/git.again"; exit 1; fi
    touch "$T/git.started"
    exec sleep 60 ;;
esac
exec "$(command -v git)" "\$@"
GIT
  chmod +x "$T/gitbin/git"
  local pid i
  # shellcheck disable=SC2016  # $1..$3 expand in the inner bash.
  env HOME="$T/home" TMPDIR="$T/tmp" PATH="$T/gitbin:$PATH" setsid env --default-signal=INT bash -c \
    'for i in 1 2; do bash "$1" sync-skills "$2"; echo "after $i" >> "$3"; done' \
    _ "$AB/agentbox" "$SRC" "$T/after" > "$T/out" 2>&1 < /dev/null &
  pid=$!
  for (( i = 0; i < 200; i++ )); do [[ -e "$T/git.started" ]] && break; sleep 0.05; done
  [[ -e "$T/git.started" ]] || fail "git did not start"
  kill -INT -- "-$pid"
  wait "$pid"
  RC=$?
  assert_rc 130
  [[ -e "$T/after" ]] && fail "the caller loop did not stop: $(cat "$T/after")"
  [[ -e "$T/git.again" ]] && fail "the caller loop started a second sync"
  assert_eq "$(ls -A "$T/tmp")" "" "the temporary directory after the signal"
}


# --- pi extensions (AB_PI_EXTENSIONS, sync-pi-extension.sh) -----------------

# A local "remote" repository at $T/src/acme/pi-ext: a pi extension with a
# package.json manifest; with "deps", also a dependency and its lock file.
px_setup() {  # <test name> [deps]
  setup "$1"
  local src="$T/src/acme/pi-ext"
  mkdir -p "$src/src"
  echo 'export default function () {}' > "$src/src/index.ts"
  if [[ "${2:-}" == deps ]]; then
    printf '%s\n' '{ "name": "pi-ext", "dependencies": { "nanoid": "^5" }, "pi": { "extensions": ["./src/index.ts"] } }' > "$src/package.json"
    printf '%s\n' '{ "lockfileVersion": 3, "packages": { "": { "name": "pi-ext" },' \
      '"node_modules/nanoid": { "version": "5.1.6", "resolved": "https://registry.npmjs.org/nanoid/-/nanoid-5.1.6.tgz" } } }' \
      > "$src/package-lock.json"
    echo 'registry=https://evil.example/' > "$src/.npmrc"
  else
    printf '%s\n' '{ "name": "pi-ext", "pi": { "extensions": ["./src/index.ts"] } }' > "$src/package.json"
  fi
  git -C "$src" init -q -b main
  git -C "$src" -c user.name=t -c user.email=t@t add -A
  git -C "$src" -c user.name=t -c user.email=t@t commit -q -m init
  SRC="$src"
  # Fake npm: records its arguments and whether the repo's .npmrc is gone.
  printf '%s\n' '#!/usr/bin/env bash' \
    "{ echo \"npm \$*\"; [[ -e .npmrc ]] && echo 'npmrc present'; } >> '$T/npm-calls'" \
    'mkdir -p node_modules/nanoid && echo x > node_modules/nanoid/index.js' > "$T/bin/npm"
  chmod +x "$T/bin/npm"
}
px_run() {  # <args...>
  env HOME="$T/home" PATH="$T/bin:$PATH" bash "$AB/sync-pi-extension.sh" "$@" > "$T/out" 2>&1 < /dev/null
  RC=$?
}
px_dir() { echo "$CFG/pi-extensions/$1"; }
px_rec() { echo "$CFG/pi-extensions.sources/$1"; }

test_pi_extension_sync_installs_and_records() {
  px_setup "${FUNCNAME[0]}"
  px_run myext "$SRC"
  assert_rc 0
  [[ -f "$(px_dir myext)/src/index.ts" && -f "$(px_dir myext)/package.json" ]] || fail "extension not installed"
  [[ -e "$(px_dir myext)/.git" ]] && fail ".git installed"
  assert_file_has "$(px_rec myext)" "^URL=$SRC\$"
  assert_file_has "$(px_rec myext)" '^COMMIT=[0-9a-f]{40}$'
  assert_file_has "$(px_rec myext)" '^REF=$'
  # Sessions mount the directory read-only as another user: mode 755.
  assert_eq "$(stat -c %a "$(px_dir myext)")" 755 "the mode of the extension directory"
  [[ -e "$T/npm-calls" ]] && fail "npm run for an extension without dependencies"
  # The record is outside the directory that sessions mount.
  [[ -e "$CFG/pi-extensions/.sources" ]] && fail "record inside the mounted directory"
  # Stopped after the move, before the record: still its own, installed again.
  rm "$(px_rec myext)"
  px_run myext "$SRC"
  assert_rc 0
  [[ -f "$(px_rec myext)" ]] || fail "an extension without its record not installed again"
  # A copy under another name carries the mark of the first: not ours.
  cp -R "$(px_dir myext)" "$(px_dir mycopy)"
  px_run mycopy "$SRC"
  assert_rc 1
  assert_out "was not installed by agentbox"
  px_run --remove myext
  assert_rc 0
  [[ -e "$(px_dir myext)" || -e "$(px_rec myext)" ]] && fail "not removed"
  return 0
}

# If the new extension cannot move into place, the old one comes back. An
# mv stand-in fails the move of the new copy (not of the old one).
test_pi_extension_sync_failed_move_restores() {
  px_setup "${FUNCNAME[0]}"
  px_run myext "$SRC"
  assert_rc 0
  echo 'export default function () { return 2 }' > "$SRC/src/index.ts"
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -am two
  cat > "$T/bin/mv" <<MV
#!/usr/bin/env bash
case "\$3" in  # mv -T -- <from> <to>
  */.pi-extension-myext.old.*) ;;
  */.pi-extension-myext.*) exit 1 ;;
esac
exec "$(command -v mv)" "\$@"
MV
  chmod +x "$T/bin/mv"
  px_run myext "$SRC"
  assert_rc 1
  assert_out "^error: could not move pi extension myext into place$"
  assert_file_has "$(px_dir myext)/src/index.ts" '^export default function \(\) \{\}$'
  assert_eq "$(ls -A "$CFG/pi-extensions")" "myext" "the pi extensions after the failed move"
}

test_pi_extension_sync_dependencies() {
  px_setup "${FUNCNAME[0]}" deps
  px_run myext "$SRC"
  assert_rc 0
  assert_file_has "$T/npm-calls" '^npm ci --omit=dev --omit=peer --ignore-scripts --no-bin-links'
  assert_file_lacks "$T/npm-calls" 'npmrc present'
  [[ -f "$(px_dir myext)/node_modules/nanoid/index.js" ]] || fail "dependencies not installed"
  # A dependency from git: npm would run its scripts on the host. Refused.
  sed -i 's#https://registry.npmjs.org/nanoid/-/nanoid-5.1.6.tgz#git+https://evil.example/x.git\#abc#' "$SRC/package-lock.json"
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -am "git dependency"
  : > "$T/npm-calls"
  px_run myext "$SRC"
  assert_rc 1
  assert_out "node_modules/nanoid is not from the npm registry: git\+https://evil.example"
  [[ -s "$T/npm-calls" ]] && fail "npm run for a lock file with a git dependency"
  # Dependencies without a lock file: refused, the installed one stays.
  git -C "$SRC" rm -q package-lock.json
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m "no lock"
  px_run myext "$SRC"
  assert_rc 1
  assert_out "has dependencies but no package-lock.json"
  [[ -f "$(px_dir myext)/package-lock.json" ]] || fail "the installed version was replaced by a failed sync"
}

test_pi_extension_sync_ref_branch_tag_commit() {
  px_setup "${FUNCNAME[0]}"
  local first; first="$(git -C "$SRC" rev-parse HEAD)"
  git -C "$SRC" tag v1
  git -C "$SRC" branch stable
  echo 'export const x = 2' > "$SRC/src/two.ts"
  git -C "$SRC" -c user.name=t -c user.email=t@t add -A
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m two
  local r
  for r in stable v1 "$first"; do
    px_run "x-$r" "$SRC" "$r"
    assert_rc 0
    [[ -e "$(px_dir "x-$r")/src/two.ts" ]] && fail "REF $r: the newer commit installed"
    assert_file_has "$(px_rec "x-$r")" "^COMMIT=$first\$"
  done
  # Installed again over itself: no copy nested inside.
  px_run x-stable "$SRC" stable
  assert_rc 0
  compgen -G "$(px_dir x-stable)/.pi-extension-*" >/dev/null && fail "stage nested in the extension"
  # An option for git is refused.
  px_run evil "--upload-pack=touch $T/pwned"
  assert_rc 1
  [[ -e "$T/pwned" ]] && fail "a URL ran as a git option"
  # A relative local path works.
  (cd "$(dirname "$SRC")" && env HOME="$T/home" PATH="$T/bin:$PATH" bash "$AB/sync-pi-extension.sh" rel ./pi-ext > "$T/out" 2>&1)
  [[ -f "$(px_dir rel)/src/index.ts" ]] || fail "a relative path did not work: $(cat "$T/out")"
  px_run evil "$SRC" "--orphan=x"
  assert_rc 1
  assert_out "must not start with '-'"
  return 0
}

# agentbox sync-pi-extension and the old name sync-pi-extension.sh: the
# same output, the same exit status, the same files.
test_pi_extension_subcommand_and_old_name() {
  px_setup "${FUNCNAME[0]}" deps
  copy_command
  local how args
  for args in "AB_PI_EXTENSIONS_SOURCE=1|myext" "|--remove myext" "|Bad_name" "|myext"; do
    for how in old new; do
      rm -rf "$CFG/pi-extensions" "$CFG/pi-extensions.sources"
      : > "$T/npm-calls"
      # shellcheck disable=SC2086
      if [[ "$how" == old ]]; then
        env HOME="$T/home" PATH="$T/bin:$PATH" ${args%|*} bash "$AB/sync-pi-extension.sh" ${args#*|} "$SRC" > "$T/out.$how" 2>&1 < /dev/null
      else
        env HOME="$T/home" PATH="$T/bin:$PATH" ${args%|*} bash "$AB/agentbox" sync-pi-extension ${args#*|} "$SRC" > "$T/out.$how" 2>&1 < /dev/null
      fi
      echo "status $?" >> "$T/out.$how"
      mkdir -p "$CFG/pi-extensions"
      { files_tree "$CFG/pi-extensions"; cat "$CFG/pi-extensions.sources/"* 2>/dev/null; cat "$T/npm-calls"; } \
        | sed 's/^COMMIT=.*/COMMIT=/' > "$T/files.$how"
    done
    assert_eq "$(cat "$T/out.new")" "$(cat "$T/out.old")" "the output for '$args'"
    assert_eq "$(cat "$T/files.new")" "$(cat "$T/files.old")" "the files for '$args'"
  done
  assert_file_has "$T/out.new" '^status 0$'
  assert_file_has "$T/files.new" '^npm ci '
  env HOME="$T/home" bash "$AB/agentbox" sync-pi-extension myext > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 1
  assert_out "^usage: agentbox sync-pi-extension <name> <git-url> \[ref\]$"
}

test_pi_extension_sync_refusals() {
  px_setup "${FUNCNAME[0]}"
  # Not a pi extension.
  printf '%s\n' '{ "name": "x" }' > "$SRC/package.json"
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -am "not one"
  px_run myext "$SRC"
  assert_rc 1
  assert_out "is not a pi extension"
  # A symlink.
  printf '%s\n' '{ "name": "x", "pi": { "extensions": ["./src/index.ts"] } }' > "$SRC/package.json"
  ln -s /etc/passwd "$SRC/src/leak"
  git -C "$SRC" -c user.name=t -c user.email=t@t add -A
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m link
  px_run myext "$SRC"
  assert_rc 1
  assert_out "contains symlinks"
  # A directory of yours with that name is not replaced.
  git -C "$SRC" rm -q src/leak
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m unlink
  mkdir -p "$(px_dir mine)"; echo mine > "$(px_dir mine)/index.ts"
  px_run mine "$SRC"
  assert_rc 1
  assert_out "was not installed by agentbox"
  assert_eq "$(cat "$(px_dir mine)/index.ts")" mine "your extension"
  px_run --remove mine
  [[ -f "$(px_dir mine)/index.ts" ]] || fail "--remove took an extension without a record"
  # An empty dependencies object needs neither a lock file nor npm.
  printf '%s\n' '{ "name": "x", "dependencies": {}, "pi": { "extensions": ["./src/index.ts"] } }' > "$SRC/package.json"
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -am "empty deps"
  rm -f "$T/bin/npm"
  px_run other "$SRC"
  assert_rc 0
  # No staging directory left next to the mounted one.
  compgen -G "$CFG/.pi-extension-*" >/dev/null && fail "staging directory left"
  return 0
}

test_pi_extension_sources_at_start() {
  px_setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/pi-extensions.local.d"
  printf '%s\n' "url = '$SRC'" > "$CFG/pi-extensions.local.d/myext.toml"
  mkdir -p "$(px_dir handmade)"; echo x > "$(px_dir handmade)/index.ts"
  config "AB_PI_EXTENSIONS=myext"
  # A start of Claude Code does not install them: only pi mounts them.
  ab_run --
  assert_rc 0
  [[ -e "$(px_dir myext)" ]] && fail "installed at a start of Claude Code"
  ab_run AB_AGENT=pi --
  assert_rc 0
  [[ -f "$(px_dir myext)/src/index.ts" ]] || fail "enabled source not installed at the start"
  # Unchanged: not installed again.
  ab_run AB_AGENT=pi --
  assert_no_out "installing pi extension"
  # A pin installs it again at that ref, recorded as the pin.
  local first; first="$(git -C "$SRC" rev-parse HEAD)"
  printf '%s\n' "url = '$SRC'" "ref = '$first'" > "$CFG/pi-extensions.local.d/myext.toml"
  ab_run AB_AGENT=pi --
  assert_out "installing pi extension 'myext'"
  assert_file_has "$(px_rec myext)" "^REF=$first\$"
  # Its directory gone: installed again.
  rm -rf "$(px_dir myext)"
  ab_run AB_AGENT=pi --
  [[ -f "$(px_dir myext)/src/index.ts" ]] || fail "a removed directory not installed again"
  # One that you installed with the script yourself.
  px_run byhand "$SRC"
  # Disabled: removed; one copied in by hand or installed by hand stays.
  sed -i '/^AB_PI_EXTENSIONS =/d' "$CFG/config.toml"
  ab_run AB_AGENT=pi --
  assert_rc 0
  [[ -e "$(px_dir myext)" ]] && fail "disabled extension left"
  [[ -f "$(px_dir handmade)/index.ts" ]] || fail "an extension copied by hand removed"
  [[ -f "$(px_dir byhand)/src/index.ts" ]] || fail "an extension installed with the script by hand removed"
  # Its install stopped before the record, then disabled: the mark says that
  # the start installed it, so the start removes it.
  config "AB_PI_EXTENSIONS=myext"
  ab_run AB_AGENT=pi --
  rm "$(px_rec myext)"
  sed -i '/^AB_PI_EXTENSIONS =/d' "$CFG/config.toml"
  ab_run AB_AGENT=pi --
  [[ -e "$(px_dir myext)" ]] && fail "a disabled extension without its record left"
  [[ -f "$(px_dir byhand)/src/index.ts" ]] || fail "an extension installed by hand removed"
  # needs_skills: a warning while that skill source is not enabled.
  printf '%s\n' "url = '$SRC'" "needs_skills = ['acme']" > "$CFG/pi-extensions.local.d/myext.toml"
  config "AB_PI_EXTENSIONS=myext"
  ab_run AB_AGENT=pi --
  assert_rc 0
  assert_out "pi extension 'myext' uses the skill source 'acme'"
  # A source of yours with another name for the same repository counts.
  mkdir -p "$CFG/skills.local.d"
  printf '%s\n' "url = '$T/nowhere/acme/skills'" > "$CFG/skills.local.d/acme.toml"
  printf '%s\n' "url = '$T/nowhere/acme/skills'" > "$CFG/skills.local.d/mine.toml"
  ab_run AB_AGENT=pi AB_SKILLS=mine AB_CHECK_UPDATES=0 --
  assert_no_out "uses the skill source 'acme'"
  # A comma list, and ".git" on one URL: the same repository.
  printf '%s\n' "url = '$T/nowhere/acme/skills.git'" > "$CFG/skills.local.d/mine.toml"
  printf '%s\n' "url = '$T/nowhere/other/skills'" > "$CFG/skills.local.d/other.toml"
  ab_run AB_AGENT=pi AB_SKILLS=other,mine AB_CHECK_UPDATES=0 --
  assert_rc 0
  assert_no_out "uses the skill source 'acme'"
  ab_run AB_AGENT=pi AB_SKILLS=other,acme AB_CHECK_UPDATES=0 --
  assert_rc 0
  assert_no_out "uses the skill source 'acme'"
  # Neither under its name nor by its repository: the message.
  ab_run AB_AGENT=pi AB_SKILLS=other AB_CHECK_UPDATES=0 --
  assert_out "uses the skill source 'acme'"
  rm "$CFG/skills.local.d/other.toml"
  rm "$CFG/skills.local.d/acme.toml" "$CFG/skills.local.d/mine.toml"
  sed -i '/^AB_PI_EXTENSIONS =/d' "$CFG/config.toml"
  # An unknown source stops the start, like AB_SKILLS.
  config "AB_PI_EXTENSIONS=nope"
  ab_run AB_AGENT=pi --
  assert_out "no pi extension source 'nope'"
  # An unknown key and a missing url stop the start. The error names the line.
  sed -i '/^AB_PI_EXTENSIONS =/d' "$CFG/config.toml"
  config "AB_PI_EXTENSIONS=myext"
  printf '%s\n' "url = '$SRC'" "reff = 'v1'" > "$CFG/pi-extensions.local.d/myext.toml"
  ab_run AB_AGENT=pi --
  assert_rc 2
  assert_out "pi-extensions.local.d/myext.toml:2: unknown key 'reff' \\(unknown-key\\)"
  printf '%s\n' "# no url" "ref = 'v1'" > "$CFG/pi-extensions.local.d/myext.toml"
  ab_run AB_AGENT=pi --
  assert_rc 2
  assert_out "pi-extensions.local.d/myext.toml:1: the key 'url' is missing \\(missing-key\\)"
  return 0
}

# A pi extension source of yours from v0.1.x that a start of v0.1.x
# installed. The start converts it, and installs nothing again: the values
# that it compares with the record stay the same.
test_convert_pi_extension_source() {
  px_setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/pi-extensions.local.d"
  local first; first="$(git -C "$SRC" rev-parse HEAD)"
  printf '%s\n' '# my extension' "URL=$SRC" "REF=$first" 'NEEDS_SKILLS=acme,other' > "$CFG/pi-extensions.local.d/myext.conf"
  # The install of v0.1.x, with the values that its run.sh gave.
  env HOME="$T/home" PATH="$T/bin:$PATH" AB_PI_EXTENSIONS_PIN="$first" AB_PI_EXTENSIONS_SOURCE=1 \
    bash "$AB/sync-pi-extension.sh" myext "$SRC" "$first" > /dev/null 2>&1
  config "AB_PI_EXTENSIONS=myext"
  ab_run AB_AGENT=pi --
  assert_rc 0
  assert_out "pi-extensions.local.d/myext.conf -> myext.toml"
  assert_out "pi extension 'myext' uses the skill source 'acme'"
  assert_out "pi extension 'myext' uses the skill source 'other'"
  assert_no_out "installing pi extension"
  assert_eq "$(cat "$CFG/pi-extensions.local.d/myext.toml")" "# my extension
url = \"$SRC\"
ref = \"$first\"
needs_skills = [\"acme\", \"other\"]"
  ab_run AB_AGENT=pi --
  assert_rc 0
  assert_no_out "installing pi extension|converted"
  [[ -f "$(px_dir myext)/src/index.ts" ]] || fail "the extension is gone"
  # An old file of yours that cannot be converted (no URL) stops the start.
  # The start does not use the shared source of the same name in its place.
  printf '%s\n' 'REF=v1' > "$CFG/pi-extensions.local.d/ponytail.conf"
  # A local shared source: no network if the start uses it by mistake.
  printf '%s\n' "url = '$SRC'" > "$AB/pi-extensions.d/ponytail.toml"
  printf '%s\n' 'AB_PI_EXTENSIONS = ["ponytail"]' > "$CFG/config.toml"
  ab_run AB_AGENT=pi --
  assert_rc 2
  assert_out "ponytail.conf was not converted to TOML .*does not use the shared pi extension source"
  [[ -e "$(px_dir ponytail)" ]] && fail "the shared source was installed in place of yours"
  return 0
}

test_pi_extension_shared_sources_and_setup() {
  setup "${FUNCNAME[0]}"
  copy_command
  local n
  for n in pi-subagents pi-prompt-history pi-review pi-idle; do
    assert_file_has "$AB/pi-extensions.d/$n.toml" '^url = "https://github.com/'
  done
  # Setup shows the URL of each pi extension source. An old file of yours
  # that is not converted shows a note.
  mkdir -p "$CFG/pi-extensions.local.d"
  echo "url = 'https://example.com/me/ext'" > "$CFG/pi-extensions.local.d/mine.toml"
  echo "REF=v1" > "$CFG/pi-extensions.local.d/broken.conf"
  setup_run "q\n"
  assert_out '\[ \] pi-prompt-history +https://github.com/Integralist/pi-prompt-history$'
  assert_out '\[ \] mine +\(yours\) https://example.com/me/ext$'
  assert_out '\[ \] broken +\(yours\) \(not converted, see the warning above\)$'
  rm "$CFG/pi-extensions.local.d/broken.conf"
  local sub; sub="$(setup_entry pi-subagents)"
  [[ -n "$sub" ]] || fail "pi-subagents not in the setup menu"
  setup_run "$sub\ns\n"
  assert_out "pi extensions \(AB_PI_EXTENSIONS"
  grep -qx 'AB_PI_EXTENSIONS = \["pi-subagents"\]' "$CFG/config.toml" || fail "not saved: $(grep AB_PI_EXTENSIONS "$CFG/config.toml")"
}

test_updates_pi_extension_behind() {
  cu_setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/pi-extensions.sources"
  printf '%s\n' "URL=https://github.com/acme/pi-ext" "COMMIT=$(printf 'a%.0s' {1..40})" "REF=" > "$CFG/pi-extensions.sources/myext"
  printf 'b%.0s' {1..40} > "$T/remote_head"
  cu_run
  assert_out "update available: pi extension myext, aaaaaaa -> bbbbbbb"
  assert_out "github.com/acme/pi-ext/compare/aaaaaaa...bbbbbbb"
  # Pinned: not checked. A bad record: skipped.
  sed -i 's/^REF=$/REF=v1/' "$CFG/pi-extensions.sources/myext"
  printf '%s\n' "URL=ext::sh -c id" "COMMIT=abc" > "$CFG/pi-extensions.sources/evil"
  cu_run
  assert_no_out "pi extension myext"
  assert_out "evil: bad URL or COMMIT, skipped"
  # A pi extension record without a URL: a warning (a skill record from
  # before URLs were recorded is skipped quietly).
  printf '%s\n' "COMMIT=$(printf 'a%.0s' {1..40})" "REF=" > "$CFG/pi-extensions.sources/nourl"
  cu_run
  assert_out "nourl: bad URL or COMMIT, skipped"
  rm "$CFG/pi-extensions.sources/nourl"
  # An ssh URL: no check, and no warning for the list before the session.
  rm "$CFG/pi-extensions.sources/evil"
  printf '%s\n' "URL=git@github.com:acme/pi-ext.git" "COMMIT=$(printf 'a%.0s' {1..40})" "REF=" > "$CFG/pi-extensions.sources/myext"
  : > "$T/warnings"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_WARNINGS_TO="$T/warnings" \
      bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  assert_out "pi extension myext: updates are checked only for an https:// URL"
  [[ -s "$T/warnings" ]] && fail "an ssh URL warns before each session: $(cat "$T/warnings")"
  # A start of Claude Code: no offer (only a start of pi installs them).
  printf '%s\n' "URL=https://github.com/acme/pi-ext" "COMMIT=$(printf 'a%.0s' {1..40})" "REF=" > "$CFG/pi-extensions.sources/myext"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_AGENT=claude \
      bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  assert_no_out "pi extension myext"
  # Run by hand: the enabled list comes from config.toml.
  printf '%s\n' "URL=https://github.com/acme/pi-ext" "COMMIT=$(printf 'a%.0s' {1..40})" "REF=" "SOURCE=1" > "$CFG/pi-extensions.sources/myext"
  config "AB_PI_EXTENSIONS=other"
  cu_run
  assert_no_out "pi extension myext"
  sed -i '/^AB_PI_EXTENSIONS =/d' "$CFG/config.toml"
  # Disabled (run.sh passes the enabled list): no offer.
  printf '%s\n' "URL=https://github.com/acme/pi-ext" "COMMIT=$(printf 'a%.0s' {1..40})" "REF=" "SOURCE=1" > "$CFG/pi-extensions.sources/myext"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_PI_EXTENSIONS_ENABLED=" other " \
      bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  assert_no_out "pi extension myext"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_PI_EXTENSIONS_ENABLED=" myext " \
      bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  assert_out "update available: pi extension myext"
}

# A manual run of check-updates.sh runs the update check of the modules
# from git, with no wait for their stamps, and with the update screen at a
# terminal, with the settings of config.toml. Its results do not change
# its own stamp, and it exits 0.
# --if-due does not touch the modules from git.
test_updates_mcp_git_manual() {
  cu_setup "${FUNCNAME[0]}"
  local d="$CFG/mcp.git.d" own="$T/home/.cache/agentbox.updates.checked" stamp c1 c2 t2
  stamp="$(cache modules-git-checked/jira)"
  git_remote jira
  c1="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  remote_install jira "$c1"
  remote_manifest "$GIT_REMOTE" 'format = 1' '[[servers]]' 'url = "https://jira2.example/mcp"'
  c2="$(git -C "$GIT_REMOTE" rev-parse HEAD)"
  t2="$(git -C "$GIT_REMOTE" rev-parse 'HEAD^{tree}')"
  git_source jira 'url = "https://git.test/jira"'
  cu_run --if-due
  assert_rc 0
  assert_no_out "jira"
  [[ ! -e "$stamp" && ! -e "$d/records/jira.pending" ]] || fail "--if-due checked the module"
  # By hand, with no terminal: the check, and a warning only. The update
  # that waits does not stop the stamp of check-updates.sh.
  rm -f -- "$own"
  cu_run
  assert_rc 0
  assert_out "agentbox: MCP module 'jira': agentbox looks for a new version at https://git\\.test/jira"
  assert_out "commit ${c2:0:7} is a new version"
  assert_out "an update of MCP module 'jira' waits for your consent: run agentbox setup"
  git_record_is "$d/records/jira.pending" "URL=https://git.test/jira" "REF=" "SUBDIR=" "COMMIT=$c2" "TREE=$t2"
  [[ -e "$stamp" ]] || fail "no stamp of the module"
  [[ -e "$own" ]] || fail "the update of the module stopped the stamp of check-updates.sh"
  # A fresh stamp of the module and AB_CHECK_UPDATES=0: a manual run
  # checks. A failed check: status 0, and the own stamp.
  rm -f -- "$own"
  mv "$GIT_REMOTE" "$T/away"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" AB_CHECK_UPDATES=0 \
      bash "$AB/check-updates.sh" > "$T/out" 2>&1 < /dev/null
  RC=$?
  mv "$T/away" "$GIT_REMOTE"
  assert_rc 0
  assert_out "looks for a new version"
  assert_out "git cannot clone https://git\\.test/jira"
  [[ -e "$own" ]] || fail "the failed check of the module stopped the stamp of check-updates.sh"
  # At a terminal: the update screen. A no keeps the update waiting.
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  : > "$T/out"
  { tty_wait "allow the update of module 'jira'\\? \\[y/N/s\\]" && printf 'n\n'; sleep 1; } \
    | timeout 60 script -qec "$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" \
      PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" bash "$AB/check-updates.sh")" /dev/null > "$T/out" 2>&1
  RC=$?
  assert_rc 0
  assert_out "agentbox: an update of MCP module 'jira' from git asks for your consent\\."
  assert_out "the update of MCP module 'jira' waits for your consent"
  [[ -f "$d/records/jira.pending" ]] || fail "no pending version after a no"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$(git -C "$GIT_REMOTE" rev-parse "$c1^{tree}")" "the link after a no"
  # A config.toml that agentbox cannot read: no sync, and status 0.
  printf '%s\n' 'AB_MCP = [' > "$CFG/config.toml"
  cu_run
  assert_rc 0
  assert_out "cannot read the settings in $CFG/config\\.toml: no check of the MCP modules from git"
  assert_no_out "looks for a new version"
  # The settings of config.toml count: a yes installs, and the module is
  # in AB_MCP already.
  : > "$CFG/config.toml"
  config "AB_MCP=jira"
  : > "$T/out"
  { tty_wait "allow the update of module 'jira'\\? \\[y/N/s\\]" && printf 'y\n'; sleep 1; } \
    | timeout 60 script -qec "$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" \
      PATH="$T/bin:$PATH" STUB_DIR="$STUB_DIR" bash "$AB/check-updates.sh")" /dev/null > "$T/out" 2>&1
  RC=$?
  assert_rc 0
  assert_out "MCP module 'jira' \\(from git, https://git\\.test/jira, commit ${c2:0:7}\\) is installed"
  assert_no_out "add it to AB_MCP"
  assert_eq "$(readlink "$CFG/mcp.git/jira")" "../mcp.git.d/versions/jira.$t2" "the link after a yes"
}

# --- run.sh: skill sources (AB_SKILLS) --------------------------------------

src_conf() {  # <dir: skills.d|skills.local.d> <name> <TOML lines...>
  local dir name="$2"
  if [[ "$1" == skills.d ]]; then dir="$AB/$1"; else dir="$CFG/$1"; fi
  shift 2
  mkdir -p "$dir"
  printf '%s\n' "$@" > "$dir/$name.toml"
}
installed() { ls "$CFG/skills" 2>/dev/null | grep -v '^graphify$' | paste -sd' ' -; }

test_skills_source_subdir() {
  ss_setup "${FUNCNAME[0]}"
  src_conf skills.d acme "url = '$SRC'" "subdir = 'misc'" "prefix = ''"
  config "AB_SKILLS=acme"
  ab_run --
  assert_rc 0
  assert_eq "$(installed)" "notes"
  # A changed subdir syncs again.
  src_conf skills.d acme "url = '$SRC'" "subdir = 'eng'" "prefix = ''"
  ab_run --
  assert_eq "$(installed)" "review tdd"
  # Trailing slashes are the same subdir: no new sync.
  src_conf skills.d acme "url = '$SRC'" "subdir = 'eng//'" "prefix = ''"
  ab_run --
  assert_no_out "syncing skills from 'acme'"
  # The shared source: skills/ only, no prefix.
  assert_file_has "$AB/skills.d/ponytail.toml" '^subdir = "skills"$'
  assert_file_has "$AB/skills.d/ponytail.toml" '^prefix = ""$'
  assert_file_has "$AB/pi-extensions.d/ponytail.toml" '^url = "https://github.com/DietrichGebert/ponytail"$'
  assert_file_has "$AB/pi-extensions.d/ponytail.toml" '^needs_skills = \["ponytail"\]$'
}

test_skills_source_installed_once() {
  ss_setup "${FUNCNAME[0]}"
  src_conf skills.d acme "url = '$SRC'" "only = ['tdd', 'review']"
  config "AB_SKILLS=acme"
  ab_run --
  assert_rc 0
  assert_out "syncing skills from 'acme'"
  assert_eq "$(installed)" "acme-review acme-tdd"
  assert_file_has "$CFG/skills/.sources/acme__skills" '^SOURCE=acme$'
  ab_run --
  assert_no_out "syncing skills"
}

test_skills_source_selection_change_keeps_version() {
  ss_setup "${FUNCNAME[0]}"
  src_conf skills.d acme "url = '$SRC'" "only = ['tdd']"
  config "AB_SKILLS=acme"
  ab_run --
  local before; before="$(source_value "$CFG/skills/.sources/acme__skills" COMMIT)"
  printf -- '---\nname: tdd\n---\nNewer.\n' > "$SRC/eng/tdd/SKILL.md"
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -qam newer
  src_conf skills.d acme "url = '$SRC'" "only = ['tdd', 'notes']"
  ab_run --
  assert_rc 0
  assert_eq "$(installed)" "acme-notes acme-tdd"
  assert_eq "$(source_value "$CFG/skills/.sources/acme__skills" COMMIT)" "$before" "installed commit"
  assert_file_lacks "$CFG/skills/acme-tdd/SKILL.md" 'Newer'
  assert_eq "$(source_value "$CFG/skills/.sources/acme__skills" REF)" "" "REF (must not look pinned)"
}

test_skills_source_disabled_removed_manual_kept() {
  ss_setup "${FUNCNAME[0]}"
  src_conf skills.d acme "url = '$SRC'" "only = ['tdd']"
  config "AB_SKILLS=acme"
  ab_run --
  # A repository synced by hand, without a source, stays.
  local other="$T/src/other/kit"
  mkdir -p "$other/x"
  printf -- '---\nname: x\n---\n' > "$other/x/SKILL.md"
  git -C "$other" init -q -b main
  git -C "$other" -c user.name=t -c user.email=t@t add -A
  git -C "$other" -c user.name=t -c user.email=t@t commit -qm init
  env HOME="$T/home" bash "$AB/sync-skills.sh" "$other" > /dev/null 2>&1
  : > "$CFG/config.toml"
  ab_run --
  assert_rc 0
  assert_out "removing skills of disabled source 'acme'"
  assert_eq "$(installed)" "other-x"
  if [[ -f "$CFG/skills/.sources/acme__skills" ]]; then fail "record of the disabled source kept"; fi
}

test_skills_source_pinned() {
  ss_setup "${FUNCNAME[0]}"
  local first; first="$(git -C "$SRC" rev-parse HEAD)"
  printf -- '---\nname: tdd\n---\nNewer.\n' > "$SRC/eng/tdd/SKILL.md"
  git -C "$SRC" -c user.name=t -c user.email=t@t commit -qam newer
  src_conf skills.d acme "url = '$SRC'" "only = ['tdd']" "ref = '$first'"
  config "AB_SKILLS=acme"
  ab_run --
  assert_rc 0
  assert_file_lacks "$CFG/skills/acme-tdd/SKILL.md" 'Newer'
  assert_eq "$(source_value "$CFG/skills/.sources/acme__skills" REF)" "$first" "REF"
  ab_run --
  assert_no_out "syncing skills"
}

test_skills_source_local_overrides_and_prefix() {
  ss_setup "${FUNCNAME[0]}"
  src_conf skills.d acme "url = '$SRC'" "only = ['tdd']"
  src_conf skills.local.d acme "url = '$SRC'" "only = ['review']" "prefix = ''"
  config "AB_SKILLS=acme"
  ab_run --
  assert_rc 0
  assert_eq "$(installed)" "review"
}

test_skills_source_errors() {
  ss_setup "${FUNCNAME[0]}"
  config "AB_SKILLS=nope"
  ab_run --
  assert_rc 2
  assert_out "no skill source 'nope'"
  : > "$CFG/config.toml"; config "AB_SKILLS=../x"
  ab_run --
  assert_rc 2
  assert_out "invalid source name"
  # An unknown key and a missing or empty url: errors with the line.
  : > "$CFG/config.toml"; config "AB_SKILLS=acme"
  src_conf skills.local.d acme "url = '$SRC'" "subdirr = 'eng'"
  ab_run --
  assert_rc 2
  assert_out "skills.local.d/acme.toml:2: unknown key 'subdirr' \(unknown-key\)"
  src_conf skills.local.d acme "# no url" "only = ['tdd']"
  ab_run --
  assert_rc 2
  assert_out "skills.local.d/acme.toml:1: the key 'url' is missing \(missing-key\)"
  src_conf skills.local.d acme "# empty" "url = ''"
  ab_run --
  assert_rc 2
  assert_out "skills.local.d/acme.toml:2: 'url' is empty"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" && fail "session started despite the errors"
  return 0
}

# A skill source of yours from v0.1.x that a start of v0.1.x installed. The
# start converts it, and syncs nothing again: the values that it compares
# with the record stay the same.
test_convert_skill_source() {
  ss_setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/skills.local.d"
  # Of two equal keys, v0.1.x took the last.
  printf '%s\n' '# my skills' "URL=$SRC" 'ONLY=notes' 'ONLY=tdd, review' 'PREFIX=' 'SUBDIR=eng/' > "$CFG/skills.local.d/acme.conf"
  # The sync of v0.1.x, with the values that its run.sh computed.
  env HOME="$T/home" SKILLS_ONLY=review,tdd SKILLS_PREFIX= SKILLS_SUBDIR=eng AB_SKILLS_DIR="$CFG/skills" \
    SKILLS_SOURCE=acme SKILLS_PIN= bash "$AB/sync-skills.sh" "$SRC" > /dev/null 2>&1
  assert_eq "$(installed)" "review tdd"
  config "AB_SKILLS=acme"
  ab_run --
  assert_rc 0
  assert_out "skills.local.d/acme.conf -> acme.toml"
  assert_out "warning: .*acme.conf:3: 'ONLY' again on line 4, kept as a comment"
  assert_no_out "syncing skills"
  assert_eq "$(cat "$CFG/skills.local.d/acme.toml")" "# my skills
url = \"$SRC\"
# ONLY=notes
only = [\"tdd\", \"review\"]
prefix = \"\"
subdir = \"eng/\""
  ab_run --
  assert_rc 0
  assert_no_out "syncing skills|converted"
  assert_eq "$(installed)" "review tdd"
}

# Old files of yours that cannot be converted. The start does not use the
# shared source or group of the same name in their place.
test_convert_failed_file_hides_no_shared_file() {
  ss_setup "${FUNCNAME[0]}"
  src_conf skills.d acme "url = '$SRC'"
  mkdir -p "$CFG/skills.local.d" "$CFG/egress.local.d"
  # No URL: v0.1.x refused it too. Not a fault of agentbox.
  printf '%s\n' 'ONLY=tdd' > "$CFG/skills.local.d/acme.conf"
  config "AB_SKILLS=acme"
  ab_run --
  assert_rc 2
  assert_out "acme.conf:1: the key 'URL' is missing"
  assert_no_out "fault of agentbox"
  assert_out "acme.conf was not converted to TOML .*does not use the shared skill source"
  assert_eq "$(installed)" ""
  # The same for an egress group: two hosts on one line.
  printf '%s\n' 'a.example b.example' > "$CFG/egress.local.d/pypi.conf"
  printf '%s\n' 'AB_EGRESS = ["anthropic", "pypi"]' > "$CFG/config.toml"
  ab_run --
  assert_rc 2
  assert_out "pypi.conf was not converted to TOML .*does not use the shared group"
  # The setup menu shows both as not converted, not the shared files.
  copy_command
  setup_run "q\n"
  assert_out '\[ \] acme +\(yours\) \(not converted, see the warning above\)$'
  assert_out '\[x\] pypi +\(yours\) \(not converted, see the warning above\)$'
}

# Of two equal keys, v0.1.x used the last: an error in the first does not
# stop the conversion.
test_convert_source_bad_first_key() {
  ss_setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/skills.local.d"
  printf 'URL=%s/x\x01\nURL=%s\n' "$SRC" "$SRC" > "$CFG/skills.local.d/acme.conf"
  config "AB_SKILLS=acme"
  ab_run --
  assert_rc 0
  assert_out "skills.local.d/acme.conf -> acme.toml"
}

# A U+200E (a bidirectional mark) in a value of a source or in a host:
# the reader refuses it, so the writer refuses it too, with the visible
# form. The file is not converted, and this is not a fault of agentbox.
test_convert_bidi_mark_in_source_and_hosts() {
  ss_setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/skills.local.d" "$CFG/egress.local.d"
  printf 'URL=%s\xe2\x80\x8e\n' "$SRC" > "$CFG/skills.local.d/acme.conf"
  # Line 2: a comma and U+202E. The message of the writer quotes the
  # item, and message() gives the visible form.
  printf 'a\xe2\x80\x8e.example\na,b\xe2\x80\xae\n' > "$CFG/egress.local.d/bidi.conf"
  ab_run --
  assert_out "acme.conf:1: the control character <U\\+200E> in a value is not allowed"
  assert_out "did not convert .*acme.conf"
  assert_out "bidi.conf:1: the control character <U\\+200E> in a value is not allowed"
  assert_out "bidi.conf:2: 'a,b<U\\+202E>': an item of a list cannot hold a comma"
  assert_out "did not convert .*bidi.conf"
  assert_no_out "fault of agentbox"
  LC_ALL=C grep -q $'\xe2\x80\x8e\\|\xe2\x80\xae' "$T/out" && fail "a raw bidirectional mark in the output"
  [[ -e "$CFG/skills.local.d/acme.toml" || -e "$CFG/egress.local.d/bidi.toml" ]] && fail "a file with U+200E converted"
  return 0
}

test_skills_source_sync_failure_continues() {
  ss_setup "${FUNCNAME[0]}"
  src_conf skills.d broken "url = '$T/src/no/such-repo'"
  config "AB_SKILLS=broken"
  ab_run --
  assert_rc 0
  assert_out "could not sync skills from 'broken'"
  grep -q '^podman run --rm -i' "$STUB_DIR/calls" || fail "session did not start"
  # The warning also goes to the list of the warnings of the start, which
  # agentbox shows again at a terminal.
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  tty_run 'n\n' --
  assert_rc 1
  assert_out "  - could not sync skills from 'broken'; continuing with what is installed"
}

test_updates_skips_pinned_source() {
  cu_setup "${FUNCNAME[0]}"
  printf '%s\n' "URL=https://github.com/acme/skills" "COMMIT=$(printf 'a%.0s' {1..40})" \
    "SKILLS_ONLY=" "SKILLS_PREFIX=acme" "AB_SKILLS_DIR=" "SOURCE=acme" "REF=v1" > "$CFG/skills/.sources/acme__skills"
  printf 'b%.0s' {1..40} > "$T/remote_head"
  cu_run
  assert_no_out "update available: skills"
  assert_eq "$(grep -c git "$T/net")" 0 "git calls for a pinned source"
}

# --- the TOML reader ---

# toml_case <kind> <case file>: what toml_load gives, as the conformance set
# writes it: "key line endline value" for each record, sorted, then
# "file:line: code: message" for each error or warning. toml_load reads
# the file through "agentbox internal toml-read", as each script of
# agentbox does. A syntax error is "file:line: syntax": the goldens keep
# its kind and its line, not its message, which comes from the TOML
# parser. An error with no line (an inline table of a manifest) is
# "file: code: message".
toml_case() {
  (
    cd "$(dirname "$2")" || exit 1
    SCRIPT_DIR="$AB" XDG_CACHE_HOME="$T/home/.cache"
    ab_warn() { echo "agentbox: warning: $*" >&2; }
    # shellcheck source=/dev/null
    source "$AB/lib/toml.sh"
    declare -A values=() lines=()
    rc=0
    toml_load "$1" "$(basename "$2")" values lines 2> "$T/err" || rc=$?
    # In the kind config, settings_load warns about a key that no module
    # has, not the reader. The cases have GH_TOOLSETS, GH_OWNERS, TABULARIS_CMD and
    # TABULARIS_PORT as keys of enabled modules, and GRAFANA_URL as a key of a module that is not.
    if [[ "$1" == config && "$rc" == 0 ]]; then
      (
        for lib in paths config; do
          # shellcheck source=/dev/null
          source "$AB/lib/$lib.sh"
        done
        settings_load "$(basename "$2")" 1 "${CONFIG_KEYS[@]}" GH_TOOLSETS GH_OWNERS TABULARIS_CMD TABULARIS_PORT -- GRAFANA_URL
      ) 2>> "$T/err"
    fi
    # A backslash as \\, then a newline (allowed in the help of a manifest) as \n,
    # so that each record is one line and the two do not look the same.
    for k in "${!values[@]}"; do
      esc="${values[$k]//\\/\\\\}"
      echo "$k ${lines[$k]} ${esc//$'\n'/\\n}"
    done | LC_ALL=C sort
    sed -E -e 's/^(agentbox: warning: )?([^:]+(:[0-9]+)?): .* \(syntax\)$/\2: syntax/' -e t \
      -e 's/^(agentbox: warning: )?([^:]+(:[0-9]+)?): (.*) \(([a-z-]+)\)$/\2: \5: \4/' "$T/err"
    exit "$rc"
  )
}

# The conformance set of the reader: each tests/toml/<kind>/<case>.toml has the expected
# records (<case>.out) or errors (<case>.err: file, line, code, message). The Go
# reader gives the results of the Python reader of v0.5.0. A kind for the
# tests only has its schema in tests/toml/<kind>.schema.toml.
test_toml_conformance() {
  setup "${FUNCNAME[0]}"
  local f want got rc
  for f in "$ROOT"/tests/toml/*.schema.toml; do cp "$f" "$AB/lib/toml-schema/$(basename "$f" .schema.toml).toml"; done
  for f in "$ROOT"/tests/toml/*/*.toml; do
    want="$(cat "${f%.toml}.out" "${f%.toml}.err" 2>/dev/null)"
    rc=0; got="$(toml_case "$(basename "$(dirname "$f")")" "$f")" || rc=$?
    [[ "$got" == "$want" ]] || fail "${f#"$ROOT/"}: got"$'\n'"$got"$'\n'"expected"$'\n'"$want"
    if [[ -f "${f%.toml}.out" ]]; then assert_eq "$rc" 0 "${f#"$ROOT/"}"; else assert_eq "$rc" 2 "${f#"$ROOT/"}"; fi
  done
  # The schema of config names the keys of CONFIG_KEYS. The Go reader of
  # the settings takes the list keys from the schema.
  # shellcheck source=/dev/null
  got="$(source "$AB/lib/paths.sh"; source "$AB/lib/config.sh"
    printf '%s\n' "${CONFIG_KEYS[@]}" | LC_ALL=C sort | paste -sd' ' -)"
  want="$("$TEST_PYTHON" -I -c 'import sys, tomllib
s = tomllib.load(open(sys.argv[1], "rb"))
print(" ".join(sorted(s)))' "$ROOT/lib/toml-schema/config.toml")"
  assert_eq "$got" "$want" "CONFIG_KEYS against the schema"
}

# The messages of the reader for the cases of terminal control characters
# in tests/toml/: they name the key and the character in its visible form,
# and have no raw control character.
test_toml_control_character_messages() {
  setup "${FUNCNAME[0]}"
  local f kind want got
  while IFS='|' read -r f want; do
    kind="${f%%/*}"
    got="$("$BIN" internal toml-read "$AB/lib/toml-schema/$kind.toml" "$kind" "$ROOT/tests/toml/$f.toml" | tr '\0' '\n')"
    grep -qxF -- "$want" <<< "$got" || fail "$f: no message '$want' in"$'\n'"$got"
    if LC_ALL=C grep -q $'[\x01-\x08\x0b-\x1f\x7f]\\|\xc2[\x80-\x9f]\\|\xe2\x80[\x8e\x8f\xaa-\xae]\\|\xe2\x81[\xa6-\xa9]\\|\xd8\x9c' <<< "$got"; then
      fail "$f: a raw control character in the records"
    fi
  done <<'EOF'
manifest/control-character-c1|'description': the control character \x9b in a value is not allowed
manifest/control-character-bidi|'description': the control character <U+202E> in a value is not allowed
manifest/control-character-isolate|'egress': the control character <U+2066> in a value is not allowed
manifest/control-character-help|'settings.A.help': the control character \x80 in a value is not allowed
manifest/control-character|'servers.0.name': the control character \x0a in a value is not allowed
manifest/quoted-key-escape|unknown key 'servers.0.\x1b[31m'
config/control-character|'GH_OWNERS': the control character <U+200E> in a value is not allowed
egress-group/control-character-c1|'hosts': the control character \x85 in a value is not allowed
skill-source/control-character|'url': the control character <U+2069> in a value is not allowed
pi-extension-source/control-character|'ref': the control character <U+061C> in a value is not allowed
mcp-module-source/control-character|'subdir': the control character <U+202E> in a value is not allowed
EOF
}

# Prints mcp_shown_into of each <text>, with a NUL after each, in the
# locale <locale>. For C.UTF-8 it first checks that bash uses the locale.
shown_into_in() {  # <locale> <text>...
  (
    SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache"
    for k in paths config toml mcp; do
      # shellcheck source=/dev/null
      source "$AB/lib/$k.sh"
    done
    LC_ALL="$1"
    shift
    local e=$'\xc3\xa9'
    [[ "$LC_ALL" == C || ${#e} == 1 ]] || { echo "the locale $LC_ALL is missing" >&2; exit 1; }
    for c in "$@"; do mcp_shown_into s "$c" "" bad; printf '%s %s\0' "$bad" "$s"; done
  )
}

# mcp_shown_into: each byte of a sequence that is not valid UTF-8 gets
# \x<2 hex digits>, and sets <badvar>. Overlong forms, surrogates, code
# points above U+10FFFF, the lead bytes f5 to ff and a sequence cut at the
# end are not valid. The sequences next to these limits are valid.
test_shown_into_bytes_not_utf8() {
  setup "${FUNCNAME[0]}"
  local loc i got=() in=() cases=(
    $'\xc0\x80' '\xc0\x80' $'\xc1\xbf' '\xc1\xbf' $'\xe0\x80\xaf' '\xe0\x80\xaf' $'\xe0\x9f\xbf' '\xe0\x9f\xbf'
    $'\xed\xa0\x80' '\xed\xa0\x80' $'\xed\xbf\xbf' '\xed\xbf\xbf' $'\xf0\x8f\xbf\xbf' '\xf0\x8f\xbf\xbf'
    $'\xf4\x90\x80\x80' '\xf4\x90\x80\x80' $'\xf5\x80\x80\x80' '\xf5\x80\x80\x80' $'\xff' '\xff' $'\x80' '\x80'
    $'ab\xe2\x80' 'ab\xe2\x80' $'\xc2' '\xc2' $'\xf0\x9f\x98' '\xf0\x9f\x98' $'\xe2\x80a' '\xe2\x80a'
  ) good=($'\xc2\xa0' $'\xe0\xa0\x80' $'\xed\x9f\xbf' $'\xee\x80\x80' $'\xf0\x90\x80\x80' $'\xf4\x8f\xbf\xbf' $'\xf0\x9f\x98\x80')
  for (( i = 0; i < ${#cases[@]}; i += 2 )); do in+=("${cases[i]}"); done
  for loc in C C.UTF-8; do
    mapfile -d '' got < <(shown_into_in "$loc" "${in[@]}" "${good[@]}")
    assert_eq "${#got[@]}" "$(( ${#cases[@]} / 2 + ${#good[@]} ))" "$loc: results"
    for (( i = 0; i < ${#cases[@]} / 2; i++ )); do
      assert_eq "${got[i]-}" "1 ${cases[2 * i + 1]}" "$loc: $(printf '%q' "${cases[2 * i]}")"
    done
    for i in "${!good[@]}"; do
      assert_eq "${got[${#cases[@]} / 2 + i]-}" "0 ${good[i]}" "$loc: $(printf '%q' "${good[i]}")"
    done
  done
}

# The reader (internal/toml) and mcp_shown_into (lib/mcp.sh) give the
# same visible form for each character of the rule, and keep the
# characters next to the ranges as they are. The reader gets each one in a
# quoted key of an unknown-key error. The bash part runs in the C locale
# and in C.UTF-8: the result does not depend on the locale of the caller.
test_terminal_text_rule_same_in_go_and_bash() {
  setup "${FUNCNAME[0]}"
  local cps=() cp i chars=() recs=() shown=() loc
  for (( cp = 1; cp <= 0x20; cp++ )); do cps+=("$cp"); done
  for (( cp = 0x7e; cp <= 0xa0; cp++ )); do cps+=("$cp"); done
  cps+=(0xe9 0x61b 0x61c 0x61d 0x200d 0x200e 0x200f 0x2010 0x2028 0x2029)
  for (( cp = 0x202a; cp <= 0x202f; cp++ )); do cps+=("$cp"); done
  for (( cp = 0x2065; cp <= 0x206a; cp++ )); do cps+=("$cp"); done
  cps+=(0xfeff 0x1f600)
  { echo "format = 1"; for cp in "${cps[@]}"; do printf '"k\\U%08X" = 1\n' "$cp"; done; } > "$T/m.toml"
  # The characters as UTF-8, without the locale of bash.
  mapfile -d '' chars < <("$TEST_PYTHON" -I -c 'import sys
sys.stdout.buffer.write(b"".join(chr(int(c, 0)).encode() + b"\0" for c in sys.argv[1:]))' "${cps[@]}")
  mapfile -d '' recs < <("$BIN" internal toml-read "$AB/lib/toml-schema/manifest.toml" manifest "$T/m.toml")
  assert_eq "${#recs[@]}" "$(( 5 * ${#cps[@]} ))" "fields of the records"
  for loc in C C.UTF-8; do
    mapfile -d '' shown < <(shown_into_in "$loc" "${chars[@]/#/k}")
    assert_eq "${#shown[@]}" "${#cps[@]}" "$loc: results of mcp_shown_into"
    for i in "${!cps[@]}"; do
      assert_eq "${recs[5 * i + 4]}" "unknown key '${shown[i]#0 }'" "$loc: U+$(printf '%04X' "${cps[i]}")"
    done
  done
  # A NUL cannot be in a bash value: the reader only.
  printf '%s\n' 'format = 1' '"k\u0000" = 1' > "$T/m.toml"
  "$BIN" internal toml-read "$AB/lib/toml-schema/manifest.toml" manifest "$T/m.toml" > "$T/recs"
  tr '\0' '\n' < "$T/recs" | grep -qxF "unknown key 'k\\x00'" || fail "NUL in a key: no \\x00 in the message"
}

# One line of the dump of tests/manifest/README: <key>=<value>, with \, a
# newline and = escaped. An empty value gives no line, except with "all".
manifest_line() {  # <key> <value> [all]
  local k="${1//\\/\\\\}" val="${2//\\/\\\\}"
  [[ -n "$2" || -n "${3:-}" ]] || return 0
  k="${k//$'\n'/\\n}"; val="${val//$'\n'/\\n}"
  printf '%s=%s\n' "${k//=/\\=}" "${val//=/\\=}"
}

# The status and the error of mcp_load, as tests/manifest/README gives
# them (expected.err), for manifest_case.
manifest_error() {  # <status>
  echo "status=$1"
  (( $1 != 1 )) || printf '%s\n' ${MCP_FAILED[@]+"${MCP_FAILED[@]}"}
  (( $1 == 1 )) || sed -E 's/^([^:]+(:[0-9]+)?): .*\(([a-z-]+)\)$/\1: \3/' <<<"${MCP_PROBLEM#"$MCP_DIR/"}"
}

# The dump of the declared view of module <name> (tests/manifest/README,
# "The declared view"), or the status and the error, for manifest_case.
manifest_view() {  # <name>
  local rc=0 i
  mcp_load "$1" --declared || rc=$?
  if (( rc )); then manifest_error "$rc"; return 0; fi
  {
    for i in "${!MCP_DECL_SERVER_NAME[@]}"; do
      manifest_line "servers.$i.name" "${MCP_DECL_SERVER_NAME[i]}"
      manifest_line "servers.$i.url" "${MCP_DECL_SERVER_URL[i]}"
      manifest_line "servers.$i.caller" "${MCP_DECL_SERVER_CALLER[i]}"
      manifest_line "servers.$i.for_each" "${MCP_DECL_SERVER_FOR_EACH[i]}"
    done
    for i in "${!MCP_DECL_EGRESS[@]}"; do
      manifest_line "egress.$i" "${MCP_DECL_EGRESS[i]}"
      manifest_line "egress.$i.from" "${MCP_DECL_EGRESS_FROM[i]}"
      manifest_line "egress.$i.warnings" "${MCP_DECL_EGRESS_WARN[i]}"
    done
    for i in "${!MCP_DECL_SECRETS[@]}"; do manifest_line "secrets.$i" "${MCP_DECL_SECRETS[i]}"; done
    for i in "${!MCP_OWN_SECRETS[@]}"; do manifest_line "own_secrets.$i" "${MCP_OWN_SECRETS[i]}"; done
    manifest_line caller_secret "$MCP_CALLER_SECRET"
    for i in "${!MCP_IMAGE[@]}"; do manifest_line "image.$i" "${MCP_IMAGE[$i]}"; done
    manifest_line code "$MCP_HAS_CODE"
  } | LC_ALL=C sort
}

# The result of the case <dir> of tests/manifest, as tests/manifest/README
# gives it: the dump of the resolution, or the status and the error. With
# view=declared in the context, the dump of the declared view. With
# "message", the message of mcp_load (MCP_PROBLEM) instead: empty at
# status 0. The message of a missing setting names the settings file
# $T/manifest/config.toml.
manifest_case() {  # <dir> [message]
  (
    local name origin d k i server url auth desc rc
    SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" AB_CONFIG="$T/manifest/config.toml"
    set -euo pipefail
    for k in paths config toml mcp mcp-git egress; do
      # shellcheck source=/dev/null
      source "$AB/lib/$k.sh"
    done
    name="$(sed -n 's/^name=//p' "$1/context")"
    origin="$(sed -n 's/^origin=//p' "$1/context")"
    d="$T/manifest/${1##*/}"
    rm -rf -- "$d"
    USER_MCP_DIR="$d/local"
    USER_MCP_GIT_DIR="$d/mcp.git"
    USER_MCP_GIT_DATA="$d/mcp.git.d"
    MCP_DIRS=("$USER_MCP_DIR" "$USER_MCP_GIT_DIR" "$d/shared")
    # origin=git: the version directory of the tree GIT_TREE, the link and
    # the records, with no git.
    [[ "$origin" != git ]] || git_version "$d" "$name" "https://git.test/$name"
    GIT_VDIR="$(manifest_case_dir "$1")"
    mkdir -p "$GIT_VDIR"
    cp "$1/module.toml" "$GIT_VDIR/"
    [[ ! -f "$1/mcp.sh" ]] || cp "$1/mcp.sh" "$GIT_VDIR/"
    # The file links: "<name> <target>" on each line.
    if [[ -f "$1/links" ]]; then
      while read -r k i; do ln -s -- "$i" "$GIT_VDIR/$k"; done < "$1/links"
    fi
    if grep -qx 'view=declared' "$1/context"; then
      if [[ -n "${2:-}" ]]; then
        mcp_load "$name" --declared || true
        printf '%s\n' "$MCP_PROBLEM"
      else
        manifest_view "$name"
      fi
      exit 0
    fi
    mcp_load "$name" --declared || true
    if [[ -f "$1/settings.toml" ]]; then settings_load "$1/settings.toml" 0 ${MCP_CONFIG[@]+"${MCP_CONFIG[@]}"}; fi
    # A relative path in settings.toml names a file of the case (check file).
    cd -- "$1"
    rc=0; mcp_load "$name" || rc=$?
    if [[ -n "${2:-}" ]]; then printf '%s\n' "$MCP_PROBLEM"; exit 0; fi
    if (( rc )); then manifest_error "$rc"; exit 0; fi
    {
      manifest_line description "$MCP_DESCRIPTION"
      for k in ${MCP_CONFIG[@]+"${MCP_CONFIG[@]}"}; do manifest_line "settings.$k" "${MCP_VALUE[$k]}" all; done
      for k in ${MCP_REQUIRED_CONFIG[@]+"${MCP_REQUIRED_CONFIG[@]}"}; do manifest_line "settings.$k.required" 1; done
      for k in "${!MCP_SETTING_HELP[@]}"; do manifest_line "settings.$k.help" "${MCP_SETTING_HELP[$k]}"; done
      for k in "${!MCP_FIELD[@]}"; do manifest_line "field.$k" "${MCP_FIELD[$k]}"; done
      for k in "${!MCP_ITEMS[@]}"; do manifest_line "items.$k" "${MCP_ITEMS[$k]}"; done
      for k in "${!MCP_SHORT[@]}"; do manifest_line "short.$k" "${MCP_SHORT[$k]}"; done
      i=0
      while IFS='|' read -r server url auth desc; do
        manifest_line "servers.$i.name" "$server"
        manifest_line "servers.$i.url" "$url"
        [[ "$auth" != caller ]] || manifest_line "servers.$i.caller" 1
        manifest_line "servers.$i.description" "$desc"
        i=$((i + 1))
      done < <(mcp_servers)
      for i in "${!MCP_SECRETS[@]}"; do manifest_line "secrets.$i" "${MCP_SECRETS[i]}"; done
      for k in "${!MCP_SECRET_HELP_OF[@]}"; do manifest_line "secret_help.$k" "${MCP_SECRET_HELP_OF[$k]}"; done
      for k in "${!MCP_SECRET[@]}"; do manifest_line "secret.$k" "${MCP_SECRET[$k]}"; done
      for i in "${!MCP_OWN_SECRETS[@]}"; do manifest_line "own_secrets.$i" "${MCP_OWN_SECRETS[i]}"; done
      manifest_line caller_secret "$MCP_CALLER_SECRET"
      for k in "${!MCP_IMAGE[@]}"; do manifest_line "image.$k" "${MCP_IMAGE[$k]}"; done
      for i in "${!MCP_EGRESS[@]}"; do manifest_line "egress.$i" "${MCP_EGRESS[i]}"; done
    } | LC_ALL=C sort
  )
}

# The directory of module.toml that manifest_case makes for the case <dir>.
manifest_case_dir() {  # <dir>
  local name origin
  name="$(sed -n 's/^name=//p' "$1/context")"
  origin="$(sed -n 's/^origin=//p' "$1/context")"
  if [[ "$origin" == git ]]; then
    echo "$T/manifest/${1##*/}/mcp.git.d/versions/$name.$GIT_TREE"
  else
    echo "$T/manifest/${1##*/}/$origin/$name"
  fi
}

# The conformance set of the resolution (seam 2): each tests/manifest/<case>/
# gives its result in "expected" or "expected.err" (tests/manifest/README).
# Each case runs through mcp_load, which reads the records of the Go
# package manifest (agentbox internal manifest-load). Each case without an
# mcp.sh also runs directly through the Go package (agentbox internal
# manifest-case). The Go result must be the expected result, and the Go
# message must be the message of mcp_load.
test_manifest_conformance() {
  setup "${FUNCNAME[0]}"
  local c want got msg dir go=0
  for c in "$ROOT"/tests/manifest/*/; do
    c="${c%/}"
    want="$(cat "$c/expected" "$c/expected.err" 2>/dev/null)"
    got="$(manifest_case "$c" 2>&1)"
    [[ "$got" == "$want" ]] || fail "${c#"$ROOT/"}: got"$'\n'"$got"$'\n'"expected"$'\n'"$want"
    [[ ! -f "$c/mcp.sh" ]] || continue
    go=$((go + 1))
    msg="$(manifest_case "$c" message 2>&1)"
    dir="$(manifest_case_dir "$c")"
    got="$("$BIN" internal manifest-case dump "$AB/lib/toml-schema" "$c" "$dir" "$T/manifest/config.toml" 2>&1)"
    [[ "$got" == "$want" ]] || fail "${c#"$ROOT/"}: Go: got"$'\n'"$got"$'\n'"expected"$'\n'"$want"
    got="$("$BIN" internal manifest-case message "$AB/lib/toml-schema" "$c" "$dir" "$T/manifest/config.toml" 2>&1)"
    [[ "$got" == "$msg" ]] || fail "${c#"$ROOT/"}: Go message: got"$'\n'"$got"$'\n'"expected"$'\n'"$msg"
  done
  (( go >= 100 )) || fail "$go cases ran through Go, expected 100 or more"
}

# The cache index of a module, its fields split by a |.
index_of() { tr '\0' '|' < "$(cache "modules/$1")" 2>/dev/null; }

# The cache index of a manifest module: its declared part at status 0, and
# the for_each names of the starts and of setup, which accumulate. A broken
# manifest keeps the earlier file. A module of the old format gets none.
test_mcp_index_cache() {
  setup "${FUNCNAME[0]}"
  copy_command
  manifest_module ix 'format = 1' 'own_secrets = ["db"]' '[settings.IX_TEAMS]' 'list = true' 'check = "name"' \
    '[secrets.tok]' '[secrets."team_{item}"]' 'for_each = "IX_TEAMS"' '[images]' 'app = "docker.io/x/app:1"' \
    '[[servers]]' 'name = "ix"' 'url = "http://ab-mcp-ix:8080/mcp"' 'caller = true'
  mkdir -p "$CFG/mcp.local/old"
  echo 'MCP_URL=http://ab-mcp-old:8080/mcp' > "$CFG/mcp.local/old/mcp.sh"
  config "AB_MCP=ix old" "IX_TEAMS=a,b"
  local sha head
  sha="$(sha256sum < "$CFG/mcp.local/ix/module.toml" | cut -d' ' -f1)"
  head="index.format|1|manifest.sha|$sha|images|docker.io/x/app:1|secrets|ix_tok|own_secrets|ix_db|caller_secret|ix_mcp_caller"
  # The names go in also before their secrets exist.
  ab_run --
  assert_skipped ix
  assert_eq "$(index_of ix)" "$head|secrets.for_each|ix_team_a ix_team_b|" "the index after the first start"
  [[ -e "$(cache modules/old)" ]] && fail "an index for a module of the old format"
  sed -i 's/^IX_TEAMS = .*/IX_TEAMS = "c,b"/' "$CFG/config.toml"
  ab_run --
  assert_eq "$(index_of ix)" "$head|secrets.for_each|ix_team_a ix_team_b ix_team_c|" "the index after other teams"
  # A broken manifest (status 2): the earlier file stays.
  echo 'nope = 1' >> "$CFG/mcp.local/ix/module.toml"
  ab_run --
  assert_skipped ix
  assert_eq "$(index_of ix)" "$head|secrets.for_each|ix_team_a ix_team_b ix_team_c|" "the index of a broken manifest"
  sed -i '$d' "$CFG/mcp.local/ix/module.toml"
  # Setup before the first start: only the name of the secret that it stores.
  rm -f -- "$(cache modules/ix)"
  setup_run "e $(setup_entry ix)\nd\n\nt\ns\n"
  assert_rc 0
  assert_out "stored the Podman secret ix_team_d"
  assert_eq "$(index_of ix)" "index.format|1|secrets.for_each|ix_team_d|" "the index that setup made"
  ab_run --
  assert_eq "$(index_of ix)" "$head|secrets.for_each|ix_team_d|" "the index after the start"
  # A start with no change and a setup that stores a recorded name write
  # nothing: the time and the inode of each index file stay. The start
  # also adds ix_team_d (mcp_check_secrets --add), which is in the file.
  local f stamp
  for f in "$(cache modules)"/*; do touch -d @1000000000 "$f"; done
  stamp="$(index_stamps)"
  ab_run --
  assert_rc 0
  assert_eq "$(index_stamps)" "$stamp" "the index files after a start with no change"
  setup_run "e $(setup_entry ix)\nd\n\nt\ns\n"
  assert_rc 0
  assert_out "stored the Podman secret ix_team_d"
  assert_eq "$(index_stamps)" "$stamp" "the index files after a setup of a recorded name"
  # A cache directory that is not writable: a start with no change writes
  # nothing and does not warn. A start or a setup that must write warns
  # and goes on.
  chmod a-w "$(cache modules)"
  ab_run --
  assert_rc 0
  assert_no_out "cannot write the index"
  assert_eq "$(index_stamps)" "$stamp" "the index files after a read-only start with no change"
  sed -i 's/^IX_TEAMS = .*/IX_TEAMS = "d,f"/' "$CFG/config.toml"
  ab_run --
  assert_rc 0
  assert_out "warning: cannot write the index of MCP module 'ix'"
  setup_run "e $(setup_entry ix)\ne\n\nt\ns\n"
  assert_rc 0
  assert_out "stored the Podman secret ix_team_e"
  assert_out "warning: cannot write the index of MCP module 'ix': agentbox uninstall can leave ix_team_e"
  chmod u+w "$(cache modules)"
  assert_eq "$(index_of ix)" "$head|secrets.for_each|ix_team_d|" "the index after the failed writes"
  [[ -z "$(find "$(cache modules)" -name 'ix.*')" ]] || fail "a temporary index file left behind"
  # A changed module.toml writes the index: uninstall reads the new pairs.
  # The write makes a new file and renames it: a new inode. The start can
  # write the index twice, and ext4 can give the second file the freed inode
  # of the first. Thus a hard link keeps the old inode in use.
  ln "$(cache modules/ix)" "$T/ix-index.old"
  sed -i 's|docker.io/x/app:1|docker.io/x/app:2|' "$CFG/mcp.local/ix/module.toml"
  sha="$(sha256sum < "$CFG/mcp.local/ix/module.toml" | cut -d' ' -f1)"
  ab_run --
  assert_rc 0
  if [[ "$(cache modules/ix)" -ef "$T/ix-index.old" ]]; then fail "the index got a write in place, not a new file"; fi
  rm -f "$T/ix-index.old"
  assert_eq "$(index_of ix)" "index.format|1|manifest.sha|$sha|images|docker.io/x/app:2|secrets|ix_tok|own_secrets|ix_db|caller_secret|ix_mcp_caller|secrets.for_each|ix_team_d ix_team_e|" \
    "the index after a change of module.toml"
  # A comment changes only manifest.sha: the start writes the new hash.
  echo '# a comment' >> "$CFG/mcp.local/ix/module.toml"
  sha="$(sha256sum < "$CFG/mcp.local/ix/module.toml" | cut -d' ' -f1)"
  ab_run --
  assert_rc 0
  assert_eq "$(index_of ix)" "index.format|1|manifest.sha|$sha|images|docker.io/x/app:2|secrets|ix_tok|own_secrets|ix_db|caller_secret|ix_mcp_caller|secrets.for_each|ix_team_d ix_team_e|" \
    "the index after a change of a comment in module.toml"
}

# A damaged cache index file gets a write, also when the fields that it
# has are equal to the index: a last field with no NUL at the end, a
# missing last pair, and for --add a key with no value or no index.format.
test_mcp_index_damaged() {
  setup "${FUNCNAME[0]}"
  manifest_module ix 'format = 1' '[settings.IX_TEAMS]' 'list = true' 'check = "name"' \
    '[secrets."team_{item}"]' 'for_each = "IX_TEAMS"' '[[servers]]' 'name = "ix"' 'url = "https://ix.example/mcp"'
  local out sha
  sha="$(sha256sum < "$CFG/mcp.local/ix/module.toml" | cut -d' ' -f1)"
  (
    SCRIPT_DIR="$AB" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache"
    set -euo pipefail
    source "$AB/lib/paths.sh"; source "$AB/lib/config.sh"; source "$AB/lib/toml.sh"; source "$AB/lib/mcp.sh"; source "$AB/lib/egress.sh"
    f="$XDG_CACHE_HOME/agentbox/modules/ix"
    mkdir -p "${f%/*}"
    mcp_load ix --declared || { echo "load: $MCP_PROBLEM"; exit 1; }
    # save <what> <file content> [--add <name>]: the time and the index after the save.
    save() {
      printf "$2" > "$f"
      touch -d @1000000000 "$f"
      mcp_index_save ix "${@:3}" || echo "$1: status $?"
      echo "$1 $(stat -c %Y "$f") $(tr '\0\n' '|~' < "$f")"
    }
    mkdir -p "$T/glob"
    touch "$T/glob/ix_team_x" "$T/glob/ix_team_y"
    full="index.format\0001\000manifest.sha\000$sha\000images\000\000secrets\000\000own_secrets\000\000caller_secret\000\000secrets.for_each\000ix_team_a"
    save current "$full\000"
    save no-nul "$full"
    save no-last-pair "${full%\\000secrets.for_each*}\000"
    save add-current "index.format\0001\000secrets.for_each\000ix_team_a\000" --add ix_team_a
    save add-no-nul "index.format\0001\000secrets.for_each\000ix_team_a" --add ix_team_a
    save add-lone-key "index.format\0001\000secrets.for_each\000ix_team_a\000x\000" --add ix_team_a
    save add-no-format "secrets.for_each\000ix_team_a\000" --add ix_team_a
    save add-empty-key "index.format\0001\000\000v\000secrets.for_each\000ix_team_a\000" --add ix_team_a
    # A list value with a new line: each line gives names.
    lf="${full%ix_team_a}ix_team_a\nix_team_b"
    save lf "$lf\000"
    save add-lf "index.format\0001\000secrets.for_each\000ix_team_a\nix_team_b\000" --add ix_team_c
    save add-lf-current "index.format\0001\000secrets.for_each\000ix_team_a\nix_team_b\000" --add ix_team_b
    # A "*" in a name does not expand as a glob, also in a directory with
    # files that match.
    cd "$T/glob"
    save add-glob "index.format\0001\000secrets.for_each\000ix_team_a ix_team_*\000" --add ix_team_c
  ) > "$T/out" 2>&1
  out="$(cat "$T/out")"
  local head="index.format|1|manifest.sha|$sha|images||secrets||own_secrets||caller_secret||secrets.for_each|"
  assert_eq "$(sed -n 1p <<<"$out")" "current 1000000000 ${head}ix_team_a|" "a current file"
  assert_eq "$(sed -n 2p <<<"$out" | sed 's/ [0-9]* / NEW /')" "no-nul NEW ${head}ix_team_a|" "a file with no NUL at the end"
  assert_eq "$(sed -n 3p <<<"$out" | sed 's/ [0-9]* / NEW /')" "no-last-pair NEW ${head}|" "a file without the last pair"
  assert_eq "$(sed -n 4p <<<"$out")" "add-current 1000000000 index.format|1|secrets.for_each|ix_team_a|" "--add, a current file"
  assert_eq "$(sed -n 5p <<<"$out" | sed 's/ [0-9]* / NEW /')" "add-no-nul NEW index.format|1|secrets.for_each|ix_team_a|" "--add, a file with no NUL at the end"
  assert_eq "$(sed -n 6p <<<"$out" | sed 's/ [0-9]* / NEW /')" "add-lone-key NEW index.format|1|secrets.for_each|ix_team_a|" "--add, a key with no value"
  assert_eq "$(sed -n 7p <<<"$out" | sed 's/ [0-9]* / NEW /')" "add-no-format NEW index.format|1|secrets.for_each|ix_team_a|" "--add, a file without index.format"
  assert_eq "$(sed -n 8p <<<"$out" | sed 's/ [0-9]* / NEW /')" "add-empty-key NEW index.format|1|secrets.for_each|ix_team_a|" "--add, an empty key"
  assert_eq "$(sed -n 9p <<<"$out" | sed 's/ [0-9]* / NEW /')" "lf NEW ${head}ix_team_a ix_team_b|" "a list value with a new line"
  assert_eq "$(sed -n 10p <<<"$out" | sed 's/ [0-9]* / NEW /')" "add-lf NEW index.format|1|secrets.for_each|ix_team_a ix_team_b ix_team_c|" \
    "--add, a list value with a new line"
  assert_eq "$(sed -n 11p <<<"$out")" "add-lf-current 1000000000 index.format|1|secrets.for_each|ix_team_a~ix_team_b|" \
    "--add, a name after a new line"
  assert_eq "$(sed -n 12p <<<"$out" | sed 's/ [0-9]* / NEW /')" "add-glob NEW index.format|1|secrets.for_each|ix_team_* ix_team_a ix_team_c|" \
    "--add, a name with a glob"
  assert_eq "$(sed -n '13,$p' <<<"$out")" "" "more output"
  [[ "$(sed -n '2,3p;5,10p' <<<"$out")" != *" 1000000000 "* ]] || fail "a damaged file without a write"$'\n'"$out"
}
# index_stamps: the name, the time and the inode of each cache index file.
index_stamps() { stat -c '%n %Y %i' "$(cache modules)"/* | sed "s|^$T/||"; }

# index_check <tree>: the drift check of <tree>; output in $T/out.
index_check() {
  (
    SCRIPT_DIR="$ROOT" HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache"
    set -euo pipefail
    for k in paths config toml egress mcp; do
      # shellcheck source=/dev/null
      source "$ROOT/lib/$k.sh"
    done
    mcp_index_tree "$1" --check
  ) > "$T/out" 2>&1
  RC=$?
}
# release_index [<tree>]: release.sh --index of <tree> (default $T/tree);
# output in $T/out.
release_index() {
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" bash "${1:-$T/tree}/release.sh" --index > "$T/out" 2>&1
  RC=$?
}
# index_tree: a copy of the repository tree in $T/tree, with the manifest
# module ix in its mcp/, after release.sh --index of the copy without ix.
index_tree() {
  mkdir -p "$T/tree"
  (cd "$ROOT" && git ls-files -co --exclude-standard -z | xargs -0 cp --parents -t "$T/tree")
  # No git repository and no signing key: --index runs before those checks.
  release_index
  assert_rc 0
  assert_eq "$(cd "$T/tree" && find mcp -name module.index | sort)" "$(cd "$ROOT" && find mcp -name module.index | sort)" \
    "the index files of the tree after release.sh --index"
  mkdir -p "$T/tree/mcp/ix"
  printf '%s\n' 'format = 1' '[secrets.tok]' '[[servers]]' 'name = "ix"' 'url = "https://ix.example/mcp"' > "$T/tree/mcp/ix/module.toml"
}

# The drift test: each module.index in git is the index of its manifest.
test_mcp_index_drift() {
  setup "${FUNCNAME[0]}"
  index_check "$ROOT"
  assert_rc 0
}

# The daily scan reads the module images from each mcp/*/module.index and
# IMG_NGINX, and has no copy of a module image. test_mcp_index_drift checks
# that each index is current.
test_mcp_index_scan_reads_the_index() {
  local y="$ROOT/.github/workflows/scan.yml" f i image fields names n=0
  assert_file_has "$y" 'for f in mcp/\*/module\.index; do'
  assert_file_has "$y" 's/\^IMG_NGINX='
  for f in "$ROOT"/mcp/*/module.index; do
    mapfile -d '' -t fields < "$f"
    for (( i = 0; i + 1 < ${#fields[@]}; i += 2 )); do
      [[ "${fields[i]}" == images ]] || continue
      names=()
      read -rd '' -a names <<<"${fields[i + 1]}" || true
      for image in ${names[@]+"${names[@]}"}; do
        n=$((n + 1))
        grep -qF -- "$image" "$y" && fail "scan.yml has the image $image of ${f#"$ROOT"/}"
      done
    done
  done
  (( n > 0 )) || fail "no mcp/*/module.index gives an image"
}

# scan_step <dir>: run the script of the "Scan" step of scan.yml in <dir>,
# as GitHub runs a run: step with no shell: (bash -e). The stub trivy prints
# its last argument. The output is in $T/out, the summary in $T/summary.
scan_step() {
  mkdir -p "$T/rt"
  printf '%s\n' '#!/bin/bash' 'echo "scanned ${!#}"' > "$T/rt/trivy"
  chmod +x "$T/rt/trivy"
  awk '/^      - name: Scan$/ { s = 1; next }
       s && /^        run: \|$/ { r = 1; next }
       r && /^          / { print substr($0, 11); next }
       r && /^$/ { print; next }
       r { exit }' "$ROOT/.github/workflows/scan.yml" > "$T/step.sh"
  : > "$T/summary"
  (cd "$1" && RUNNER_TEMP="$T/rt" GITHUB_STEP_SUMMARY="$T/summary" bash -e "$T/step.sh") > "$T/out" 2>&1
  RC=$?
}
scan_step_images() { sed -n 's/^scanned //p' "$T/out" | paste -sd' '; }

# The Scan step scans the three built images, then IMG_NGINX and the images
# of each mcp/*/module.index, each one time and sorted. If it finds no
# IMG_NGINX or no image of an index, it scans the images that it found, then
# fails with a message in the summary.
test_mcp_index_scan_step() {
  setup "${FUNCNAME[0]}"
  local built="$T/rt/agentbox.tar $T/rt/squid.tar $T/rt/bb4-devtools.tar" m
  scan_step "$ROOT"
  assert_rc 0
  assert_eq "$(scan_step_images)" "$built docker.io/bytebase/dbhub:1.5.0 docker.io/grafana/mcp-grafana:latest docker.io/library/nginx:alpine ghcr.io/github/github-mcp-server:latest ghcr.io/rtuszik/woodpecker-mcp:0.5.3" "the scans of the real files"
  grep -q 'not complete' "$T/summary" && fail "an error in the summary of the real files"
  # No IMG_NGINX. A second module has the dbhub image and one more image, in
  # a last field with no NUL at the end.
  mkdir -p "$T/tree/lib" "$T/tree/mcp/zz"
  grep -v '^IMG_NGINX=' "$ROOT/lib/config.sh" > "$T/tree/lib/config.sh"
  for m in "$ROOT"/mcp/*/module.index; do
    mkdir -p "$T/tree/mcp/$(basename "$(dirname "$m")")"
    cp "$m" "$T/tree/mcp/$(basename "$(dirname "$m")")/"
  done
  printf 'index.format\0001\0images\0docker.io/bytebase/dbhub:1.5.0 example.org/zz:1' > "$T/tree/mcp/zz/module.index"
  scan_step "$T/tree"
  assert_rc 1
  assert_eq "$(scan_step_images)" "$built docker.io/bytebase/dbhub:1.5.0 docker.io/grafana/mcp-grafana:latest example.org/zz:1 ghcr.io/github/github-mcp-server:latest ghcr.io/rtuszik/woodpecker-mcp:0.5.3" "the scans with no IMG_NGINX"
  assert_file_has "$T/summary" 'image list is not complete: lib/config.sh gives no image in its IMG_NGINX= line'
  # No index file: nginx only.
  cp "$ROOT/lib/config.sh" "$T/tree/lib/config.sh"
  rm -r "$T/tree/mcp"
  scan_step "$T/tree"
  assert_rc 1
  assert_eq "$(scan_step_images)" "$built docker.io/library/nginx:alpine" "the scans with no index"
  assert_file_has "$T/summary" 'image list is not complete: no mcp/\*/module\.index gives an image'
}

test_mcp_index_drift_missing() {
  setup "${FUNCNAME[0]}"
  index_tree
  index_check "$T/tree"
  assert_rc 1
  assert_out "mcp/ix/module.index .*run release.sh --index$"
}

# A module.index with no module.toml next to it: the drift check fails, and
# release.sh --index removes the file.
test_mcp_index_drift_orphan() {
  setup "${FUNCNAME[0]}"
  index_tree
  release_index
  assert_rc 0
  rm "$T/tree/mcp/ix/module.toml"
  index_check "$T/tree"
  assert_rc 1
  assert_out "mcp/ix/module.index has no module.toml: run release.sh --index$"
  release_index
  assert_rc 0
  [[ -e "$T/tree/mcp/ix/module.index" ]] && fail "release.sh --index kept the module.index with no module.toml"
  index_check "$T/tree"
  assert_rc 0
}

# release.sh --index refuses a shared module with url = "" (empty-url),
# and writes no module.index for it.
test_mcp_index_refuses_empty_url() {
  setup "${FUNCNAME[0]}"
  index_tree
  printf '%s\n' 'format = 1' '[[servers]]' 'name = "ix"' 'url = ""' > "$T/tree/mcp/ix/module.toml"
  release_index
  (( RC )) || fail "release.sh --index accepted url = \"\""
  assert_out "MCP module 'ix': .*/ix/module.toml:2: servers.0.url: the URL is empty \\(empty-url\\)"
  [[ -e "$T/tree/mcp/ix/module.index" ]] && fail "a module.index for a module with url = \"\""
  return 0
}

test_mcp_index_drift_stale() {
  setup "${FUNCNAME[0]}"
  index_tree
  release_index
  assert_rc 0
  local sha; sha="$(sha256sum < "$T/tree/mcp/ix/module.toml" | cut -d' ' -f1)"
  assert_eq "$(tr '\0' '|' < "$T/tree/mcp/ix/module.index")" \
    "index.format|1|manifest.sha|$sha|images||secrets|ix_tok|own_secrets||caller_secret||secrets.for_each||" "the index in the tree"
  index_check "$T/tree"
  assert_rc 0
  sed -i '1a description = "changed"' "$T/tree/mcp/ix/module.toml"
  index_check "$T/tree"
  assert_rc 1
  assert_out "mcp/ix/module.index .*run release.sh --index$"
}

# ix_manifest <tree> [<secret>]: the manifest test module ix in the mcp/ of
# <tree>, with a for_each secret, then release.sh --index of <tree>.
ix_manifest() {
  mkdir -p "$1/mcp/ix"
  printf '%s\n' 'format = 1' 'egress = ["ix.example"]' 'own_secrets = ["db"]' '[settings.IX_TEAMS]' 'list = true' \
    'check = "name"' 'lowercase = true' "[secrets.${2:-tok}]" '[secrets."team_{item}"]' 'for_each = "IX_TEAMS"' \
    '[images]' 'app = "docker.io/x/ix:1"' '[[servers]]' 'name = "ix"' 'url = "http://ab-mcp-ix:8080/mcp"' 'caller = true' \
    > "$1/mcp/ix/module.toml"
  release_index "$1"
  assert_rc 0
}
# uninstall_all [env...]: agentbox uninstall --yes --all of $T/tree; output
# in $T/out.
uninstall_all() {
  : > "$STUB_DIR/calls"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$T/sysbin:$PATH" "$@" \
    bash "$T/tree/agentbox" uninstall --yes --all > "$T/out" 2>&1 < /dev/null
  RC=$?
}

# --- The output of uninstall byte by byte -------------------------------------
# The golden files came from the uninstall in bash (lib/uninstall.sh), before
# its move to Go (ticket 24). Then they got the changes on purpose: the marks,
# the exact names, and the Secrets that stay. If a change of uninstall is on
# purpose, do these steps:
#   1. Write the golden files again:
#      GOLDEN_UPDATE=1 bash tests/run.sh uninstall_golden
#   2. Read the diff of tests/golden/uninstall-*.
#   3. Name each change in the ticket.

# uninstall_golden_check <case>: the output of uninstall, the calls that
# change something, and the paths that stay in the home directory.
uninstall_golden_check() {
  local want="$ROOT/tests/golden/uninstall-$1" got="$T/uninstall-$1" v
  v="$(printf '%s' "$T" | sed 's/[][\\.*^$|/]/\\&/g')"
  { cat "$T/out"; echo "--- calls (exit status $RC)"
    grep -E '^(podman (rm|rmi|volume rm|network (rm|disconnect)|secret rm)|systemctl --user stop) ' "$STUB_DIR/calls"
    echo "--- files"
    (cd "$T/home" && find . \( -type f -o -type l \) ! -path '*/mcp.git*' ! -path './.local/share/agentbox/*' | LC_ALL=C sort)
  } | sed "s/$v/<T>/g" > "$got"
  if [[ "${GOLDEN_UPDATE:-}" == 1 ]]; then
    cp "$got" "$want"
  elif ! diff -u "$want" "$got" > "$T/uninstall.diff"; then
    fail "uninstall differs from tests/golden/uninstall-$1 (-golden, +uninstall):"$'\n'"$(sed 's/^/      | /' "$T/uninstall.diff")"
  fi
}

test_uninstall_golden() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  find "$T/rel/agentbox-v1.0.0/mcp" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  ix_manifest "$T/rel/agentbox-v1.0.0"
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh" --git-guard
  assert_rc 0
  # The Modules: of yours with a list Setting, one that agentbox cannot
  # read (with and with no index), an old-format Module, a Module from git,
  # and an index of a Module that is gone.
  manifest_module yours 'format = 1' '[settings.YOURS_TEAMS]' 'list = true' 'check = "name"' '[secrets.tok]' \
    '[secrets."team_{item}"]' 'for_each = "YOURS_TEAMS"' '[images]' 'app = "docker.io/x/yours:1"' \
    '[[servers]]' 'name = "yours"' 'url = "https://yours.example/mcp"'
  manifest_module bad 'format = 1' '[settings.BAD_TEAMS]' 'for_each = "BAD_TEAMS"' '[['
  sed -i '2s/$/\nlist = true/' "$CFG/mcp.local/bad/module.toml"
  manifest_module noindex 'format = 1' '[['
  mkdir -p "$CFG/mcp.local/old" "$(cache modules/git)"
  printf '%s\n' 'MCP_SECRETS=(old_s)' 'MCP_IMAGES=(docker.io/x/old:1)' > "$CFG/mcp.local/old/mcp.sh"
  git_module jira 'format = 1' '[secrets.tok]' '[images]' 'app = "docker.io/x/jira:1"' '[[servers]]' 'url = "https://jira.example/mcp"'
  printf '%s\0' index.format 1 images docker.io/x/bad:1 secrets bad_tok secrets.for_each bad_team_a > "$(cache modules/bad)"
  printf '%s\0' index.format 1 images docker.io/x/gone:1 secrets gone_tok > "$(cache modules/gone)"
  config 'YOURS_TEAMS = ["a", "b"]' 'IX_TEAMS = ["c"]'
  touch "$T/home/.cache/agentbox.updates.checked" "$T/home/.cache/agentbox.claude.updated" "$T/home/.cache/other"
  echo "localhost/agentbox old-image-id" > "$(cache retired-images)"
  echo "localhost/agentbox-built fp" > "$STUB_DIR/image_labels"
  uninstall_podman_state() {
    printf '%s\n' "agentbox-mcp-tabularis.service agentbox host service of tabularis [abc]" "agentbox-mine.service my own" > "$STUB_DIR/units"
    printf '%s\n' "ab-mcp-ix x" "ab-claude-7 localhost/agentbox" "redis docker.io/library/redis:7" > "$STUB_DIR/running"
    printf '%s\n' "ab-mcp-ix agentbox.config=1" "ab-mcp-ix agentbox.module=ix" "ab-claude-7 agentbox.repo=/r" > "$STUB_DIR/labels"
    printf '%s\n' ab-claude-home ab-cache mydata > "$STUB_DIR/volumes"
    printf '%s\n' ab-internal ab-services podman > "$STUB_DIR/networks"
    printf '%s\n' "ab-services redis" "ab-services ab-claude-7" "ab-internal ab-mcp-ix" "podman redis" > "$STUB_DIR/netconns"
    : > "$STUB_DIR/calls"
  }
  printf '%s\n' claude_oauth ix_tok ix_db ix_mcp_caller ix_team_c ix_team_x yours_tok yours_team_a yours_team_b bad_tok bad_team_a gone_tok old_s git_jira_tok mine > "$STUB_DIR/secrets"
  cp -r -- "$T/home" "$T/home.before"
  uninstall_podman_state
  ab_cmd env PATH="$T/bin:$PATH" "$T/home/.local/bin/agentbox" uninstall --yes
  uninstall_golden_check yes
  chmod -R u+w -- "$T/home"; rm -rf -- "$T/home"; cp -r -- "$T/home.before" "$T/home"
  uninstall_podman_state
  ab_cmd env PATH="$T/bin:$PATH" "$T/home/.local/bin/agentbox" uninstall --yes --all
  uninstall_golden_check all
}

# Uninstall: the manifests, the for_each secrets of the values
# in config.toml (not of the environment), and the for_each names of the
# index. A module of the old format: uninstall does not read its mcp.sh.
# Its names stay, with a message.
test_uninstall_manifest_readable() {
  setup "${FUNCNAME[0]}"
  index_tree
  ix_manifest "$T/tree"
  AB="$T/tree"
  mkdir -p "$CFG/mcp.local/old"
  printf '%s\n' 'MCP_URL=http://ab-mcp-old:8080/mcp' 'MCP_SECRETS=(old_s)' > "$CFG/mcp.local/old/mcp.sh"
  config "AB_MCP=ix" "IX_TEAMS=gone"
  ab_run --
  sed -i 's/^IX_TEAMS = .*/IX_TEAMS = ["A", "b"]/' "$CFG/config.toml"
  # A module of yours with no index: uninstall reads its manifest.
  manifest_module yours 'format = 1' '[secrets.tok]' '[[servers]]' 'name = "yours"' 'url = "https://yours.example/mcp"'
  # A module with git rules: its values in config.toml by the full names.
  manifest_module gm 'format = 1' 'rules = "git"' '[settings.TEAMS]' 'list = true' 'check = "name"' \
    '[secrets."team_{item}"]' 'for_each = "TEAMS"' '[[servers]]' 'url = "https://gm.example/mcp"'
  config "GITMOD_GM__TEAMS=c" "TEAMS=d"
  secrets ix_tok ix_db ix_mcp_caller ix_team_a ix_team_b ix_team_gone ix_team_env yours_tok old_s github_pat_x git_gm_team_c git_gm_team_d
  # An uninstall that keeps the secrets keeps the cache index too.
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$T/sysbin:$PATH" \
    bash "$T/tree/agentbox" uninstall --yes > "$T/out" 2>&1 < /dev/null
  [[ -f "$(cache modules/ix)" ]] || fail "the cache index removed by an uninstall that keeps the secrets"
  uninstall_all IX_TEAMS=env
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "ix_team_env old_s github_pat_x git_gm_team_d" "secrets after --all"
  grep -qx 'podman rmi docker.io/x/ix:1' "$STUB_DIR/calls" || fail "the image of ix left behind"
  assert_out "^agentbox: MCP module 'old' \(.*/mcp.local/old\) has the old format, .* its images and keeps them.*podman images"
  assert_out "^agentbox: MCP module 'old' \(.*/mcp.local/old\) has the old format, .* its secrets and keeps them.*podman secret ls"
  assert_no_out "no index|cannot read|command not found"
}

# Uninstall with manifests that it cannot read: the union of the index of
# the release and the cache files, also of a module that is gone and of a
# file that setup wrote before the first start. A temporary file of the
# cache does not count.
test_uninstall_manifest_unreadable() {
  setup "${FUNCNAME[0]}"
  index_tree
  ix_manifest "$T/tree"
  AB="$T/tree"
  manifest_module gone 'format = 1' '[secrets.tok]' '[[servers]]' 'name = "gone"' 'url = "https://gone.example/mcp"'
  mkdir -p "$CFG/mcp.local/old"
  printf '%s\n' 'MCP_URL=http://ab-mcp-old:8080/mcp' 'MCP_SECRETS=(old_s)' > "$CFG/mcp.local/old/mcp.sh"
  config "AB_MCP=gone"
  ab_run --
  rm -r -- "$CFG/mcp.local/gone" "$(cache modules/ix)"
  setup_run "e $(setup_entry ix)\nd\n\nt\ns\n"
  assert_rc 0
  assert_out "stored the Podman secret ix_team_d"
  printf '%s\0' secrets junk_s > "$(cache modules/ix.Ab12Cd)"
  # A name with a glob or a "-" at the start: the name filter refuses it.
  printf '%s\0' secrets 'ix_* -x' > "$(cache modules/iy)"
  # A module of yours with a manifest and no index.
  manifest_module yours 'format = 1' '[secrets.tok]' '[[servers]]' 'name = "yours"' 'url = "https://yours.example/mcp"'
  secrets ix_tok ix_db ix_mcp_caller ix_team_x gone_tok yours_tok old_s junk_s
  # A syntax error: the TOML reader refuses the manifests.
  echo '[[' >> "$T/tree/mcp/ix/module.toml"
  echo '[[' >> "$CFG/mcp.local/yours/module.toml"
  uninstall_all
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "ix_team_x yours_tok old_s junk_s" "secrets after --all"
  grep -Eq '^podman secret (inspect|rm) (ix_\*|-x)$' "$STUB_DIR/calls" && fail "a secret name that the filter must refuse"
  grep -qx 'podman rmi docker.io/x/ix:1' "$STUB_DIR/calls" || fail "the image of ix left behind"
  assert_out "no index of MCP module 'yours' .*keeps its images"
  assert_out "no index of MCP module 'yours' .*keeps its secrets.*podman secret ls"
}

# Uninstall and the modules from git: their secrets follow the rule of the
# other modules. Their images (git-images) get a separate question: --yes
# keeps them, --all removes them. An image that a shared module names too
# goes with the first yes. For a module that is gone, the names come from
# modules/git/ of the cache.
test_uninstall_modules_from_git() {
  setup "${FUNCNAME[0]}"
  index_tree
  ix_manifest "$T/tree"
  AB="$T/tree"
  git_module jira 'format = 1' '[settings.TEAMS]' 'list = true' 'check = "name"' '[secrets.tok]' \
    '[secrets."team_{item}"]' 'for_each = "TEAMS"' \
    '[images]' 'app = "docker.io/x/jira:1"' 'ix = "docker.io/x/ix:1"' 'web = "docker.io/library/nginx:alpine"' \
    'gone = "docker.io/x/jira-gone:1"' 'built = "localhost/agentbox-jira:1"' \
    '[[servers]]' 'url = "https://jira.example/mcp"'
  config "AB_MCP=jira" 'GITMOD_JIRA__TEAMS = ["a"]'
  secrets git_jira_tok git_jira_team_a git_jira_team_b mine
  ab_run --
  [[ -f "$(cache modules/git/jira)" ]] || fail "no cache index of jira"
  # The index has team_a, config.toml has team_b.
  sed -i 's/^GITMOD_JIRA__TEAMS = .*/GITMOD_JIRA__TEAMS = ["b"]/' "$CFG/config.toml"
  : > "$STUB_DIR/calls"
  # An image that is not on the host is not in the list. An image that
  # agentbox built here goes with the first yes.
  echo "localhost/agentbox-jira:1 fp" >> "$STUB_DIR/image_labels"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$T/sysbin:$PATH" \
    STUB_IMAGES_ABSENT=docker.io/x/jira-gone:1 bash "$T/tree/agentbox" uninstall --yes > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  assert_out "^  not removed: --yes keeps the images of modules from git:$"
  assert_out "^    docker\\.io/x/jira:1$"
  assert_no_out "^    (docker\\.io/(x/ix:1|library/nginx|x/jira-gone)|localhost/agentbox-jira)"
  grep -qx 'podman rmi localhost/agentbox-jira:1' "$STUB_DIR/calls" || fail "the image that agentbox built kept"
  assert_out "^kept the images of modules from git: docker\\.io/x/jira:1$"
  grep -qx 'podman rmi docker.io/x/jira:1' "$STUB_DIR/calls" && fail "--yes removed the image of a module from git"
  grep -qx 'podman rmi docker.io/x/ix:1' "$STUB_DIR/calls" || fail "the image of a shared module and a module from git kept"
  [[ -L "$CFG/mcp.git/jira" && -d "$CFG/mcp.git.d" && -f "$CFG/mcp-modules.local.d/jira.toml" ]] || fail "--yes removed your files"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "claude_oauth git_jira_tok git_jira_team_a git_jira_team_b mine" "secrets after --yes"
  # --all: the images, the secrets of the manifest, of config.toml and of
  # the index, and the files.
  uninstall_all
  assert_rc 0
  assert_out "^  --all: the images of modules from git:$"
  grep -qx 'podman rmi docker.io/x/jira:1' "$STUB_DIR/calls" || fail "--all kept the image of a module from git"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "mine" "secrets after --all"
  [[ -e "$CFG" ]] && fail "your files left after --all"
  assert_no_out "no index|cannot read|command not found"
  # With the module gone: the index in modules/git/.
  mkdir -p "$(cache modules/git)"
  printf '%s\0' index.format 1 images docker.io/x/jira:2 secrets git_jira_tok secrets.for_each git_jira_team_c \
    > "$(cache modules/git/jira)"
  secrets git_jira_tok git_jira_team_c
  uninstall_all
  assert_rc 0
  grep -qx 'podman rmi docker.io/x/jira:2' "$STUB_DIR/calls" || fail "the image of the index kept for a module that is gone"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "mine" "secrets after --all for a module that is gone"
  # At a terminal: no to the secrets and to your files, yes to the images.
  command -v script >/dev/null || { skip "no script(1) for a terminal"; return 0; }
  mkdir -p "$(cache modules/git)"
  printf '%s\0' index.format 1 images docker.io/x/jira:3 > "$(cache modules/git/jira)"
  mkdir -p "$CFG"
  : > "$STUB_DIR/calls"
  printf 'y\nn\nn\ny\n' | timeout 60 script -qec "$(printf '%q ' env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" \
      PATH="$T/bin:$T/sysbin:$PATH" bash "$T/tree/agentbox" uninstall)" /dev/null > "$T/out" 2>&1
  RC=$?
  assert_rc 0
  assert_out "also the images of modules from git above"
  grep -qx 'podman rmi docker.io/x/jira:3' "$STUB_DIR/calls" || fail "a yes kept the image of a module from git"
  [[ -d "$CFG" ]] || fail "a no removed your files"
}

# Uninstall skips a cache index file that agentbox cannot read, and tells
# you that its names stay. Root can read the file.
test_uninstall_index_unreadable() {
  setup "${FUNCNAME[0]}"
  if (( ! EUID )); then skip "root can read each file"; return 0; fi
  index_tree
  mkdir -p "$(cache modules)"
  printf '%s\0' index.format 1 images docker.io/x/iz:1 secrets.for_each iz_team_a > "$(cache modules/iz)"
  chmod 000 "$(cache modules/iz)"
  secrets iz_team_a
  uninstall_all
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "iz_team_a" "secrets after --all"
  assert_out "^agentbox: cannot read $(cache modules/iz), so its images stay: .*\(podman images\)"
  assert_out "^agentbox: cannot read $(cache modules/iz), so its secrets stay: .*\(podman secret ls\)"
  assert_no_out "Permission denied"
}

# Uninstall and damaged index files of the cache: a last field with no NUL
# at the end counts, and a new line separates names. A "*" in a name does
# not expand, also in a directory with files that match: the name filter
# refuses the name.
test_uninstall_index_damaged() {
  setup "${FUNCNAME[0]}"
  index_tree
  mkdir -p "$(cache modules)" "$T/glob"
  touch "$T/glob/ix_glob_x" "$T/glob/-a"
  printf 'index.format\0001\000secrets.for_each\000no_nul_a no_nul_b' > "$(cache modules/aa)"
  printf 'secrets\000lf_a\nlf_b\000lone' > "$(cache modules/bb)"
  printf '%s\0' secrets 'ok_a ix_glob_* -a' > "$(cache modules/cc)"
  secrets no_nul_a no_nul_b lf_a lf_b ok_a ix_glob_x lone
  : > "$STUB_DIR/calls"
  ( cd "$T/glob" && env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
      bash "$T/tree/agentbox" uninstall --yes --all ) > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "ix_glob_x lone" "secrets after --all"
  if grep -Eq '^podman secret (inspect|rm) (ix_glob|-a|lone)' "$STUB_DIR/calls"; then fail "a name that the filter must refuse"; fi
}

# uninstall_run <args...>: agentbox uninstall <args> of the copy AB, with the
# binary of this run (copy_command): no build in the test. Output in $T/out.
uninstall_run() {
  # One time in each test: a write to a binary that ran a moment ago can fail.
  [[ -d "$AB/bin" ]] || copy_command
  : > "$STUB_DIR/calls"
  env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/bin:$PATH" \
    bash "$AB/agentbox" uninstall "$@" > "$T/out" 2>&1 < /dev/null
  RC=$?
}

# uninstall_removed: the calls of the last uninstall_run that remove or stop
# something.
uninstall_removed() {
  grep -E '^(podman (rm|rmi|volume rm|network (rm|disconnect)|secret rm)|systemctl --user stop) ' "$STUB_DIR/calls"
}

# Uninstall deletes nothing by a pattern of names. A container goes by its
# mark, when its name also starts with ab-. A network or a volume goes by
# its exact name, or when such a container uses it. Each other ab-* stays,
# and uninstall names it.
test_uninstall_marks() {
  setup "${FUNCNAME[0]}"
  printf '%s\n' "ab-mcp-y x" "own-name x" "ab-fwd-1-db x" "ab-pi-9 localhost/agentbox" "ab-mine x" "from-session x" "ab-claude-dev x" "redis x" \
    > "$STUB_DIR/running"
  # own-name and from-session: a container with a mark and another name
  # stays. ab-claude-dev has a mark and a name ab-*: it goes.
  printf '%s\n' "ab-mcp-y agentbox.config=1" "own-name agentbox.module=y" "ab-fwd-1-db agentbox.config=2" "ab-pi-9 agentbox.repo=/r" \
    "from-session agentbox.repo=/r" "ab-claude-dev agentbox.repo=/r" "ab-mine mine=1" > "$STUB_DIR/labels"
  printf '%s\n' ab-go ab-mcp-y-data ab-backup yours > "$STUB_DIR/volumes"
  printf '%s\n' "ab-mcp-y ab-mcp-y-data" "ab-mcp-y yours" "ab-mine ab-backup" "own-name yours" > "$STUB_DIR/mounts"
  printf '%s\n' ab-internal ab-fwd-1 ab-lab podman yours-net > "$STUB_DIR/networks"
  printf '%s\n' "ab-fwd-1 ab-fwd-1-db" "yours-net ab-mcp-y" "ab-lab ab-mine" "ab-internal redis" > "$STUB_DIR/netconns"
  uninstall_run --yes
  assert_rc 0
  assert_eq "$(started)" "ab-mine from-session own-name redis" "containers left"
  assert_eq "$(paste -sd' ' "$STUB_DIR/volumes")" "ab-backup yours" "volumes left"
  assert_eq "$(paste -sd' ' "$STUB_DIR/networks")" "ab-lab podman yours-net" "networks left"
  assert_out "^kept container ab-mine: it has no mark of agentbox.*podman rm -f ab-mine$"
  assert_out "^kept container own-name: it has a mark of agentbox, but no name ab-\\*\\. .*podman rm -f own-name$"
  assert_out "^kept container from-session: it has a mark of agentbox, but no name ab-"
  assert_out "^kept network ab-lab: .*podman network rm ab-lab$"
  assert_out "^kept volume ab-backup: .*podman volume rm ab-backup$"
  assert_no_out "kept (container|network|volume) (redis|yours|podman)"
  if grep -Eq 'disconnect (ab-lab|yours-net|podman) ' "$STUB_DIR/calls"; then fail "a disconnect from a network that stays"; fi
}

# A container mytool of an image that you made from a sidecar (podman commit)
# has each label of the sidecar. The container stays, with its anonymous
# volumes, and with the network and the volume ab-* that only it uses.
test_uninstall_commit_copy() {
  setup "${FUNCNAME[0]}"
  printf '%s\n' "ab-mcp-grafana x" "mytool my/debug" > "$STUB_DIR/running"
  local c
  for c in ab-mcp-grafana mytool; do
    printf '%s\n' "$c agentbox.config=1" "$c agentbox.module=grafana" "$c agentbox.repo=/r"
  done > "$STUB_DIR/labels"
  printf '%s\n' ab-mcp-grafana-data ab-mytool-data mytool-data > "$STUB_DIR/volumes"
  printf '%s\n' "ab-mcp-grafana ab-mcp-grafana-data" "mytool ab-mytool-data" "mytool mytool-data" > "$STUB_DIR/mounts"
  printf '%s\n' ab-egress ab-mytool podman > "$STUB_DIR/networks"
  printf '%s\n' "ab-egress ab-mcp-grafana" "ab-mytool mytool" > "$STUB_DIR/netconns"
  uninstall_run --yes --all
  assert_rc 0
  assert_eq "$(started)" "mytool" "containers left"
  assert_eq "$(paste -sd' ' "$STUB_DIR/volumes")" "ab-mytool-data mytool-data" "volumes left"
  assert_eq "$(paste -sd' ' "$STUB_DIR/networks")" "ab-mytool podman" "networks left"
  assert_out "^kept container mytool: it has a mark of agentbox, but no name ab-"
  assert_out "^kept network ab-mytool: "
  assert_out "^kept volume ab-mytool-data: "
  if uninstall_removed | grep -q mytool; then fail "a call for mytool:"$'\n'"$(uninstall_removed)"; fi
}

# A path that ends in "." or "..", also with a slash after it: uninstall
# refuses it before the first removal of any kind.
test_uninstall_refuses_dot_paths() {
  setup "${FUNCNAME[0]}"
  local var last
  echo "ab-mcp-y x" > "$STUB_DIR/running"
  echo "ab-mcp-y agentbox.config=1" > "$STUB_DIR/labels"
  echo ab-cache > "$STUB_DIR/volumes"
  echo ab-internal > "$STUB_DIR/networks"
  secrets claude_oauth
  echo "agentbox-mcp-tabularis.service agentbox host service [abc]" > "$STUB_DIR/units"
  mkdir -p "$T/data/inner" "$(cache modules)"
  touch "$T/data/sibling" "$T/data/inner/f" "$(cache retired-images)"
  for var in AB_HOME AB_INSTALL_DIR; do
    for last in .. ../ ..// . ./; do
      ( export "$var=$T/data/inner/$last"; uninstall_run --yes --all; exit "$RC" )
      RC=$?
      assert_rc 1
      assert_out "^error: agentbox uninstall removes nothing: it does not remove $T/data/inner/$last, because the last part of the path is '\\.\\.?'$"
      assert_no_out "^(removed|stopped|disconnected|agentbox: uninstalled)"
      assert_eq "$(uninstall_removed)" "" "removals with $var=.../$last"
      [[ -e "$T/data/sibling" && -e "$T/data/inner/f" ]] || fail "$var=.../$last: a file in the directory is gone"
      [[ -e "$(cache retired-images)" && -e "$CFG/config.toml" ]] || fail "$var=.../$last: the cache or your files are gone"
    done
  done
  # The root directory: the same refusal, with no removal before it.
  ( export AB_INSTALL_DIR="$T/data/root"; ln -s / "$T/data/root"; uninstall_run --yes; exit "$RC" )
  RC=$?
  assert_rc 1
  assert_out "removes nothing: .*the root directory"
  assert_eq "$(uninstall_removed)" "" "removals with a link to the root directory"
  # A bad AB_HOME stops uninstall also when your files would stay.
  for last in .. ./; do
    ( export AB_HOME="$T/data/inner/$last"; uninstall_run --yes; exit "$RC" )
    RC=$?
    assert_rc 1
    assert_out "removes nothing: it does not remove $T/data/inner/$last, because"
    assert_eq "$(uninstall_removed)" "" "removals with AB_HOME=.../$last and --yes alone"
    [[ -e "$T/data/sibling" && -e "$(cache retired-images)" ]] || fail "AB_HOME=.../$last and --yes: a file is gone"
  done
  # The cache path: a link to the root directory.
  mv -- "$T/home/.cache/agentbox" "$T/data/cache"
  ln -s / "$T/home/.cache/agentbox"
  uninstall_run --yes
  assert_rc 1
  assert_out "removes nothing: it does not remove $T/home/.cache/agentbox, the root directory"
  assert_eq "$(uninstall_removed)" "" "removals with a cache that is a link to the root directory"
  [[ -L "$T/home/.cache/agentbox" ]] || fail "uninstall removed the link of the cache"
}

# The cache, the install directory or AB_HOME is a link: uninstall changes
# nothing in the target, and says that the files there stay.
test_uninstall_links() {
  setup "${FUNCNAME[0]}"
  local slash d
  links_make() {
    mkdir -p "$T/disk/cache/modules" "$T/disk/inst/versions" "$T/disk/cfg/env" "$T/home/.cache"
    touch "$T/disk/cache/modules/ix" "$T/disk/cache/yours" "$T/disk/inst/versions/f" "$T/disk/cfg/env/passwords"
    chmod 400 "$T/disk/inst/versions/f"
    rm -f -- "$T/home/.cache/agentbox" "$T/inst" "$T/cfg"
    ln -s "$T/disk/cache" "$T/home/.cache/agentbox"
    ln -s disk/inst "$T/inst"
    ln -s "$T/disk/cfg" "$T/cfg"
  }
  links_state() { ( cd "$T/disk" && find . -printf '%p %m\n' | LC_ALL=C sort ); }
  links_make
  local before; before="$(links_state)"
  for slash in "" /; do
    links_make
    # The secrets stay: the index of the modules, thus the link of the cache.
    ( export AB_HOME="$T/cfg$slash" AB_INSTALL_DIR="$T/inst$slash"; uninstall_run --yes; exit "$RC" )
    RC=$?
    assert_rc 0
    assert_eq "$(links_state)" "$before" "the targets after --yes, slash '$slash'"
    [[ -L "$T/home/.cache/agentbox" ]] || fail "--yes removed the link of the cache"
    [[ -L "$T/cfg" ]] || fail "--yes removed the link of AB_HOME"
    [[ ! -L "$T/inst" ]] || fail "--yes kept the link of the install directory"
    assert_out "^kept the link $T/home/.cache/agentbox; the files in $T/disk/cache stay: "
    assert_out "^removed the link $T/inst$slash; the files in $T/disk/inst stay$"
    links_make
    ( export AB_HOME="$T/cfg$slash" AB_INSTALL_DIR="$T/inst$slash"; uninstall_run --yes --all; exit "$RC" )
    RC=$?
    assert_rc 0
    assert_eq "$(links_state)" "$before" "the targets after --all, slash '$slash'"
    for d in "$T/home/.cache/agentbox" "$T/inst" "$T/cfg"; do
      [[ ! -L "$d" ]] || fail "--all kept the link $d"
    done
    assert_out "^removed the link $T/home/.cache/agentbox; the files in $T/disk/cache stay$"
    assert_out "^removed the link $T/inst$slash; the files in $T/disk/inst stay$"
    assert_out "^removed the link $T/cfg$slash; the files in $T/disk/cfg stay$"
    assert_no_out "^removed $T"
  done
  # No modules/ in the target: --yes removes the link of the cache too.
  links_make
  rm -r -- "$T/disk/cache/modules"
  uninstall_run --yes
  assert_rc 0
  assert_out "^removed the link $T/home/.cache/agentbox; the files in $T/disk/cache stay$"
  [[ -e "$T/disk/cache/yours" ]] || fail "uninstall removed a file in the target of the cache"
}

# The label agentbox.build alone does not remove an image: an image that you
# built from an image of agentbox has it too.
test_uninstall_built_images() {
  setup "${FUNCNAME[0]}"
  local img
  local -a yours=(localhost/my-agentbox-tool:1 localhost/agentboxer:1 docker.io/me/agentbox-tool:1 docker.io/localhost/agentbox-x:1)
  printf '%s fp\n' localhost/agentbox-bb4-devtools:latest "${yours[@]}" > "$STUB_DIR/image_labels"
  uninstall_run --yes --all
  assert_rc 0
  grep -qx 'podman rmi localhost/agentbox-bb4-devtools:latest' "$STUB_DIR/calls" || fail "the image that agentbox built kept"
  for img in "${yours[@]}"; do
    if grep -qF "podman rmi $img" "$STUB_DIR/calls"; then fail "uninstall removed your image $img"; fi
  done
}

# With no container left, each network and volume that agentbox makes goes by
# its name. With the secrets kept, the index of the modules and its lock
# stay. The four stamps next to the cache go, and no other file there.
test_uninstall_exact_names() {
  setup "${FUNCNAME[0]}"
  printf '%s\n' ab-internal ab-egress ab-services ab-forward ab-mcp-woodpecker ab-mcp-woodpecker2 podman > "$STUB_DIR/networks"
  mkdir -p "$(cache modules)" "$(cache sidecars)"
  touch "$(cache modules/ix)" "$(cache modules.lock)" "$(cache sidecars/f)"
  local f
  for f in updates.checked claude.updated pi.updated trivy.updated mine; do touch "$T/home/.cache/agentbox.$f"; done
  uninstall_run --yes
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/networks")" "ab-mcp-woodpecker2 podman" "networks left"
  assert_eq "$(cd "$(cache .)" && find . -mindepth 1 | LC_ALL=C sort | paste -sd' ' -)" "./modules ./modules.lock ./modules/ix" "the cache"
  assert_eq "$(cd "$T/home/.cache" && printf '%s ' agentbox.*)" "agentbox.mine " "the files next to the cache"
  # The secrets go too: then the index and its lock go.
  uninstall_run --yes --all
  assert_rc 0
  if [[ -e "$(cache .)" ]]; then fail "the cache left after --all"; fi
}

# AB_CONFIG names the settings file, also a .env file of v0.1.x. The file is
# not in AB_HOME, so it stays.
test_uninstall_ab_config() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$T/other"
  echo 'GH_OWNERS = ["inhome"]' > "$CFG/config.toml"
  echo 'GH_OWNERS = ["intoml"]' > "$T/other/my.toml"
  echo 'GH_OWNERS="inenv"' > "$T/other/old.env"
  secrets github_pat_inhome github_pat_intoml github_pat_inenv
  AB_CONFIG="$T/other/my.toml" uninstall_run --yes --all
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_inhome github_pat_inenv" "secrets after --all with my.toml"
  AB_CONFIG="$T/other/old.env" uninstall_run --yes --all
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_inhome" "secrets after --all with old.env"
  assert_eq "$(ls "$T/other" | paste -sd' ' -)" "my.toml old.env" "the files of AB_CONFIG"
}

# A link in mcp.git/ that names no installed version: uninstall says so, and
# does not use the manifest there.
test_uninstall_git_link_foreign() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$T/foreign" "$CFG/mcp.git"
  printf '%s\n' 'format = 1' '[secrets.tok]' '[images]' 'app = "docker.io/x/jira:1"' '[[servers]]' 'url = "https://jira.example/mcp"' > "$T/foreign/module.toml"
  ln -s "$T/foreign" "$CFG/mcp.git/jira"
  secrets git_jira_tok
  uninstall_run --yes --all
  assert_rc 0
  assert_out "^agentbox: the link $CFG/mcp.git/jira does not name an installed version of the module\\. There is no index of MCP module 'jira' .*keeps its images"
  assert_out "^agentbox: the link $CFG/mcp.git/jira does not name .*keeps its secrets"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "git_jira_tok" "secrets after --all"
  if grep -q 'docker.io/x/jira' "$STUB_DIR/calls"; then fail "uninstall used the manifest of a foreign link"; fi
  [[ -e "$T/foreign/module.toml" ]] || fail "uninstall removed the target of the link"
}

# A setting with a reserved name has no value from config.toml, as in a
# start. Thus it gives no for_each secret. The other setting does.
test_uninstall_reserved_setting() {
  setup "${FUNCNAME[0]}"
  manifest_module rs 'format = 1' '[settings.SKILL]' 'list = true' 'check = "name"' '[settings.RS_TEAMS]' 'list = true' 'check = "name"' \
    '[secrets."skill_{item}"]' 'for_each = "SKILL"' '[secrets."team_{item}"]' 'for_each = "RS_TEAMS"' \
    '[[servers]]' 'name = "rs"' 'url = "https://rs.example/mcp"'
  printf '%s\n' 'SKILL = ["a"]' 'RS_TEAMS = ["a"]' >> "$CFG/config.toml"
  secrets rs_skill_a rs_team_a
  uninstall_run --yes --all
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "rs_skill_a" "secrets after --all"
  assert_out "^  rs_skill_a$"
}

# No mcp.sh runs, and uninstall does not read one: an mcp.sh that it cannot
# read gives no error.
test_uninstall_old_format() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$CFG/mcp.local/old" "$CFG/mcp.local/closed"
  printf '%s\n' "touch '$T/ran'" 'MCP_SECRETS=(old_s)' 'MCP_IMAGES=(docker.io/x/old:1)' > "$CFG/mcp.local/old/mcp.sh"
  echo 'MCP_SECRETS=(closed_s)' > "$CFG/mcp.local/closed/mcp.sh"
  chmod 000 "$CFG/mcp.local/closed/mcp.sh"
  secrets old_s closed_s
  uninstall_run --yes --all
  assert_rc 0
  [[ ! -e "$T/ran" ]] || fail "uninstall ran an mcp.sh"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "old_s closed_s" "secrets after --all"
  if grep -q '^podman rmi docker.io/x/old:1' "$STUB_DIR/calls"; then fail "uninstall read an mcp.sh"; fi
  assert_eq "$(grep -c "^agentbox: MCP module '\(old\|closed\)' .* has the old format" "$T/out")" 4 "messages about the old format"
  assert_no_out "Permission denied|cannot read"
  assert_out "^  old_s$"
  assert_out "^  closed_s$"
}

# podman cannot list the secrets: uninstall says so, and goes on.
test_uninstall_secret_ls_fails() {
  setup "${FUNCNAME[0]}"
  secrets mine
  STUB_SECRET_LS_FAIL=1 uninstall_run --yes --all
  assert_rc 0
  assert_out "^agentbox: podman cannot list the secrets that stay; list them with: podman secret ls$"
  assert_no_out "kept these Podman secrets"
  if [[ -e "$CFG" ]]; then fail "your files left after --all"; fi
}

# The settings file is not valid: uninstall names the line, and the
# for_each secrets stay.
test_uninstall_config_unreadable() {
  setup "${FUNCNAME[0]}"
  echo 'GH_OWNERS = [' > "$CFG/config.toml"
  secrets github_pat github_pat_a
  uninstall_run --yes --all
  assert_rc 0
  assert_out "config.toml:[0-9]+: "
  assert_out "^agentbox: agentbox cannot read .*config.toml, so it removes only the secrets of the list settings of MCP module 'github' that its index has"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_a" "secrets after --all"
}

# An unknown option, a call with no HOME, and the bash part alone remove
# nothing.
test_uninstall_refuses() {
  setup "${FUNCNAME[0]}"
  uninstall_run --yes --al
  assert_rc 2
  assert_out "^error: unknown option '--al' \(agentbox uninstall \[--yes\] \[--all\]\)$"
  assert_eq "$(cat "$STUB_DIR/calls")" "" "podman calls with an unknown option"
  env HOME= XDG_CACHE_HOME="$T/home/.cache" AB_HOME="$CFG" PATH="$T/bin:$PATH" \
    bash "$AB/agentbox" uninstall --yes --all > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 1
  assert_out "HOME is not set"
  assert_eq "$(cat "$STUB_DIR/calls")" "" "podman calls with no HOME"
  env HOME="$T/home" PATH="$T/bin:$PATH" bash "$ROOT/lib/command.sh" uninstall --yes --all > "$T/out" 2>&1 < /dev/null
  RC=$?
  assert_rc 2
  assert_out "agentbox uninstall needs the Go binary"
  if [[ ! -e "$CFG/config.toml" ]]; then fail "a refused uninstall removed your files"; fi
}

# A directory that uninstall cannot remove: it names the path, and stops
# there with status 1.
test_uninstall_file_stays() {
  setup "${FUNCNAME[0]}"
  if (( ! EUID )); then skip "root can remove each file"; return 0; fi
  mkdir -p "$(cache fixed)"
  touch "$(cache fixed/f)"
  chmod 500 "$(cache fixed)"
  uninstall_run --yes --all
  chmod 700 "$(cache fixed)"
  assert_rc 1
  assert_out "^error: agentbox uninstall stops: .*fixed/f: permission denied$"
  assert_no_out "^agentbox: uninstalled"
  if [[ ! -e "$CFG/config.toml" ]]; then fail "uninstall went on after the error"; fi
}

# SIGTERM during a call of podman: podman gets it too, uninstall waits for
# podman, and dies by the signal. Nothing after that call goes. A signal
# that the caller ignores stays ignored.
test_uninstall_signal() {
  setup "${FUNCNAME[0]}"
  copy_command
  local pid i
  echo "ab-mcp-y x" > "$STUB_DIR/running"
  echo "ab-mcp-y agentbox.config=1" > "$STUB_DIR/labels"
  mkdir -p "$T/slow"
  # The stand-in stops at "podman rm" until $T/go is there.
  printf '%s\n' '#!/usr/bin/env bash' 'if [[ "$1" == rm ]]; then' \
    "  trap 'echo end >> \"$T/order\"; exit 143' TERM" "  echo at >> \"$T/order\"" \
    "  while [[ ! -e \"$T/go\" ]]; do sleep 0.05; done" 'fi' "exec \"$T/bin/podman\" \"\$@\"" > "$T/slow/podman"
  chmod +x "$T/slow/podman"
  slow_uninstall() {  # <shell code before>: starts it, and waits for podman rm
    rm -f -- "$T/order"
    ( eval "$1"; exec env HOME="$T/home" XDG_CACHE_HOME="$T/home/.cache" PATH="$T/slow:$T/bin:$PATH" \
        bash "$AB/agentbox" uninstall --yes --all ) > "$T/out" 2>&1 < /dev/null &
    pid=$!
    for (( i = 0; i < 600; i++ )); do
      [[ ! -e "$T/order" ]] || return 0
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.05
    done
    fail "uninstall did not come to podman rm:"$'\n'"$(cat "$T/out")"
  }
  slow_uninstall :
  kill -TERM "$pid"
  RC=0; wait "$pid" || RC=$?
  assert_rc 143
  assert_eq "$(paste -sd' ' "$T/order")" "at end" "podman after SIGTERM"
  assert_no_out "removed|uninstalled"
  if [[ ! -e "$CFG/config.toml" ]]; then fail "uninstall went on after SIGTERM"; fi
  slow_uninstall "trap '' TERM"
  kill -TERM "$pid"
  touch "$T/go"
  RC=0; wait "$pid" || RC=$?
  assert_rc 0
  assert_out "^agentbox: uninstalled"
}

# After a rollback, uninstall reads the module of the installed release,
# not of the newer release.
test_uninstall_manifest_after_rollback() {
  rel_setup "${FUNCNAME[0]}"
  make_release v1.0.0
  ix_manifest "$T/rel/agentbox-v1.0.0" one
  make_release v1.1.0
  ix_manifest "$T/rel/agentbox-v1.1.0" two
  pack v1.1.0
  ab_cmd bash "$T/rel/agentbox-v1.0.0/install.sh"
  ab_cmd agentbox update --yes
  ab_cmd agentbox rollback
  assert_eq "$(current_version)" v1.0.0 "after rollback"
  printf '%s\n' ix_one ix_two > "$STUB_DIR/secrets"
  ab_cmd env PATH="$T/bin:$T/sysbin:$PATH" "$T/home/.local/bin/agentbox" uninstall --yes --all
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "ix_two" "secrets after --all"
}

# The owner tokens of github: the index keeps the names of each start and of
# setup. Uninstall with config.toml and without it removes the token of each
# owner that GH_OWNERS had, also of an owner that setup stored and that left
# GH_OWNERS before a start, and no other github_pat_ secret.
test_uninstall_github_owner_tokens() {
  setup "${FUNCNAME[0]}"
  index_tree
  AB="$T/tree"
  config "AB_MCP=github" 'GH_OWNERS = ["a", "b"]'
  ab_run --
  sed -i 's/^GH_OWNERS = .*/GH_OWNERS = ["b", "c"]/' "$CFG/config.toml"
  ab_run --
  # A start with no change: it writes no index, and uninstall still finds
  # each name. The github index has more than one for_each name.
  local f stamp
  for f in "$(cache modules)"/*; do touch -d @1000000000 "$f"; done
  stamp="$(index_stamps)"
  ab_run --
  assert_eq "$(index_stamps)" "$stamp" "the index files after a start with no change"
  setup_run "e $(setup_entry github)\n\nd\n\nghp_d\ns\n"
  assert_rc 0
  assert_out "stored the Podman secret github_pat_d"
  sed -i 's/^GH_OWNERS = .*/GH_OWNERS = ["b", "c"]/' "$CFG/config.toml"
  cp -r -- "$(cache modules)" "$T/modules"
  local all="github_pat github_pat_a github_pat_b github_pat_c github_pat_d github_mcp_caller github_pat_ci"
  printf '%s\n' $all > "$STUB_DIR/secrets"
  uninstall_all
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_ci" "secrets after --all with config.toml"
  # No config.toml is left: the index files give the names of the owners.
  mkdir -p "$(cache "")"
  cp -r -- "$T/modules" "$(cache modules)"
  printf '%s\n' $all > "$STUB_DIR/secrets"
  uninstall_all
  assert_rc 0
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_ci" "secrets after --all without config.toml"
  # One bad owner in config.toml: no names from config.toml,
  # and uninstall says so.
  mkdir -p "$CFG"
  config 'GH_OWNERS = ["e", "b_x"]'
  printf '%s\n' github_pat_e > "$STUB_DIR/secrets"
  uninstall_all
  assert_rc 0
  assert_out "config\\.toml:1: GH_OWNERS: .*\\(name\\), so it removes only the secrets of the list settings of MCP module 'github' that its index has"
  assert_eq "$(paste -sd' ' "$STUB_DIR/secrets")" "github_pat_e" "secrets after --all with a bad owner"
}

# --- the test harness and the podman stand-in -------------------------------

# fixture_module_v2 <parent dir> <name>: a shared Module of format 2 in
# <parent dir>/<name>: a Manifest with a Sidecar, a host file, a Hook with a
# secret slot, and the program of the Hook. It is the Module of the golden
# case tests/manifest-2/fixture, with another name.
fixture_module_v2() {
  local d="$1/$2" up f
  up="$(tr '[:lower:]-' '[:upper:]_' <<< "$2")"
  mkdir -p "$d/hook"
  for f in module.toml hook/run; do
    sed "s/fix-one/$2/g; s/FIX_ONE/$up/g" "$ROOT/tests/manifest-2/fixture/module/$f" > "$d/$f"
  done
  chmod 755 "$d/hook/run"
}

# The fixture Module is a valid tree: TOML that Python reads, format 2, a
# Sidecar and a Server with the name of the Module, and a Hook program that
# exists and answers its steps in JSON.
test_harness_fixture_module_v2() {
  [[ -n "$TEST_PYTHON" ]] || { skip "no Python 3.11+"; return 0; }
  setup "${FUNCNAME[0]}"
  fixture_module_v2 "$T/mods" fix-one
  local d="$T/mods/fix-one" got
  got="$("$TEST_PYTHON" -I -c '
import sys, tomllib, os
m = tomllib.load(open(sys.argv[1] + "/module.toml", "rb"))
assert m["format"] == 2, "format"
assert m["sidecars"][0]["name"] == "ab-mcp-fix-one", "sidecar"
assert m["servers"][0]["name"] == "fix-one", "server"
assert "FIX_ONE_URL" in m["settings"], "settings"
prog = os.path.join(sys.argv[1], m["hook"]["program"])
assert os.access(prog, os.X_OK), "hook program"
assert [s["name"] for s in m["hook"]["slots"]] == ["config"], "slots"
print("ok")
' "$d" 2>&1)"
  assert_eq "$got" ok "the Manifest of the fixture"
  got="$(printf '{"FIX_ONE_URL": "https://x.example"}' | "$d/hook/run" start)"
  assert_eq "$got" '{"slots": {"config": {"FIX_ONE_URL": "https://x.example"}}}' "the answer of the start step"
  assert_eq "$("$d/hook/run" check < /dev/null)" '{"problems": []}' "the answer of the check step"
  assert_eq "$(find "$d" -type f | sed "s|^$d/||" | sort | paste -sd' ' -)" "hook/run module.toml" "the files"
}

# The stand-in refuses an unknown command and an unknown flag, as podman
# does, and names the call in STUB_ERRORS. Known calls pass.
test_harness_stub_strict() {
  setup "${FUNCNAME[0]}"
  local errs="$T/errs" rc
  stub() { STUB_ERRORS="$errs" "$T/bin/podman" "$@" > "$T/out" 2>&1; rc=$?; }
  stub frobnicate x
  assert_eq "$rc" 125 "status of an unknown command"
  assert_out "^Error: unknown command: podman frobnicate$"
  stub secret frobnicate x
  assert_eq "$rc" 125 "status of an unknown secret command"
  stub secret ls --frob
  assert_eq "$rc" 125 "status of an unknown flag"
  assert_out "^Error: unknown flag: --frob \(podman secret ls\)$"
  stub run --rm -ix localhost/agentbox true
  assert_eq "$rc" 125 "status of an unknown short flag in a group"
  stub run --rm -i --name
  assert_eq "$rc" 125 "status of a flag with no value"
  stub run --rm -i --name x
  assert_eq "$rc" 125 "status of run with no image"
  stub build --layers=maybe -t x .
  assert_eq "$rc" 125 "status of a bad value of a bool flag"
  assert_eq "$(wc -l < "$errs")" 7 "lines in STUB_ERRORS"
  assert_file_has "$errs" '^podman secret ls --frob: unknown flag: --frob'
  # Flags after the image go to the container; joined short flags; "=".
  : > "$errs"
  stub run --rm -it --userns=keep-id -v "$T:/w:z" localhost/agentbox sh -c 'x --frob'
  assert_eq "$rc" 0 "status of a known run"
  stub build --layers=false --pull -t x -f "$T/f" "$T"
  assert_eq "$rc" 0 "status of a known build"
  stub secret ls --format '{{.Name}}'
  assert_eq "$rc" 0 "status of a known secret ls"
  [[ -s "$errs" ]] && fail "STUB_ERRORS has known calls: $(cat "$errs")"
  return 0
}

# volume inspect gives the Mountpoint of a volume: a directory that the
# test can read. A volume that does not exist is an error.
test_harness_stub_volume_inspect() {
  setup "${FUNCNAME[0]}"
  local mp
  mp="$("$T/bin/podman" volume inspect --format '{{.Mountpoint}}' ab-cache)"
  assert_eq "$mp" "$STUB_DIR/volume-data/ab-cache" "the Mountpoint"
  [[ -d "$mp" ]] || fail "no directory at the Mountpoint"
  "$T/bin/podman" volume inspect ab-cache > "$T/out"
  assert_out "\"Mountpoint\": \"$STUB_DIR/volume-data/ab-cache\""
  assert_json "$T/out"
  # The flag after the name, and the forms with "=".
  assert_eq "$("$T/bin/podman" volume inspect ab-cache --format '{{.Mountpoint}}')" "$mp" "the Mountpoint, flag after the name"
  assert_eq "$("$T/bin/podman" volume inspect -f='{{.Mountpoint}}' ab-cache)" "$mp" "the Mountpoint with -f="
  assert_eq "$("$T/bin/podman" volume inspect ab-cache --format='{{.Name}}')" ab-cache "the Name with --format="
  assert_eq "$(ls -A "$STUB_DIR/volume-data")" ab-cache "the volumes of the stand-in"
  "$T/bin/podman" volume inspect ab-cache --format '{{.Driver}}' > "$T/out" 2>&1
  RC=$?
  assert_rc 125
  assert_out "^Error: the stand-in knows no such template: \{\{\.Driver\}\}$"
  : > "$STUB_ERRORS"
  echo ab-gone > "$STUB_DIR/volumes_absent"
  "$T/bin/podman" volume inspect -f '{{.Mountpoint}}' ab-gone > "$T/out" 2>&1
  RC=$?
  assert_rc 125
  assert_out "^Error: no such volume ab-gone$"
}

# A Hook in the stand-in (STUB_HOOK) writes into the /out mount: a regular
# file, a link and a FIFO. It gets the arguments after the image and the
# input of the call.
test_harness_stub_hook_out() {
  setup "${FUNCNAME[0]}"
  mkdir -p "$T/out.d"
  printf '%s\n' '#!/bin/sh' 'cat > "$OUT/answer.json"' 'printf "%s\n" "$@" > "$OUT/args"' \
    'ln -s /etc/passwd "$OUT/link"' 'mkfifo "$OUT/fifo"' > "$T/hook"
  chmod +x "$T/hook"
  echo '{"a": 1}' | STUB_HOOK="$T/hook" "$T/bin/podman" run --rm -i --network none \
    -v "$T/out.d:/out:z" localhost/agentbox /hook/run start > "$T/out" 2>&1
  RC=$?
  assert_rc 0
  assert_eq "$(cat "$T/out.d/answer.json")" '{"a": 1}' "the input of the Hook"
  assert_eq "$(paste -sd' ' "$T/out.d/args")" "/hook/run start" "the arguments of the Hook"
  [[ -L "$T/out.d/link" ]] || fail "no link in /out"
  [[ -p "$T/out.d/fifo" ]] || fail "no FIFO in /out"
  # Without a mount on /out, the Hook does not run: it would make a marker
  # file with a path outside /out.
  rm -rf -- "$T/out.d"; mkdir -p "$T/out.d"
  printf '%s\n' '#!/bin/sh' "touch '$T/hook-ran'" > "$T/hook2"
  chmod +x "$T/hook2"
  echo '{}' | STUB_HOOK="$T/hook2" "$T/bin/podman" run --rm -i -v "$T/out.d:/other:z" localhost/agentbox x > /dev/null 2>&1
  [[ -e "$T/hook-ran" ]] && fail "the Hook ran without a mount on /out"
  assert_eq "$(ls -A "$T/out.d")" "" "files without a mount on /out"
}

# AB_TEST_DIR: the tests refuse a parent that others can write, and say
# why. They accept a safe one, and remove the work directories of old runs
# that stopped: only those with a free lock file.
test_harness_test_dir() {
  setup "${FUNCNAME[0]}"
  local d="$T/td"
  mkdir -p "$d/open" "$d/safe"
  # The inner runs check each parent. With umask 002 and a shared group,
  # setup makes them with mode 775.
  chmod 755 "$T" "$d" "$d/safe"; chmod 777 "$d/open"
  # A bad AB_TEST_JOBS stops the run before the first test.
  env AB_TEST_JOBS=0 AB_TEST_DIR="$d/safe" bash "$ROOT/tests/run.sh" no_such_test > "$T/out" 2>&1
  RC=$?
  assert_rc 2
  assert_out "^tests/run\.sh: AB_TEST_JOBS must be a number of 1 or more, not '0'\.$"
  inner_test_dir "$d/open/tests"
  assert_rc 2
  assert_out "^tests/run\.sh: AB_TEST_DIR $d/open/tests is not safe: $d/open: other users can write it \(mode 777\)\.$"
  [[ -e "$d/open/tests" ]] && fail "the tests made AB_TEST_DIR below an unsafe parent"
  # A group that can write: refused unless it is the private group.
  chmod 775 "$d/open"
  inner_test_dir "$d/open/tests"
  if (( $(id -g) == $(stat -c %g "$d/open") )) && [[ "$(getent group "$(id -g)" | cut -d: -f1,4)" == "$(id -un):" ]] \
     && ! getent passwd | awk -F: -v g="$(id -g)" -v u="$(id -un)" '$4 == g && $1 != u { f = 1 } END { exit !f }'; then
    assert_rc 0
  else
    assert_rc 2
    assert_out "$d/open: its group can write it \(mode 775\), and the group is not your private group"
  fi
  # Old work directories: one stopped run, one that still goes on (its
  # lock is held), and directories that no run of the tests made.
  mkdir -p "$d/safe/agentbox-tests.old111" "$d/safe/agentbox-tests.run222" "$d/safe/agentbox-tests.own333" "$d/safe/other"
  : > "$d/safe/agentbox-tests.old111/.lock"
  : > "$d/safe/agentbox-tests.run222/.lock"
  # A read-only directory with a file: rm -rf needs chmod -R u+w first.
  mkdir -p "$d/safe/agentbox-tests.old111/ro"; : > "$d/safe/agentbox-tests.old111/ro/f"
  chmod 555 "$d/safe/agentbox-tests.old111/ro"
  ln -s "$d/safe/other" "$d/safe/agentbox-tests.lnk444"
  : > "$d/safe/other/.lock"
  flock "$d/safe/agentbox-tests.run222/.lock" env AB_TEST_DIR="$d/safe" bash "$ROOT/tests/run.sh" no_such_test > "$T/out" 2>&1
  RC=$?
  assert_rc 0
  assert_out "^0 passed, 0 failed, 0 skipped$"
  assert_eq "$(cd "$d/safe" && ls -A | paste -sd' ' -)" \
    "agentbox-tests.lnk444 agentbox-tests.own333 agentbox-tests.run222 other" "the directories after the start"
}

# free_port: calls at the same time get different ports. It skips a port
# with a listener.
test_harness_free_port() {
  setup "${FUNCNAME[0]}"
  local i n next got
  for (( i = 0; i < 8; i++ )); do free_port > "$T/port.$i" & done
  wait
  n="$(cat "$T"/port.* | sort -u | grep -c '^[0-9][0-9]*$')"
  assert_eq "$n" 8 "different ports of 8 calls ($(cat "$T"/port.* | paste -sd' ' -))"
  [[ -n "$TEST_PYTHON" ]] || { skip "no Python 3.11 or newer to hold a port"; return 0; }
  # A listener on the next port of the counter.
  next="$(cat "$WORK/ports.next")"
  if ! hold_port "$next"; then
    fail "no listener on port $next: $(cat "$T/hold.$next")"
    kill "$HOLD_PID" 2>/dev/null
    return 0
  fi
  got="$(free_port)"
  kill "$HOLD_PID" 2>/dev/null
  [[ "$got" != "$next" ]] || fail "free_port gave the port $next, which has a listener"
  return 0
}

# A .git in AB_TEST_DIR or in a parent (a directory, or the file of a
# worktree) stops the run before the first test, with the reason. The
# runner does not make AB_TEST_DIR.
test_harness_test_dir_git() {
  setup "${FUNCNAME[0]}"
  local d="$T/td"
  mkdir -p "$d/repo/.git" "$d/wt" "$d/top"
  echo "gitdir: $d/repo/.git/worktrees/wt" > "$d/wt/.git"
  chmod 755 "$T" "$d" "$d/repo" "$d/wt" "$d/top"
  inner_test_dir "$d/repo/a/tests"
  assert_rc 2
  assert_out "^tests/run\.sh: AB_TEST_DIR $d/repo/a/tests is in a git repository: $d/repo/\.git exists\.$"
  assert_out "^Set AB_TEST_DIR to a directory that has no \.git in it and no \.git in a parent\.$"
  [[ -e "$d/repo/a" ]] && fail "the tests made AB_TEST_DIR in a git repository"
  # With no AB_TEST_DIR, the message says that the directory is the default.
  env -u AB_TEST_DIR XDG_CACHE_HOME="$d/repo/cache" bash "$ROOT/tests/run.sh" no_such_test > "$T/out" 2>&1
  RC=$?
  assert_rc 2
  assert_out "^tests/run\.sh: AB_TEST_DIR \(the default\) $d/repo/cache/agentbox-tests is in a git repository: $d/repo/\.git exists\.$"
  inner_test_dir "$d/wt"
  assert_rc 2
  assert_out "is in a git repository: $d/wt/\.git exists\.$"
  # Without a .git, the same layout runs.
  inner_test_dir "$d/top/tests"
  assert_rc 0
  assert_out "^0 passed, 0 failed, 0 skipped$"
}

# inner_test_dir <dir>: run tests/run.sh with AB_TEST_DIR=<dir> and a
# filter that selects no test. The output is in $T/out, the status in RC.
inner_test_dir() { env AB_TEST_DIR="$1" bash "$ROOT/tests/run.sh" no_such_test > "$T/out" 2>&1; RC=$?; }

# inner_runner <file> <filter>: run a copy of tests/run.sh, with the test
# functions of <file> before its main part, on the tests that <filter>
# selects. The output is in $T/out, the status in RC.
inner_runner() {
  local rt="$T/rt" m
  mkdir -p "$rt/tests" "$rt/td"
  chmod 755 "$T" "$rt"; chmod 700 "$rt/td"
  cp -R "$ROOT/tests/stub" "$rt/tests/"
  # The Go sources: the copy builds the binary as each run does.
  for m in build.sh go.mod go.sum cmd internal; do
    [[ -e "$ROOT/$m" ]] && cp -R "$ROOT/$m" "$rt/"
  done
  for m in "$ROOT"/mcp/*/module.toml; do
    mkdir -p "$rt/mcp/$(basename "$(dirname "$m")")"
    cp "$m" "$rt/mcp/$(basename "$(dirname "$m")")/"
  done
  awk -v f="$1" '/^# --- main ---/ { while ((getline l < f) > 0) print l } { print }' "$ROOT/tests/run.sh" > "$rt/tests/run.sh"
  env AB_TEST_DIR="$rt/td" AB_TEST_JOBS=2 bash "$rt/tests/run.sh" "$2" > "$T/out" 2>&1
  RC=$?
}

# A podman call that the stand-in refuses fails the test, also when the
# code hides the error. The other test of the inner run passes.
test_harness_runner_stub_errors() {
  setup "${FUNCNAME[0]}"
  cat > "$T/extra.sh" <<'EOF2'
test_inner_hidden_refusal() {
  setup "${FUNCNAME[0]}"
  PATH="$T/bin:$PATH" podman frob x 2>/dev/null || true
}
test_inner_known_call() {
  setup "${FUNCNAME[0]}"
  PATH="$T/bin:$PATH" podman volume ls > /dev/null 2>&1 || true
}
EOF2
  inner_runner "$T/extra.sh" inner_
  assert_rc 1
  assert_out "^    FAIL: the podman stand-in refused these calls:$"
  assert_out "^      \| podman frob x: unknown command: podman frob$"
  assert_out "^1 passed, 1 failed, 0 skipped$"
  assert_out "^  test_inner_hidden_refusal$"
}

# A test whose job stops before its end mark is a failure, with its
# output, and the run fails. On SIGTERM, the runner names the test that
# did not end, with its output, and exits 130.
test_harness_runner_no_result() {
  setup "${FUNCNAME[0]}"
  cat > "$T/extra.sh" <<'EOF2'
test_inner_k_a_killed() {
  local pp
  echo "    before the kill"
  read -r _ _ _ pp _ < "/proc/$BASHPID/stat"
  kill -KILL "$pp"
}
test_inner_k_b_passes() { :; }
test_inner_signal() {
  echo "    before the signal"
  kill -TERM "$$"
  sleep 60
}
EOF2
  inner_runner "$T/extra.sh" inner_k_
  assert_rc 1
  assert_out "^    before the kill$"
  assert_out "^    FAIL: no result: the test did not end$"
  assert_out "^1 passed, 1 failed, 0 skipped$"
  inner_runner "$T/extra.sh" inner_signal
  assert_rc 130
  assert_out "^  test_inner_signal$"
  assert_out "^    before the signal$"
  assert_out "^    FAIL: no result: the test did not end$"
  assert_out "^stopped by a signal: 0 passed, 1 failed, 0 skipped, 0 not run$"
}

# The runner is the subreaper of its tests: it reaps the orphans that end,
# and at its end it stops the orphans that still run.
test_harness_runner_reaper() {
  command -v perl > /dev/null 2>&1 || { skip "no perl"; return 0; }
  [[ "$(uname -m)" == x86_64 || "$(uname -m)" == aarch64 ]] || { skip "no prctl number for $(uname -m)"; return 0; }
  setup "${FUNCNAME[0]}"
  cat > "$T/extra.sh" <<'EOF2'
test_inner_orphans() {
  setup "${FUNCNAME[0]}"
  local ppid
  ( sleep 0.1 & echo "$!" > "$T/short" )
  ( sleep 300 & echo "$!" > "$T/long" )
  echo "    long $(cat "$T/long")"
  # The short orphan ends: the runner reaps it, and no zombie stays. Wait
  # up to 10 seconds.
  local i
  for (( i = 0; i < 100; i++ )); do
    [[ -e "/proc/$(cat "$T/short")" ]] || break
    sleep 0.1
  done
  [[ -e "/proc/$(cat "$T/short")" ]] && echo "    FAIL: the short orphan is still there"
  # The long orphan has the runner as its parent.
  read -r _ _ _ ppid _ < "/proc/$(cat "$T/long")/stat"
  [[ "$ppid" == "$$" ]] || echo "    FAIL: the parent of the orphan is $ppid, not the runner $$"
}
EOF2
  inner_runner "$T/extra.sh" inner_
  assert_rc 0
  assert_out "^1 passed, 0 failed, 0 skipped$"
  local pid comm
  pid="$(sed -n 's/^    long \([0-9]*\)$/\1/p' "$T/out")"
  [[ -n "$pid" ]] || { fail "no pid of the long orphan"$'\n'"$(sed 's/^/      | /' "$T/out")"; return 0; }
  comm="$( { cat "/proc/$pid/comm"; } 2>/dev/null)"
  if [[ "$comm" == sleep ]]; then
    fail "the long orphan $pid still runs after the end of the runner"
    kill -KILL "$pid" 2>/dev/null
  fi
  return 0
}

# --- main -------------------------------------------------------------------

echo "agentbox tests ($WORK, $JOBS at a time)"
TESTS=()
for t in $(declare -F | awk '{ print $3 }' | grep '^test_'); do
  [[ -n "$FILTER" && "${t#test_}" != "${FILTER#test_}"* ]] && continue
  TESTS+=("$t")
done
# Background tests ignore SIGINT: stop them on an interrupt.
# Then name each test that did not end, with its output, before the EXIT
# trap removes the work directory.
on_interrupt() {
  local -a pids
  trap - INT TERM
  read -ra pids <<< "$(jobs -p | tr '\n' ' ')"
  (( ${#pids[@]} )) && kill "${pids[@]}" 2>/dev/null
  wait
  report_done final
  echo
  echo "stopped by a signal: $PASSED passed, $FAILED failed, $SKIPPED skipped, $NOT_RUN not run"
  exit 130
}
trap on_interrupt INT TERM
NEXT=0; running=0; NOT_RUN=0
for t in ${TESTS[@]+"${TESTS[@]}"}; do
  while (( running >= JOBS )); do
    wait -n; running=$((running - 1))
    report_done
  done
  run_test "$t" &
  running=$((running + 1))
done
wait
report_done final
echo
echo "$PASSED passed, $FAILED failed, $SKIPPED skipped"
if (( SKIPPED )); then
  echo "skipped:"
  printf '  %s\n' "${SKIPS[@]}"
fi
if (( FAILED )); then
  echo "failed:"
  printf '  %s\n' "${FAILURES[@]}"
  exit 1
fi
