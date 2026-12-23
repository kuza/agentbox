package manifest

import (
	"maps"
	"slices"
	"strconv"
	"strings"
)

// RecordFields is the number of fields of each record of Records.
const RecordFields = 5

// Records gives the records of the Module for bash: mcp_load (lib/mcp.sh)
// reads them into its MCP_* variables. Each record has RecordFields
// fields: the type and four values. An unused value is empty.
//
// With a nil view, the records give the declared view only (mcp_load
// --declared). With a view, they also give the values of the Settings,
// the servers, the egress hosts and the Secrets from for_each.
//
// The records, in this order:
//
//	module          <1 for an mcp.sh> <the format, or 0 when Load could not read it>
//	description     <text>
//	setting         <full name> <short name> <1 if required> <1 if a list>
//	setting-help    <full name> <help>
//	secret          <name in the Manifest> <Podman name>
//	secrets         <Podman name>: a Secret that must exist before the start
//	for-each-secret <Podman name>
//	secret-help     <Podman name> <help>
//	decl-secret     <Podman name>: a Secret with for_each is a template
//	own-secret      <Podman name>
//	caller-secret   <Podman name>
//	image           <name> <reference>: with a view, after the image pins
//	decl-server     <full name> <URL> <1 for caller> <full name of the for_each Setting>
//	decl-egress     <host> <full names of the Settings> <warnings>
//	value           <full name> <value>
//	items           <full name> <the items, with a space between them>
//	field           <full name>.<field> <value>
//	server          <name> <URL> <caller or -> <description>
//	egress          <host>
//	failed          <full name> <code>: a Setting problem
//	status          <0, 1 or 2> <message>
//
// At status 2, the records before status can give only a part of the
// Module, as mcp_load does.
func (m *Module) Records(v *View) [][]string {
	var recs [][]string
	add := func(fields ...string) {
		for len(fields) < RecordFields {
			fields = append(fields, "")
		}
		recs = append(recs, fields)
	}
	add("module", flag(m.hasCode), strconv.Itoa(m.format))
	add("description", m.description)
	for _, k := range m.settings {
		short := ""
		if m.gitRule {
			short = m.short[k]
		}
		add("setting", k, short, flag(m.required[k]), flag(m.list[k]))
		if h := m.help[k]; h != "" {
			add("setting-help", k, h)
		}
	}
	names, secrets, help, images := m.secret, m.secrets, m.secretHelp, m.images
	// A View after a Load problem has no Secrets and no images. The images of
	// another View have the image pins.
	if v != nil && v.SecretNames != nil {
		names, secrets, help = v.SecretNames, v.Secrets, v.SecretHelp
		images = v.Images
	}
	for _, k := range slices.Sorted(maps.Keys(names)) {
		add("secret", k, names[k])
	}
	for _, s := range secrets {
		add("secrets", s)
	}
	if v != nil {
		for _, s := range v.ForEachSecrets {
			add("for-each-secret", s)
		}
	}
	for _, k := range slices.Sorted(maps.Keys(help)) {
		add("secret-help", k, help[k])
	}
	for _, s := range m.declared.Secrets {
		add("decl-secret", s)
	}
	for _, s := range m.ownSecrets {
		add("own-secret", s)
	}
	if m.callerSecret != "" {
		add("caller-secret", m.callerSecret)
	}
	for _, img := range images {
		add("image", img.Name, img.Ref)
	}
	for _, s := range m.declared.Servers {
		add("decl-server", s.Name, s.URL, flag(s.Caller), s.ForEach)
	}
	for _, e := range m.declared.Egress {
		add("decl-egress", e.Host, strings.Join(e.From, " "), strings.Join(e.Warnings, " "))
	}
	if v == nil {
		status, message := 0, ""
		if len(m.problems) > 0 {
			status, message = 2, m.problems[0].Text
		}
		add("status", strconv.Itoa(status), message)
		return recs
	}
	for _, s := range v.Settings {
		add("value", s.Key, s.Value)
		if s.List {
			add("items", s.Key, strings.Join(s.Items, " "))
		}
		for _, f := range slices.Sorted(maps.Keys(s.Fields)) {
			add("field", s.Key+"."+f, s.Fields[f])
		}
	}
	for _, s := range v.Servers {
		auth := "-"
		if s.Caller {
			auth = "caller"
		}
		add("server", s.Name, s.URL, auth, s.Description)
	}
	for _, h := range v.Egress {
		add("egress", h)
	}
	for _, p := range v.Problems {
		if p.Kind == Setting {
			add("failed", p.Key, p.Code)
		}
	}
	add("status", strconv.Itoa(v.Status()), v.Message())
	return recs
}

func flag(b bool) string {
	if b {
		return "1"
	}
	return ""
}

// Secrets gives the Podman names of the Secrets with no for_each, in the
// order of the Manifest. module.index has them.
func (m *Module) Secrets() []string { return slices.Clone(m.secrets) }
