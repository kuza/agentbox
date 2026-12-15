module github.com/kuza/agentbox

go 1.26

// The pinned Go of the builds. CI (actions/setup-go) reads this line. The
// release build must use the same Go.
toolchain go1.26.12
