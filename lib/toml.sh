# The TOML reader: one unit reads the TOML files that you write.
#
#   toml_load <kind> <file> <values> [<lines>]
#
# Reads <file> of <kind> into the associative array named <values> (key ->
# value for bash) and, when given, into the one named <lines> (key ->
# "<line> <end line>"). Values for bash: an integer as its digits, true as
# 1, false as 0, a list as its items joined with a space. In the kind
# config, a key outside the schema is a setting of a module: each type is
# good, and an array joins with a comma. In the kind manifest, the key is
# a flat path (settings.X_URL.check, servers.0.name). servers.# is the
# number of servers. A table of names (settings) gives its names. A value
# in a table has the line of the table header. A value in an inline table
# in an array has line 0. A manifest value has the same start and end
# line. Returns 0; 2 for a bad file, with "file:line: reason (code)" on
# stderr, and when the reader fails. It never exits and never reads the
# settings from the environment: each caller decides what to do. TOML_SHA
# gets the sha256 (hex) of <file>, or empty when toml_load cannot read it.
# It also holds the hash when the file is bad.
#
#   lib/toml-schema/<kind>.toml   the keys of a kind: type and required; nested tables for manifest
#   internal/toml/                the reader (Go): agentbox internal toml-read <schema> <kind> <file>
#
# The tests in tests/toml/<kind>/ give the expected result of each case.
#
# The Python functions below (toml_python, toml_no_python) are for the
# writer of the conversion (lib/toml-writer.py) only.
#
# Needs SCRIPT_DIR.

# shellcheck source=lib/internal.sh
source "$SCRIPT_DIR/lib/internal.sh"

TOML_PYTHON=""   # the interpreter, found at the first need; "-" for none
TOML_SHA=""      # the sha256 of the file that toml_load read last

# The first of python3, python3.13, python3.12, python3.11 that is 3.11 or
# newer, into TOML_PYTHON. 1 if there is none.
toml_python() {
  local p
  if [[ -z "$TOML_PYTHON" ]]; then
    TOML_PYTHON=-
    for p in python3 python3.13 python3.12 python3.11; do
      if command -v "$p" >/dev/null && "$p" -I -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
        TOML_PYTHON="$p"
        break
      fi
    done
  fi
  [[ "$TOML_PYTHON" != - ]]
}

# The one message about a missing Python, with the packages to install.
toml_no_python() {  # <what agentbox needs it for> [error|warning]
  echo "${2:-error}: agentbox needs Python 3.11 or newer (python3, python3.13, python3.12 or python3.11) to $1." >&2
  echo "  Fedora: python3 is new enough (dnf install python3). RHEL 9: dnf install python3.11." >&2
  echo "  Ubuntu 22.04: apt install python3.11 (a release candidate build from jammy-updates), or python3.11 from the deadsnakes PPA." >&2
}

toml_load() {  # <kind> <file> <values> [<lines>]
  local _tl_kind="$1" _tl_file="$2" _tl_schema="$SCRIPT_DIR/lib/toml-schema/$1.toml" _tl_hash _tl_bad=0
  local -n _tl_values="$3"
  local -A _tl_none=()
  TOML_SHA=""
  if [[ -n "${4:-}" ]]; then local -n _tl_lines="$4"; else local -n _tl_lines=_tl_none; fi
  if [[ ! -f "$_tl_schema" ]]; then
    echo "error: toml_load: no kind '$_tl_kind'" >&2
    return 2
  fi
  # The diagnostic of bash about the redirect goes: the message below
  # gives the reason.
  if ! _tl_hash="$(sha256sum 2>/dev/null < "$_tl_file")"; then
    echo "error: cannot read $_tl_file" >&2
    return 2
  fi
  TOML_SHA="${_tl_hash%% *}"
  _tl_values=()
  _tl_lines=()
  if ! internal_records 5 toml_record toml-read "$_tl_schema" "$_tl_kind" "$_tl_file"; then
    _tl_values=()
    _tl_lines=()
    echo "error: $_tl_file: the TOML reader failed" >&2
    return 2
  fi
  (( ! _tl_bad )) || return 2
}

# The handler of toml_load for one record (internal/toml): a value goes
# into the arrays of toml_load, an error to stderr.
toml_record() {  # <type> <key or code> <line> <end line> <value or message>
  local _tr_at
  case "$1" in
    value) _tl_values[$2]="$5"; _tl_lines[$2]="$3 $4" ;;
    error)
      _tl_bad=1
      # Line 0: a value in an inline table has no line. The message gives its path.
      _tr_at="$_tl_file:$3"
      [[ "$3" != 0 ]] || _tr_at="$_tl_file"
      echo "$_tr_at: $5 ($2)" >&2 ;;
  esac
}
