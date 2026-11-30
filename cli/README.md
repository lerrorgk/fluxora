# fluxora-cli

Local control CLI for Fluxora Desktop — designed for terminal workflows, scripts, and AI agents.

The CLI controls the running desktop instance over a Unix domain socket on macOS and Linux, with loopback TCP as a fallback. Windows uses loopback TCP. All TCP connections require a per-session token.

## Installation & PATH

`fluxora-cli` is bundled with every Fluxora desktop release:

- **Windows (Installer)**: Installed to `<InstallDir>\bin\fluxora-cli.exe` and automatically added to `PATH` when the *"Add Fluxora CLI (fluxora-cli) to PATH"* task is selected (open a new terminal after installing).
- **Windows (Portable ZIP)**: Located at `fluxora-cli.exe` next to `Fluxora.exe` (automatically detects `.portable` / `userData`).
- **Linux (`.deb` / `.rpm`)**: Symlinked automatically to `/usr/bin/fluxora-cli`.
- **macOS (`.dmg`)**: Bundled at `/Applications/Fluxora.app/Contents/MacOS/fluxora-cli`. Create a symlink if you want it on `PATH`:
  ```bash
  ln -sf /Applications/Fluxora.app/Contents/MacOS/fluxora-cli /usr/local/bin/fluxora-cli
  ```

### Building from source

Requires Go 1.20+ (stdlib-only, zero third-party Go dependencies):

```bash
cd cli
CGO_ENABLED=0 go build -o fluxora-cli .
```

## Quick Start

```bash
# Inspect runtime status, ports, system proxy & TUN OS readback
fluxora-cli status

# Launch Fluxora desktop if not running and wait until ready
fluxora-cli app launch --wait

# Switch outbound mode, system proxy, TUN, or proxy group node
fluxora-cli mode global
fluxora-cli sysproxy on
fluxora-cli tun on
fluxora-cli proxy groups
fluxora-cli proxy select Proxy "HK-01"

# Stream logs, requests, traffic, or active connections (Ctrl+C to stop)
fluxora-cli logs list --follow
fluxora-cli requests list --follow
fluxora-cli traffic --watch
fluxora-cli connections list --watch

# Inspect per-command usage or dump full machine-readable RPC schema
fluxora-cli profile --help
fluxora-cli schema --json
```

## Global Flags & Safety Model

Global flags may appear before or after subcommands:

| Flag | Description |
| --- | --- |
| `--json` / `--text` | Force JSON envelope or human-readable text (defaults to `--text` on TTY, `--json` when piped) |
| `--compact` | Single-line compact JSON output |
| `--data-dir <path>` | Override Fluxora data directory (env: `FLUXORA_DATA_DIR`) |
| `--identity <name>` | Target `release`, `dev`, or `hosttest` (env: `FLUXORA_IDENTITY`). An explicit selection requires the running instance to report the same identity before the command executes. |
| `--timeout <duration>` | RPC timeout, e.g. `30s`, `2m` |
| `--dry-run` | Validate and preview changes without applying |
| `--show-secrets` | Reveal redacted secrets, passwords, keys, tokens, and URL queries |
| `--allow-unsafe` | Explicitly permit high-risk operations (see below) |

For `chain landing import --text <lines>`, `--text` supplies the import data. To force human-readable output for this command, put the output flag before `chain`.

For `app launch`, the CLI starts the desktop executable beside the CLI by default. Use `--exe <path>` to select another installation. With `--wait`, the CLI waits for the targeted instance to finish initialization.

`profile yaml get` re-encodes redacted YAML, dropping comments and expanding aliases. Pass `--show-secrets` to retrieve the original text.

`backup export` and `backup restore` accept archives up to 64 MiB, including encryption overhead.

**Operations gated behind `--allow-unsafe`**:
- Network exposure & credentials: `clash.allowLan=true`, `clash.externalController=open`, `clash.forceLoopbackController=false`, `clash.secret`, `clash.authentication`, `vpn.networkFix=true`
- Raw profile YAML replacement (`profile yaml set`), direct server-side file output (`--server-out`), provider sideloading (`provider sideload`)
- JavaScript override scripts (`script use/set/sync/options/delete`, `profile edit --script/--use-script-override=true`)
- Destructive restore / cloud credential changes (`backup restore`, `webdav set/restore`)
- Windows privileged actions (`system helper install|start|stop`, `system loopback`)

**Passing secrets safely**: Prefer `--password-stdin` or `--password-file <path>` (and `--age-key-file <path>`) over inline `--password` arguments so secrets do not appear in shell history or process listings.

## Command Groups

Run `fluxora-cli <command> --help` for full flag details:

- **Lifecycle & Core**: `status`, `schema`, `core <start|stop|restart|status|health|gc>`, `app <show|restart|exit|launch|local-ip|check-update>`
- **Routing & Proxies**: `mode`, `sysproxy`, `tun`, `dns flush`, `fakeip flush`, `proxy <groups|list|select|delay>`, `fixed <list|catalog|set|enable|disable|remove|retry|probe>`
- **Settings**: `setting <list|get|set|patch>`
- **Profiles & Aggregates**: `profile <list|current|use|update|add|delete|reorder|edit|export|age|yaml|nodes|chain>`, `aggregate <status|report|create|update|use|delete>`
- **Rules, Providers, Geo & Tunnels**: `rule <list|enable|disable|add|remove|replace>` (`--profile` or `--aggregate`), `provider <list|update|sideload>`, `geo <list|update>`, `tunnel <list|add|remove>`
- **Chain Proxy & WARP**: `chain <status|enable|disable|set|landing|fallback|diagnostic|support-package|probe>`, `warp <status|enable|disable|set|probe|register|scan|noise|reset>`
- **Diagnostics & Observability**: `diag <speedtest|ip|unlock>`, `logs <list|clear>`, `requests <list|clear>`, `connections <list|close>`, `traffic <get|reset>`
- **Backup, Scripts & System**: `backup <export|restore>`, `webdav <status|set|list|backup|restore>`, `script <list|get|use|set|sync|options|delete>`, `system <helper|loopback>`, `rpc <method> [json]`

## JSON Envelope & Exit Codes (Automation / AI)

When piped or invoked with `--json`, responses always use a uniform JSON envelope:

```json
{"ok": true, "data": { ... }}
```

```json
{"ok": false, "error": {"code": "UNSAFE_OPERATION_DENIED", "message": "...", "hint": "..."}}
```

| Exit Code | Meaning |
| --- | --- |
| `0` | Success |
| `1` | Runtime / core / application error |
| `2` | Invalid arguments, validation error, redacted secret refusal, or `--allow-unsafe` required |
| `3` | Fluxora is not running, not ready yet, or control channel is unreachable |
| `4` | Control channel unauthorized, protocol version mismatch, or running instance identity differs from the explicit selection |

## Shell Completions

```bash
# Bash
source <(fluxora-cli completion bash)

# Zsh
fluxora-cli completion zsh > "${fpath[1]}/_fluxora-cli"

# Fish
fluxora-cli completion fish > ~/.config/fish/completions/fluxora-cli.fish

# PowerShell
fluxora-cli completion powershell | Out-String | Invoke-Expression
```
