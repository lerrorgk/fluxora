package main

import (
	"encoding/json"
	"strings"
	"time"
)

// ── Profile Deep Subcommands ────────────────────────────────────────────────

func planProfileEdit(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(
		args,
		map[string]bool{
			"profile":             true,
			"target":              true,
			"label":               true,
			"url":                 true,
			"portal-url":          true,
			"portal-label":        true,
			"auto-update":         true,
			"auto-update-minutes": true,
			"script":              true,
			"use-script-override": true,
			"join-aggregate":      true,
			"aggregate-alias":     true,
			"group-switch":        true,
			"age-key":             true,
			"age-key-file":        true,
		},
		map[string]bool{
			"replace-group-switches": true,
		},
	)
	if err != nil {
		return nil, err
	}
	params := map[string]interface{}{}
	if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile"), firstPositional(p.Positional)); t != "" {
		params["target"] = t
	}
	for flagName, jsonKey := range map[string]string{
		"label":           "label",
		"url":             "url",
		"portal-url":      "portalUrl",
		"portal-label":    "portalLabel",
		"script":          "scriptId",
		"aggregate-alias": "aggregateAlias",
	} {
		if p.hasFlag(flagName) {
			params[jsonKey] = p.stringVal(flagName)
		}
	}
	if p.hasFlag("age-key") && p.hasFlag("age-key-file") {
		return nil, usageErr("specify at most one of --age-key or --age-key-file")
	}
	if p.hasFlag("age-key-file") {
		key, ok, err := readSecretInput("", p.stringVal("age-key-file"), false, "age-key")
		if err != nil {
			return nil, err
		}
		if ok {
			params["ageSecretKey"] = key
		}
	} else if p.hasFlag("age-key") {
		// Allow empty --age-key="" to clear an existing key.
		params["ageSecretKey"] = p.stringVal("age-key")
	}
	for flagName, jsonKey := range map[string]string{
		"auto-update":         "autoUpdate",
		"use-script-override": "useScriptOverride",
		"join-aggregate":      "joinAggregate",
	} {
		if b, ok, err := p.boolVal(flagName); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params[jsonKey] = b
		}
	}
	if n, ok, err := p.intVal("auto-update-minutes"); err != nil {
		return nil, usageErr("%v", err)
	} else if ok {
		params["autoUpdateMinutes"] = n
	}
	if switches := p.allStrings("group-switch"); len(switches) > 0 {
		m := map[string]interface{}{}
		for _, item := range switches {
			idx := strings.IndexByte(item, '=')
			if idx <= 0 {
				return nil, usageErr("invalid --group-switch %q (expected <group>=true|false)", item)
			}
			k := strings.TrimSpace(item[:idx])
			b, err := parseBoolStrict(item[idx+1:])
			if err != nil {
				return nil, usageErr("invalid boolean in --group-switch %q: %v", item, err)
			}
			m[k] = b
		}
		params["groupSwitches"] = m
		if p.Bools["replace-group-switches"] {
			params["replaceGroupSwitches"] = true
		}
	}
	return &commandPlan{
		Method:         "profile.edit",
		Params:         params,
		DefaultTimeout: 45 * time.Second,
	}, nil
}

func planProfileExport(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(
		args,
		map[string]bool{
			"profile": true,
			"target":  true,
			"name":    true,
			"query":   true,
			"type":    true,
			"out":     true,
		},
		nil,
	)
	if err != nil {
		return nil, err
	}
	params := map[string]interface{}{}
	if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile"), firstPositional(p.Positional)); t != "" {
		params["target"] = t
	}
	if v := p.stringVal("name"); v != "" {
		params["name"] = v
	}
	if v := p.stringVal("query"); v != "" {
		params["query"] = v
	}
	if v := p.stringVal("type"); v != "" {
		params["type"] = v
	}
	plan := &commandPlan{Method: "profile.export", Params: params}
	if out := p.stringVal("out"); out != "" {
		plan.OutFile = out
	}
	return plan, nil
}

func planProfileAge(args []string) (*commandPlan, error) {
	if len(args) == 0 {
		return nil, usageErr("usage: fluxora-cli profile age <keygen | pubkey>")
	}
	switch strings.ToLower(args[0]) {
	case "keygen", "generate":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{
			Method: "profile.age",
			Params: map[string]interface{}{"action": "keygen"},
		}, nil
	case "pubkey", "public":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"secret-key": true, "secret-key-file": true},
			map[string]bool{"secret-key-stdin": true},
		)
		if err != nil {
			return nil, err
		}
		inline := firstNonEmpty(p.stringVal("secret-key"), firstPositional(p.Positional))
		secret, ok, err := readSecretInput(inline, p.stringVal("secret-key-file"), p.Bools["secret-key-stdin"], "secret-key")
		if err != nil {
			return nil, err
		}
		if !ok {
			return nil, usageErr("usage: fluxora-cli profile age pubkey (<secret-key> | --secret-key-file F | --secret-key-stdin)")
		}
		return &commandPlan{
			Method: "profile.age",
			Params: map[string]interface{}{"action": "pubkey", "secretKey": secret},
		}, nil
	default:
		return nil, usageErr("unknown profile age subcommand %q (expected keygen, pubkey)", args[0])
	}
}

func planProfileYaml(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "get" || strings.HasPrefix(args[0], "-") {
		sub := args
		if len(sub) > 0 && strings.ToLower(sub[0]) == "get" {
			sub = sub[1:]
		}
		p, err := parseSubArgs(
			sub,
			map[string]bool{"profile": true, "target": true, "out": true, "server-out": true},
			map[string]bool{"effective": true, "preview": true},
		)
		if err != nil {
			return nil, err
		}
		if p.Bools["effective"] && p.Bools["preview"] {
			return nil, usageErr("cannot specify both --effective and --preview")
		}
		if p.hasFlag("out") && p.hasFlag("server-out") {
			return nil, usageErr("cannot specify both --out and --server-out")
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile"), firstPositional(p.Positional)); t != "" {
			params["target"] = t
		}
		if p.Bools["effective"] {
			params["effective"] = true
		}
		if p.Bools["preview"] {
			params["preview"] = true
		}
		plan := &commandPlan{Method: "profile.yaml.get", Params: params}
		if so := p.stringVal("server-out"); so != "" {
			abs, err := resolveAbsPath(so)
			if err != nil {
				return nil, err
			}
			params["outFile"] = abs
		} else if o := p.stringVal("out"); o != "" {
			// Write locally from the CLI process using the caller's cwd without needing --allow-unsafe.
			plan.OutFile = o
		}
		return plan, nil
	}
	if strings.ToLower(args[0]) == "set" {
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"profile": true, "target": true, "file": true, "content": true},
			nil,
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile"), firstPositional(p.Positional)); t != "" {
			params["target"] = t
		}
		if f := p.stringVal("file"); f != "" {
			abs, err := resolveAbsPath(f)
			if err != nil {
				return nil, err
			}
			params["file"] = abs
		}
		if c := p.stringVal("content"); c != "" {
			params["content"] = c
		}
		if params["file"] == nil && params["content"] == nil {
			return nil, usageErr("usage: fluxora-cli profile yaml set [target] (--file <path> | --content <yaml>) --allow-unsafe")
		}
		return &commandPlan{
			Method:         "profile.yaml.set",
			Params:         params,
			DefaultTimeout: 60 * time.Second,
		}, nil
	}
	return nil, usageErr("usage: fluxora-cli profile yaml <get|set> ...")
}

func planProfileNodes(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" || strings.HasPrefix(args[0], "-") {
		sub := args
		if len(sub) > 0 && strings.ToLower(sub[0]) == "list" {
			sub = sub[1:]
		}
		p, err := parseSubArgs(
			sub,
			map[string]bool{"profile": true, "target": true, "query": true, "type": true, "limit": true},
			map[string]bool{"verbose": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile"), firstPositional(p.Positional)); t != "" {
			params["target"] = t
		}
		if q := p.stringVal("query"); q != "" {
			params["query"] = q
		}
		if tp := p.stringVal("type"); tp != "" {
			params["type"] = tp
		}
		if n, ok, err := p.intVal("limit"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["limit"] = n
		}
		if p.Bools["verbose"] {
			params["verbose"] = true
		}
		return &commandPlan{Method: "profile.nodes.list", Params: params}, nil
	}

	switch strings.ToLower(args[0]) {
	case "add", "import":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"profile": true, "target": true, "file": true, "link": true},
			nil,
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile")); t != "" {
			params["target"] = t
		}
		if f := p.stringVal("file"); f != "" {
			abs, err := resolveAbsPath(f)
			if err != nil {
				return nil, err
			}
			params["file"] = abs
		} else {
			links := append([]string{}, p.allStrings("link")...)
			links = append(links, p.Positional...)
			if len(links) == 0 {
				return nil, usageErr("usage: fluxora-cli profile nodes add [--profile P] (--file <path> | --link <uri>... | <uri>...)")
			}
			params["links"] = links
		}
		return &commandPlan{
			Method:         "profile.nodes.add",
			Params:         params,
			DefaultTimeout: 60 * time.Second,
		}, nil
	case "remove", "rm", "delete":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"profile": true, "target": true, "name": true},
			nil,
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile")); t != "" {
			params["target"] = t
		}
		names := append([]string{}, p.allStrings("name")...)
		names = append(names, p.Positional...)
		if len(names) == 0 {
			return nil, usageErr("usage: fluxora-cli profile nodes remove [--profile P] <nodeName>...")
		}
		params["names"] = names
		return &commandPlan{
			Method:         "profile.nodes.remove",
			Params:         params,
			DefaultTimeout: 60 * time.Second,
		}, nil
	case "override":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{
				"profile": true,
				"target":  true,
				"node":    true,
				"set":     true,
				"fields":  true,
				"rename":  true,
			},
			map[string]bool{"clear": true, "replace": true},
		)
		if err != nil {
			return nil, err
		}
		node := firstNonEmpty(p.stringVal("node"), firstPositional(p.Positional))
		if node == "" {
			return nil, usageErr("usage: fluxora-cli profile nodes override --node <name> [--profile P] [--set k=v]... [--fields <json>] [--rename <new>] [--clear]")
		}
		params := map[string]interface{}{"node": node}
		if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile")); t != "" {
			params["target"] = t
		}
		if p.Bools["clear"] {
			params["clear"] = true
		}
		if p.Bools["replace"] {
			params["replace"] = true
		}
		if p.hasFlag("rename") {
			params["rename"] = p.stringVal("rename")
		}
		fields := map[string]interface{}{}
		if rawFields := p.stringVal("fields"); rawFields != "" {
			if err := json.Unmarshal([]byte(rawFields), &fields); err != nil {
				return nil, usageErr("invalid --fields JSON: %v", err)
			}
			if fields == nil {
				return nil, usageErr("--fields expects a JSON object")
			}
		}
		for _, kv := range p.allStrings("set") {
			idx := strings.IndexByte(kv, '=')
			if idx <= 0 {
				return nil, usageErr("invalid --set %q (expected key=value)", kv)
			}
			fields[strings.TrimSpace(kv[:idx])] = parseSmartValue(kv[idx+1:])
		}
		if len(fields) > 0 || p.hasFlag("fields") {
			params["fields"] = fields
		}
		return &commandPlan{
			Method:         "profile.nodes.override",
			Params:         params,
			DefaultTimeout: 45 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown profile nodes subcommand %q (expected list, add, remove, override)", args[0])
	}
}

func planProfileChain(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "get" || strings.HasPrefix(args[0], "-") {
		sub := args
		if len(sub) > 0 && strings.ToLower(sub[0]) == "get" {
			sub = sub[1:]
		}
		p, err := parseSubArgs(sub, map[string]bool{"profile": true, "target": true}, nil)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile"), firstPositional(p.Positional)); t != "" {
			params["target"] = t
		}
		return &commandPlan{Method: "profile.chain.get", Params: params}, nil
	}
	if strings.ToLower(args[0]) == "set" {
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{
				"profile": true,
				"target":  true,
				"enable":  true,
				"pre":     true,
				"landing": true,
			},
			map[string]bool{"clear-pre": true, "clear-landing": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), p.stringVal("profile"), firstPositional(p.Positional)); t != "" {
			params["target"] = t
		}
		if b, ok, err := p.boolVal("enable"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["enable"] = b
		}
		if p.hasFlag("pre") {
			params["preProxy"] = p.stringVal("pre")
		}
		if p.hasFlag("landing") {
			params["landingProxy"] = p.stringVal("landing")
		}
		if p.Bools["clear-pre"] {
			params["clearPreProxy"] = true
		}
		if p.Bools["clear-landing"] {
			params["clearLandingProxy"] = true
		}
		return &commandPlan{
			Method:         "profile.chain.set",
			Params:         params,
			DefaultTimeout: 45 * time.Second,
		}, nil
	}
	return nil, usageErr("usage: fluxora-cli profile chain <get|set> ...")
}

// ── Multi-Subscription Aggregate ────────────────────────────────────────────

func planAggregate(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "status" || strings.ToLower(args[0]) == "list" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "aggregate.status"}, nil
	}
	aggValueFlags := map[string]bool{
		"name":                 true,
		"member":               true,
		"add-member":           true,
		"remove-member":        true,
		"mode":                 true,
		"script-timing":        true,
		"merge-nodes":          true,
		"merge-groups":         true,
		"merge-rules":          true,
		"merge-rule-providers": true,
		"merge-member-scripts": true,
		"apply-node-overrides": true,
	}
	switch strings.ToLower(args[0]) {
	case "report":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "aggregate.report"}, nil
	case "create", "add":
		p, err := parseSubArgs(args[1:], aggValueFlags, map[string]bool{"use": true})
		if err != nil {
			return nil, err
		}
		name := firstNonEmpty(p.stringVal("name"), firstPositional(p.Positional))
		if name == "" {
			return nil, usageErr("usage: fluxora-cli aggregate create --name <name> [--member <id|label>]... [--mode nodePool|full|custom] [--use]")
		}
		params := map[string]interface{}{"name": name}
		if members := p.allStrings("member"); len(members) > 0 {
			params["members"] = members
		}
		if p.Bools["use"] {
			params["use"] = true
		}
		if err := applyAggregateOptions(p, params); err != nil {
			return nil, err
		}
		return &commandPlan{
			Method:         "aggregate.create",
			Params:         params,
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "update", "edit", "set":
		p, err := parseSubArgs(args[1:], aggValueFlags, nil)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstPositional(p.Positional); t != "" {
			params["target"] = t
		}
		if p.hasFlag("name") {
			params["name"] = p.stringVal("name")
		}
		if members := p.allStrings("member"); len(members) > 0 {
			params["members"] = members
		}
		if addM := p.allStrings("add-member"); len(addM) > 0 {
			params["addMembers"] = addM
		}
		if rmM := p.allStrings("remove-member"); len(rmM) > 0 {
			params["removeMembers"] = rmM
		}
		if err := applyAggregateOptions(p, params); err != nil {
			return nil, err
		}
		return &commandPlan{
			Method:         "aggregate.update",
			Params:         params,
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "use", "select":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli aggregate use <id|name|none>")
		}
		return &commandPlan{
			Method:         "aggregate.use",
			Params:         map[string]interface{}{"target": pos[0]},
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "delete", "remove", "rm":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli aggregate delete <id|name>")
		}
		return &commandPlan{
			Method:         "aggregate.delete",
			Params:         map[string]interface{}{"target": pos[0]},
			DefaultTimeout: 45 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown aggregate subcommand %q (expected status, report, create, update, use, delete)", args[0])
	}
}

func applyAggregateOptions(p *parsedSubArgs, params map[string]interface{}) error {
	if p.hasFlag("mode") {
		params["mode"] = p.stringVal("mode")
	}
	if p.hasFlag("script-timing") {
		params["scriptTiming"] = p.stringVal("script-timing")
	}
	for flagName, jsonKey := range map[string]string{
		"merge-nodes":          "mergeNodes",
		"merge-groups":         "mergeGroups",
		"merge-rules":          "mergeRules",
		"merge-rule-providers": "mergeRuleProviders",
		"merge-member-scripts": "mergeMemberScripts",
		"apply-node-overrides": "applyNodeOverrides",
	} {
		if b, ok, err := p.boolVal(flagName); err != nil {
			return usageErr("%v", err)
		} else if ok {
			params[jsonKey] = b
		}
	}
	return nil
}

// ── External Providers & Geo Databases ──────────────────────────────────────

func planProvider(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" || strings.HasPrefix(args[0], "-") {
		sub := args
		if len(sub) > 0 && strings.ToLower(sub[0]) == "list" {
			sub = sub[1:]
		}
		p, err := parseSubArgs(sub, map[string]bool{"type": true}, nil)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if tp := p.stringVal("type"); tp != "" {
			params["type"] = tp
		}
		return &commandPlan{Method: "provider.list", Params: params}, nil
	}
	switch strings.ToLower(args[0]) {
	case "update", "refresh":
		p, err := parseSubArgs(args[1:], map[string]bool{"name": true}, map[string]bool{"all": true})
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if p.Bools["all"] {
			params["all"] = true
		} else {
			name := firstNonEmpty(p.stringVal("name"), firstPositional(p.Positional))
			if name == "" {
				return nil, usageErr("usage: fluxora-cli provider update (<name> | --all)")
			}
			params["name"] = name
		}
		return &commandPlan{
			Method:         "provider.update",
			Params:         params,
			DefaultTimeout: 90 * time.Second,
		}, nil
	case "sideload":
		p, err := parseSubArgs(args[1:], map[string]bool{"name": true, "file": true}, nil)
		if err != nil {
			return nil, err
		}
		name := firstNonEmpty(p.stringVal("name"), firstPositional(p.Positional))
		file := p.stringVal("file")
		if name == "" || file == "" {
			return nil, usageErr("usage: fluxora-cli provider sideload <name> --file <path> --allow-unsafe")
		}
		abs, err := resolveAbsPath(file)
		if err != nil {
			return nil, err
		}
		return &commandPlan{
			Method:         "provider.sideload",
			Params:         map[string]interface{}{"name": name, "file": abs},
			DefaultTimeout: 60 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown provider subcommand %q (expected list, update, sideload)", args[0])
	}
}

func planGeo(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "geo.list"}, nil
	}
	if strings.ToLower(args[0]) == "update" || strings.ToLower(args[0]) == "sync" {
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		target := "all"
		if len(pos) > 0 {
			target = pos[0]
		}
		return &commandPlan{
			Method:         "geo.update",
			Params:         map[string]interface{}{"target": target},
			DefaultTimeout: 120 * time.Second,
		}, nil
	}
	return nil, usageErr("usage: fluxora-cli geo <list | update [geosite|mmdb|asn|all]>")
}

// ── Tunnels ─────────────────────────────────────────────────────────────────

func planTunnel(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "tunnel.list"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "add":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"network": true, "address": true, "target": true, "proxy": true, "spec": true},
			map[string]bool{"override": true, "no-override": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{
			"enableOverride": p.Bools["override"] && !p.Bools["no-override"],
		}
		spec := firstNonEmpty(p.stringVal("spec"), firstPositional(p.Positional))
		if spec != "" {
			params["spec"] = spec
		} else {
			if n := p.stringVal("network"); n != "" {
				params["network"] = n
			}
			addr := p.stringVal("address")
			tgt := p.stringVal("target")
			if addr == "" || tgt == "" {
				return nil, usageErr("usage: fluxora-cli tunnel add (<spec> | --address <a:p> --target <t:p> [--network tcp/udp] [--proxy P]) [--override]")
			}
			params["address"] = addr
			params["target"] = tgt
			if pr := p.stringVal("proxy"); pr != "" {
				params["proxyName"] = pr
			}
		}
		return &commandPlan{
			Method:         "tunnel.add",
			Params:         params,
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "remove", "rm", "delete":
		p, err := parseSubArgs(args[1:], map[string]bool{"id": true, "index": true}, map[string]bool{"all": true})
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if p.Bools["all"] {
			params["all"] = true
		} else if idx, ok, err := p.intVal("index"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["index"] = idx
		} else {
			id := firstNonEmpty(p.stringVal("id"), firstPositional(p.Positional))
			if id == "" {
				return nil, usageErr("usage: fluxora-cli tunnel remove (--id ID | --index N | --all)")
			}
			params["id"] = id
		}
		return &commandPlan{
			Method:         "tunnel.remove",
			Params:         params,
			DefaultTimeout: 45 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown tunnel subcommand %q (expected list, add, remove)", args[0])
	}
}

// ── Observability & Diagnostics ─────────────────────────────────────────────

func planRequests(args []string) (*commandPlan, error) {
	if len(args) > 0 && strings.ToLower(args[0]) == "clear" {
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "requests.clear"}, nil
	}
	sub := args
	if len(sub) > 0 && strings.ToLower(sub[0]) == "list" {
		sub = sub[1:]
	}
	p, err := parseSubArgs(
		sub,
		map[string]bool{"limit": true, "host": true, "process": true, "rule": true, "interval": true},
		map[string]bool{"follow": true, "f": true},
	)
	if err != nil {
		return nil, err
	}
	params := map[string]interface{}{}
	if n, ok, err := p.intVal("limit"); err != nil {
		return nil, usageErr("%v", err)
	} else if ok {
		params["limit"] = n
	}
	if v := p.stringVal("host"); v != "" {
		params["host"] = v
	}
	if v := p.stringVal("process"); v != "" {
		params["process"] = v
	}
	if v := p.stringVal("rule"); v != "" {
		params["rule"] = v
	}
	plan := &commandPlan{Method: "requests.list", Params: params}
	if p.Bools["follow"] || p.Bools["f"] {
		iv, err := parseFollowInterval(p.stringVal("interval"))
		if err != nil {
			return nil, err
		}
		plan.Follow = &followSpec{Mode: "requests", Interval: iv}
	}
	return plan, nil
}

func planTraffic(args []string) (*commandPlan, error) {
	if len(args) > 0 && (strings.ToLower(args[0]) == "reset" || strings.ToLower(args[0]) == "clear") {
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "traffic.reset"}, nil
	}
	sub := args
	if len(sub) > 0 && (strings.ToLower(sub[0]) == "get" || strings.ToLower(sub[0]) == "status") {
		sub = sub[1:]
	}
	p, err := parseSubArgs(sub, map[string]bool{"interval": true}, map[string]bool{"watch": true, "w": true})
	if err != nil {
		return nil, err
	}
	if len(p.Positional) > 0 {
		return nil, usageErr("usage: fluxora-cli traffic [get [--watch] [--interval 1s] | reset]")
	}
	plan := &commandPlan{Method: "traffic.get"}
	if p.Bools["watch"] || p.Bools["w"] {
		iv, err := parseFollowInterval(p.stringVal("interval"))
		if err != nil {
			return nil, err
		}
		plan.Follow = &followSpec{Mode: "traffic", Interval: iv}
	}
	return plan, nil
}

func planDiag(args []string) (*commandPlan, error) {
	if len(args) == 0 {
		return nil, usageErr("usage: fluxora-cli diag <speedtest|ip|unlock>")
	}
	switch strings.ToLower(args[0]) {
	case "speedtest", "speed":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"outbound": true, "timeout-sec": true},
			map[string]bool{"status": true, "no-wait": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if p.Bools["status"] {
			params["statusOnly"] = true
			return &commandPlan{Method: "diag.speedtest", Params: params}, nil
		}
		if o := p.stringVal("outbound"); o != "" {
			params["outbound"] = o
		}
		wait := !p.Bools["no-wait"]
		params["wait"] = wait
		timeout := 90 * time.Second
		if n, ok, err := p.intVal("timeout-sec"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["timeoutSec"] = n
			if wait && n > 0 {
				timeout = time.Duration(n+15) * time.Second
			}
		}
		if !wait {
			timeout = 0
		}
		return &commandPlan{
			Method:         "diag.speedtest",
			Params:         params,
			DefaultTimeout: timeout,
		}, nil
	case "ip":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"version": true, "family": true, "ip": true},
			map[string]bool{"reputation": true, "direct": true, "cached": true, "v4": true, "v6": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{
			"forceRefresh": !p.Bools["cached"],
		}
		if v := firstNonEmpty(p.stringVal("family"), p.stringVal("version")); v != "" {
			params["version"] = v
		} else if p.Bools["v4"] {
			params["version"] = "v4"
		} else if p.Bools["v6"] {
			params["version"] = "v6"
		}
		if ip := firstNonEmpty(p.stringVal("ip"), firstPositional(p.Positional)); ip != "" {
			params["ip"] = ip
		}
		if p.Bools["reputation"] {
			params["reputation"] = true
		}
		if p.Bools["direct"] {
			params["direct"] = true
		}
		return &commandPlan{
			Method:         "diag.ip",
			Params:         params,
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "unlock", "media":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"category": true, "platform": true},
			map[string]bool{"all": true, "list": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if p.Bools["list"] {
			params["listOnly"] = true
			return &commandPlan{Method: "diag.unlock", Params: params}, nil
		}
		if p.Bools["all"] {
			params["all"] = true
		}
		if c := p.stringVal("category"); c != "" {
			params["category"] = c
		}
		platforms := append([]string{}, p.allStrings("platform")...)
		platforms = append(platforms, p.Positional...)
		if len(platforms) > 0 {
			params["platforms"] = platforms
		}
		return &commandPlan{
			Method:         "diag.unlock",
			Params:         params,
			DefaultTimeout: 90 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown diag subcommand %q (expected speedtest, ip, unlock)", args[0])
	}
}

// ── Chain Tier 2 Subcommands ────────────────────────────────────────────────

func planChainLandingImport(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(
		args,
		map[string]bool{"file": true, "text": true, "dialer": true},
		nil,
	)
	if err != nil {
		return nil, err
	}
	params := map[string]interface{}{}
	if f := p.stringVal("file"); f != "" {
		abs, err := resolveAbsPath(f)
		if err != nil {
			return nil, err
		}
		params["file"] = abs
	} else {
		text := p.stringVal("text")
		if text == "" && len(p.Positional) > 0 {
			text = strings.Join(p.Positional, "\n")
		}
		if strings.TrimSpace(text) == "" {
			return nil, usageErr("usage: fluxora-cli chain landing import (--file <path> | --text <lines> | <lines>) [--dialer D]")
		}
		params["text"] = text
	}
	if d := p.stringVal("dialer"); d != "" {
		params["dialerProxy"] = d
	}
	return &commandPlan{
		Method:         "chain.landing.import",
		Params:         params,
		DefaultTimeout: 45 * time.Second,
	}, nil
}

func planChainLandingEdit(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(
		args,
		map[string]bool{
			"name":          true,
			"protocol":      true,
			"server":        true,
			"port":          true,
			"username":      true,
			"password":      true,
			"password-file": true,
			"cipher":        true,
			"tls":           true,
			"sni":           true,
			"udp":           true,
			"dialer":        true,
			"enable":        true,
		},
		map[string]bool{"password-stdin": true},
	)
	if err != nil {
		return nil, err
	}
	target := firstPositional(p.Positional)
	if target == "" {
		return nil, usageErr("usage: fluxora-cli chain landing edit <id|name> [--name N] [--server S] [--port P] [--username U] [--password P | --password-file F | --password-stdin] ...")
	}
	params := map[string]interface{}{"target": target}
	for flagName, jsonKey := range map[string]string{
		"name":     "name",
		"protocol": "protocol",
		"server":   "server",
		"username": "username",
		"cipher":   "cipher",
		"sni":      "sni",
		"dialer":   "dialerProxy",
	} {
		if p.hasFlag(flagName) {
			params[jsonKey] = p.stringVal(flagName)
		}
	}
	if p.hasFlag("password") && (p.hasFlag("password-file") || p.Bools["password-stdin"]) {
		return nil, usageErr("specify at most one of --password, --password-file, or --password-stdin")
	}
	if p.hasFlag("password-file") || p.Bools["password-stdin"] {
		pw, ok, err := readSecretInput("", p.stringVal("password-file"), p.Bools["password-stdin"], "password")
		if err != nil {
			return nil, err
		}
		if ok {
			params["password"] = pw
		}
	} else if p.hasFlag("password") {
		params["password"] = p.stringVal("password")
	}
	if n, ok, err := p.intVal("port"); err != nil {
		return nil, usageErr("%v", err)
	} else if ok {
		params["port"] = n
	}
	for flagName, jsonKey := range map[string]string{
		"tls":    "tls",
		"udp":    "udp",
		"enable": "enable",
	} {
		if b, ok, err := p.boolVal(flagName); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params[jsonKey] = b
		}
	}
	return &commandPlan{
		Method:         "chain.landing.edit",
		Params:         params,
		DefaultTimeout: 45 * time.Second,
	}, nil
}

func planChainLandingHealth(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(args, nil, map[string]bool{"all": true, "include-disabled": true})
	if err != nil {
		return nil, err
	}
	params := map[string]interface{}{}
	if p.Bools["include-disabled"] {
		params["includeDisabled"] = true
	}
	if !p.Bools["all"] {
		if t := firstPositional(p.Positional); t != "" {
			params["target"] = t
		}
	}
	return &commandPlan{
		Method:         "chain.landing.health",
		Params:         params,
		DefaultTimeout: 90 * time.Second,
	}, nil
}

func planChainLandingCheckResidential(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(
		args,
		map[string]bool{"target": true, "expected-ip": true, "timeout-ms": true},
		nil,
	)
	if err != nil {
		return nil, err
	}
	target := firstNonEmpty(p.stringVal("target"), firstPositional(p.Positional))
	if target == "" {
		return nil, usageErr("usage: fluxora-cli chain landing check-residential <id|name> [--expected-ip IP] [--timeout-ms N]")
	}
	params := map[string]interface{}{"target": target}
	if ip := p.stringVal("expected-ip"); ip != "" {
		params["expectedIp"] = ip
	}
	if ms, ok, err := p.intVal("timeout-ms"); err != nil {
		return nil, usageErr("%v", err)
	} else if ok {
		params["timeoutMs"] = ms
	}
	return &commandPlan{
		Method:         "chain.landing.checkResidential",
		Params:         params,
		DefaultTimeout: 45 * time.Second,
	}, nil
}

func planChainFallback(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "chain.fallback.list"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "add":
		p, err := parseSubArgs(args[1:], map[string]bool{"node": true, "role": true}, nil)
		if err != nil {
			return nil, err
		}
		node := firstNonEmpty(p.stringVal("node"), firstPositional(p.Positional))
		role := p.stringVal("role")
		if node == "" || role == "" {
			return nil, usageErr("usage: fluxora-cli chain fallback add <node> --role <entry|relay|exit>")
		}
		return &commandPlan{
			Method: "chain.fallback.add",
			Params: map[string]interface{}{"node": node, "role": role},
		}, nil
	case "remove", "rm", "delete":
		p, err := parseSubArgs(args[1:], map[string]bool{"node": true, "role": true}, nil)
		if err != nil {
			return nil, err
		}
		node := firstNonEmpty(p.stringVal("node"), firstPositional(p.Positional))
		role := p.stringVal("role")
		if node == "" || role == "" {
			return nil, usageErr("usage: fluxora-cli chain fallback remove <node> --role <entry|relay|exit>")
		}
		return &commandPlan{
			Method: "chain.fallback.remove",
			Params: map[string]interface{}{"node": node, "role": role},
		}, nil
	case "enable", "disable":
		p, err := parseSubArgs(args[1:], map[string]bool{"node": true, "role": true}, nil)
		if err != nil {
			return nil, err
		}
		node := firstNonEmpty(p.stringVal("node"), firstPositional(p.Positional))
		role := p.stringVal("role")
		if node == "" || role == "" {
			return nil, usageErr("usage: fluxora-cli chain fallback %s <node> --role <entry|relay|exit>", args[0])
		}
		return &commandPlan{
			Method: "chain.fallback.setEnabled",
			Params: map[string]interface{}{
				"node":    node,
				"role":    role,
				"enabled": strings.ToLower(args[0]) == "enable",
			},
		}, nil
	case "role", "move":
		p, err := parseSubArgs(args[1:], map[string]bool{"node": true, "from": true, "to": true}, nil)
		if err != nil {
			return nil, err
		}
		node := firstNonEmpty(p.stringVal("node"), firstPositional(p.Positional))
		fromRole := p.stringVal("from")
		toRole := p.stringVal("to")
		if node == "" || fromRole == "" || toRole == "" {
			return nil, usageErr("usage: fluxora-cli chain fallback role <node> --from <entry|relay|exit> --to <entry|relay|exit>")
		}
		return &commandPlan{
			Method: "chain.fallback.setRole",
			Params: map[string]interface{}{
				"node":     node,
				"fromRole": fromRole,
				"toRole":   toRole,
			},
		}, nil
	default:
		return nil, usageErr("unknown chain fallback subcommand %q (expected list, add, remove, enable, disable, role)", args[0])
	}
}

func planChainDiagnostic(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "export" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "chain.diagnostic.export"}, nil
	}
	return nil, usageErr("usage: fluxora-cli chain diagnostic export")
}

func planChainSupportPackage(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(args, map[string]bool{"section": true}, nil)
	if err != nil {
		return nil, err
	}
	params := map[string]interface{}{}
	if secs := p.allStrings("section"); len(secs) > 0 {
		params["sections"] = secs
	}
	return &commandPlan{
		Method:         "chain.supportPackage",
		Params:         params,
		DefaultTimeout: 60 * time.Second,
	}, nil
}

// ── WARP Tier 2 Subcommands ─────────────────────────────────────────────────

func planWarpScan(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(
		args,
		map[string]bool{"limit": true, "candidate": true},
		map[string]bool{"apply-best": true},
	)
	if err != nil {
		return nil, err
	}
	params := map[string]interface{}{}
	if n, ok, err := p.intVal("limit"); err != nil {
		return nil, usageErr("%v", err)
	} else if ok {
		params["limit"] = n
	}
	if p.Bools["apply-best"] {
		params["applyBest"] = true
	}
	if cands := p.allStrings("candidate"); len(cands) > 0 {
		params["candidates"] = cands
	}
	return &commandPlan{
		Method:         "warp.scan",
		Params:         params,
		DefaultTimeout: 90 * time.Second,
	}, nil
}

func planWarpNoise(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(
		args,
		map[string]bool{"count": true, "mode": true, "size": true, "delay": true},
		nil,
	)
	if err != nil {
		return nil, err
	}
	params := map[string]interface{}{}
	for _, k := range []string{"count", "mode", "size", "delay"} {
		if p.hasFlag(k) {
			params[k] = p.stringVal(k)
		}
	}
	if len(params) == 0 {
		return nil, usageErr("usage: fluxora-cli warp noise [--count C] [--mode M] [--size S] [--delay D]")
	}
	return &commandPlan{
		Method:         "warp.noise",
		Params:         params,
		DefaultTimeout: 45 * time.Second,
	}, nil
}

func planWarpReset(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(args, nil, map[string]bool{"keys-only": true})
	if err != nil {
		return nil, err
	}
	return &commandPlan{
		Method:         "warp.reset",
		Params:         map[string]interface{}{"regenKeysOnly": p.Bools["keys-only"]},
		DefaultTimeout: 45 * time.Second,
	}, nil
}

// ── Backup & WebDAV ─────────────────────────────────────────────────────────

func planBackup(args []string) (*commandPlan, error) {
	if len(args) == 0 {
		return nil, usageErr("usage: fluxora-cli backup <export|restore> ...")
	}
	switch strings.ToLower(args[0]) {
	case "export", "create":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"file": true, "password": true, "password-file": true},
			map[string]bool{"password-stdin": true},
		)
		if err != nil {
			return nil, err
		}
		file := firstNonEmpty(p.stringVal("file"), firstPositional(p.Positional))
		if file == "" {
			return nil, usageErr("usage: fluxora-cli backup export <file> [--password P | --password-file F | --password-stdin]")
		}
		abs, err := resolveAbsPath(file)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{"file": abs}
		if pw, ok, err := readSecretInput(p.stringVal("password"), p.stringVal("password-file"), p.Bools["password-stdin"], "password"); err != nil {
			return nil, err
		} else if ok {
			params["password"] = pw
		}
		return &commandPlan{
			Method:         "backup.export",
			Params:         params,
			DefaultTimeout: 60 * time.Second,
		}, nil
	case "restore", "import":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"file": true, "option": true, "password": true, "password-file": true},
			map[string]bool{"password-stdin": true},
		)
		if err != nil {
			return nil, err
		}
		file := firstNonEmpty(p.stringVal("file"), firstPositional(p.Positional))
		if file == "" {
			return nil, usageErr("usage: fluxora-cli backup restore <file> [--option all|onlyProfiles] [--password P | --password-file F | --password-stdin] --allow-unsafe")
		}
		abs, err := resolveAbsPath(file)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{"file": abs}
		if opt := p.stringVal("option"); opt != "" {
			params["option"] = opt
		}
		if pw, ok, err := readSecretInput(p.stringVal("password"), p.stringVal("password-file"), p.Bools["password-stdin"], "password"); err != nil {
			return nil, err
		} else if ok {
			params["password"] = pw
		}
		return &commandPlan{
			Method:         "backup.restore",
			Params:         params,
			DefaultTimeout: 90 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown backup subcommand %q (expected export, restore)", args[0])
	}
}

func planWebDav(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "status" || strings.HasPrefix(args[0], "-") {
		sub := args
		if len(sub) > 0 && strings.ToLower(sub[0]) == "status" {
			sub = sub[1:]
		}
		p, err := parseSubArgs(sub, nil, map[string]bool{"ping": true})
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if p.Bools["ping"] {
			params["ping"] = true
		}
		return &commandPlan{Method: "webdav.status", Params: params}, nil
	}
	switch strings.ToLower(args[0]) {
	case "set", "config":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"uri": true, "user": true, "password": true, "password-file": true, "file-name": true},
			map[string]bool{"clear": true, "test": true, "password-stdin": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if p.Bools["clear"] {
			params["clear"] = true
		} else {
			for flagName, jsonKey := range map[string]string{
				"uri":       "uri",
				"user":      "user",
				"file-name": "fileName",
			} {
				if p.hasFlag(flagName) {
					params[jsonKey] = p.stringVal(flagName)
				}
			}
			if pw, ok, err := readSecretInput(p.stringVal("password"), p.stringVal("password-file"), p.Bools["password-stdin"], "password"); err != nil {
				return nil, err
			} else if ok {
				params["password"] = pw
			}
			if p.Bools["test"] {
				params["test"] = true
			}
			if len(params) == 0 {
				return nil, usageErr("usage: fluxora-cli webdav set (--clear | --uri U --user U (--password P | --password-file F | --password-stdin) [--file-name N] [--test]) --allow-unsafe")
			}
		}
		return &commandPlan{Method: "webdav.set", Params: params}, nil
	case "list", "ls":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "webdav.list", DefaultTimeout: 45 * time.Second}, nil
	case "backup", "push":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"password": true, "password-file": true},
			map[string]bool{"password-stdin": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if pw, ok, err := readSecretInput(p.stringVal("password"), p.stringVal("password-file"), p.Bools["password-stdin"], "password"); err != nil {
			return nil, err
		} else if ok {
			params["password"] = pw
		}
		return &commandPlan{
			Method:         "webdav.backup",
			Params:         params,
			DefaultTimeout: 90 * time.Second,
		}, nil
	case "restore", "pull":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"name": true, "option": true, "password": true, "password-file": true},
			map[string]bool{"password-stdin": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if name := firstNonEmpty(p.stringVal("name"), firstPositional(p.Positional)); name != "" {
			params["name"] = name
		}
		if opt := p.stringVal("option"); opt != "" {
			params["option"] = opt
		}
		if pw, ok, err := readSecretInput(p.stringVal("password"), p.stringVal("password-file"), p.Bools["password-stdin"], "password"); err != nil {
			return nil, err
		} else if ok {
			params["password"] = pw
		}
		return &commandPlan{
			Method:         "webdav.restore",
			Params:         params,
			DefaultTimeout: 90 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown webdav subcommand %q (expected status, set, list, backup, restore)", args[0])
	}
}

// ── System Tools ────────────────────────────────────────────────────────────

func planSystem(args []string) (*commandPlan, error) {
	if len(args) == 0 {
		return &commandPlan{Method: "system.helper"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "helper":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) == 0 || strings.ToLower(pos[0]) == "status" {
			return &commandPlan{Method: "system.helper"}, nil
		}
		action := strings.ToLower(pos[0])
		switch action {
		case "install", "register", "start", "stop":
			return &commandPlan{
				Method:         "system.helper.action",
				Params:         map[string]interface{}{"action": action},
				DefaultTimeout: 45 * time.Second,
			}, nil
		default:
			return nil, usageErr("unknown system helper action %q (expected status, install, register, start, stop)", pos[0])
		}
	case "loopback":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "system.loopback"}, nil
	default:
		return nil, usageErr("usage: fluxora-cli system <helper [status|install|register|start|stop] | loopback --allow-unsafe>")
	}
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

func firstPositional(pos []string) string {
	if len(pos) == 0 {
		return ""
	}
	return strings.TrimSpace(pos[0])
}
