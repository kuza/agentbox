package manifest

import (
	"path"
	"strings"
)

// The short names that a Module with git rules cannot have, as globs
// (MCP_RESERVED_SHORT, lib/mcp.sh). The list does not grow after v0.4.0.
var reservedShort = []string{
	"AB_*", "MCP_*", "GITMOD_*", "BASH*", "GIT_*", "LD_*", "XDG_*", "LC_*",
	"HOME", "PATH", "IFS", "PWD", "OLDPWD", "SHELL", "USER", "LOGNAME", "TERM", "TZ", "LANG", "TMPDIR",
	"CDPATH", "CHILD_MAX", "COLUMNS", "COMPREPLY", "COMP_*", "COPROC", "DIRSTACK", "EMACS", "ENV", "EPOCHREALTIME", "EPOCHSECONDS", "EUID",
	"EXECIGNORE", "FCEDIT", "FIGNORE", "FUNCNAME", "FUNCNEST", "GLOBIGNORE", "GLOBSORT", "GROUPS", "HISTCMD", "HISTCONTROL", "HISTFILE",
	"HISTFILESIZE", "HISTIGNORE", "HISTSIZE", "HISTTIMEFORMAT", "HOSTFILE", "HOSTNAME", "HOSTTYPE", "IGNOREEOF", "INPUTRC",
	"INSIDE_EMACS", "LINENO", "LINES", "MACHTYPE", "MAIL", "MAILCHECK", "MAILPATH", "MAPFILE", "OPTARG", "OPTERR", "OPTIND", "OSTYPE",
	"PIPESTATUS", "POSIXLY_CORRECT", "PPID", "PROMPT_COMMAND", "PROMPT_DIRTRIM", "PS0", "PS1", "PS2", "PS3", "PS4", "RANDOM", "READLINE_*",
	"REPLY", "SECONDS", "SHELLOPTS", "SHLVL", "SRANDOM", "TIMEFORMAT", "TMOUT", "UID",
	"TEXTDOMAIN", "TEXTDOMAINDIR", "COPROC_*",
}

// The names that a Setting of a Module cannot have, as globs
// (RESERVED_NAMES, lib/config.sh). A Setting becomes a shell variable in
// bash. The test TestReservedListsAreTheListsOfBash compares this list
// with lib/config.sh.
var reservedNames = []string{
	"AB_*", "MCP_*", "GITMOD_*", "BASH*", "GIT_*", "LD_*", "XDG_*", "LC_*", "HOME", "PATH", "IFS", "PWD",
	"OLDPWD", "SHELL", "USER", "LOGNAME", "TERM", "TZ", "LANG", "TMPDIR", "CDPATH", "CHILD_MAX", "COLUMNS",
	"COMPREPLY", "COMP_*", "COPROC", "DIRSTACK", "EMACS", "ENV", "EPOCHREALTIME", "EPOCHSECONDS", "EUID",
	"EXECIGNORE", "FCEDIT", "FIGNORE", "FUNCNAME", "FUNCNEST", "GLOBIGNORE", "GLOBSORT", "GROUPS", "HISTCMD",
	"HISTCONTROL", "HISTFILE", "HISTFILESIZE", "HISTIGNORE", "HISTSIZE", "HISTTIMEFORMAT", "HOSTFILE",
	"HOSTNAME", "HOSTTYPE", "IGNOREEOF", "INPUTRC", "INSIDE_EMACS", "LINENO", "LINES", "MACHTYPE", "MAIL",
	"MAILCHECK", "MAILPATH", "MAPFILE", "OPTARG", "OPTERR", "OPTIND", "OSTYPE", "PIPESTATUS", "POSIXLY_CORRECT",
	"PPID", "PROMPT_COMMAND", "PROMPT_DIRTRIM", "PS0", "PS1", "PS2", "PS3", "PS4", "RANDOM", "READLINE_*",
	"REPLY", "SECONDS", "SHELLOPTS", "SHLVL", "SRANDOM", "TIMEFORMAT", "TMOUT", "UID", "TEXTDOMAIN",
	"TEXTDOMAINDIR", "COPROC_*", "AGENT_*", "AGENTBOX_*", "CONFIG_*", "CONVERT_*", "EGRESS_*", "ENVIRONMENT_*",
	"FORWARD_*", "FWD_*", "GRAPHIFY_*", "HOST_*", "IMG_*", "OLD_*", "PI_*", "RELEASE_*", "SECRET_*",
	"SERVICE_*", "SETUP_*", "SKILLS_*", "TOML_*", "TRIVY_*", "USER_*", "AGENT", "AGENTBOX_IMAGE_ID",
	"BUILD_ARGS", "CLAUDE_CODE_DISABLE_ARTIFACT", "COMPLETION_LINK", "ENABLE_CLAUDEAI_MCP_SERVERS",
	"ENV_FILE_ARGS", "HTTPS_PROXY", "HTTP_PROXY", "IMAGE", "INSTALL_DIR", "LESSHISTFILE", "LESSKEY",
	"LESSKEY_SYSTEM", "LESSKEYIN", "LESSKEYIN_SYSTEM", "LESSSECURE", "NO_PROXY", "REPO", "RESERVED_NAMES",
	"RETIRED_IMAGES", "RUNNING_VERSION", "SCRIPT_DIR", "SESSION_LOG_LINES", "SETTING_AT", "SIDECARS_WANTED",
	"SKILL", "SOURCE", "SOURCE_FILE", "SSH_ASKPASS_REQUIRE", "STAMP", "STATUSLINE", "TERM_RESET", "TZ_ENV",
	"UNINSTALL_CONFIG", "UPDATE_EVERY", "USERNS", "UV_PROJECT_ENVIRONMENT", "VERSION_RE", "WITH_TRIVY",
	"WORK_DIR",
}

// Reserved is true when key, a full name of a Setting of m, is reserved
// (setting_name_reserved, lib/config.sh). A glob of the reserved names
// matches it. A Module with git rules can use the names with its own
// prefix. Each other GITMOD_ name stays reserved. The caller of View
// leaves out the values of reserved names.
func (m *Module) Reserved(key string) bool {
	if pre := GitPrefix(m.name); m.gitRule && strings.HasPrefix(key, pre) && len(key) > len(pre) {
		return false
	}
	for _, glob := range reservedNames {
		if ok, _ := path.Match(glob, key); ok {
			return true
		}
	}
	return false
}
