package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"
)

// Overridden at build time via -ldflags "-X main.cliVersion=..."
var cliVersion = "dev"

// Test seams for stdin and RPC dispatch.
var (
	cliStdin    io.Reader = os.Stdin
	sendRPCFunc           = sendRPC
)

type globalOpts struct {
	JSON        bool
	Text        bool
	Compact     bool
	DataDir     string
	Identity    string
	Timeout     time.Duration
	HasTimeout  bool
	DryRun      bool
	ShowSecrets bool
	AllowUnsafe bool
	ShowHelp    bool
	ShowVersion bool
}

func extractGlobalFlags(args []string) (globalOpts, []string, error) {
	opts := globalOpts{
		Identity: os.Getenv("FLUXORA_IDENTITY"),
	}
	var rest []string
	stop := false

	for i := 0; i < len(args); i++ {
		a := args[i]
		if stop {
			rest = append(rest, a)
			continue
		}
		if a == "--" {
			stop = true
			// Only preserve "--" if a command has already been seen so subcommand
			// flag parsers stop parsing flags while `fluxora-cli -- status` still works.
			if len(rest) > 0 {
				rest = append(rest, a)
			}
			continue
		}
		if !strings.HasPrefix(a, "-") || a == "-" {
			rest = append(rest, a)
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

		nextVal := func(flagName string) (string, error) {
			if hasEq {
				return val, nil
			}
			if i+1 >= len(args) {
				return "", usageErr("global flag --%s requires a value", flagName)
			}
			i++
			return args[i], nil
		}

		boolVal := func(flagName string) (bool, error) {
			if !hasEq {
				return true, nil
			}
			b, err := parseBoolStrict(val)
			if err != nil {
				return false, usageErr("invalid boolean for --%s: %q", flagName, val)
			}
			return b, nil
		}

		switch name {
		case "json":
			b, err := boolVal(name)
			if err != nil {
				return opts, nil, err
			}
			opts.JSON = b
		case "text":
			// After this subcommand, --text is the import payload. Normalize it
			// to one argument so its contents cannot be reinterpreted as flags.
			hasImportValue := hasEq || (i+1 < len(args) && !strings.HasPrefix(args[i+1], "-"))
			if hasImportValue && len(rest) >= 3 && strings.EqualFold(rest[0], "chain") &&
				strings.EqualFold(rest[1], "landing") && strings.EqualFold(rest[2], "import") {
				if !hasEq {
					i++
					val = args[i]
				}
				rest = append(rest, "--text="+val)
				continue
			}
			b, err := boolVal(name)
			if err != nil {
				return opts, nil, err
			}
			opts.Text = b
		case "compact":
			b, err := boolVal(name)
			if err != nil {
				return opts, nil, err
			}
			opts.Compact = b
		case "dry-run":
			b, err := boolVal(name)
			if err != nil {
				return opts, nil, err
			}
			opts.DryRun = b
		case "show-secrets":
			b, err := boolVal(name)
			if err != nil {
				return opts, nil, err
			}
			opts.ShowSecrets = b
		case "allow-unsafe":
			b, err := boolVal(name)
			if err != nil {
				return opts, nil, err
			}
			opts.AllowUnsafe = b
		case "h", "help":
			if len(rest) == 0 && !hasEq {
				opts.ShowHelp = true
			} else {
				rest = append(rest, a)
			}
		case "v", "version":
			if len(rest) == 0 && !hasEq {
				opts.ShowVersion = true
			} else {
				rest = append(rest, a)
			}
		case "data-dir":
			v, err := nextVal(name)
			if err != nil {
				return opts, nil, err
			}
			opts.DataDir = v
		case "identity":
			v, err := nextVal(name)
			if err != nil {
				return opts, nil, err
			}
			opts.Identity = v
		case "timeout":
			v, err := nextVal(name)
			if err != nil {
				return opts, nil, err
			}
			d, err := time.ParseDuration(v)
			if err != nil || d <= 0 {
				return opts, nil, usageErr("invalid --timeout %q (example: 30s)", v)
			}
			opts.Timeout = d
			opts.HasTimeout = true
		default:
			rest = append(rest, a)
		}
	}

	return opts, rest, nil
}

func runCLI(args []string, stdout, stderr io.Writer, isTTY bool) int {
	return runCLIWithContext(context.Background(), args, stdout, stderr, isTTY)
}

func runCLIWithContext(ctx context.Context, args []string, stdout, stderr io.Writer, isTTY bool) int {
	g, rest, err := extractGlobalFlags(args)
	useJSON := g.JSON || (!g.Text && !isTTY)

	emitErr := func(err error) int {
		code := exitRuntime
		rpcErr := &rpcError{Code: "ERROR", Message: err.Error()}
		var ce *cliError
		if errors.As(err, &ce) {
			code = ce.ExitCode
			rpcErr = &rpcError{
				Code:    ce.Code,
				Message: ce.Message,
				Hint:    ce.Hint,
			}
		}
		if useJSON {
			writeJSONEnvelope(stdout, false, nil, rpcErr, g.Compact)
		} else {
			fmt.Fprintf(stderr, "Error [%s]: %s\n", rpcErr.Code, rpcErr.Message)
			if rpcErr.Hint != "" {
				fmt.Fprintf(stderr, "Hint: %s\n", rpcErr.Hint)
			}
		}
		return code
	}

	if err != nil {
		return emitErr(err)
	}
	if g.ShowHelp {
		fmt.Fprint(stdout, rootHelpText())
		return exitOK
	}
	if g.ShowVersion {
		rest = []string{"version"}
	}

	identity, err := normalizeIdentity(g.Identity)
	if err != nil {
		return emitErr(err)
	}

	plan, err := buildCommandPlan(rest)
	if err != nil {
		return emitErr(err)
	}
	if plan.HelpText != "" {
		fmt.Fprint(stdout, plan.HelpText)
		return exitOK
	}
	if plan.RawOutput != "" {
		_, _ = io.WriteString(stdout, plan.RawOutput)
		return exitOK
	}

	timeout := 30 * time.Second
	if plan.DefaultTimeout > 0 {
		timeout = plan.DefaultTimeout
	}
	if g.HasTimeout {
		timeout = g.Timeout
	}

	cOpts := clientOptions{
		Context:         ctx,
		DataDir:         g.DataDir,
		Identity:        identity,
		RequireIdentity: strings.TrimSpace(g.Identity) != "",
		Timeout:         timeout,
	}

	if plan.LocalExec != nil {
		data, err := plan.LocalExec(cOpts, g.DryRun)
		if err != nil {
			return emitErr(err)
		}
		if useJSON {
			writeJSONEnvelope(stdout, true, data, nil, g.Compact)
		} else {
			raw, _ := json.Marshal(data)
			prettyPrint(stdout, raw)
		}
		return exitOK
	}

	if plan.Follow != nil {
		followCtx, stop := signal.NotifyContext(ctx, os.Interrupt, syscall.SIGTERM)
		defer stop()
		cOpts.Context = followCtx
		if err := runFollowLoop(followCtx, cOpts, g, plan, stdout, useJSON); err != nil && followCtx.Err() == nil {
			return emitErr(err)
		}
		return exitOK
	}

	resp, err := sendRPCFunc(cOpts, rpcRequest{
		V:      rpcProtocolVersion,
		Method: plan.Method,
		Params: plan.Params,
		Flags: rpcFlags{
			DryRun:      g.DryRun,
			ShowSecrets: g.ShowSecrets,
			AllowUnsafe: g.AllowUnsafe,
		},
	})
	if err != nil {
		return emitErr(err)
	}

	if plan.OutFile != "" {
		updatedData, err := writeLocalOutFile(plan.OutFile, resp.Data, g.DryRun)
		if err != nil {
			return emitErr(err)
		}
		resp.Data = updatedData
	}

	if useJSON {
		var dataVal interface{}
		if len(resp.Data) > 0 {
			_ = json.Unmarshal(resp.Data, &dataVal)
		}
		writeJSONEnvelope(stdout, true, dataVal, nil, g.Compact)
	} else {
		writeHumanOutput(stdout, plan.Method, resp.Data)
	}
	return exitOK
}

func writeLocalOutFile(outPath string, raw json.RawMessage, dryRun bool) (json.RawMessage, error) {
	var m map[string]interface{}
	if err := json.Unmarshal(raw, &m); err != nil {
		return raw, &cliError{
			ExitCode: exitRuntime,
			Code:     "INVALID_RESPONSE",
			Message:  fmt.Sprintf("expected object payload for --out: %v", err),
		}
	}
	content, ok := m["content"].(string)
	if !ok {
		return raw, &cliError{
			ExitCode: exitRuntime,
			Code:     "NO_CONTENT",
			Message:  "server response did not include inline content to write locally",
		}
	}
	absPath, err := filepath.Abs(outPath)
	if err != nil {
		return raw, &cliError{
			ExitCode: exitUsage,
			Code:     "INVALID_PATH",
			Message:  fmt.Sprintf("invalid output path %q: %v", outPath, err),
		}
	}
	if !dryRun {
		if err := writePrivateFile(absPath, content); err != nil {
			return raw, &cliError{
				ExitCode: exitRuntime,
				Code:     "FILE_WRITE_ERROR",
				Message:  fmt.Sprintf("failed writing %s: %v", absPath, err),
			}
		}
	} else {
		m["dryRun"] = true
	}
	delete(m, "content")
	delete(m, "links")
	m["outFile"] = absPath
	m["writtenLocally"] = !dryRun
	m["bytes"] = len(content)
	updated, err := json.Marshal(m)
	if err != nil {
		return raw, err
	}
	return updated, nil
}

func writePrivateFile(path, content string) error {
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			path, err = filepath.EvalSymlinks(path)
			if err != nil {
				return err
			}
			info, err = os.Stat(path)
			if err != nil {
				return err
			}
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("output destination must be a regular file")
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	if runtime.GOOS == "windows" {
		// Overwrite in place to preserve the destination's Windows ACL.
		return os.WriteFile(path, []byte(content), 0o600)
	}
	// CreateTemp starts with owner-only permissions, including when the
	// destination it replaces previously granted access to other users.
	file, err := os.CreateTemp(dir, ".fluxora-export-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	_, writeErr := file.WriteString(content)
	closeErr := file.Close()
	if writeErr != nil {
		return writeErr
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(file.Name(), path)
}

type followSpec struct {
	Mode     string // "logs" | "requests" | "traffic" | "connections"
	Interval time.Duration
	MaxTicks int // 0 = run until ctx cancelled
}

type boundedSeenSet struct {
	limit int
	order []string
	set   map[string]struct{}
}

func newBoundedSeenSet(limit int) *boundedSeenSet {
	return &boundedSeenSet{
		limit: limit,
		set:   make(map[string]struct{}, limit),
	}
}

func (b *boundedSeenSet) add(key string) bool {
	if _, exists := b.set[key]; exists {
		return false
	}
	b.set[key] = struct{}{}
	b.order = append(b.order, key)
	if len(b.order) > b.limit {
		evict := b.order[0]
		b.order = b.order[1:]
		delete(b.set, evict)
	}
	return true
}

func runFollowLoop(
	ctx context.Context,
	cOpts clientOptions,
	g globalOpts,
	plan *commandPlan,
	stdout io.Writer,
	useJSON bool,
) error {
	spec := plan.Follow
	interval := spec.Interval
	if interval <= 0 {
		interval = time.Second
	}
	seen := newBoundedSeenSet(4000)
	ticks := 0

	runOnce := func() error {
		resp, err := sendRPCFunc(cOpts, rpcRequest{
			V:      rpcProtocolVersion,
			Method: plan.Method,
			Params: plan.Params,
			Flags: rpcFlags{
				DryRun:      g.DryRun,
				ShowSecrets: g.ShowSecrets,
				AllowUnsafe: g.AllowUnsafe,
			},
		})
		if err != nil {
			return err
		}

		var m map[string]interface{}
		if err := json.Unmarshal(resp.Data, &m); err != nil {
			return err
		}

		switch spec.Mode {
		case "logs":
			items, _ := m["logs"].([]interface{})
			for _, item := range items {
				row, ok := item.(map[string]interface{})
				if !ok {
					continue
				}
				key := fmt.Sprintf("%v|%v|%v", row["time"], row["level"], row["payload"])
				if !seen.add(key) {
					continue
				}
				if useJSON {
					writeJSONEnvelope(stdout, true, row, nil, true)
				} else {
					fmt.Fprintf(stdout, "%v [%-7v] %v\n", row["time"], row["level"], row["payload"])
				}
			}
		case "requests":
			items, _ := m["requests"].([]interface{})
			for _, item := range items {
				row, ok := item.(map[string]interface{})
				if !ok {
					continue
				}
				key := fmt.Sprintf("%v", row["id"])
				if key == "" || key == "<nil>" {
					key = fmt.Sprintf("%v|%v|%v|%v|%v", row["start"], row["host"], row["destinationPort"], row["process"], row["rule"])
				}
				if !seen.add(key) {
					continue
				}
				if useJSON {
					writeJSONEnvelope(stdout, true, row, nil, true)
				} else {
					host := row["host"]
					if host == nil || fmt.Sprint(host) == "" {
						host = row["destinationIP"]
					}
					fmt.Fprintf(stdout, "%v %-4v %v:%v  rule=%v(%v)  proc=%v  chains=%v\n",
						row["start"], row["network"], host, row["destinationPort"], row["rule"], row["rulePayload"], row["process"], row["chains"])
				}
			}
		case "traffic":
			if useJSON {
				writeJSONEnvelope(stdout, true, m, nil, true)
			} else {
				fmt.Fprintf(stdout, "[%s] up=%v B/s  down=%v B/s  totalUp=%v B  totalDown=%v B  mem=%v B\n",
					time.Now().Format("15:04:05"), m["upBps"], m["downBps"], m["totalUpBytes"], m["totalDownBytes"], m["memoryBytes"])
			}
		case "connections":
			if useJSON {
				writeJSONEnvelope(stdout, true, m, nil, true)
			} else {
				fmt.Fprintf(stdout, "--- [%s] connections=%v/%v ---\n", time.Now().Format("15:04:05"), m["returned"], m["total"])
				printConnectionsListText(stdout, m)
			}
		}
		return nil
	}

	if err := runOnce(); err != nil {
		return err
	}
	ticks++
	if spec.MaxTicks > 0 && ticks >= spec.MaxTicks {
		return nil
	}

	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			if err := runOnce(); err != nil {
				return err
			}
			ticks++
			if spec.MaxTicks > 0 && ticks >= spec.MaxTicks {
				return nil
			}
		}
	}
}

func main() {
	os.Exit(runCLI(os.Args[1:], os.Stdout, os.Stderr, isStdoutTerminal()))
}
