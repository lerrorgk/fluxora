package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type parsedSubArgs struct {
	Positional []string
	Flags      map[string][]string
	Bools      map[string]bool
}

func (p *parsedSubArgs) hasFlag(name string) bool {
	if _, ok := p.Flags[name]; ok {
		return true
	}
	_, ok := p.Bools[name]
	return ok
}

func (p *parsedSubArgs) stringVal(name string) string {
	vals := p.Flags[name]
	if len(vals) == 0 {
		return ""
	}
	return vals[len(vals)-1]
}

func (p *parsedSubArgs) allStrings(name string) []string {
	return p.Flags[name]
}

func (p *parsedSubArgs) boolVal(name string) (bool, bool, error) {
	if vals, ok := p.Flags[name]; ok && len(vals) > 0 {
		b, err := parseBoolStrict(vals[len(vals)-1])
		return b, true, err
	}
	if b, ok := p.Bools[name]; ok {
		return b, true, nil
	}
	return false, false, nil
}

func (p *parsedSubArgs) intVal(name string) (int, bool, error) {
	vals := p.Flags[name]
	if len(vals) == 0 {
		return 0, false, nil
	}
	n, err := strconv.Atoi(strings.TrimSpace(vals[len(vals)-1]))
	if err != nil {
		return 0, true, fmt.Errorf("--%s expects an integer, got %q", name, vals[len(vals)-1])
	}
	return n, true, nil
}

// parseSubArgs parses flags anywhere in args (before or after positionals).
// valueFlags lists flag names (without leading "--") that expect a value argument.
// boolFlags lists flag names that are bare boolean switches (also accepting --flag=true|false).
func parseSubArgs(args []string, valueFlags, boolFlags map[string]bool) (*parsedSubArgs, error) {
	res := &parsedSubArgs{
		Flags: map[string][]string{},
		Bools: map[string]bool{},
	}
	stopFlags := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if stopFlags || !strings.HasPrefix(a, "-") || a == "-" {
			res.Positional = append(res.Positional, a)
			continue
		}
		if a == "--" {
			stopFlags = true
			continue
		}
		name := strings.TrimLeft(a, "-")
		val := ""
		hasEq := false
		if idx := strings.IndexByte(name, '='); idx >= 0 {
			val = name[idx+1:]
			name = name[:idx]
			hasEq = true
		}

		if valueFlags[name] {
			if !hasEq {
				if i+1 >= len(args) {
					return nil, usageErr("flag --%s requires a value", name)
				}
				i++
				val = args[i]
			}
			res.Flags[name] = append(res.Flags[name], val)
			continue
		}

		if boolFlags[name] {
			if hasEq {
				b, err := parseBoolStrict(val)
				if err != nil {
					return nil, usageErr("invalid boolean for --%s: %q", name, val)
				}
				res.Bools[name] = b
			} else {
				res.Bools[name] = true
			}
			continue
		}

		return nil, usageErr("unknown flag: --%s", name)
	}
	return res, nil
}

func parsePositionalOnly(args []string) ([]string, error) {
	p, err := parseSubArgs(args, nil, nil)
	if err != nil {
		return nil, err
	}
	return p.Positional, nil
}

func resolveAbsPath(p string) (string, error) {
	p = strings.TrimSpace(p)
	if p == "" || p == "-" {
		return p, nil
	}
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", usageErr("invalid file path %q: %v", p, err)
	}
	return abs, nil
}

func readSecretInput(inline, filePath string, fromStdin bool, label string) (string, bool, error) {
	sources := 0
	if inline != "" {
		sources++
	}
	if filePath != "" {
		sources++
	}
	if fromStdin {
		sources++
	}
	if sources == 0 {
		return "", false, nil
	}
	if sources > 1 {
		return "", false, usageErr("specify at most one of --%s, --%s-file, or --%s-stdin", label, label, label)
	}
	if inline != "" {
		return inline, true, nil
	}
	var data []byte
	var err error
	if fromStdin || filePath == "-" {
		data, err = io.ReadAll(cliStdin)
		if err != nil {
			return "", false, usageErr("failed reading %s from stdin: %v", label, err)
		}
	} else {
		data, err = os.ReadFile(filePath)
		if err != nil {
			return "", false, &cliError{
				ExitCode: exitUsage,
				Code:     "FILE_READ_ERROR",
				Message:  fmt.Sprintf("failed reading %s file %s: %v", label, filePath, err),
			}
		}
	}
	val := strings.TrimRight(string(data), "\r\n")
	if val == "" {
		return "", false, usageErr("%s input is empty", label)
	}
	return val, true, nil
}

func parseFollowInterval(raw string) (time.Duration, error) {
	if strings.TrimSpace(raw) == "" {
		return time.Second, nil
	}
	d, err := time.ParseDuration(strings.TrimSpace(raw))
	if err != nil || d < 200*time.Millisecond {
		return 0, usageErr("invalid --interval %q (minimum 200ms, e.g. 1s)", raw)
	}
	return d, nil
}

func usageErr(format string, args ...interface{}) error {
	return &cliError{
		ExitCode: exitUsage,
		Code:     "INVALID_ARGS",
		Message:  fmt.Sprintf(format, args...),
	}
}

func parseBoolStrict(raw string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "true", "1", "on", "yes":
		return true, nil
	case "false", "0", "off", "no":
		return false, nil
	default:
		return false, fmt.Errorf("expected true/false, got %q", raw)
	}
}

// parseSmartValue parses JSON literals (bool, number, array, object, null, quoted string)
// and falls back to plain string for bare text values like "rule" or "https://...".
func parseSmartValue(raw string) interface{} {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	var decoded interface{}
	if err := json.Unmarshal([]byte(trimmed), &decoded); err == nil {
		return decoded
	}
	return raw
}

func readJSONObjectArgOrFile(rawJSON, filePath string) (map[string]interface{}, error) {
	var data []byte
	var err error
	if filePath != "" {
		if filePath == "-" {
			data, err = io.ReadAll(cliStdin)
		} else {
			data, err = os.ReadFile(filePath)
		}
		if err != nil {
			return nil, &cliError{
				ExitCode: exitUsage,
				Code:     "FILE_READ_ERROR",
				Message:  fmt.Sprintf("failed reading %s: %v", filePath, err),
			}
		}
	} else if rawJSON != "" {
		data = []byte(rawJSON)
	} else {
		data, err = io.ReadAll(cliStdin)
		if err != nil {
			return nil, usageErr("failed reading stdin: %v", err)
		}
	}

	var obj map[string]interface{}
	if err := json.Unmarshal(data, &obj); err != nil {
		return nil, usageErr("invalid JSON object: %v", err)
	}
	if obj == nil {
		obj = map[string]interface{}{}
	}
	return obj, nil
}

type commandPlan struct {
	Method         string
	Params         map[string]interface{}
	DefaultTimeout time.Duration
	LocalExec      func(opts clientOptions, dryRun bool) (map[string]interface{}, error)
	HelpText       string
	RawOutput      string
	OutFile        string
	Follow         *followSpec
}

func buildCommandPlan(args []string) (*commandPlan, error) {
	if len(args) == 0 {
		return &commandPlan{HelpText: rootHelpText()}, nil
	}

	cmd := strings.ToLower(args[0])
	rest := args[1:]

	if cmd == "help" {
		return &commandPlan{HelpText: commandHelpText(rest)}, nil
	}
	if hasHelpFlag(rest) {
		return &commandPlan{HelpText: commandHelpText(args)}, nil
	}

	switch cmd {
	case "version":
		if _, err := parsePositionalOnly(rest); err != nil {
			return nil, err
		}
		return &commandPlan{
			LocalExec: func(_ clientOptions, _ bool) (map[string]interface{}, error) {
				return map[string]interface{}{
					"cli":             "fluxora-cli",
					"version":         cliVersion,
					"protocolVersion": rpcProtocolVersion,
				}, nil
			},
		}, nil
	case "completion":
		return planCompletion(rest)
	case "status":
		if _, err := parsePositionalOnly(rest); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "status"}, nil
	case "schema", "capabilities":
		if _, err := parsePositionalOnly(rest); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "schema"}, nil
	case "rpc":
		return planRawRPC(rest)
	case "core":
		return planCore(rest)
	case "mode":
		return planMode(rest)
	case "sysproxy":
		return planSysProxy(rest)
	case "tun":
		return planTun(rest)
	case "dns":
		return planDns(rest)
	case "fakeip":
		return planFakeIP(rest)
	case "connections", "conn":
		return planConnections(rest)
	case "proxy":
		return planProxy(rest)
	case "setting", "settings", "config":
		return planSetting(rest)
	case "profile", "profiles":
		return planProfile(rest)
	case "aggregate", "agg":
		return planAggregate(rest)
	case "provider", "providers":
		return planProvider(rest)
	case "geo":
		return planGeo(rest)
	case "tunnel", "tunnels":
		return planTunnel(rest)
	case "requests", "request", "req":
		return planRequests(rest)
	case "traffic", "stats":
		return planTraffic(rest)
	case "diag", "diagnostics":
		return planDiag(rest)
	case "rule", "rules":
		return planRule(rest)
	case "fixed":
		return planFixed(rest)
	case "chain":
		return planChain(rest)
	case "warp":
		return planWarp(rest)
	case "backup":
		return planBackup(rest)
	case "webdav", "dav":
		return planWebDav(rest)
	case "system", "sys":
		return planSystem(rest)
	case "script", "scripts":
		return planScript(rest)
	case "logs", "log":
		return planLogs(rest)
	case "app":
		return planApp(rest)
	default:
		return nil, usageErr("unknown command %q (run \"fluxora-cli --help\" for usage)", args[0])
	}
}

func planRawRPC(args []string) (*commandPlan, error) {
	p, err := parseSubArgs(args, map[string]bool{"params": true, "params-file": true}, nil)
	if err != nil {
		return nil, err
	}
	if len(p.Positional) < 1 {
		return nil, usageErr("usage: fluxora-cli rpc <method> [json-params | --params-file <path|->]")
	}
	method := p.Positional[0]
	params := map[string]interface{}{}
	if p.hasFlag("params-file") || p.hasFlag("params") || len(p.Positional) > 1 {
		raw := p.stringVal("params")
		if raw == "" && len(p.Positional) > 1 {
			raw = p.Positional[1]
		}
		params, err = readJSONObjectArgOrFile(raw, p.stringVal("params-file"))
		if err != nil {
			return nil, err
		}
	}
	return &commandPlan{Method: method, Params: params}, nil
}

func planCore(args []string) (*commandPlan, error) {
	if len(args) == 0 {
		return nil, usageErr("usage: fluxora-cli core <start|stop|restart|status|health|gc>")
	}
	switch strings.ToLower(args[0]) {
	case "start":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "core.start", DefaultTimeout: 45 * time.Second}, nil
	case "stop":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "core.stop"}, nil
	case "restart":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "core.restart", DefaultTimeout: 45 * time.Second}, nil
	case "status":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "status"}, nil
	case "health":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "core.health"}, nil
	case "gc":
		p, err := parseSubArgs(args[1:], nil, map[string]bool{"free-os-memory": true, "force": true})
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if p.Bools["free-os-memory"] || p.Bools["force"] {
			params["forceFreeOSMemory"] = true
		}
		return &commandPlan{Method: "core.gc", Params: params}, nil
	default:
		return nil, usageErr("unknown core subcommand %q (expected start, stop, restart, status, health, gc)", args[0])
	}
}

func planMode(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "get" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "mode.get"}, nil
	}
	if strings.ToLower(args[0]) == "set" {
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli mode set <rule|global|direct>")
		}
		return &commandPlan{
			Method: "mode.set",
			Params: map[string]interface{}{"mode": pos[0]},
		}, nil
	}
	// Shorthand: `fluxora-cli mode global`
	pos, err := parsePositionalOnly(args)
	if err != nil {
		return nil, err
	}
	if len(pos) == 1 {
		switch strings.ToLower(pos[0]) {
		case "rule", "global", "direct":
			return &commandPlan{
				Method: "mode.set",
				Params: map[string]interface{}{"mode": strings.ToLower(pos[0])},
			}, nil
		}
	}
	return nil, usageErr("usage: fluxora-cli mode [get | set <rule|global|direct>]")
}

func planSysProxy(args []string) (*commandPlan, error) {
	pos, err := parsePositionalOnly(args)
	if err != nil {
		return nil, err
	}
	if len(pos) == 0 || strings.ToLower(pos[0]) == "get" {
		return &commandPlan{Method: "sysproxy.get"}, nil
	}
	switch strings.ToLower(pos[0]) {
	case "on", "enable", "true":
		return &commandPlan{Method: "sysproxy.set", Params: map[string]interface{}{"enabled": true}}, nil
	case "off", "disable", "false":
		return &commandPlan{Method: "sysproxy.set", Params: map[string]interface{}{"enabled": false}}, nil
	default:
		return nil, usageErr("usage: fluxora-cli sysproxy [get | on | off]")
	}
}

func planTun(args []string) (*commandPlan, error) {
	pos, err := parsePositionalOnly(args)
	if err != nil {
		return nil, err
	}
	if len(pos) == 0 || strings.ToLower(pos[0]) == "get" {
		return &commandPlan{Method: "tun.get"}, nil
	}
	switch strings.ToLower(pos[0]) {
	case "on", "enable", "true":
		return &commandPlan{Method: "tun.set", Params: map[string]interface{}{"enabled": true}}, nil
	case "off", "disable", "false":
		return &commandPlan{Method: "tun.set", Params: map[string]interface{}{"enabled": false}}, nil
	default:
		return nil, usageErr("usage: fluxora-cli tun [get | on | off]")
	}
}

func planDns(args []string) (*commandPlan, error) {
	pos, err := parsePositionalOnly(args)
	if err != nil {
		return nil, err
	}
	if len(pos) == 1 && strings.ToLower(pos[0]) == "flush" {
		return &commandPlan{Method: "dns.flush"}, nil
	}
	return nil, usageErr("usage: fluxora-cli dns flush")
}

func planFakeIP(args []string) (*commandPlan, error) {
	pos, err := parsePositionalOnly(args)
	if err != nil {
		return nil, err
	}
	if len(pos) == 1 && strings.ToLower(pos[0]) == "flush" {
		return &commandPlan{Method: "fakeip.flush"}, nil
	}
	return nil, usageErr("usage: fluxora-cli fakeip flush")
}

func planConnections(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" || strings.HasPrefix(args[0], "-") {
		sub := args
		if len(sub) > 0 && strings.ToLower(sub[0]) == "list" {
			sub = sub[1:]
		}
		p, err := parseSubArgs(
			sub,
			map[string]bool{"limit": true, "host": true, "process": true, "interval": true},
			map[string]bool{"watch": true, "w": true},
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
		plan := &commandPlan{Method: "connections.list", Params: params}
		if p.Bools["watch"] || p.Bools["w"] {
			iv, err := parseFollowInterval(p.stringVal("interval"))
			if err != nil {
				return nil, err
			}
			plan.Follow = &followSpec{Mode: "connections", Interval: iv}
		}
		return plan, nil
	}
	if strings.ToLower(args[0]) == "close" {
		p, err := parseSubArgs(args[1:], map[string]bool{"id": true}, map[string]bool{"all": true})
		if err != nil {
			return nil, err
		}
		if p.Bools["all"] {
			return &commandPlan{Method: "connections.close", Params: map[string]interface{}{"all": true}}, nil
		}
		id := p.stringVal("id")
		if id == "" && len(p.Positional) > 0 {
			id = p.Positional[0]
		}
		if id == "" {
			return nil, usageErr("usage: fluxora-cli connections close (<id> | --all)")
		}
		return &commandPlan{Method: "connections.close", Params: map[string]interface{}{"id": id}}, nil
	}
	return nil, usageErr("usage: fluxora-cli connections <list|close>")
}

func planProxy(args []string) (*commandPlan, error) {
	if len(args) == 0 {
		return nil, usageErr("usage: fluxora-cli proxy <groups|list|select|delay>")
	}
	switch strings.ToLower(args[0]) {
	case "groups":
		p, err := parseSubArgs(args[1:], nil, map[string]bool{"all": true, "include-hidden": true})
		if err != nil {
			return nil, err
		}
		return &commandPlan{
			Method: "proxy.groups",
			Params: map[string]interface{}{
				"includeHidden": p.Bools["all"] || p.Bools["include-hidden"],
			},
		}, nil
	case "list":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli proxy list <group>")
		}
		return &commandPlan{
			Method: "proxy.list",
			Params: map[string]interface{}{"group": pos[0]},
		}, nil
	case "select", "use":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 2 {
			return nil, usageErr("usage: fluxora-cli proxy select <group> <node>")
		}
		return &commandPlan{
			Method: "proxy.select",
			Params: map[string]interface{}{"group": pos[0], "proxy": pos[1]},
		}, nil
	case "delay", "test":
		p, err := parseSubArgs(args[1:], map[string]bool{"group": true, "proxy": true, "url": true}, nil)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		group := p.stringVal("group")
		proxy := p.stringVal("proxy")
		if group == "" && len(p.Positional) >= 1 {
			group = p.Positional[0]
		}
		if proxy == "" && len(p.Positional) >= 2 {
			proxy = p.Positional[1]
		}
		if group == "" && proxy == "" {
			return nil, usageErr("usage: fluxora-cli proxy delay <group> [node] [--url <test-url>]")
		}
		if group != "" {
			params["group"] = group
		}
		if proxy != "" {
			params["proxy"] = proxy
		}
		if u := p.stringVal("url"); u != "" {
			params["url"] = u
		}
		return &commandPlan{
			Method:         "proxy.delay",
			Params:         params,
			DefaultTimeout: 90 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown proxy subcommand %q (expected groups, list, select, delay)", args[0])
	}
}

func planSetting(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "setting.list"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "get":
		keys, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(keys) == 0 {
			return &commandPlan{Method: "setting.get"}, nil
		}
		if len(keys) == 1 {
			return &commandPlan{
				Method: "setting.get",
				Params: map[string]interface{}{"key": keys[0]},
			}, nil
		}
		return &commandPlan{
			Method: "setting.get",
			Params: map[string]interface{}{"keys": keys},
		}, nil
	case "set":
		p, err := parseSubArgs(args[1:], nil, map[string]bool{"string": true})
		if err != nil {
			return nil, err
		}
		if len(p.Positional) == 0 {
			return nil, usageErr("usage: fluxora-cli setting set <key=value>... (or <key> <value>)")
		}
		values := map[string]interface{}{}
		forceString := p.Bools["string"]
		// Support both `setting set key value` (single pair) and `setting set k1=v1 k2=v2`.
		if len(p.Positional) == 2 && !strings.Contains(p.Positional[0], "=") {
			k := strings.TrimSpace(p.Positional[0])
			v := p.Positional[1]
			if forceString {
				values[k] = v
			} else {
				values[k] = parseSmartValue(v)
			}
		} else {
			for _, item := range p.Positional {
				if idx := strings.Index(item, ":="); idx > 0 {
					values[strings.TrimSpace(item[:idx])] = item[idx+2:]
					continue
				}
				idx := strings.IndexByte(item, '=')
				if idx <= 0 {
					return nil, usageErr("invalid assignment %q (expected key=value or key:=rawstring)", item)
				}
				k := strings.TrimSpace(item[:idx])
				rawVal := item[idx+1:]
				if forceString {
					values[k] = rawVal
				} else {
					values[k] = parseSmartValue(rawVal)
				}
			}
		}
		return &commandPlan{
			Method:         "setting.set",
			Params:         map[string]interface{}{"values": values},
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "patch":
		p, err := parseSubArgs(args[1:], map[string]bool{"file": true}, nil)
		if err != nil {
			return nil, err
		}
		raw := ""
		if len(p.Positional) > 0 {
			raw = p.Positional[0]
		}
		obj, err := readJSONObjectArgOrFile(raw, p.stringVal("file"))
		if err != nil {
			return nil, err
		}
		return &commandPlan{
			Method:         "setting.set",
			Params:         map[string]interface{}{"values": obj},
			DefaultTimeout: 45 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown setting subcommand %q (expected list, get, set, patch)", args[0])
	}
}

func planProfile(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "profile.list"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "current":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "profile.current"}, nil
	case "use", "select":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli profile use <id|label>")
		}
		return &commandPlan{
			Method:         "profile.use",
			Params:         map[string]interface{}{"target": pos[0]},
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "update", "refresh":
		p, err := parseSubArgs(args[1:], nil, map[string]bool{"all": true})
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if p.Bools["all"] {
			params["all"] = true
		} else if len(p.Positional) > 0 {
			params["target"] = p.Positional[0]
		}
		return &commandPlan{
			Method:         "profile.update",
			Params:         params,
			DefaultTimeout: 90 * time.Second,
		}, nil
	case "add", "import":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"url": true, "file": true, "label": true, "age-key": true, "age-key-file": true},
			map[string]bool{"use": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if u := p.stringVal("url"); u != "" {
			params["url"] = u
		}
		if f := p.stringVal("file"); f != "" {
			abs, err := resolveAbsPath(f)
			if err != nil {
				return nil, err
			}
			params["file"] = abs
		}
		if l := p.stringVal("label"); l != "" {
			params["label"] = l
		}
		if key, ok, err := readSecretInput(p.stringVal("age-key"), p.stringVal("age-key-file"), false, "age-key"); err != nil {
			return nil, err
		} else if ok {
			params["ageSecretKey"] = key
		}
		if p.Bools["use"] {
			params["use"] = true
		}
		return &commandPlan{
			Method:         "profile.add",
			Params:         params,
			DefaultTimeout: 90 * time.Second,
		}, nil
	case "delete", "remove", "rm":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli profile delete <id|label>")
		}
		return &commandPlan{
			Method: "profile.delete",
			Params: map[string]interface{}{"target": pos[0]},
		}, nil
	case "reorder", "order":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) == 0 {
			return nil, usageErr("usage: fluxora-cli profile reorder <id|label>...")
		}
		return &commandPlan{
			Method: "profile.reorder",
			Params: map[string]interface{}{"order": pos},
		}, nil
	case "edit", "set":
		return planProfileEdit(args[1:])
	case "export":
		return planProfileExport(args[1:])
	case "age":
		return planProfileAge(args[1:])
	case "yaml", "config":
		return planProfileYaml(args[1:])
	case "nodes", "node":
		return planProfileNodes(args[1:])
	case "chain":
		return planProfileChain(args[1:])
	default:
		return nil, usageErr("unknown profile subcommand %q (expected list, current, use, update, add, delete, reorder, edit, export, age, yaml, nodes, chain)", args[0])
	}
}

func applyRuleTargetParams(p *parsedSubArgs, params map[string]interface{}) error {
	pr := p.stringVal("profile")
	agg := p.stringVal("aggregate")
	if pr != "" && agg != "" {
		return usageErr("cannot specify both --profile and --aggregate")
	}
	if pr != "" {
		params["profile"] = pr
	}
	if agg != "" {
		params["aggregate"] = agg
	}
	return nil
}

func planRule(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" || strings.HasPrefix(args[0], "-") {
		sub := args
		if len(sub) > 0 && strings.ToLower(sub[0]) == "list" {
			sub = sub[1:]
		}
		p, err := parseSubArgs(sub, map[string]bool{"profile": true, "aggregate": true}, nil)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if err := applyRuleTargetParams(p, params); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "rule.list", Params: params}, nil
	}
	switch strings.ToLower(args[0]) {
	case "enable", "disable":
		enabled := strings.ToLower(args[0]) == "enable"
		p, err := parseSubArgs(args[1:], map[string]bool{"profile": true, "aggregate": true, "type": true}, nil)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{"enabled": enabled}
		if err := applyRuleTargetParams(p, params); err != nil {
			return nil, err
		}
		if t := p.stringVal("type"); t != "" {
			params["type"] = t
		}
		return &commandPlan{Method: "rule.setEnabled", Params: params, DefaultTimeout: 45 * time.Second}, nil
	case "add":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"profile": true, "aggregate": true, "position": true, "type": true},
			map[string]bool{"no-enable": true},
		)
		if err != nil {
			return nil, err
		}
		if len(p.Positional) == 0 {
			return nil, usageErr("usage: fluxora-cli rule add <rule>... [--profile P | --aggregate A] [--position top|bottom] [--type override|added]")
		}
		params := map[string]interface{}{
			"rules":  p.Positional,
			"enable": !p.Bools["no-enable"],
		}
		if err := applyRuleTargetParams(p, params); err != nil {
			return nil, err
		}
		if pos := p.stringVal("position"); pos != "" {
			params["position"] = pos
		}
		if t := p.stringVal("type"); t != "" {
			params["type"] = t
		}
		return &commandPlan{Method: "rule.add", Params: params, DefaultTimeout: 45 * time.Second}, nil
	case "remove", "rm", "delete":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"profile": true, "aggregate": true, "id": true, "value": true, "index": true},
			map[string]bool{"all": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if err := applyRuleTargetParams(p, params); err != nil {
			return nil, err
		}
		if p.Bools["all"] {
			params["all"] = true
		}
		if id := p.stringVal("id"); id != "" {
			params["id"] = id
		}
		if v := p.stringVal("value"); v != "" {
			params["value"] = v
		}
		if idx, ok, err := p.intVal("index"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["index"] = idx
		}
		if !p.Bools["all"] && params["id"] == nil && params["value"] == nil && params["index"] == nil {
			if len(p.Positional) > 0 {
				params["value"] = p.Positional[0]
			} else {
				return nil, usageErr("usage: fluxora-cli rule remove (--id ID | --value RULE | --index N | --all)")
			}
		}
		return &commandPlan{Method: "rule.remove", Params: params, DefaultTimeout: 45 * time.Second}, nil
	case "replace":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"profile": true, "aggregate": true, "type": true, "file": true, "enable": true},
			nil,
		)
		if err != nil {
			return nil, err
		}
		var rules []string
		if f := p.stringVal("file"); f != "" {
			var raw []byte
			if f == "-" {
				raw, err = io.ReadAll(cliStdin)
			} else {
				raw, err = os.ReadFile(f)
			}
			if err != nil {
				return nil, usageErr("failed reading rules file: %v", err)
			}
			for _, line := range splitLines(string(raw)) {
				t := strings.TrimSpace(line)
				if t != "" && !strings.HasPrefix(t, "#") {
					rules = append(rules, t)
				}
			}
		} else {
			rules = p.Positional
		}
		params := map[string]interface{}{"rules": rules}
		if err := applyRuleTargetParams(p, params); err != nil {
			return nil, err
		}
		if t := p.stringVal("type"); t != "" {
			params["type"] = t
		}
		if en, ok, err := p.boolVal("enable"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["enable"] = en
		}
		return &commandPlan{Method: "rule.replace", Params: params, DefaultTimeout: 45 * time.Second}, nil
	default:
		return nil, usageErr("unknown rule subcommand %q (expected list, enable, disable, add, remove, replace)", args[0])
	}
}

func planFixed(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "fixed.list"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "catalog", "nodes":
		p, err := parseSubArgs(args[1:], map[string]bool{"source": true}, nil)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if s := p.stringVal("source"); s != "" {
			params["source"] = s
		}
		return &commandPlan{Method: "fixed.catalog", Params: params}, nil
	case "set", "add", "update":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{
				"port":          true,
				"previous-port": true,
				"name":          true,
				"enabled":       true,
				"hop":           true,
				"hops-json":     true,
			},
			nil,
		)
		if err != nil {
			return nil, err
		}
		port, ok, err := p.intVal("port")
		if err != nil || !ok {
			return nil, usageErr("usage: fluxora-cli fixed set --port <PORT> --hop <source:node> [--hop ...] [--name N] [--enabled true|false]")
		}
		params := map[string]interface{}{"port": port}
		if prev, ok, err := p.intVal("previous-port"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["previousPort"] = prev
		}
		if n := p.stringVal("name"); n != "" {
			params["name"] = n
		}
		if en, ok, err := p.boolVal("enabled"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["enabled"] = en
		}
		if hj := p.stringVal("hops-json"); hj != "" {
			var hops []map[string]interface{}
			if err := json.Unmarshal([]byte(hj), &hops); err != nil {
				return nil, usageErr("invalid --hops-json: %v", err)
			}
			params["hops"] = hops
		} else if rawHops := p.allStrings("hop"); len(rawHops) > 0 {
			hops := make([]map[string]interface{}, 0, len(rawHops))
			for _, h := range rawHops {
				idx := strings.IndexByte(h, ':')
				if idx < 0 {
					return nil, usageErr("invalid --hop %q (expected <profileIdOrLabel>:<nodeName> or landing:<landingIdOrName>)", h)
				}
				src := strings.TrimSpace(h[:idx])
				node := strings.TrimSpace(h[idx+1:])
				if node == "" {
					return nil, usageErr("invalid --hop %q: node name is empty", h)
				}
				hops = append(hops, map[string]interface{}{"source": src, "node": node})
			}
			params["hops"] = hops
		}
		return &commandPlan{Method: "fixed.set", Params: params, DefaultTimeout: 45 * time.Second}, nil
	case "enable", "disable", "remove", "rm", "delete", "retry":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli fixed %s <port>", args[0])
		}
		port, err := strconv.Atoi(strings.TrimSpace(pos[0]))
		if err != nil {
			return nil, usageErr("invalid port %q", pos[0])
		}
		method := "fixed.remove"
		switch strings.ToLower(args[0]) {
		case "enable":
			method = "fixed.enable"
		case "disable":
			method = "fixed.disable"
		case "retry":
			method = "fixed.retry"
		}
		return &commandPlan{
			Method:         method,
			Params:         map[string]interface{}{"port": port},
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "probe", "test":
		p, err := parseSubArgs(args[1:], map[string]bool{"url": true, "timeout-ms": true}, nil)
		if err != nil {
			return nil, err
		}
		if len(p.Positional) < 1 {
			return nil, usageErr("usage: fluxora-cli fixed probe <port> [--url U] [--timeout-ms N]")
		}
		port, err := strconv.Atoi(strings.TrimSpace(p.Positional[0]))
		if err != nil {
			return nil, usageErr("invalid port %q", p.Positional[0])
		}
		params := map[string]interface{}{"port": port}
		if u := p.stringVal("url"); u != "" {
			params["testUrl"] = u
		}
		if ms, ok, err := p.intVal("timeout-ms"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["timeoutMs"] = ms
		}
		return &commandPlan{Method: "fixed.probe", Params: params, DefaultTimeout: 45 * time.Second}, nil
	default:
		return nil, usageErr("unknown fixed subcommand %q (expected list, catalog, set, enable, disable, remove, retry, probe)", args[0])
	}
}

func planChain(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "status" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "chain.status"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "enable":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "chain.set", Params: map[string]interface{}{"enable": true}, DefaultTimeout: 45 * time.Second}, nil
	case "disable":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "chain.set", Params: map[string]interface{}{"enable": false}, DefaultTimeout: 45 * time.Second}, nil
	case "probe":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "chain.probe", DefaultTimeout: 90 * time.Second}, nil
	case "set":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{
				"enable":              true,
				"hop-mode":            true,
				"dialer":              true,
				"hop1":                true,
				"hop2":                true,
				"hop3":                true,
				"front-hops":          true,
				"group-name":          true,
				"auto-inject":         true,
				"dedicated-group":     true,
				"prevent-dns-leak":    true,
				"prevent-webrtc-leak": true,
			},
			nil,
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		boolFields := map[string]string{
			"enable":              "enable",
			"auto-inject":         "autoInjectGroups",
			"dedicated-group":     "createDedicatedGroup",
			"prevent-dns-leak":    "preventDnsLeak",
			"prevent-webrtc-leak": "preventWebRtcLeak",
		}
		for flagName, jsonKey := range boolFields {
			if b, ok, err := p.boolVal(flagName); err != nil {
				return nil, usageErr("%v", err)
			} else if ok {
				params[jsonKey] = b
			}
		}
		strFields := map[string]string{
			"hop-mode":   "hopMode",
			"dialer":     "defaultDialerProxy",
			"hop1":       "hop1Node",
			"hop2":       "hop2Node",
			"hop3":       "hop3Node",
			"group-name": "dedicatedGroupName",
		}
		for flagName, jsonKey := range strFields {
			if p.hasFlag(flagName) {
				params[jsonKey] = p.stringVal(flagName)
			}
		}
		if p.hasFlag("front-hops") {
			raw := p.stringVal("front-hops")
			var hops []string
			if strings.TrimSpace(raw) != "" {
				for _, item := range strings.Split(raw, ",") {
					if t := strings.TrimSpace(item); t != "" {
						hops = append(hops, t)
					}
				}
			}
			params["frontHops"] = hops
		}
		if len(params) == 0 {
			return nil, usageErr("provide at least one option to chain set")
		}
		return &commandPlan{Method: "chain.set", Params: params, DefaultTimeout: 45 * time.Second}, nil
	case "landing":
		return planChainLanding(args[1:])
	case "fallback", "pool":
		return planChainFallback(args[1:])
	case "diagnostic", "diag":
		return planChainDiagnostic(args[1:])
	case "support-package", "support":
		return planChainSupportPackage(args[1:])
	default:
		return nil, usageErr("unknown chain subcommand %q (expected status, enable, disable, set, landing, fallback, diagnostic, support-package, probe)", args[0])
	}
}

func planChainLanding(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "chain.landing.list"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "add":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{
				"name":          true,
				"protocol":      true,
				"server":        true,
				"port":          true,
				"username":      true,
				"password":      true,
				"password-file": true,
				"cipher":        true,
				"sni":           true,
				"dialer":        true,
			},
			map[string]bool{"tls": true, "no-udp": true, "disabled": true, "password-stdin": true},
		)
		if err != nil {
			return nil, err
		}
		server := p.stringVal("server")
		port, ok, err := p.intVal("port")
		if err != nil || !ok || server == "" {
			return nil, usageErr("usage: fluxora-cli chain landing add --server <host> --port <port> [--protocol socks5|http|ss|trojan|vless|vmess] [--name N] [--username U] [--password P | --password-file F | --password-stdin]")
		}
		params := map[string]interface{}{
			"server": server,
			"port":   port,
			"tls":    p.Bools["tls"],
			"udp":    !p.Bools["no-udp"],
			"enable": !p.Bools["disabled"],
		}
		for flagName, jsonKey := range map[string]string{
			"name":     "name",
			"protocol": "protocol",
			"username": "username",
			"cipher":   "cipher",
			"sni":      "sni",
			"dialer":   "dialerProxy",
		} {
			if v := p.stringVal(flagName); v != "" {
				params[jsonKey] = v
			}
		}
		if pw, ok, err := readSecretInput(p.stringVal("password"), p.stringVal("password-file"), p.Bools["password-stdin"], "password"); err != nil {
			return nil, err
		} else if ok {
			params["password"] = pw
		}
		return &commandPlan{Method: "chain.landing.add", Params: params, DefaultTimeout: 45 * time.Second}, nil
	case "import":
		return planChainLandingImport(args[1:])
	case "prune":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "chain.landing.prune", DefaultTimeout: 45 * time.Second}, nil
	case "remove", "rm", "delete":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli chain landing remove <id|name>")
		}
		return &commandPlan{
			Method:         "chain.landing.remove",
			Params:         map[string]interface{}{"target": pos[0]},
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "enable", "disable":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli chain landing %s <id|name>", args[0])
		}
		return &commandPlan{
			Method: "chain.landing.setEnabled",
			Params: map[string]interface{}{
				"target":  pos[0],
				"enabled": strings.ToLower(args[0]) == "enable",
			},
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "edit", "update":
		return planChainLandingEdit(args[1:])
	case "health", "check":
		return planChainLandingHealth(args[1:])
	case "check-residential", "residential":
		return planChainLandingCheckResidential(args[1:])
	default:
		return nil, usageErr("unknown chain landing subcommand %q (expected list, add, import, edit, remove, prune, enable, disable, health, check-residential)", args[0])
	}
}

func planWarp(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "status" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "warp.status"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "enable":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "warp.set", Params: map[string]interface{}{"enable": true}, DefaultTimeout: 45 * time.Second}, nil
	case "disable":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "warp.set", Params: map[string]interface{}{"enable": false}, DefaultTimeout: 45 * time.Second}, nil
	case "probe", "test":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "warp.probe", DefaultTimeout: 45 * time.Second}, nil
	case "register":
		p, err := parseSubArgs(args[1:], map[string]bool{"license": true}, nil)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if l := p.stringVal("license"); l != "" {
			params["license"] = l
		}
		return &commandPlan{Method: "warp.register", Params: params, DefaultTimeout: 45 * time.Second}, nil
	case "scan":
		return planWarpScan(args[1:])
	case "noise":
		return planWarpNoise(args[1:])
	case "reset":
		return planWarpReset(args[1:])
	case "set":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{
				"enable":             true,
				"mode":               true,
				"routing":            true,
				"server":             true,
				"port":               true,
				"clean-ip":           true,
				"mtu":                true,
				"udp":                true,
				"remote-dns-resolve": true,
				"dialer":             true,
				"proxy-name":         true,
				"group-name":         true,
				"license":            true,
				"private-key":        true,
				"public-key":         true,
				"peer-public-key":    true,
				"ip":                 true,
				"ipv6":               true,
				"reserved":           true,
				"custom-rules":       true,
			},
			nil,
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		for flagName, jsonKey := range map[string]string{
			"enable":             "enable",
			"udp":                "udp",
			"remote-dns-resolve": "remoteDnsResolve",
		} {
			if b, ok, err := p.boolVal(flagName); err != nil {
				return nil, usageErr("%v", err)
			} else if ok {
				params[jsonKey] = b
			}
		}
		if n, ok, err := p.intVal("port"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["port"] = n
		}
		if n, ok, err := p.intVal("mtu"); err != nil {
			return nil, usageErr("%v", err)
		} else if ok {
			params["mtu"] = n
		}
		for flagName, jsonKey := range map[string]string{
			"mode":            "mode",
			"routing":         "routingMode",
			"server":          "server",
			"clean-ip":        "cleanIp",
			"dialer":          "defaultDialerProxy",
			"proxy-name":      "proxyName",
			"group-name":      "dedicatedGroupName",
			"license":         "licenseKey",
			"private-key":     "privateKey",
			"public-key":      "publicKey",
			"peer-public-key": "peerPublicKey",
			"ip":              "ip",
			"ipv6":            "ipv6",
		} {
			if p.hasFlag(flagName) {
				params[jsonKey] = p.stringVal(flagName)
			}
		}
		if p.hasFlag("reserved") {
			raw := strings.TrimSpace(p.stringVal("reserved"))
			var nums []int
			if raw != "" {
				for _, part := range strings.Split(raw, ",") {
					n, err := strconv.Atoi(strings.TrimSpace(part))
					if err != nil || n < 0 || n > 255 {
						return nil, usageErr("invalid --reserved %q (expected 3 byte integers like 1,2,3)", raw)
					}
					nums = append(nums, n)
				}
			}
			params["reserved"] = nums
		}
		if p.hasFlag("custom-rules") {
			raw := p.stringVal("custom-rules")
			var rules []string
			if strings.TrimSpace(raw) != "" {
				for _, r := range strings.Split(raw, ";") {
					if t := strings.TrimSpace(r); t != "" {
						rules = append(rules, t)
					}
				}
			}
			params["customRules"] = rules
		}
		if len(params) == 0 {
			return nil, usageErr("provide at least one option to warp set")
		}
		return &commandPlan{Method: "warp.set", Params: params, DefaultTimeout: 45 * time.Second}, nil
	default:
		return nil, usageErr("unknown warp subcommand %q (expected status, enable, disable, set, probe, register, scan, noise, reset)", args[0])
	}
}

func planScript(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" {
		if len(args) > 1 {
			if _, err := parsePositionalOnly(args[1:]); err != nil {
				return nil, err
			}
		}
		return &commandPlan{Method: "script.list"}, nil
	}
	switch strings.ToLower(args[0]) {
	case "get", "cat", "show":
		p, err := parseSubArgs(args[1:], map[string]bool{"target": true, "out": true}, nil)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), firstPositional(p.Positional)); t != "" {
			params["target"] = t
		}
		plan := &commandPlan{Method: "script.get", Params: params}
		if out := p.stringVal("out"); out != "" {
			plan.OutFile = out
		}
		return plan, nil
	case "use":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli script use <id|label|none> [--allow-unsafe]")
		}
		return &commandPlan{
			Method:         "script.use",
			Params:         map[string]interface{}{"target": pos[0]},
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "set":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"label": true, "file": true, "content": true},
			map[string]bool{"use": true},
		)
		if err != nil {
			return nil, err
		}
		label := p.stringVal("label")
		if label == "" {
			return nil, usageErr("usage: fluxora-cli script set --label <name> (--file <path> | --content <js>) [--use] --allow-unsafe")
		}
		params := map[string]interface{}{"label": label, "use": p.Bools["use"]}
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
		return &commandPlan{Method: "script.set", Params: params, DefaultTimeout: 45 * time.Second}, nil
	case "sync", "import":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"target": true, "url": true, "label": true},
			map[string]bool{"use": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), firstPositional(p.Positional)); t != "" {
			params["target"] = t
		}
		if u := p.stringVal("url"); u != "" {
			params["url"] = u
		}
		if l := p.stringVal("label"); l != "" {
			params["label"] = l
		}
		if p.Bools["use"] {
			params["use"] = true
		}
		if params["target"] == nil && params["url"] == nil {
			return nil, usageErr("usage: fluxora-cli script sync ([target] | --url <url> [--label L] [--use]) --allow-unsafe")
		}
		return &commandPlan{
			Method:         "script.sync",
			Params:         params,
			DefaultTimeout: 60 * time.Second,
		}, nil
	case "options", "opts":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"target": true, "set": true},
			map[string]bool{"clear": true, "replace": true},
		)
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if t := firstNonEmpty(p.stringVal("target"), firstPositional(p.Positional)); t != "" {
			params["target"] = t
		}
		if p.Bools["clear"] {
			params["clear"] = true
		}
		if p.Bools["replace"] {
			params["replace"] = true
		}
		if sets := p.allStrings("set"); len(sets) > 0 {
			optMap := map[string]interface{}{}
			for _, item := range sets {
				idx := strings.IndexByte(item, '=')
				if idx <= 0 {
					return nil, usageErr("invalid --set %q (expected key=true|false)", item)
				}
				k := strings.TrimSpace(item[:idx])
				b, err := parseBoolStrict(item[idx+1:])
				if err != nil {
					return nil, usageErr("invalid boolean in --set %q: %v", item, err)
				}
				optMap[k] = b
			}
			params["set"] = optMap
		}
		return &commandPlan{
			Method:         "script.options",
			Params:         params,
			DefaultTimeout: 45 * time.Second,
		}, nil
	case "delete", "remove", "rm":
		pos, err := parsePositionalOnly(args[1:])
		if err != nil {
			return nil, err
		}
		if len(pos) < 1 {
			return nil, usageErr("usage: fluxora-cli script delete <id|label> --allow-unsafe")
		}
		return &commandPlan{
			Method:         "script.delete",
			Params:         map[string]interface{}{"target": pos[0]},
			DefaultTimeout: 45 * time.Second,
		}, nil
	default:
		return nil, usageErr("unknown script subcommand %q (expected list, get, use, set, sync, options, delete)", args[0])
	}
}

func planLogs(args []string) (*commandPlan, error) {
	if len(args) == 0 || strings.ToLower(args[0]) == "list" || strings.HasPrefix(args[0], "-") {
		sub := args
		if len(sub) > 0 && strings.ToLower(sub[0]) == "list" {
			sub = sub[1:]
		}
		p, err := parseSubArgs(
			sub,
			map[string]bool{"limit": true, "level": true, "query": true, "interval": true},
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
		if v := p.stringVal("level"); v != "" {
			params["level"] = v
		}
		if v := p.stringVal("query"); v != "" {
			params["query"] = v
		}
		plan := &commandPlan{Method: "logs.list", Params: params}
		if p.Bools["follow"] || p.Bools["f"] {
			iv, err := parseFollowInterval(p.stringVal("interval"))
			if err != nil {
				return nil, err
			}
			plan.Follow = &followSpec{Mode: "logs", Interval: iv}
		}
		return plan, nil
	}
	if strings.ToLower(args[0]) == "clear" {
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "logs.clear"}, nil
	}
	return nil, usageErr("usage: fluxora-cli logs [list --limit N --level L --query Q --follow | clear]")
}

func planApp(args []string) (*commandPlan, error) {
	if len(args) == 0 {
		return nil, usageErr("usage: fluxora-cli app <show|restart|exit|launch|local-ip|check-update>")
	}
	switch strings.ToLower(args[0]) {
	case "show":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "app.show"}, nil
	case "restart":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "app.restart"}, nil
	case "exit", "quit":
		if _, err := parsePositionalOnly(args[1:]); err != nil {
			return nil, err
		}
		return &commandPlan{Method: "app.exit"}, nil
	case "local-ip", "localip":
		p, err := parseSubArgs(args[1:], nil, map[string]bool{"cached": true})
		if err != nil {
			return nil, err
		}
		return &commandPlan{
			Method: "app.localIp",
			Params: map[string]interface{}{"refresh": !p.Bools["cached"]},
		}, nil
	case "check-update", "update-check":
		p, err := parseSubArgs(args[1:], nil, map[string]bool{"prerelease": true})
		if err != nil {
			return nil, err
		}
		params := map[string]interface{}{}
		if p.Bools["prerelease"] {
			params["prerelease"] = true
		}
		return &commandPlan{
			Method:         "app.checkUpdate",
			Params:         params,
			DefaultTimeout: 30 * time.Second,
		}, nil
	case "launch", "start":
		p, err := parseSubArgs(
			args[1:],
			map[string]bool{"exe": true, "wait-timeout": true},
			map[string]bool{"wait": true},
		)
		if err != nil {
			return nil, err
		}
		waitTimeout := 20 * time.Second
		if raw := p.stringVal("wait-timeout"); raw != "" {
			d, err := time.ParseDuration(raw)
			if err != nil {
				return nil, usageErr("invalid --wait-timeout %q: %v", raw, err)
			}
			waitTimeout = d
		}
		exe := p.stringVal("exe")
		wait := p.Bools["wait"]
		return &commandPlan{
			LocalExec: func(opts clientOptions, dryRun bool) (map[string]interface{}, error) {
				return launchFluxoraApp(opts, exe, wait, waitTimeout, dryRun)
			},
		}, nil
	default:
		return nil, usageErr("unknown app subcommand %q (expected show, restart, exit, launch, local-ip, check-update)", args[0])
	}
}
