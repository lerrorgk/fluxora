package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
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
		return rpcResponse{OK: true, Data: json.RawMessage(`{"ok":true}`)}
	})
	defer stop()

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
				"--auto-update", "true",
				"--auto-update-minutes", "720",
				"--join-aggregate", "true",
				"--group-switch", "Media=true",
			},
			wantMethod: "profile.edit",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["target"] != "main" || req.Params["label"] != "MainSub" {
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
			name:       "profile yaml effective",
			args:       []string{"profile", "yaml", "get", "--effective", "--out", "out.yaml"},
			wantMethod: "profile.yaml.get",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["effective"] != true || req.Params["outFile"] != "out.yaml" {
					t.Fatalf("unexpected profile.yaml.get params: %#v", req.Params)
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
			name:       "tunnel add spec",
			args:       []string{"tunnel", "add", "tcp/udp,127.0.0.1:6553,114.114.114.114:53,Proxy"},
			wantMethod: "tunnel.add",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["enableOverride"] != true || req.Params["spec"] == "" {
					t.Fatalf("unexpected tunnel.add params: %#v", req.Params)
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
			name:       "chain diagnostic export",
			args:       []string{"chain", "diagnostic", "export"},
			wantMethod: "chain.diagnostic.export",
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
			name:       "backup export encrypted",
			args:       []string{"backup", "export", "fluxora.zip.enc", "--password", "pw123"},
			wantMethod: "backup.export",
			check: func(t *testing.T, req rpcRequest) {
				if req.Params["file"] != "fluxora.zip.enc" || req.Params["password"] != "pw123" {
					t.Fatalf("unexpected backup.export params: %#v", req.Params)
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
			name:       "system helper",
			args:       []string{"system", "helper"},
			wantMethod: "system.helper",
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
