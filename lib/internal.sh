# The bash side of "agentbox internal": the commands of the Go binary that
# the bash scripts call.
#
#   internal_run <command> [args...]
#
# Runs "agentbox internal <command> [args...]" with the stdin, stdout and
# stderr of the caller, for a command that gives bash no records. Returns
# the exit status of the command, and 2 when the binary is not known.
#
#   internal_records <fields> <handler> <command> [args...]
#
# Runs "agentbox internal <command> [args...]" and reads its output as
# records of <fields> fields, each field with a NUL at its end: the form of
# the TOML reader (lib/toml.sh, agentbox internal toml-read). It calls <handler>
# with the fields of each record as its arguments, in the order of the
# records. The handler keeps the stdin of the caller. The stderr of the
# command goes to stderr.
#
# Returns the exit status of the command when it is not 0. The handler
# then sees no record. Returns 2 when the binary is not known, and when
# the output ends inside a record (the handler saw the full records before
# it). Returns the status of the handler when it is not 0, and reads no
# more records.
#
# Errors in the handler: bash does not apply set -e in the handler, because
# internal_records reads its status. Thus a failed command in the middle of
# the handler does not stop it. Make the handler return a status that is
# not 0 for each error, for example with "cmd || return 1". A handler can
# also exit; the records leave no file behind.
#
# The binary: AGENTBOX_BINARY, which the Go binary sets for bash. See
# internal_binary for a script that the agentbox command did not start.

internal_run() {  # <command> [args...]
  internal_binary || return 2
  if [[ ! -x "$AGENTBOX_BINARY" ]]; then
    echo "error: no agentbox binary (AGENTBOX_BINARY='$AGENTBOX_BINARY'); start this through the agentbox command" >&2
    return 2
  fi
  "$AGENTBOX_BINARY" internal "$@"
}

internal_records() {  # <fields> <handler> <command> [args...]
  local _ir_n="$1" _ir_handler="$2" _ir_bin _ir_tmp _ir_w _ir_r _ir_rc=0 _ir_f
  local -a _ir_rec=()
  shift 2
  if [[ ! "$_ir_n" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: internal_records: the number of fields must be 1 or more, not '$_ir_n'" >&2
    return 2
  fi
  internal_binary || return 2
  _ir_bin="$AGENTBOX_BINARY"
  if [[ ! -x "$_ir_bin" ]]; then
    echo "error: no agentbox binary (AGENTBOX_BINARY='$_ir_bin'); start this through the agentbox command" >&2
    return 2
  fi
  # Through a file with no name, not a pipe: the exit status of the
  # command counts before the handler sees a record. The name goes at
  # once, thus no exit leaves the records on disk.
  _ir_tmp="$(mktemp)" || return 2
  if ! { exec {_ir_w}> "$_ir_tmp" && exec {_ir_r}< "$_ir_tmp"; }; then
    rm -f -- "$_ir_tmp"
    return 2
  fi
  rm -f -- "$_ir_tmp"
  "$_ir_bin" internal "$@" >&"$_ir_w" || _ir_rc=$?
  exec {_ir_w}>&-
  if (( _ir_rc != 0 )); then
    exec {_ir_r}<&-
    return "$_ir_rc"
  fi
  # LC_ALL=C for read only. In a UTF-8 locale, read takes a byte that is
  # not UTF-8 as the start of a character. It then eats the NUL after it,
  # and two fields become one.
  while LC_ALL=C IFS= read -r -d '' -u "$_ir_r" _ir_f; do
    _ir_rec+=("$_ir_f")
    (( ${#_ir_rec[@]} == _ir_n )) || continue
    "$_ir_handler" "${_ir_rec[@]}" {_ir_r}<&- || { _ir_rc=$?; break; }
    _ir_rec=()
  done
  exec {_ir_r}<&-
  (( _ir_rc == 0 )) || return "$_ir_rc"
  # A last field with no NUL: read gives it, and returns 1.
  [[ -z "${_ir_f:-}" ]] || _ir_rec+=("$_ir_f")
  if (( ${#_ir_rec[@]} )); then
    echo "error: agentbox internal $1: the output ends inside a record (${#_ir_rec[@]} of $_ir_n fields)" >&2
    return 2
  fi
}

# internal_binary: sets AGENTBOX_BINARY (exported) when it is empty. A
# script that the agentbox command did not start (./check-updates.sh of a
# release, ./run.sh or ./release.sh --index of a clone) has no
# AGENTBOX_BINARY. Then the launcher next to the scripts
# ($SCRIPT_DIR/agentbox) gives the path of its binary. The launcher of a
# clone builds the binary first (build.sh). The export stays in the shell
# that calls internal_binary, and its subshells get it. Thus each such
# script calls it one time in its main shell, before the first read. An
# internal_records in a subshell does not change the main shell. Returns
# 1, with the reason on stderr, when there is no binary.
internal_binary() {
  local bin launcher="${SCRIPT_DIR:-}/agentbox"
  [[ -z "${AGENTBOX_BINARY:-}" ]] || return 0
  if [[ -z "${SCRIPT_DIR:-}" || ! -x "$launcher" ]]; then
    echo "error: no agentbox binary (AGENTBOX_BINARY=''); start this through the agentbox command" >&2
    return 1
  fi
  bin="$("$launcher" internal binary)" || return 1
  export AGENTBOX_BINARY="$bin"
}
