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
	case "core.health":
		printCoreHealthText(w, m)
	case "setting.list":
		printSettingListText(w, m)
	case "proxy.groups":
		printProxyGroupsText(w, m)
	case "proxy.list":
		printProxyListText(w, m)
	case "profile.list":
		printProfileListText(w, m)
	case "profile.nodes.list":
		printProfileNodesListText(w, m)
	case "profile.export":
		printRawContentOrPretty(w, m, raw)
	case "profile.yaml.get":
		printRawContentOrPretty(w, m, raw)
	case "aggregate.status":
		printAggregateStatusText(w, m)
	case "aggregate.report":
		printAggregateReportText(w, m)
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
	case "connections.list":
		printConnectionsListText(w, m)
	case "requests.list":
		printRequestsListText(w, m)
	case "traffic.get":
		printTrafficText(w, m)
	case "diag.ip":
		printDiagIpText(w, m)
	case "diag.speedtest":
		printDiagSpeedtestText(w, m)
	case "diag.unlock":
		printUnlockText(w, m)
	case "chain.status":
		printChainStatusText(w, m)
	case "warp.status":
		printWarpStatusText(w, m)
	case "script.list":
		printScriptListText(w, m)
	case "script.get":
		printRawContentOrPretty(w, m, raw)
	case "logs.list":
		printLogsListText(w, m)
	case "system.helper":
		printSystemHelperText(w, m)
	case "webdav.status":
		printWebDavStatusText(w, m)
	case "webdav.list":
		printWebDavListText(w, m)
	case "backup.export", "backup.restore":
		printBackupText(w, m)
	default:
		prettyPrint(w, raw)
	}
}

func printRawContentOrPretty(w io.Writer, m map[string]interface{}, raw json.RawMessage) {
	if content, ok := m["content"].(string); ok {
		_, _ = io.WriteString(w, content)
		if !strings.HasSuffix(content, "\n") {
			_, _ = io.WriteString(w, "\n")
		}
		return
	}
	prettyPrint(w, raw)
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

func printCoreHealthText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "State:      %v (running=%v)\n", m["state"], m["isRunning"])
	if m["latencyMs"] != nil {
		fmt.Fprintf(w, "Latency:    %v ms\n", m["latencyMs"])
	}
	if m["checkedAt"] != nil {
		fmt.Fprintf(w, "Checked At: %v\n", m["checkedAt"])
	}
	if m["error"] != nil {
		fmt.Fprintf(w, "Error:      %v\n", m["error"])
	}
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
		fmt.Fprintf(w, "%-36s %-10s = %v%s\n", row["key"], row["type"], row["value"], tag)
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

func printProxyListText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Group: %v (%v) -> %v\n", m["group"], m["type"], m["selected"])
	nodes, ok := m["proxies"].([]interface{})
	if !ok {
		return
	}
	for _, item := range nodes {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		mark := " "
		if row["isSelected"] == true {
			mark = "*"
		}
		delay := "-"
		if d := row["delayMs"]; d != nil {
			delay = fmt.Sprintf("%vms", d)
		}
		fmt.Fprintf(w, "%s %-32v type=%-12v delay=%s\n", mark, row["name"], row["type"], delay)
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

func printProfileNodesListText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Profile: %v (%v/%v nodes)\n", m["profileLabel"], m["returned"], m["total"])
	nodes, ok := m["nodes"].([]interface{})
	if !ok {
		return
	}
	for _, item := range nodes {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		renamed := ""
		if row["renamedTo"] != nil && fmt.Sprint(row["renamedTo"]) != "" {
			renamed = fmt.Sprintf(" -> %v", row["renamedTo"])
		}
		fmt.Fprintf(w, "- %-28v type=%-10v %v:%v%s\n", row["name"], row["type"], row["server"], row["port"], renamed)
	}
}

func printAggregateStatusText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Active Aggregate: %v (mode=%v)\n", m["currentAggregateId"], m["mode"])
	items, ok := m["aggregates"].([]interface{})
	if !ok || len(items) == 0 {
		fmt.Fprintln(w, "(no aggregates)")
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		mark := " "
		if row["isCurrent"] == true {
			mark = "*"
		}
		fmt.Fprintf(w, "%s %-22v id=%-14v mode=%-8v members=%v\n", mark, row["name"], row["id"], row["mode"], row["memberIds"])
	}
}

func printAggregateReportText(w io.Writer, m map[string]interface{}) {
	if m["hasReport"] != true {
		fmt.Fprintln(w, "(no aggregate merge report recorded yet)")
		return
	}
	if m["isEmpty"] == true {
		fmt.Fprintln(w, "Aggregate merge report: clean (no conflicts or dropped items)")
		return
	}
	if renames, ok := m["groupRenames"].([]interface{}); ok && len(renames) > 0 {
		fmt.Fprintf(w, "Group Renames (%d):\n", len(renames))
		for _, item := range renames {
			if row, ok := item.(map[string]interface{}); ok {
				fmt.Fprintf(w, "  - [%v] %v -> %v\n", row["alias"], row["from"], row["to"])
			}
		}
	}
	if dropped, ok := m["droppedRules"].([]interface{}); ok && len(dropped) > 0 {
		fmt.Fprintf(w, "Dropped Rules (%d):\n", len(dropped))
		for _, r := range dropped {
			fmt.Fprintf(w, "  - %v\n", r)
		}
	}
	if dropped, ok := m["droppedGroupProxies"].([]interface{}); ok && len(dropped) > 0 {
		fmt.Fprintf(w, "Dropped Group Proxies (%d):\n", len(dropped))
		for _, r := range dropped {
			fmt.Fprintf(w, "  - %v\n", r)
		}
	}
	if skipped, ok := m["skippedProviders"].([]interface{}); ok && len(skipped) > 0 {
		fmt.Fprintf(w, "Skipped Providers (%d):\n", len(skipped))
		for _, r := range skipped {
			fmt.Fprintf(w, "  - %v\n", r)
		}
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
	if scope := m["scope"]; scope != nil && fmt.Sprint(scope) != "" && fmt.Sprint(scope) != "profile" {
		fmt.Fprintf(w, "Scope: %v target=%v (enable=%v, type=%v, count=%v)\n", scope, m["target"], m["enable"], m["type"], m["count"])
	} else {
		fmt.Fprintf(w, "Profile: %v (enable=%v, type=%v, count=%v)\n", m["profileLabel"], m["enable"], m["type"], m["count"])
	}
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

func printConnectionsListText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Connections: %v/%v\n", m["returned"], m["total"])
	items, ok := m["connections"].([]interface{})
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
		fmt.Fprintf(w, "- %-8v %-4v %v:%v  up=%v down=%v  rule=%v  proc=%v  chains=%v\n",
			row["id"], row["network"], host, row["destinationPort"],
			row["upload"], row["download"], row["rule"], row["process"], row["chains"])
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

func printDiagIpText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "IP:          %v (viaProxyPort=%v)\n", m["ip"], m["viaProxyPort"])
	if pub, ok := m["publicIp"].(map[string]interface{}); ok {
		fmt.Fprintf(w, "Location:    %v / %v / %v (ISP=%v)\n", pub["country"], pub["regionName"], pub["city"], pub["isp"])
		if pub["as"] != nil || pub["org"] != nil {
			fmt.Fprintf(w, "ASN:         %v (%v)\n", pub["as"], pub["org"])
		}
	}
	if rep, ok := m["reputation"].(map[string]interface{}); ok {
		fmt.Fprintf(w, "Reputation:  risk=%v score=%v proxy=%v vpn=%v hosting=%v\n",
			rep["riskLevel"], rep["riskScore"], rep["isProxy"], rep["isVpn"], rep["isHosting"])
	}
}

func printDiagSpeedtestText(w io.Writer, m map[string]interface{}) {
	if m["running"] != nil {
		fmt.Fprintf(w, "Running:   %v\n", m["running"])
	}
	if m["outbound"] != nil {
		fmt.Fprintf(w, "Outbound:  %v\n", m["outbound"])
	}
	if m["downloadMbps"] != nil || m["uploadMbps"] != nil {
		fmt.Fprintf(w, "Download:  %v Mbps\n", m["downloadMbps"])
		fmt.Fprintf(w, "Upload:    %v Mbps\n", m["uploadMbps"])
	}
	if m["latencyMs"] != nil {
		fmt.Fprintf(w, "Latency:   %v ms (jitter=%v ms)\n", m["latencyMs"], m["jitterMs"])
	}
	if m["server"] != nil {
		fmt.Fprintf(w, "Server:    %v\n", m["server"])
	}
	if m["error"] != nil && fmt.Sprint(m["error"]) != "" {
		fmt.Fprintf(w, "Error:     %v\n", m["error"])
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

func printChainStatusText(w io.Writer, m map[string]interface{}) {
	cfg, _ := m["config"].(map[string]interface{})
	if cfg == nil {
		cfg = m
	}
	fmt.Fprintf(w, "Chain:     enabled=%v  hopMode=%v\n", cfg["enable"], cfg["hopMode"])
	fmt.Fprintf(w, "Front:     %v (dialer=%v)\n", cfg["effectiveFrontHops"], cfg["defaultDialerProxy"])
	fmt.Fprintf(w, "Exit:      %v (group=%v)\n", cfg["effectiveExitNode"], cfg["dedicatedGroupName"])
	if lps, ok := cfg["landingProxies"].([]interface{}); ok {
		fmt.Fprintf(w, "Landings:  %d configured\n", len(lps))
		for _, item := range lps {
			if row, ok := item.(map[string]interface{}); ok {
				fmt.Fprintf(w, "  - %-20v %-6v %v:%v enabled=%v\n", row["name"], row["protocol"], row["server"], row["port"], row["enable"])
			}
		}
	}
}

func printWarpStatusText(w io.Writer, m map[string]interface{}) {
	cfg, _ := m["config"].(map[string]interface{})
	if cfg == nil {
		cfg = m
	}
	fmt.Fprintf(w, "WARP:      enabled=%v  mode=%v  routing=%v\n", cfg["enable"], cfg["mode"], cfg["routingMode"])
	fmt.Fprintf(w, "Endpoint:  %v:%v (mtu=%v, udp=%v, hasKeys=%v)\n",
		cfg["effectiveServer"], cfg["effectivePort"], cfg["mtu"], cfg["udp"], cfg["hasKeys"])
	fmt.Fprintf(w, "Account:   type=%v  id=%v\n", cfg["accountType"], cfg["accountId"])
	if rep, ok := m["latestReport"].(map[string]interface{}); ok {
		fmt.Fprintf(w, "LastProbe: active=%v type=%v ip=%v colo=%v latency=%vms\n",
			rep["isWarpActive"], rep["warpType"], rep["ip"], rep["colo"], rep["latencyMs"])
	}
}

func printScriptListText(w io.Writer, m map[string]interface{}) {
	items, ok := m["scripts"].([]interface{})
	if !ok || len(items) == 0 {
		fmt.Fprintln(w, "(no scripts)")
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		mark := " "
		if row["isCurrent"] == true {
			mark = "*"
		}
		fmt.Fprintf(w, "%s %-24v id=%-15v compat=%-5v url=%v\n",
			mark, row["label"], row["id"], row["compatible"], row["url"])
	}
}

func printLogsListText(w io.Writer, m map[string]interface{}) {
	items, ok := m["logs"].([]interface{})
	if !ok || len(items) == 0 {
		fmt.Fprintln(w, "(no logs)")
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		fmt.Fprintf(w, "%v [%-7v] %v\n", row["time"], row["level"], row["payload"])
	}
}

func printSystemHelperText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Platform:   %v\n", m["platform"])
	if m["serviceName"] != nil {
		fmt.Fprintf(w, "Service:    %v (status=%v, elevated=%v)\n", m["serviceName"], m["status"], m["isElevated"])
		fmt.Fprintf(w, "Pipe:       %v\n", m["pipeName"])
		fmt.Fprintf(w, "Helper:     %v (exists=%v)\n", m["helperPath"], m["helperExists"])
	}
	fmt.Fprintf(w, "Core:       %v (exists=%v)\n", m["corePath"], m["coreExists"])
	if m["coreSha256"] != nil {
		fmt.Fprintf(w, "Core SHA:   %v\n", m["coreSha256"])
	}
}

func printWebDavStatusText(w io.Writer, m map[string]interface{}) {
	fmt.Fprintf(w, "Configured: %v\n", m["configured"])
	if m["configured"] == true {
		fmt.Fprintf(w, "URI:        %v\n", m["uri"])
		fmt.Fprintf(w, "User:       %v\n", m["user"])
		fmt.Fprintf(w, "File Name:  %v\n", m["fileName"])
	}
	if m["reachable"] != nil {
		fmt.Fprintf(w, "Reachable:  %v\n", m["reachable"])
	}
}

func printWebDavListText(w io.Writer, m map[string]interface{}) {
	items, ok := m["entries"].([]interface{})
	if !ok || len(items) == 0 {
		fmt.Fprintln(w, "(no WebDAV backup entries)")
		return
	}
	for _, item := range items {
		row, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		fmt.Fprintf(w, "- %-32v size=%-10v encrypted=%-5v modified=%v\n",
			row["name"], row["size"], row["encrypted"], row["modified"])
	}
}

func printBackupText(w io.Writer, m map[string]interface{}) {
	if m["file"] != nil {
		fmt.Fprintf(w, "File:       %v\n", m["file"])
	}
	if m["encrypted"] != nil {
		fmt.Fprintf(w, "Encrypted:  %v\n", m["encrypted"])
	}
	if m["bytes"] != nil {
		fmt.Fprintf(w, "Bytes:      %v\n", m["bytes"])
	}
	if m["restored"] != nil {
		fmt.Fprintf(w, "Restored:   %v (option=%v, profiles=%v)\n", m["restored"], m["option"], m["profilesCount"])
	}
}

func rootHelpText() string {
	return `fluxora-cli - Local control CLI for Fluxora (AI & automation friendly)

Usage:
  fluxora-cli [global-flags] <command> [subcommand] [args...]
  fluxora-cli help <command>
  fluxora-cli <command> --help

Global Flags (may appear before or after subcommands):
  --json                  Output structured JSON envelope (default when non-TTY)
  --text                  Output human-readable text
  --compact               Compact single-line JSON output
  --data-dir <path>       Override Fluxora data directory (env: FLUXORA_DATA_DIR)
  --identity <name>       Target identity: release | dev | hosttest (env: FLUXORA_IDENTITY)
  --timeout <duration>    RPC timeout, e.g. 30s, 2m
  --dry-run               Validate and preview changes without applying
  --show-secrets          Explicitly reveal redacted secrets, tokens, keys, URLs
  --allow-unsafe          Explicitly allow high-risk changes (allowLan, externalController, secrets/auth, JS scripts, raw YAML, backup restore, WebDAV set, Windows service/network-fix)
  -v, --version           Print CLI version
  -h, --help              Show this help (or per-command help when given after a command)

Commands:
  status                                           Show runtime status, ports, sysproxy/TUN readback, active profile
  schema                                           Dump full machine-readable RPC methods & settings schema
  completion <bash|zsh|fish|powershell>            Generate shell completion script
  core <start|stop|restart|status|health|gc>       Control Mihomo core lifecycle, health probe, and GC
  mode [get | set <rule|global|direct>]            Read or switch outbound routing mode
  sysproxy [get | on | off]                        Read or set desktop system proxy (with OS readback)
  tun [get | on | off]                             Read or set TUN interface (with OS readback)
  dns flush                                        Flush core DNS cache
  fakeip flush                                     Flush core Fake-IP pool
  connections list [--watch] | close               Inspect, watch, or close active connections
  requests list [--follow] | clear                 Inspect, tail, or clear historical request tracker
  traffic [get [--watch] | reset]                  Read, watch, or reset traffic/memory/core stats
  proxy groups|list|select|delay                   Manage proxy groups, selections, and latency tests
  setting list|get|set|patch                       Inspect or atomically update typed Fluxora settings
  profile list|current|use|update|add|delete|reorder|edit|export|age|yaml|nodes|chain
                                                   Manage subscriptions, raw YAML, manual nodes, Age keys & per-profile chain
  aggregate status|report|create|update|use|delete Manage multi-subscription aggregates and merge reports
  provider list|update|sideload                    Inspect, update, or side-load external proxy/rule providers
  geo list|update                                  Inspect or update GeoSite/MMDB/ASN databases
  tunnel list|add|remove                           Manage Clash port-forwarding tunnels
  rule list|enable|disable|add|remove|replace      Manage per-profile or aggregate override rules
  fixed list|catalog|set|enable|disable|remove|retry|probe
                                                   Manage fixed local proxy ports
  chain status|enable|disable|set|landing|fallback|diagnostic|support-package|probe
                                                   Manage chain proxy, landing import/prune/residential check & diagnostics
  warp status|enable|disable|set|probe|register|scan|noise|reset
                                                   Manage Cloudflare WARP, clean IP scan, noise & keys
  diag speedtest|ip|unlock                         Run speed test, public IP/reputation lookup, and media/AI unlock checks
  backup export|restore                            Export or restore local (optionally AES-256-GCM encrypted) backups
  webdav status|set|list|backup|restore            Configure and sync backups with WebDAV
  script list|get|use|set|sync|options|delete      Manage JS override scripts (writes require --allow-unsafe)
  logs list [--follow] | clear                     Read, tail, or clear core & app logs
  system helper|loopback                           Inspect/manage Windows helper service or UWP loopback manager
  app show|restart|exit|launch|local-ip|check-update
                                                   Control desktop app window, launch, local IP & update checks
  rpc <method> [json-params]                       Send a raw JSON-RPC method call

Exit Codes:
  0  Success
  1  Runtime / core / application error
  2  Invalid usage, validation error, or unsafe operation denied
  3  Fluxora not running or control channel unreachable
  4  Control channel unauthorized or protocol version mismatch
`
}
