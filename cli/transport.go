package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

const (
	rpcProtocolVersion = 1

	exitOK           = 0
	exitRuntime      = 1
	exitUsage        = 2
	exitNotRunning   = 3
	exitUnauthorized = 4
)

// Test seams (default to stdlib implementations in production).
var (
	osExecutableFunc = os.Executable
	runtimeGOOS      = runtime.GOOS
)

type rpcFlags struct {
	DryRun      bool `json:"dryRun,omitempty"`
	ShowSecrets bool `json:"showSecrets,omitempty"`
	AllowUnsafe bool `json:"allowUnsafe,omitempty"`
}

type rpcRequest struct {
	V      int                    `json:"v"`
	ID     string                 `json:"id"`
	Method string                 `json:"method"`
	Params map[string]interface{} `json:"params,omitempty"`
	Flags  rpcFlags               `json:"flags,omitempty"`
}

type rpcError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
	Hint    string `json:"hint,omitempty"`
}

type rpcResponse struct {
	V     int             `json:"v"`
	ID    string          `json:"id,omitempty"`
	OK    bool            `json:"ok"`
	Data  json.RawMessage `json:"data,omitempty"`
	Error *rpcError       `json:"error,omitempty"`
}

type cliError struct {
	ExitCode int
	Code     string
	Message  string
	Hint     string
}

func (e *cliError) Error() string {
	return e.Message
}

type clientOptions struct {
	Context         context.Context
	DataDir         string
	Identity        string
	RequireIdentity bool
	Timeout         time.Duration
}

func (opts clientOptions) context() context.Context {
	if opts.Context == nil {
		return context.Background()
	}
	return opts.Context
}

func resolveExecutableRealPath() (string, error) {
	exePath, err := osExecutableFunc()
	if err != nil {
		return "", err
	}
	if resolved, err := filepath.EvalSymlinks(exePath); err == nil && resolved != "" {
		return resolved, nil
	}
	return exePath, nil
}

func normalizeIdentity(raw string) (string, error) {
	v := strings.ToLower(strings.TrimSpace(raw))
	if v == "" {
		return "release", nil
	}
	switch v {
	case "release", "prod", "production":
		return "release", nil
	case "dev", "debug":
		return "dev", nil
	case "hosttest", "host-test", "host_test":
		return "hosttest", nil
	default:
		return "", &cliError{
			ExitCode: exitUsage,
			Code:     "INVALID_IDENTITY",
			Message:  fmt.Sprintf("unknown identity %q (expected release, dev, or hosttest)", raw),
		}
	}
}

func dataDirNameForIdentity(identity string) string {
	if identity == "hosttest" {
		return "FluxoraHostTest"
	}
	return "Fluxora"
}

func resolveDataDir(explicitDir, identity string) (string, error) {
	if d := strings.TrimSpace(explicitDir); d != "" {
		return d, nil
	}
	if d := strings.TrimSpace(os.Getenv("FLUXORA_DATA_DIR")); d != "" {
		return d, nil
	}

	dirName := dataDirNameForIdentity(identity)

	if runtimeGOOS == "windows" {
		// Mirror AppPath._resolvePortableDir(): .portable marker or userData beside the executable.
		// Also check the parent directory to support `{app}\bin\fluxora-cli.exe` installs.
		if identity != "hosttest" {
			if exePath, err := resolveExecutableRealPath(); err == nil {
				exeDir := filepath.Dir(exePath)
				checkDirs := []string{exeDir}
				if parent := filepath.Dir(exeDir); parent != "" && parent != exeDir {
					checkDirs = append(checkDirs, parent)
				}
				for _, dir := range checkDirs {
					portableMarker := filepath.Join(dir, ".portable")
					portableUserData := filepath.Join(dir, "userData")
					if pathExists(portableMarker) || dirExists(portableUserData) {
						return portableUserData, nil
					}
				}
			}
		}
		if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
			return filepath.Join(appData, dirName), nil
		}
		home, err := os.UserHomeDir()
		if err != nil {
			return "", fmt.Errorf("cannot resolve APPDATA or home directory: %w", err)
		}
		return filepath.Join(home, "AppData", "Roaming", dirName), nil
	}

	if runtimeGOOS == "darwin" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		candidates := []string{
			filepath.Join(home, "Library", "Application Support", "io.fluxora.app"),
			filepath.Join(home, "Library", "Application Support", dirName),
		}
		if identity == "dev" {
			// Xcode Debug builds use PRODUCT_BUNDLE_IDENTIFIER = io.fluxora.app.debug.
			candidates = []string{
				filepath.Join(home, "Library", "Application Support", "io.fluxora.app.debug"),
				filepath.Join(home, "Library", "Application Support", "io.fluxora.app.dev"),
			}
		} else if identity == "hosttest" {
			candidates = []string{filepath.Join(home, "Library", "Application Support", dirName)}
		}
		for _, c := range candidates {
			if dirExists(c) {
				return c, nil
			}
		}
		return candidates[0], nil
	}

	// Linux / POSIX
	xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME"))
	if xdg == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		xdg = filepath.Join(home, ".local", "share")
	}
	candidates := []string{
		filepath.Join(xdg, "io.fluxora.app"),
		filepath.Join(xdg, dirName),
	}
	if identity == "dev" {
		candidates = []string{
			filepath.Join(xdg, "io.fluxora.app.dev"),
			filepath.Join(xdg, "io.fluxora.app.debug"),
		}
	} else if identity == "hosttest" {
		candidates = []string{filepath.Join(xdg, dirName)}
	}
	for _, c := range candidates {
		if dirExists(c) {
			return c, nil
		}
	}
	return candidates[0], nil
}

func pathExists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}

func dirExists(p string) bool {
	st, err := os.Stat(p)
	return err == nil && st.IsDir()
}

func sendRPC(opts clientOptions, req rpcRequest) (*rpcResponse, error) {
	ctx := opts.context()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if req.V == 0 {
		req.V = rpcProtocolVersion
	}
	if req.ID == "" {
		req.ID = strconv.FormatInt(time.Now().UnixNano(), 10)
	}
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = 30 * time.Second
	}

	dataDir, err := resolveDataDir(opts.DataDir, opts.Identity)
	if err != nil {
		return nil, &cliError{
			ExitCode: exitRuntime,
			Code:     "DATA_DIR_ERROR",
			Message:  err.Error(),
		}
	}

	dirName := dataDirNameForIdentity(opts.Identity)
	sockPath := filepath.Join(dataDir, dirName+".control.sock")
	portPath := filepath.Join(dataDir, dirName+".control.port")

	payloadBytes, err := json.Marshal(req)
	if err != nil {
		return nil, &cliError{
			ExitCode: exitRuntime,
			Code:     "MARSHAL_ERROR",
			Message:  err.Error(),
		}
	}
	identity := ""
	if opts.RequireIdentity {
		identity = opts.Identity
	}

	exchange := func(network, addr, token string) (*rpcResponse, error) {
		return exchangeRPC(ctx, network, addr, token, payloadBytes, identity, timeout)
	}

	var transientErr error

	// Never touch AF_UNIX on Windows (guards against afunix.sys BSOD 0xD1).
	if runtimeGOOS != "windows" && pathExists(sockPath) {
		resp, err := exchange("unix", sockPath, "")
		if err == nil {
			return resp, nil
		}
		var ce *cliError
		if !errors.As(err, &ce) || ce.ExitCode != exitNotRunning {
			return nil, err
		}
		transientErr = err
	}

	if pathExists(portPath) {
		raw, err := os.ReadFile(portPath)
		if err != nil {
			return nil, &cliError{
				ExitCode: exitNotRunning,
				Code:     "CHANNEL_UNREADABLE",
				Message:  fmt.Sprintf("failed to read control port file %s: %v", portPath, err),
			}
		}
		lines := splitLines(string(raw))
		if len(lines) > 0 {
			port, parseErr := strconv.Atoi(strings.TrimSpace(lines[0]))
			if parseErr == nil && port > 0 && port <= 65535 {
				token := ""
				if len(lines) > 1 {
					token = strings.TrimSpace(lines[1])
				}
				resp, err := exchange("tcp", fmt.Sprintf("127.0.0.1:%d", port), token)
				if err == nil {
					return resp, nil
				}
				var ce *cliError
				if !errors.As(err, &ce) || ce.ExitCode != exitNotRunning {
					return nil, err
				}
				transientErr = err
			}
		}
	}

	if transientErr != nil {
		return nil, transientErr
	}

	return nil, &cliError{
		ExitCode: exitNotRunning,
		Code:     "NOT_RUNNING",
		Message:  fmt.Sprintf("Fluxora does not appear to be running (no control channel in %s)", dataDir),
		Hint:     `Start Fluxora first, run "fluxora-cli app launch --wait", or pass --data-dir / --identity.`,
	}
}

func splitLines(s string) []string {
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.ReplaceAll(s, "\r", "\n")
	parts := strings.Split(s, "\n")
	var out []string
	for _, p := range parts {
		if strings.TrimSpace(p) != "" {
			out = append(out, p)
		}
	}
	return out
}

func exchangeRPC(ctx context.Context, network, addr, token string, payload []byte, identity string, timeout time.Duration) (*rpcResponse, error) {
	requestCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	dialer := net.Dialer{Timeout: 2 * time.Second}
	conn, err := dialer.DialContext(requestCtx, network, addr)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, &cliError{
			ExitCode: exitNotRunning,
			Code:     "UNREACHABLE",
			Message:  fmt.Sprintf("could not connect to Fluxora control channel (%s): %v", addr, err),
			Hint:     "Fluxora may still be starting or a stale control file was left behind.",
		}
	}
	defer conn.Close()

	deadline, _ := requestCtx.Deadline()
	_ = conn.SetDeadline(deadline)
	if ctx.Done() != nil {
		done := make(chan struct{})
		defer close(done)
		go func() {
			select {
			case <-ctx.Done():
				_ = conn.Close()
			case <-done:
			}
		}()
	}

	prefix := "rpc "
	if token != "" {
		prefix = token + " " + prefix
	}
	reader := bufio.NewReaderSize(conn, 64*1024)
	if identity != "" {
		if err := verifyRPCIdentity(ctx, conn, reader, prefix, identity); err != nil {
			return nil, err
		}
	}
	return exchangeRPCLine(ctx, conn, reader, prefix+string(payload))
}

func verifyRPCIdentity(ctx context.Context, conn net.Conn, reader *bufio.Reader, prefix, expected string) error {
	// Verify the peer on the same connection before sending the requested command.
	response, err := exchangeRPCLine(ctx, conn, reader, prefix+`{"v":1,"id":"identity","method":"schema"}`)
	if err != nil {
		return err
	}
	var peer struct {
		Identity string `json:"identity"`
	}
	_ = json.Unmarshal(response.Data, &peer)
	if !strings.EqualFold(peer.Identity, expected) {
		return &cliError{
			ExitCode: exitUnauthorized,
			Code:     "IDENTITY_MISMATCH",
			Message:  fmt.Sprintf("expected Fluxora identity %q, but the control channel reported %q", expected, peer.Identity),
			Hint:     "Verify --data-dir and --identity match the intended Fluxora instance.",
		}
	}
	return nil
}

func exchangeRPCLine(ctx context.Context, conn net.Conn, reader *bufio.Reader, line string) (*rpcResponse, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if _, err := conn.Write([]byte(line + "\n")); err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, &cliError{
			ExitCode: exitNotRunning,
			Code:     "WRITE_FAILED",
			Message:  fmt.Sprintf("failed sending request to Fluxora: %v", err),
		}
	}

	replyBytes, err := reader.ReadBytes('\n')
	if err != nil && len(replyBytes) == 0 {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, &cliError{
			ExitCode: exitRuntime,
			Code:     "NO_RESPONSE",
			Message:  fmt.Sprintf("no response from Fluxora control channel: %v", err),
		}
	}

	trimmed := strings.TrimSpace(string(replyBytes))
	if strings.HasPrefix(trimmed, "error ") {
		detail := strings.TrimSpace(strings.TrimPrefix(trimmed, "error "))
		if strings.Contains(strings.ToLower(detail), "unauthorized") {
			return nil, &cliError{
				ExitCode: exitUnauthorized,
				Code:     "UNAUTHORIZED",
				Message:  "control channel authentication rejected (stale or mismatched session token)",
				Hint:     "Verify --data-dir and --identity match the running Fluxora instance.",
			}
		}
		return nil, &cliError{
			ExitCode: exitRuntime,
			Code:     "CHANNEL_ERROR",
			Message:  detail,
		}
	}

	var resp rpcResponse
	if err := json.Unmarshal([]byte(trimmed), &resp); err != nil {
		return nil, &cliError{
			ExitCode: exitRuntime,
			Code:     "INVALID_RESPONSE",
			Message:  fmt.Sprintf("invalid JSON response from Fluxora: %v", err),
		}
	}
	if !resp.OK && resp.Error != nil {
		return &resp, &cliError{
			ExitCode: exitCodeForRPCError(resp.Error.Code),
			Code:     resp.Error.Code,
			Message:  resp.Error.Message,
			Hint:     resp.Error.Hint,
		}
	}
	return &resp, nil
}

func exitCodeForRPCError(code string) int {
	switch code {
	case "INVALID_REQUEST",
		"INVALID_JSON",
		"INVALID_PARAMS",
		"INVALID_VALUE",
		"INVALID_OPERATION",
		"INVALID_SCRIPT",
		"UNKNOWN_SETTING",
		"UNKNOWN_METHOD",
		"UNSAFE_OPERATION_DENIED",
		"SECRETS_REDACTED",
		"PAYLOAD_TOO_LARGE",
		"AMBIGUOUS_PROFILE",
		"AMBIGUOUS_AGGREGATE",
		"BACKUP_PASSWORD_REQUIRED",
		"UNSUPPORTED_PLATFORM":
		return exitUsage
	case "UNAUTHORIZED", "UNSUPPORTED_VERSION":
		return exitUnauthorized
	case "APP_NOT_READY", "RPC_UNAVAILABLE":
		return exitNotRunning
	default:
		return exitRuntime
	}
}

func locateFluxoraAppExecutable(explicitExe string) string {
	exePath := strings.TrimSpace(explicitExe)
	if exePath != "" {
		return exePath
	}
	selfPath, err := resolveExecutableRealPath()
	if err != nil {
		return ""
	}
	exeDir := filepath.Dir(selfPath)
	dirs := []string{exeDir}
	if parent := filepath.Dir(exeDir); parent != "" && parent != exeDir {
		dirs = append(dirs, parent)
	}
	var names []string
	if runtimeGOOS == "windows" {
		names = []string{"Fluxora.exe"}
	} else {
		names = []string{"Fluxora", "fluxora"}
	}
	for _, dir := range dirs {
		for _, name := range names {
			candidate := filepath.Join(dir, name)
			if st, err := os.Stat(candidate); err == nil && !st.IsDir() {
				return candidate
			}
		}
	}
	return ""
}

func launchFluxoraApp(opts clientOptions, explicitExe string, wait bool, waitTimeout time.Duration, dryRun bool) (map[string]interface{}, error) {
	exePath := locateFluxoraAppExecutable(explicitExe)
	if exePath == "" {
		return nil, &cliError{
			ExitCode: exitRuntime,
			Code:     "APP_EXECUTABLE_NOT_FOUND",
			Message:  "could not locate Fluxora executable next to fluxora-cli",
			Hint:     "Pass --exe <path-to-Fluxora> explicitly.",
		}
	}

	if dryRun {
		return map[string]interface{}{
			"dryRun": true, "executable": exePath, "launched": false, "wait": wait,
		}, nil
	}

	cmd := exec.Command(exePath)
	cmd.Dir = filepath.Dir(exePath)
	if err := cmd.Start(); err != nil {
		return nil, &cliError{
			ExitCode: exitRuntime,
			Code:     "LAUNCH_FAILED",
			Message:  fmt.Sprintf("failed to start %s: %v", exePath, err),
		}
	}
	pid := cmd.Process.Pid
	_ = cmd.Process.Release()

	result := map[string]interface{}{
		"launched":   true,
		"executable": exePath,
		"pid":        pid,
		"ready":      false,
	}
	if !wait {
		return result, nil
	}

	if waitTimeout <= 0 {
		waitTimeout = 20 * time.Second
	}
	ctx, cancel := context.WithTimeout(opts.context(), waitTimeout)
	defer cancel()
	probeOpts := opts
	probeOpts.Context = ctx
	probeOpts.Timeout = 3 * time.Second
	status, err := waitForInitializedApp(probeOpts)
	if err == nil {
		result["ready"] = true
		result["status"] = status
		return result, nil
	}
	if !errors.Is(err, context.DeadlineExceeded) {
		return nil, err
	}

	return nil, &cliError{
		ExitCode: exitNotRunning,
		Code:     "LAUNCH_TIMEOUT",
		Message:  fmt.Sprintf("Fluxora (pid %d) did not finish initializing within %s", pid, waitTimeout),
	}
}

func waitForInitializedApp(opts clientOptions) (map[string]interface{}, error) {
	ctx := opts.context()
	ticker := time.NewTicker(300 * time.Millisecond)
	defer ticker.Stop()
	for {
		resp, err := sendRPC(opts, rpcRequest{Method: "status"})
		if err == nil && resp != nil && resp.OK {
			var status map[string]interface{}
			if json.Unmarshal(resp.Data, &status) == nil && status["initialized"] == true {
				return status, nil
			}
		}
		var rpcErr *cliError
		if errors.As(err, &rpcErr) && rpcErr.ExitCode == exitUnauthorized {
			return nil, err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-ticker.C:
		}
	}
}
