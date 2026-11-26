package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"time"
)

// Overridden at build time via -ldflags "-X main.cliVersion=..."
var cliVersion = "dev"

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
			rest = append(rest, a)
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
			opts.ShowHelp = true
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

	timeout := 30 * time.Second
	if plan.DefaultTimeout > 0 {
		timeout = plan.DefaultTimeout
	}
	if g.HasTimeout {
		timeout = g.Timeout
	}

	cOpts := clientOptions{
		DataDir:  g.DataDir,
		Identity: identity,
		Timeout:  timeout,
	}

	if plan.LocalExec != nil {
		data, err := plan.LocalExec(cOpts)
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

	resp, err := sendRPC(cOpts, rpcRequest{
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

func main() {
	os.Exit(runCLI(os.Args[1:], os.Stdout, os.Stderr, isStdoutTerminal()))
}
