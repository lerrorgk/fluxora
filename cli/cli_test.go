package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func startMockControlServer(t *testing.T, token string, handler func(req rpcRequest) rpcResponse) (string, func()) {
	t.Helper()
	dir := t.TempDir()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen failed: %v", err)
	}
	addr := ln.Addr().(*net.TCPAddr)
	portFile := filepath.Join(dir, "Fluxora.control.port")
	if err := os.WriteFile(portFile, []byte(fmt.Sprintf("%d\n%s\n", addr.Port, token)), 0600); err != nil {
		ln.Close()
		t.Fatalf("write port file failed: %v", err)
	}

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				line, err := bufio.NewReader(c).ReadString('\n')
				if err != nil {
					return
				}
				line = strings.TrimSpace(line)
				prefix := token + " "
				if !strings.HasPrefix(line, prefix) {
					_, _ = c.Write([]byte("error unauthorized\n"))
					return
				}
				rest := strings.TrimSpace(strings.TrimPrefix(line, prefix))
				if !strings.HasPrefix(rest, "rpc ") {
					_, _ = c.Write([]byte("error unknown-command\n"))
					return
				}
				var req rpcRequest
				if err := json.Unmarshal([]byte(strings.TrimPrefix(rest, "rpc ")), &req); err != nil {
					_, _ = c.Write([]byte(`{"v":1,"ok":false,"error":{"code":"INVALID_JSON","message":"bad json"}}` + "\n"))
					return
				}
				resp := handler(req)
				if resp.V == 0 {
					resp.V = rpcProtocolVersion
				}
				if resp.ID == "" {
					resp.ID = req.ID
				}
				raw, _ := json.Marshal(resp)
				_, _ = c.Write(append(raw, '\n'))
			}(conn)
		}
	}()

	return dir, func() { _ = ln.Close() }
}

func TestSettingSetAndGlobalFlagsOrder(t *testing.T) {
	var captured rpcRequest
	dir, stop := startMockControlServer(t, "secret-tok", func(req rpcRequest) rpcResponse {
		captured = req
		return rpcResponse{
			OK:   true,
			Data: json.RawMessage(`{"applied":true}`),
		}
	})
	defer stop()

	var stdout, stderr bytes.Buffer
	code := runCLI(
		[]string{
			"setting", "set",
			"clash.mixedPort=17890",
			"clash.allowLan=true",
			"clash.dns.nameserver=[\"223.5.5.5\",\"119.29.29.29\"]",
			"--allow-unsafe",
			"--dry-run",
			"--data-dir", dir,
			"--json",
		},
		&stdout,
		&stderr,
		true,
	)
	if code != exitOK {
		t.Fatalf("expected exit 0, got %d; stdout=%s stderr=%s", code, stdout.String(), stderr.String())
	}
	if captured.Method != "setting.set" {
		t.Fatalf("expected method setting.set, got %q", captured.Method)
	}
	if !captured.Flags.AllowUnsafe || !captured.Flags.DryRun {
		t.Fatalf("expected AllowUnsafe and DryRun flags to be propagated, got %+v", captured.Flags)
	}
	vals, ok := captured.Params["values"].(map[string]interface{})
	if !ok {
		t.Fatalf("expected params.values map, got %T", captured.Params["values"])
	}
	if vals["clash.mixedPort"] != float64(17890) {
		t.Fatalf("expected mixedPort 17890, got %#v", vals["clash.mixedPort"])
	}
	if vals["clash.allowLan"] != true {
		t.Fatalf("expected allowLan true, got %#v", vals["clash.allowLan"])
	}
	ns, ok := vals["clash.dns.nameserver"].([]interface{})
	if !ok || len(ns) != 2 {
		t.Fatalf("expected 2 nameservers, got %#v", vals["clash.dns.nameserver"])
	}
}

func TestFixedSetAndRuleAddAfterPositionalFlags(t *testing.T) {
	var captured rpcRequest
	dir, stop := startMockControlServer(t, "tok2", func(req rpcRequest) rpcResponse {
		captured = req
		return rpcResponse{OK: true, Data: json.RawMessage(`{"ok":true}`)}
	})
	defer stop()

	var stdout, stderr bytes.Buffer
	code := runCLI(
		[]string{
			"fixed", "set",
			"--port", "10808",
			"--name", "US-Work",
			"--hop", "main:US-01",
			"--hop", "landing:Res-01",
			"--data-dir", dir,
		},
		&stdout,
		&stderr,
		false,
	)
	if code != exitOK {
		t.Fatalf("fixed set failed: exit=%d out=%s", code, stdout.String())
	}
	if captured.Method != "fixed.set" {
		t.Fatalf("expected fixed.set, got %q", captured.Method)
	}
	hops, ok := captured.Params["hops"].([]interface{})
	if !ok || len(hops) != 2 {
		t.Fatalf("expected 2 hops, got %#v", captured.Params["hops"])
	}

	stdout.Reset()
	code = runCLI(
		[]string{
			"rule", "add",
			"DOMAIN-SUFFIX,example.com,DIRECT",
			"--position", "bottom",
			"--profile", "work",
			"--data-dir", dir,
		},
		&stdout,
		&stderr,
		false,
	)
	if code != exitOK {
		t.Fatalf("rule add failed: exit=%d out=%s", code, stdout.String())
	}
	if captured.Method != "rule.add" || captured.Params["position"] != "bottom" || captured.Params["profile"] != "work" {
		t.Fatalf("unexpected rule.add request: %+v", captured)
	}
}

func TestNotRunningAndUnauthorizedExitCodes(t *testing.T) {
	emptyDir := t.TempDir()
	var stdout, stderr bytes.Buffer
	code := runCLI([]string{"status", "--data-dir", emptyDir, "--json"}, &stdout, &stderr, false)
	if code != exitNotRunning {
		t.Fatalf("expected exit %d for not running, got %d (out=%s)", exitNotRunning, code, stdout.String())
	}

	dir, stop := startMockControlServer(t, "expected-token", func(req rpcRequest) rpcResponse {
		return rpcResponse{OK: true, Data: json.RawMessage(`{}`)}
	})
	defer stop()
	portFile := filepath.Join(dir, "Fluxora.control.port")
	raw, _ := os.ReadFile(portFile)
	lines := splitLines(string(raw))
	_ = os.WriteFile(portFile, []byte(lines[0]+"\nwrong-token\n"), 0600)

	stdout.Reset()
	code = runCLI([]string{"status", "--data-dir", dir, "--json"}, &stdout, &stderr, false)
	if code != exitUnauthorized {
		t.Fatalf("expected exit %d for unauthorized, got %d (out=%s)", exitUnauthorized, code, stdout.String())
	}
}

func TestUnsafeDeniedExitCode(t *testing.T) {
	dir, stop := startMockControlServer(t, "tok3", func(req rpcRequest) rpcResponse {
		return rpcResponse{
			OK: false,
			Error: &rpcError{
				Code:    "UNSAFE_OPERATION_DENIED",
				Message: "requires --allow-unsafe",
			},
		}
	})
	defer stop()

	var stdout, stderr bytes.Buffer
	code := runCLI([]string{"setting", "set", "clash.allowLan=true", "--data-dir", dir, "--json"}, &stdout, &stderr, false)
	if code != exitUsage {
		t.Fatalf("expected exit %d for unsafe denied, got %d (out=%s)", exitUsage, code, stdout.String())
	}
}

func TestTier1AndTier2CommandsDispatch(t *testing.T) {
	var captured rpcRequest
	dir, stop := startMockControlServer(t, "tok-ext", func(req rpcRequest) rpcResponse {
		captured = req
		if req.Method == "profile.yaml.get" || req.Method == "profile.export" || req.Method == "script.get" {
			return rpcResponse{OK: true, Data: json.RawMessage(`{"ok":true,"content":"mixed-port: 7890\n"}`)}
		}
		return rpcResponse{OK: true, Data: json.RawMessage(`{"ok":true}`)}
	})
	defer stop()

	outDir := t.TempDir()
	localYamlOut := filepath.Join(outDir, "out.yaml")
	localLinksOut := filepath.Join(outDir, "links.txt")
	localScriptOut := filepath.Join(outDir, "script.js")

	cases := []struct {
		name       string
		args       []string
		wantMethod string
		check      func(t *testing.T, req rpcRequest)
	}{
		{
			name: "profile edit",
			args: []string{
				"profile", "edit", "main",
				"--label", "MainSub",
				"--portal-url", "https://portal.example.com",
				"--portal-label", "MyPortal",
				"--auto-update", "true",
				"--auto-update-minutes", "720",
				"--join-aggregate", "true",
				"--group-switch", "Media=true",
			},
			wantMethod: "profile.edit",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["target"] != "main" || req.Params["label"] != "MainSub" || req.Params["portalUrl"] != "https://portal.example.com" || req.Params["portalLabel"] != "MyPortal" {
					t.Fatalf("unexpected profile.edit params: %#v", req.Params)
				}
				if req.Params["autoUpdateMinutes"] != float64(720) {
					t.Fatalf("unexpected autoUpdateMinutes: %#v", req.Params["autoUpdateMinutes"])
				}
				gs, ok := req.Params["groupSwitches"].(map[string]interface{})
				if !ok || gs["Media"] != true {
					t.Fatalf("unexpected groupSwitches: %#v", req.Params["groupSwitches"])
				}
			},
		},
		{
			name:       "profile yaml effective local out",
			args:       []string{"profile", "yaml", "get", "--effective", "--out", localYamlOut},
			wantMethod: "profile.yaml.get",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["effective"] != true || req.Params["outFile"] != nil {
					t.Fatalf("expected client-side --out not to send server outFile: %#v", req.Params)
				}
				data, err := os.ReadFile(localYamlOut)
				if err != nil || string(data) != "mixed-port: 7890\n" {
					t.Fatalf("expected local out file written, got %q err=%v", string(data), err)
				}
			},
		},
		{
			name:       "profile yaml preview",
			args:       []string{"profile", "yaml", "get", "--preview"},
			wantMethod: "profile.yaml.get",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["preview"] != true {
					t.Fatalf("expected preview=true: %#v", req.Params)
				}
			},
		},
		{
			name:       "profile reorder",
			args:       []string{"profile", "reorder", "subB", "subA"},
			wantMethod: "profile.reorder",
			check: func(t *testing.T, req rpcRequest) {
				order, ok := req.Params["order"].([]interface{})
				if !ok || len(order) != 2 || order[0] != "subB" || order[1] != "subA" {
					t.Fatalf("unexpected profile.reorder params: %#v", req.Params)
				}
			},
		},
		{
			name:       "profile export local out",
			args:       []string{"profile", "export", "main", "--type", "vless", "--out", localLinksOut, "--show-secrets"},
			wantMethod: "profile.export",
			check: func(t *testing.T, req rpcRequest) {
				if !req.Flags.ShowSecrets || req.Params["target"] != "main" || req.Params["type"] != "vless" {
					t.Fatalf("unexpected profile.export request: %+v", req)
				}
				if _, err := os.Stat(localLinksOut); err != nil {
					t.Fatalf("expected exported links file written locally: %v", err)
				}
			},
		},
		{
			name:       "profile age keygen",
			args:       []string{"profile", "age", "keygen"},
			wantMethod: "profile.age",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["action"] != "keygen" {
					t.Fatalf("unexpected profile.age params: %#v", req.Params)
				}
			},
		},
		{
			name:       "profile age pubkey",
			args:       []string{"profile", "age", "pubkey", "AGE-SECRET-KEY-1TEST"},
			wantMethod: "profile.age",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["action"] != "pubkey" || req.Params["secretKey"] != "AGE-SECRET-KEY-1TEST" {
					t.Fatalf("unexpected profile.age pubkey params: %#v", req.Params)
				}
			},
		},
		{
			name:       "profile nodes override",
			args:       []string{"profile", "nodes", "override", "--node", "HK-01", "--set", "udp=true", "--rename", "HK-Fast"},
			wantMethod: "profile.nodes.override",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["node"] != "HK-01" || req.Params["rename"] != "HK-Fast" {
					t.Fatalf("unexpected override params: %#v", req.Params)
				}
				fields, ok := req.Params["fields"].(map[string]interface{})
				if !ok || fields["udp"] != true {
					t.Fatalf("unexpected fields: %#v", req.Params["fields"])
				}
			},
		},
		{
			name:       "profile chain set",
			args:       []string{"profile", "chain", "set", "main", "--pre", "Relay-1", "--landing", "Res-1"},
			wantMethod: "profile.chain.set",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["preProxy"] != "Relay-1" || req.Params["landingProxy"] != "Res-1" {
					t.Fatalf("unexpected profile.chain.set params: %#v", req.Params)
				}
			},
		},
		{
			name:       "core gc force",
			args:       []string{"core", "gc", "--free-os-memory"},
			wantMethod: "core.gc",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["forceFreeOSMemory"] != true {
					t.Fatalf("expected forceFreeOSMemory=true: %#v", req.Params)
				}
			},
		},
		{
			name:       "core health",
			args:       []string{"core", "health"},
			wantMethod: "core.health",
		},
		{
			name:       "aggregate create",
			args:       []string{"aggregate", "create", "--name", "All", "--member", "subA", "--member", "subB", "--mode", "full", "--use"},
			wantMethod: "aggregate.create",
			check: func(t *testing.T, req rpcRequest) {
				members, ok := req.Params["members"].([]interface{})
				if !ok || len(members) != 2 || req.Params["use"] != true {
					t.Fatalf("unexpected aggregate.create params: %#v", req.Params)
				}
			},
		},
		{
			name:       "aggregate report",
			args:       []string{"aggregate", "report"},
			wantMethod: "aggregate.report",
		},
		{
			name:       "rule list aggregate",
			args:       []string{"rule", "list", "--aggregate", "global"},
			wantMethod: "rule.list",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["aggregate"] != "global" {
					t.Fatalf("unexpected rule.list aggregate params: %#v", req.Params)
				}
			},
		},
		{
			name:       "fixed retry",
			args:       []string{"fixed", "retry", "10808"},
			wantMethod: "fixed.retry",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["port"] != float64(10808) {
					t.Fatalf("unexpected fixed.retry params: %#v", req.Params)
				}
			},
		},
		{
			name:       "provider update all",
			args:       []string{"provider", "update", "--all"},
			wantMethod: "provider.update",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["all"] != true {
					t.Fatalf("expected all=true: %#v", req.Params)
				}
			},
		},
		{
			name:       "geo update geosite",
			args:       []string{"geo", "update", "geosite"},
			wantMethod: "geo.update",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["target"] != "geosite" {
					t.Fatalf("expected target=geosite: %#v", req.Params)
				}
			},
		},
		{
			name:       "tunnel add spec default no override",
			args:       []string{"tunnel", "add", "tcp/udp,127.0.0.1:6553,114.114.114.114:53,Proxy"},
			wantMethod: "tunnel.add",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["enableOverride"] != false || req.Params["spec"] == "" {
					t.Fatalf("unexpected tunnel.add params: %#v", req.Params)
				}
			},
		},
		{
			name:       "tunnel add spec explicit override",
			args:       []string{"tunnel", "add", "tcp/udp,127.0.0.1:6553,114.114.114.114:53,Proxy", "--override"},
			wantMethod: "tunnel.add",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["enableOverride"] != true {
					t.Fatalf("expected enableOverride=true: %#v", req.Params)
				}
			},
		},
		{
			name:       "requests list filtered",
			args:       []string{"requests", "list", "--limit", "25", "--host", "github.com", "--rule", "DOMAIN"},
			wantMethod: "requests.list",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["limit"] != float64(25) || req.Params["host"] != "github.com" || req.Params["rule"] != "DOMAIN" {
					t.Fatalf("unexpected requests.list params: %#v", req.Params)
				}
			},
		},
		{
			name:       "traffic reset",
			args:       []string{"traffic", "reset"},
			wantMethod: "traffic.reset",
		},
		{
			name:       "diag ip with reputation",
			args:       []string{"diag", "ip", "--version", "v4", "--reputation"},
			wantMethod: "diag.ip",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["version"] != "v4" || req.Params["reputation"] != true {
					t.Fatalf("unexpected diag.ip params: %#v", req.Params)
				}
			},
		},
		{
			name:       "diag unlock ai category",
			args:       []string{"diag", "unlock", "--category", "ai"},
			wantMethod: "diag.unlock",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["category"] != "ai" {
					t.Fatalf("unexpected diag.unlock params: %#v", req.Params)
				}
			},
		},
		{
			name:       "chain fallback add",
			args:       []string{"chain", "fallback", "add", "JP-02", "--role", "entry"},
			wantMethod: "chain.fallback.add",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["node"] != "JP-02" || req.Params["role"] != "entry" {
					t.Fatalf("unexpected chain.fallback.add params: %#v", req.Params)
				}
			},
		},
		{
			name:       "chain landing health",
			args:       []string{"chain", "landing", "health", "Res-01"},
			wantMethod: "chain.landing.health",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["target"] != "Res-01" {
					t.Fatalf("unexpected chain.landing.health params: %#v", req.Params)
				}
			},
		},
		{
			name:       "chain landing import text",
			args:       []string{"chain", "landing", "import", "--text", "socks5://u:p@1.2.3.4:1080#Res1", "--dialer", "HK-01"},
			wantMethod: "chain.landing.import",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["text"] == "" || req.Params["dialerProxy"] != "HK-01" {
					t.Fatalf("unexpected chain.landing.import params: %#v", req.Params)
				}
			},
		},
		{
			name:       "chain landing prune",
			args:       []string{"chain", "landing", "prune"},
			wantMethod: "chain.landing.prune",
		},
		{
			name:       "chain landing check residential",
			args:       []string{"chain", "landing", "check-residential", "Res-01", "--expected-ip", "1.2.3.4", "--timeout-ms", "8000"},
			wantMethod: "chain.landing.checkResidential",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["target"] != "Res-01" || req.Params["expectedIp"] != "1.2.3.4" || req.Params["timeoutMs"] != float64(8000) {
					t.Fatalf("unexpected checkResidential params: %#v", req.Params)
				}
			},
		},
		{
			name:       "chain diagnostic export",
			args:       []string{"chain", "diagnostic", "export"},
			wantMethod: "chain.diagnostic.export",
		},
		{
			name:       "chain support package",
			args:       []string{"chain", "support-package", "--section", "summary", "--section", "telemetry"},
			wantMethod: "chain.supportPackage",
			check: func(t *testing.T, req rpcRequest) {
				secs, ok := req.Params["sections"].([]interface{})
				if !ok || len(secs) != 2 {
					t.Fatalf("unexpected supportPackage params: %#v", req.Params)
				}
			},
		},
		{
			name:       "warp set extended flags",
			args:       []string{"warp", "set", "--udp", "false", "--remote-dns-resolve", "true", "--proxy-name", "MyWARP", "--reserved", "1,2,3"},
			wantMethod: "warp.set",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["udp"] != false || req.Params["remoteDnsResolve"] != true || req.Params["proxyName"] != "MyWARP" {
					t.Fatalf("unexpected warp.set params: %#v", req.Params)
				}
				res, ok := req.Params["reserved"].([]interface{})
				if !ok || len(res) != 3 || res[2] != float64(3) {
					t.Fatalf("unexpected reserved: %#v", req.Params["reserved"])
				}
			},
		},
		{
			name:       "warp scan apply-best",
			args:       []string{"warp", "scan", "--limit", "5", "--apply-best"},
			wantMethod: "warp.scan",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["limit"] != float64(5) || req.Params["applyBest"] != true {
					t.Fatalf("unexpected warp.scan params: %#v", req.Params)
				}
			},
		},
		{
			name:       "warp noise",
			args:       []string{"warp", "noise", "--count", "3", "--mode", "m4"},
			wantMethod: "warp.noise",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["count"] != "3" || req.Params["mode"] != "m4" {
					t.Fatalf("unexpected warp.noise params: %#v", req.Params)
				}
			},
		},
		{
			name:       "backup export resolves relative path to absolute",
			args:       []string{"backup", "export", "fluxora.zip.enc", "--password", "pw123"},
			wantMethod: "backup.export",
			check: func(t *testing.T, req rpcRequest) {
				wantAbs, _ := filepath.Abs("fluxora.zip.enc")
				if req.Params["file"] != wantAbs || req.Params["password"] != "pw123" {
					t.Fatalf("expected abs path %q and password, got %#v", wantAbs, req.Params)
				}
			},
		},
		{
			name:       "webdav set",
			args:       []string{"webdav", "set", "--uri", "https://dav.example.com", "--user", "u", "--password", "p", "--allow-unsafe"},
			wantMethod: "webdav.set",
			check: func(t *testing.T, req rpcRequest) {
				if !req.Flags.AllowUnsafe || req.Params["uri"] != "https://dav.example.com" {
					t.Fatalf("unexpected webdav.set request: %+v", req)
				}
			},
		},
		{
			name:       "script get local out",
			args:       []string{"script", "get", "my-script", "--out", localScriptOut},
			wantMethod: "script.get",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["target"] != "my-script" {
					t.Fatalf("unexpected script.get params: %#v", req.Params)
				}
				if _, err := os.Stat(localScriptOut); err != nil {
					t.Fatalf("expected script written locally: %v", err)
				}
			},
		},
		{
			name:       "script sync remote url",
			args:       []string{"script", "sync", "--url", "https://example.com/override.js", "--label", "remote", "--use", "--allow-unsafe"},
			wantMethod: "script.sync",
			check: func(t *testing.T, req rpcRequest) {
				if !req.Flags.AllowUnsafe || req.Params["url"] != "https://example.com/override.js" || req.Params["use"] != true {
					t.Fatalf("unexpected script.sync request: %+v", req)
				}
			},
		},
		{
			name:       "script options set",
			args:       []string{"script", "options", "my-script", "--set", "openai=true", "--set", "netflix=false", "--allow-unsafe"},
			wantMethod: "script.options",
			check: func(t *testing.T, req rpcRequest) {
				setMap, ok := req.Params["set"].(map[string]interface{})
				if !ok || setMap["openai"] != true || setMap["netflix"] != false {
					t.Fatalf("unexpected script.options params: %#v", req.Params)
				}
			},
		},
		{
			name:       "system helper status",
			args:       []string{"system", "helper"},
			wantMethod: "system.helper",
		},
		{
			name:       "system helper action stop",
			args:       []string{"system", "helper", "stop", "--allow-unsafe"},
			wantMethod: "system.helper.action",
			check: func(t *testing.T, req rpcRequest) {
				if !req.Flags.AllowUnsafe || req.Params["action"] != "stop" {
					t.Fatalf("unexpected system.helper.action request: %+v", req)
				}
			},
		},
		{
			name:       "app local-ip cached",
			args:       []string{"app", "local-ip", "--cached"},
			wantMethod: "app.localIp",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["refresh"] != false {
					t.Fatalf("expected refresh=false: %#v", req.Params)
				}
			},
		},
		{
			name:       "app check-update prerelease",
			args:       []string{"app", "check-update", "--prerelease"},
			wantMethod: "app.checkUpdate",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["prerelease"] != true {
					t.Fatalf("expected prerelease=true: %#v", req.Params)
				}
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			captured = rpcRequest{}
			var stdout, stderr bytes.Buffer
			fullArgs := append(append([]string{}, tc.args...), "--data-dir", dir, "--json")
			code := runCLI(fullArgs, &stdout, &stderr, false)
			if code != exitOK {
				t.Fatalf("command failed: exit=%d stdout=%s stderr=%s", code, stdout.String(), stderr.String())
			}
			if captured.Method != tc.wantMethod {
				t.Fatalf("expected method %q, got %q", tc.wantMethod, captured.Method)
			}
			if tc.check != nil {
				tc.check(t, captured)
			}
		})
	}
}

func TestPerCommandHelpDoubleDashAndCompletions(t *testing.T) {
	// Per-command --help does NOT dump generic root help
	var stdout, stderr bytes.Buffer
	code := runCLI([]string{"profile", "--help"}, &stdout, &stderr, true)
	if code != exitOK {
		t.Fatalf("profile --help failed: %d", code)
	}
	if !strings.Contains(stdout.String(), "fluxora-cli profile reorder") || strings.Contains(stdout.String(), "Global Flags (may appear") {
		t.Fatalf("expected profile-specific help, got:\n%s", stdout.String())
	}

	stdout.Reset()
	code = runCLI([]string{"help", "warp"}, &stdout, &stderr, true)
	if code != exitOK || !strings.Contains(stdout.String(), "--peer-public-key") {
		t.Fatalf("help warp unexpected: exit=%d out=%s", code, stdout.String())
	}

	// Double-dash before command and before hyphenated positionals
	var captured rpcRequest
	dir, stop := startMockControlServer(t, "tok-dd", func(req rpcRequest) rpcResponse {
		captured = req
		return rpcResponse{OK: true, Data: json.RawMessage(`{"ok":true}`)}
	})
	defer stop()

	stdout.Reset()
	code = runCLI([]string{"--data-dir", dir, "--", "status"}, &stdout, &stderr, false)
	if code != exitOK || captured.Method != "status" {
		t.Fatalf("expected `-- status` to dispatch status, exit=%d method=%q out=%s", code, captured.Method, stdout.String())
	}

	stdout.Reset()
	code = runCLI([]string{"--data-dir", dir, "proxy", "select", "--", "-Group", "-Node"}, &stdout, &stderr, false)
	if code != exitOK || captured.Method != "proxy.select" || captured.Params["group"] != "-Group" || captured.Params["proxy"] != "-Node" {
		t.Fatalf("expected `-- -Group -Node` parsed positionally, exit=%d req=%+v out=%s", code, captured, stdout.String())
	}

	// Unknown flag on positional-only subcommand fails with exitUsage
	stdout.Reset()
	code = runCLI([]string{"profile", "use", "--bogus"}, &stdout, &stderr, false)
	if code != exitUsage {
		t.Fatalf("expected exitUsage for unknown flag, got %d", code)
	}

	// Shell completions
	for _, sh := range []string{"bash", "zsh", "fish", "powershell"} {
		stdout.Reset()
		code = runCLI([]string{"completion", sh}, &stdout, &stderr, false)
		if code != exitOK || !strings.Contains(stdout.String(), "fluxora-cli") {
			t.Fatalf("completion %s failed: exit=%d out=%q", sh, code, stdout.String())
		}
	}
	stdout.Reset()
	code = runCLI([]string{"completion", "tcsh"}, &stdout, &stderr, false)
	if code != exitUsage {
		t.Fatalf("expected exitUsage for unsupported shell, got %d", code)
	}
}

func TestSecretStdinAndFileInputs(t *testing.T) {
	var captured rpcRequest
	dir, stop := startMockControlServer(t, "tok-sec", func(req rpcRequest) rpcResponse {
		captured = req
		return rpcResponse{OK: true, Data: json.RawMessage(`{"ok":true}`)}
	})
	defer stop()

	origStdin := cliStdin
	defer func() { cliStdin = origStdin }()

	cliStdin = strings.NewReader("stdin-secret-pw\r\n")
	var stdout, stderr bytes.Buffer
	code := runCLI([]string{"backup", "export", "b.enc", "--password-stdin", "--data-dir", dir, "--json"}, &stdout, &stderr, false)
	if code != exitOK || captured.Params["password"] != "stdin-secret-pw" {
		t.Fatalf("password-stdin failed: exit=%d req=%+v out=%s", code, captured, stdout.String())
	}

	pwFile := filepath.Join(t.TempDir(), "pw.txt")
	_ = os.WriteFile(pwFile, []byte("file-secret-pw\n"), 0600)
	stdout.Reset()
	code = runCLI([]string{"webdav", "backup", "--password-file", pwFile, "--data-dir", dir, "--json"}, &stdout, &stderr, false)
	if code != exitOK || captured.Params["password"] != "file-secret-pw" {
		t.Fatalf("password-file failed: exit=%d req=%+v out=%s", code, captured, stdout.String())
	}

	// Conflicting password sources rejected
	stdout.Reset()
	code = runCLI([]string{"backup", "export", "b.enc", "--password", "a", "--password-stdin", "--data-dir", dir}, &stdout, &stderr, false)
	if code != exitUsage {
		t.Fatalf("expected exitUsage for conflicting password flags, got %d", code)
	}
}

func TestTransportDataDirAndExitCodes(t *testing.T) {
	origExe := osExecutableFunc
	origOS := runtimeGOOS
	defer func() {
		osExecutableFunc = origExe
		runtimeGOOS = origOS
	}()

	// Windows {app}\bin\fluxora-cli.exe detects portable marker in parent {app}\.portable
	appRoot := t.TempDir()
	if resolved, err := filepath.EvalSymlinks(appRoot); err == nil {
		appRoot = resolved
	}
	binDir := filepath.Join(appRoot, "bin")
	_ = os.MkdirAll(binDir, 0755)
	_ = os.WriteFile(filepath.Join(appRoot, ".portable"), []byte("# portable\n"), 0600)
	fakeCli := filepath.Join(binDir, "fluxora-cli.exe")
	_ = os.WriteFile(fakeCli, []byte("stub"), 0755)
	fakeApp := filepath.Join(appRoot, "Fluxora.exe")
	_ = os.WriteFile(fakeApp, []byte("stub"), 0755)

	runtimeGOOS = "windows"
	osExecutableFunc = func() (string, error) { return fakeCli, nil }
	t.Setenv("FLUXORA_DATA_DIR", "")

	gotDir, err := resolveDataDir("", "release")
	wantDir := filepath.Join(appRoot, "userData")
	if err != nil || gotDir != wantDir {
		t.Fatalf("expected Windows bin/ portable dir %q, got %q (err=%v)", wantDir, gotDir, err)
	}
	if located := locateFluxoraAppExecutable(""); located != fakeApp {
		t.Fatalf("expected located app %q from bin/, got %q", fakeApp, located)
	}

	// macOS dev identity prioritizes io.fluxora.app.debug
	fakeHome := t.TempDir()
	debugDir := filepath.Join(fakeHome, "Library", "Application Support", "io.fluxora.app.debug")
	_ = os.MkdirAll(debugDir, 0755)
	runtimeGOOS = "darwin"
	t.Setenv("HOME", fakeHome)
	t.Setenv("USERPROFILE", fakeHome)
	gotMac, err := resolveDataDir("", "dev")
	if err != nil || gotMac != debugDir {
		t.Fatalf("expected macOS debug dir %q, got %q (err=%v)", debugDir, gotMac, err)
	}

	runtimeGOOS = "linux"
	xdgData := t.TempDir()
	t.Setenv("XDG_DATA_HOME", xdgData)
	if err := os.Mkdir(filepath.Join(xdgData, "io.fluxora.app"), 0700); err != nil {
		t.Fatal(err)
	}
	gotLinux, err := resolveDataDir("", "dev")
	if want := filepath.Join(xdgData, "io.fluxora.app.dev"); err != nil || gotLinux != want {
		t.Fatalf("expected Linux dev dir %q, got %q (err=%v)", want, gotLinux, err)
	}

	// Exit code mapping
	if exitCodeForRPCError("SECRETS_REDACTED") != exitUsage || exitCodeForRPCError("AMBIGUOUS_AGGREGATE") != exitUsage {
		t.Fatalf("expected usage exit code for validation/redacted errors")
	}
	if exitCodeForRPCError("APP_NOT_READY") != exitNotRunning || exitCodeForRPCError("UNAUTHORIZED") != exitUnauthorized {
		t.Fatalf("unexpected exit code mapping")
	}
}

func TestLaunchPreviewAndWaitForInitialization(t *testing.T) {
	preview, err := launchFluxoraApp(clientOptions{}, "preview-only", true, time.Second, true)
	if err != nil || preview["dryRun"] != true || preview["launched"] != false {
		t.Fatalf("expected a local launch preview, got %v (err=%v)", preview, err)
	}

	var calls atomic.Int32
	dir, stop := startMockControlServer(t, "test-token", func(req rpcRequest) rpcResponse {
		if calls.Add(1) == 1 {
			return rpcResponse{OK: true, Data: json.RawMessage(`{"initialized":false}`)}
		}
		return rpcResponse{OK: true, Data: json.RawMessage(`{"initialized":true}`)}
	})
	defer stop()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	status, err := waitForInitializedApp(clientOptions{Context: ctx, DataDir: dir})
	if err != nil || status["initialized"] != true || calls.Load() != 2 {
		t.Fatalf("expected a second poll for initialized status, got %v (calls=%d, err=%v)", status, calls.Load(), err)
	}
}

func TestHumanFormattersAndFollowStreaming(t *testing.T) {
	// Spot-check human TTY formatters
	formatCases := map[string]string{
		"core.health":      `{"state":"running","isRunning":true,"latencyMs":12,"checkedAt":"2026-01-01T00:00:00Z"}`,
		"logs.list":        `{"logs":[{"time":"10:00:00","level":"info","payload":"hello world"}]}`,
		"connections.list": `{"returned":1,"total":1,"connections":[{"id":"1234567890","network":"tcp","host":"example.com","destinationPort":"443","upload":10,"download":20,"rule":"MATCH","process":"curl","chains":["DIRECT"]}]}`,
		"proxy.list":       `{"group":"Proxy","type":"Selector","selected":"HK-01","proxies":[{"name":"HK-01","type":"vless","isSelected":true,"delayMs":42}]}`,
		"chain.status":     `{"config":{"enable":true,"hopMode":"twoHop","effectiveFrontHops":["HK-01"],"defaultDialerProxy":"HK-01","effectiveExitNode":"Res-01","dedicatedGroupName":"Chain","landingProxies":[{"name":"Res-01","protocol":"socks5","server":"1.2.3.4","port":1080,"enable":true}]}}`,
		"warp.status":      `{"config":{"enable":true,"mode":"chain","routingMode":"smart","effectiveServer":"162.159.192.1","effectivePort":2408,"mtu":1280,"udp":true,"hasKeys":true,"accountType":"free","accountId":"acc1"}}`,
		"diag.ip":          `{"ip":"1.1.1.1","viaProxyPort":7890,"publicIp":{"country":"US","regionName":"CA","city":"LA","isp":"CF"}}`,
		"aggregate.report": `{"hasReport":true,"isEmpty":false,"groupRenames":[{"alias":"A","from":"Proxy","to":"[A] Proxy"}],"droppedRules":["BAD"],"droppedGroupProxies":[],"skippedProviders":[]}`,
		"script.list":      `{"scripts":[{"id":"s1","label":"main.js","isCurrent":true,"compatible":true,"url":"https://example.com/a.js"}]}`,
		"system.helper":    `{"platform":"windows","serviceName":"FluxoraHelperService","status":"running","isElevated":false,"pipeName":"\\\\.\\pipe\\x","helperPath":"h.exe","helperExists":true,"corePath":"c.exe","coreExists":true}`,
		"webdav.status":    `{"configured":true,"uri":"https://dav.example.com","user":"alice","fileName":"backup.zip","reachable":true}`,
		"backup.export":    `{"file":"b.enc","encrypted":true,"bytes":512}`,
	}
	for method, payload := range formatCases {
		var buf bytes.Buffer
		writeHumanOutput(&buf, method, json.RawMessage(payload))
		if buf.Len() == 0 {
			t.Fatalf("formatter for %s produced empty output", method)
		}
		if method == "connections.list" && !strings.Contains(buf.String(), "1234567890") {
			t.Fatal("connections list must show the complete ID accepted by connections close")
		}
	}

	// Test --follow deduplication & context cancellation
	var callCount int32
	dir, stop := startMockControlServer(t, "tok-follow", func(req rpcRequest) rpcResponse {
		n := atomic.AddInt32(&callCount, 1)
		if n == 1 {
			return rpcResponse{
				OK:   true,
				Data: json.RawMessage(`{"logs":[{"time":"10:00:01","level":"info","payload":"line1"}]}`),
			}
		}
		return rpcResponse{
			OK:   true,
			Data: json.RawMessage(`{"logs":[{"time":"10:00:01","level":"info","payload":"line1"},{"time":"10:00:02","level":"warning","payload":"line2"}]}`),
		}
	})
	defer stop()

	ctx, cancel := context.WithTimeout(context.Background(), 350*time.Millisecond)
	defer cancel()

	var stdout, stderr bytes.Buffer
	code := runCLIWithContext(ctx, []string{"logs", "list", "--follow", "--interval", "200ms", "--data-dir", dir, "--text"}, &stdout, &stderr, true)
	if code != exitOK {
		t.Fatalf("logs --follow failed: exit=%d stderr=%s", code, stderr.String())
	}
	out := stdout.String()
	if strings.Count(out, "line1") != 1 || strings.Count(out, "line2") != 1 {
		t.Fatalf("expected line1 once and line2 once (deduped), got:\n%s", out)
	}
}

func TestLandingImportTextAndNodeFieldsValidation(t *testing.T) {
	const link = "socks5://example.invalid:1080"
	for _, input := range [][]string{{"--text", link}, {"--text=" + link}} {
		g, rest, err := extractGlobalFlags(append([]string{"chain", "landing", "import"}, input...))
		if err != nil || g.Text {
			t.Fatalf("import payload treated as an output flag: %v", err)
		}
		plan, err := buildCommandPlan(rest)
		if err != nil || plan.Params["text"] != link {
			t.Fatalf("import payload not passed through: %v", err)
		}
	}
	var out, stderr bytes.Buffer
	code := runCLI([]string{"profile", "nodes", "override", "--node", "N", "--fields", "null", "--set", "port=443"}, &out, &stderr, false)
	if code != exitUsage || !strings.Contains(out.String(), "INVALID_ARGS") {
		t.Fatalf("expected a structured usage error, got %d %s", code, &out)
	}
}

func TestLocalOutputOverwritesPrivatelyAndPreviewsSafely(t *testing.T) {
	path := filepath.Join(t.TempDir(), "nodes.txt")
	if err := os.WriteFile(path, []byte("original"), 0o644); err != nil {
		t.Fatal(err)
	}
	payload := json.RawMessage(`{"content":"test-secret","links":["test-secret"]}`)
	output, err := writeLocalOutFile(path, payload, true)
	if err != nil || bytes.Contains(output, []byte("test-secret")) {
		t.Fatalf("dry run returned credentials or an error: %v", err)
	}
	if data, err := os.ReadFile(path); err != nil || string(data) != "original" {
		t.Fatalf("dry run modified the destination: %v", err)
	}
	if _, err := writeLocalOutFile(path, payload, false); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(path); err != nil || string(data) != "test-secret" {
		t.Fatalf("incorrect export content: %v", err)
	}
	if runtime.GOOS != "windows" {
		info, err := os.Stat(path)
		if err != nil || info.Mode().Perm()&0o077 != 0 {
			t.Fatalf("export left group or other access enabled: %v", err)
		}
	}
}
