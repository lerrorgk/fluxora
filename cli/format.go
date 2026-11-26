package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"
)

func isStdoutTerminal() bool {
	fi, err := os.Stdout.Stat()
	if err != nil {
		return false
	}
	return (fi.Mode() & os.ModeCharDevice) != 0
}

func writeJSONEnvelope(w io.Writer, ok bool, data interface{}, errObj *rpcError, compact bool) {
	env := map[string]interface{}{
		"ok": ok,
	}
	if ok {
		env["data"] = data
	} else if errObj != nil {
		env["error"] = errObj
	}
	var out []byte
	var err error
	if compact {
		out, err = json.Marshal(env)
	} else {
		out, err = json.MarshalIndent(env, "", "  ")
	}
	if err != nil {
		fmt.Fprintf(w, `{"ok":false,"error":{"code":"ENCODE_ERROR","message":%q}}`+"\n", err.Error())
		return
	}
	_, _ = w.Write(out)
	_, _ = w.Write([]byte("\n"))
}

func writeHumanOutput(w io.Writer, method string, raw json.RawMessage) {
	var decoded interface{}
	if err := json.Unmarshal(raw, &decoded); err != nil {
		_, _ = w.Write(raw)
		_, _ = w.Write([]byte("\n"))
		return
	}

	m, isMap := decoded.(map[string]interface{})
	if !isMap {
		prettyPrint(w, raw)
		return
	}

	switch method {
	case "status":
		printStatusText(w, m)
	case "setting.list":
		printSettingListText(w, m)
	case "proxy.groups":
		printProxyGroupsText(w, m)
	case "profile.list":
		printProfileListText(w, m)
	case "fixed.list":
		printFixedListText(w, m)
	case "rule.list":
		printRuleListText(w, m)
	case "provider.list":
		printProviderListText(w, m)
	case "geo.list":
		printGeoListText(w, m)
	case "tunnel.list":
		printTunnelListText(w, m)
	case "requests.list":
		printRequestsListText(w, m)
	case "traffic.get":
		printTrafficText(w, m)
	case "diag.unlock":
		printUnlockText(w, m)
	case "profile.yaml.get":
		if content, ok := m["content"].(string); ok {
			_, _ = io.WriteString(w, content)
			if !strings.HasSuffix(content, "\n") {
				_, _ = io.WriteString(w, "\n")
			}
		} else {
			prettyPrint(w, raw)
		}
	default:
		prettyPrint(w, raw)
	}
}

func prettyPrint(w io.Writer, raw json.RawMessage) {
	var buf bytes.Buffer
	if err := json.Indent(&buf, raw, "", "  "); err != nil {
		_, _ = w.Write(raw)
		_, _ = w.Write([]byte("\n"))
		return
	}
	_, _ = w.Write(buf.Bytes())
	_, _ = w.Write([]byte("\n"))
}

func printStatusText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Running:     %v (coreAlive=%v, uptime=%vs)\n", m["running"], m["coreProcessAlive"], m["uptimeSeconds"])
	fmt.Fprintf(w, "Mode:        %v\n", m["mode"])
	if ports, ok := m["ports"].(map[string]interface{}); ok {
		fmt.Fprintf(w, "Mixed Port:  %v (configured=%v, allowLan=%v)\n", ports["effectiveMixedPort"], ports["configuredMixedPort"], ports["allowLan"])
		fmt.Fprintf(w, "Controller:  %v (configured=%v)\n", ports["effectiveExternalController"], ports["externalControllerConfigured"])
	}
	if sp, ok := m["systemProxy"].(map[string]interface{}); ok {
		fmt.Fprintf(w, "SysProxy:    desired=%v actual=%v (%v:%v)\n", sp["desired"], sp["actual"], sp["host"], sp["port"])
	}
	if tun, ok := m["tun"].(map[string]interface{}); ok {
		fmt.Fprintf(w, "TUN:         desired=%v actual=%v (iface=%v)\n", tun["desired"], tun["actual"], tun["interfaceName"])
	}
	if pr, ok := m["currentProfile"].(map[string]interface{}); ok {
		fmt.Fprintf(w, "Profile:     %v (id=%v)\n", pr["label"], pr["id"])
	} else {
		fmt.Fprintf(w, "Profile:     <none>\n")
	}
	fmt.Fprintf(w, "Data Dir:    %v (identity=%v, portable=%v)\n", m["dataDir"], m["identity"], m["isPortable"])
}

func printSettingListText(w io.Writer, m map[string]interface{}) {
	items, ok := m["settings"].([]interface{})
	if !ok {
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		flags := []string{}
		if row["unsafe"] == true {
			flags = append(flags, "unsafe")
		}
		if row["secret"] == true {
			flags = append(flags, "secret")
		}
		tag := ""
		if len(flags) > 0 {
			tag = " [" + strings.Join(flags, ",") + "]"
		}
		fmt.Fprintf(w, "%-34s %-10s = %v%s\n", row["key"], row["type"], row["value"], tag)
	}
}

func printProxyGroupsText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Mode: %v\n", m["mode"])
	groups, ok := m["groups"].([]interface{})
	if !ok {
		return
	}
	for _, g := range groups {
		row, ok := g.(map[string]interface{})
		if !ok {
			continue
		}
		fmt.Fprintf(w, "- %-22s (%-11v, %3v) -> %v\n", row["name"], row["type"], row["count"], row["selected"])
	}
}

func printProfileListText(w io.Writer, m map[string]interface{}) {
	profiles, ok := m["profiles"].([]interface{})
	if !ok {
		return
	}
	for _, item := range profiles {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		mark := " "
		if row["isCurrent"] == true {
			mark = "*"
		}
		fmt.Fprintf(w, "%s %-24v id=%-15v type=%-4v rules=%v\n", mark, row["label"], row["id"], row["type"], row["overrideRulesCount"])
	}
}

func printFixedListText(w io.Writer, m map[string]interface{}) {
	routes, ok := m["routes"].([]interface{})
	if !ok || len(routes) == 0 {
		fmt.Fprintln(w, "(no fixed proxy routes)")
		return
	}
	for _, item := range routes {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		issue := ""
		if row["issue"] != nil && fmt.Sprint(row["issue"]) != "" {
			issue = fmt.Sprintf(" ISSUE=%v", row["issue"])
		}
		fmt.Fprintf(w, "127.0.0.1:%-5v enabled=%-5v name=%q%s\n", row["port"], row["enabled"], row["name"], issue)
	}
}

func printRuleListText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Profile: %v (enable=%v, type=%v, count=%v)\n", m["profileLabel"], m["enable"], m["type"], m["count"])
	rules, ok := m["rules"].([]interface{})
	if !ok {
		return
	}
	// Preserve deterministic index order.
	sort.SliceStable(rules, func(i, j int) bool { return i < j })
	for _, item := range rules {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		fmt.Fprintf(w, "  [%v] %v (id=%v)\n", row["index"], row["value"], row["id"])
	}
}

func printProviderListText(w io.Writer, m map[string]interface{}) {
	items, ok := m["providers"].([]interface{})
	if !ok || len(items) == 0 {
		fmt.Fprintln(w, "(no external providers)")
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		fmt.Fprintf(w, "- %-24v type=%-6v vehicle=%-6v count=%-4v updated=%v\n",
			row["name"], row["type"], row["vehicleType"], row["count"], row["updateAt"])
	}
}

func printGeoListText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Loader: %v\n", m["geodataLoader"])
	items, ok := m["files"].([]interface{})
	if !ok {
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		size := "-"
		if row["exists"] == true && row["sizeBytes"] != nil {
			size = fmt.Sprintf("%v bytes", row["sizeBytes"])
		}
		fmt.Fprintf(w, "- %-8v %-16v exists=%-5v size=%-14s modified=%v\n",
			row["key"], row["fileName"], row["exists"], size, row["lastModified"])
	}
}

func printTunnelListText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Override Tunnel: %v (count=%v)\n", m["overrideTunnel"], m["count"])
	items, ok := m["tunnels"].([]interface{})
	if !ok || len(items) == 0 {
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		fmt.Fprintf(w, "  [%v] %v (id=%v)\n", row["index"], row["display"], row["id"])
	}
}

func printRequestsListText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Requests: %v/%v\n", m["returned"], m["total"])
	items, ok := m["requests"].([]interface{})
	if !ok {
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		host := row["host"]
		if host == nil || fmt.Sprint(host) == "" {
			host = row["destinationIP"]
		}
		fmt.Fprintf(w, "- %-4v %v:%v  rule=%v(%v)  proc=%v  chains=%v\n",
			row["network"], host, row["destinationPort"], row["rule"], row["rulePayload"], row["process"], row["chains"])
	}
}

func printTrafficText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Running: %v\n", m["running"])
	fmt.Fprintf(w, "Rate:    up=%v B/s  down=%v B/s\n", m["upBps"], m["downBps"])
	fmt.Fprintf(w, "Total:   up=%v B    down=%v B\n", m["totalUpBytes"], m["totalDownBytes"])
	fmt.Fprintf(w, "Memory:  %v B\n", m["memoryBytes"])
	if cs, ok := m["coreStatus"].(map[string]interface{}); ok {
		fmt.Fprintf(w, "Core:    rules=%v proxies=%v groups=%v providers=%v/%v goroutines=%v\n",
			cs["rules"], cs["proxies"], cs["proxyGroups"], cs["proxyProviders"], cs["ruleProviders"], cs["goroutines"])
	}
}

func printUnlockText(w io.Writer, m map[string]interface{}) {
	if plats, ok := m["platforms"].([]interface{}); ok {
		for _, item := range plats {
			if row, ok := item.(map[string]interface{}); ok {
				fmt.Fprintf(w, "- %-16v (%v)\n", row["name"], row["category"])
			}
		}
		return
	}
	fmt.Fprintf(w, "Unlocked: %v/%v\n", m["unlocked"], m["checked"])
	items, ok := m["results"].([]interface{})
	if !ok {
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		fmt.Fprintf(w, "- %-14v %-10v region=%-4v latency=%vms colo=%v\n",
			row["platform"], row["status"], row["region"], row["latencyMs"], row["colo"])
	}
}

func rootHelpText() string {
	return `fluxora-cli - Local control CLI for Fluxora (AI & automation friendly)

Usage:
  fluxora-cli [global-flags] <command> [subcommand] [args...]

Global Flags (may appear before or after subcommands):
  --json                  Output structured JSON envelope (default when non-TTY)
  --text                  Output human-readable text
  --compact               Compact single-line JSON output
  --data-dir <path>       Override Fluxora data directory (env: FLUXORA_DATA_DIR)
  --identity <name>       Target identity: release | dev | hosttest (env: FLUXORA_IDENTITY)
  --timeout <duration>    RPC timeout, e.g. 30s, 2m
  --dry-run               Validate and preview changes without applying
  --show-secrets          Explicitly reveal redacted secrets, tokens, keys, URLs
  --allow-unsafe          Explicitly allow high-risk changes (allowLan, externalController, secrets/auth, JS scripts, raw YAML, backup restore, WebDAV set)
  -v, --version           Print CLI version
  -h, --help              Show this help

Commands:
  status                                           Show runtime status, ports, sysproxy/TUN readback, active profile
  schema                                           Dump full machine-readable RPC methods & settings schema
  core <start|stop|restart|status>                 Control Mihomo core lifecycle
  mode [get | set <rule|global|direct>]            Read or switch outbound routing mode
  sysproxy [get | on | off]                        Read or set desktop system proxy (with OS readback)
  tun [get | on | off]                             Read or set TUN interface (with OS readback)
  dns flush                                        Flush core DNS cache
  fakeip flush                                     Flush core Fake-IP pool
  connections list|close                           Inspect or close active connections
  requests list|clear                              Inspect or clear historical request tracker
  traffic [get | reset]                            Read traffic/memory/core stats or reset counters
  proxy groups|list|select|delay                   Manage proxy groups, selections, and latency tests
  setting list|get|set|patch                       Inspect or atomically update typed Fluxora settings
  profile list|current|use|update|add|delete|edit|yaml|nodes|chain
                                                   Manage subscriptions, raw YAML, manual nodes, overrides & per-profile chain
  aggregate status|create|update|use|delete        Manage multi-subscription aggregates
  provider list|update|sideload                    Inspect, update, or side-load external proxy/rule providers
  geo list|update                                  Inspect or update GeoSite/MMDB/ASN databases
  tunnel list|add|remove                           Manage Clash port-forwarding tunnels
  rule list|enable|disable|add|remove|replace      Manage per-profile override rules
  fixed list|catalog|set|enable|disable|remove|probe
                                                   Manage fixed local proxy ports
  chain status|enable|disable|set|landing|fallback|diagnostic|probe
                                                   Manage chain proxy, landing health, fallback pool & diagnostic export
  warp status|enable|disable|set|probe|register|scan|noise|reset
                                                   Manage Cloudflare WARP, clean IP scan, noise & keys
  diag speedtest|ip|unlock                         Run speed test, public IP/reputation lookup, and media/AI unlock checks
  backup export|restore                            Export or restore local (optionally AES-256-GCM encrypted) backups
  webdav status|set|list|backup|restore            Configure and sync backups with WebDAV
  script list|use|set|delete                       Manage JS override scripts (writes require --allow-unsafe)
  logs list|clear                                  Read or clear core logs
  system helper|loopback                           Inspect Windows helper service or launch UWP loopback manager
  app show|restart|exit|launch                     Control desktop app window & lifecycle
  rpc <method> [json-params]                       Send a raw JSON-RPC method call

Exit Codes:
  0  Success
  1  Runtime / core / application error
  2  Invalid usage, validation error, or unsafe operation denied
  3  Fluxora not running or control channel unreachable
  4  Control channel unauthorized or protocol version mismatch
`
}
