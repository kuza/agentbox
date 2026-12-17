# Egress: what the agent reaches through squid, its only way out.
#
#   squid.conf                   squid settings and access rules, no hosts
#   egress.d/<name>.toml         host groups, shared (in git)
#   <AB_HOME>/egress.local.d/<name>.toml
#                                yours; wins over egress.d/
#
# AB_EGRESS in config.toml lists the enabled groups; unset means
# EGRESS_DEFAULT, empty means none. An agent's own group (AGENT_EGRESS, set
# by agent_select) must be among them. The groups' hosts and the MCP modules'
# remote hosts (MCP_EGRESS) go into a file generated on every start and
# included by squid.conf.
#
# A group file is data, never run: a TOML file with a list of hosts, read
# by the Go binary with the schema of the kind egress-group. # starts a
# comment.
#   hosts = [
#     "example.com",         # HTTPS to example.com (port 443), plain HTTP (port 80)
#     ".example.com",        # the same for example.com and all its subdomains
#     "minio.example:9000",  # that host on that port only, HTTPS or plain HTTP
#   ]
#
# Sourced by run.sh. Provides egress_init, egress_write_conf, egress_start
# and EGRESS_SQUID_CONF, and egress_host_ok for lib/mcp.sh and
# lib/forward.sh. Needs lib/paths.sh and lib/internal.sh.

EGRESS_DIRS=("$USER_EGRESS_DIR" "$SCRIPT_DIR/egress.d")
EGRESS_DEFAULT="anthropic openai pypi go"

# Enabled groups, read and checked. Run after agent_select and after
# mcp_check_secrets, to check the groups early, and again after
# mcp_start_all, which can drop modules: both collect the modules' hosts
# (MCP_EGRESS_ALL). The Go binary reads the groups and checks the hosts
# (agentbox internal egress-hosts, internal/egress). An error stops the
# start.
# Result: EGRESS_HOSTS, one "host[:port]" each, in lower case.
egress_init() {
  EGRESS_HOSTS=()
  internal_records 1 egress_host egress-hosts "$SCRIPT_DIR/lib/toml-schema" "$AB_HOME_DIR" "${EGRESS_DIRS[@]}" \
    "${AB_EGRESS-$EGRESS_DEFAULT}" "$AGENT" "${AGENT_EGRESS[*]-}" ${MCP_EGRESS_ALL[@]+"${MCP_EGRESS_ALL[@]}"} || exit 2
}

# The handler of egress_init for one record: a host.
egress_host() { EGRESS_HOSTS+=("$1"); }

# Checks a host of AB_FORWARD (lib/forward.sh). The Go binary has the same
# rule for the hosts of the groups and of the modules (internal/egress).
egress_check_host() {  # <host[:port]> <where, for the error>
  if ! egress_host_ok "$1"; then
    echo "error: $2: '$1' is not a host name, .domain or host:port" >&2
    exit 2
  fi
}

# 0 if <host> is a host name, .domain or host:port. The manifest unit
# (lib/mcp.sh) uses it too, so a bad host leaves out one module only.
egress_host_ok() {  # <host[:port]>
  local label='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
  [[ "${1,,}" =~ ^\.?($label\.)*$label(:([1-9][0-9]{0,4}))?$ ]] && (( 10#${BASH_REMATCH[5]:-1} <= 65535 ))
}

# Writes the generated squid include into <cache>/agentbox (agentbox
# internal egress-conf, internal/egress): plain hosts join squid.conf's
# "allowed" list (port 443 for HTTPS); a host:port gets a rule of its own,
# for that port only.
egress_write_conf() {
  EGRESS_SQUID_CONF="${XDG_CACHE_HOME:-$HOME/.cache}/agentbox/squid-allow.conf"
  internal_run egress-conf "$EGRESS_SQUID_CONF" ${EGRESS_HOSTS[@]+"${EGRESS_HOSTS[@]}"} || exit 1
}

# Egress proxy. When squid.conf or the generated hosts change, start_sidecar
# recreates squid; open sessions lose egress for a moment.
egress_start() {
  local conf
  conf="$(sidecar_copy ab-egress "$SCRIPT_DIR/squid.conf")"
  # An ab-egress from before agentbox built its own squid: its image goes.
  if [[ "$(podman inspect -f '{{.ImageName}}' ab-egress 2>/dev/null)" == "$IMG_SQUID_OLD" ]]; then
    image_drop "$IMG_SQUID_OLD"
  fi
  start_sidecar ab-egress \
    --network ab-internal --network ab-egress \
    -v "$conf:/etc/squid/squid.conf:ro,Z" \
    -v "$EGRESS_SQUID_CONF:/etc/squid/agentbox-allow.conf:ro,Z" \
    "$IMG_SQUID"
}
