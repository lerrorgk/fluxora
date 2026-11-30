package main

import (
	"fmt"
	"strings"
)

func hasHelpFlag(args []string) bool {
	for _, a := range args {
		if a == "--" {
			return false
		}
		if a == "-h" || a == "--help" {
			return true
		}
	}
	return false
}

func commandHelpText(args []string) string {
	// Strip leading "help" or any -h/--help tokens to find the command topic.
	var topic []string
	for _, a := range args {
		if a == "--" {
			break
		}
		if a == "-h" || a == "--help" {
			continue
		}
		if strings.HasPrefix(a, "-") {
			continue
		}
		topic = append(topic, strings.ToLower(a))
	}
	if len(topic) > 0 && topic[0] == "help" {
		topic = topic[1:]
	}
	if len(topic) == 0 {
		return rootHelpText()
	}

	switch topic[0] {
	case "status":
		return `Usage:
  fluxora-cli status

Show runtime status: core state, uptime, effective/configured ports,
system proxy & TUN OS readback, active profile, and feature counts.
`
	case "schema", "capabilities":
		return `Usage:
  fluxora-cli schema

Dump machine-readable protocol version, flags, all supported RPC methods,
and all typed settings with types, effects, and current values.
`
	case "version":
		return `Usage:
  fluxora-cli version
  fluxora-cli --version

Print fluxora-cli version and RPC protocol version.
`
	case "core":
		return `Usage:
  fluxora-cli core <start | stop | restart | status | health | gc>

Subcommands:
  start                    Start the Mihomo core
  stop                     Stop the Mihomo core
  restart                  Restart the Mihomo core
  status                   Show full runtime status (alias of "status")
  health                   Run a live CoreHealthService probe
  gc [--free-os-memory]    Trigger Go GC in Mihomo core
`
	case "mode":
		return `Usage:
  fluxora-cli mode [get | set <rule|global|direct> | <rule|global|direct>]

Read or switch the outbound routing mode.
`
	case "sysproxy":
		return `Usage:
  fluxora-cli sysproxy [get | on | off]

Read or toggle the desktop system proxy with OS-level readback.
`
	case "tun":
		return `Usage:
  fluxora-cli tun [get | on | off]

Read or toggle the Mihomo TUN interface with OS-level readback.
`
	case "dns":
		return `Usage:
  fluxora-cli dns flush

Flush the Mihomo core DNS cache.
`
	case "fakeip":
		return `Usage:
  fluxora-cli fakeip flush

Flush the Mihomo core Fake-IP pool.
`
	case "connections", "conn":
		return `Usage:
  fluxora-cli connections [list] [--limit N] [--host Q] [--process Q] [--watch] [--interval 1s]
  fluxora-cli connections close (<id> | --all)

Inspect, watch, or close active Mihomo connections.
`
	case "requests", "request", "req":
		return `Usage:
  fluxora-cli requests [list] [--limit N] [--host Q] [--process Q] [--rule Q] [--follow] [--interval 1s]
  fluxora-cli requests clear

Inspect, tail (--follow), or clear historical request tracker entries.
`
	case "traffic", "stats":
		return `Usage:
  fluxora-cli traffic [get] [--watch] [--interval 1s]
  fluxora-cli traffic reset

Read live traffic rates, totals, memory, and core counters, or reset counters.
`
	case "proxy":
		return `Usage:
  fluxora-cli proxy groups [--all | --include-hidden]
  fluxora-cli proxy list <group>
  fluxora-cli proxy select <group> <node>
  fluxora-cli proxy delay <group> [node] [--url <test-url>]

Inspect proxy groups/nodes, change selections (supports --dry-run), and run delay tests.
`
	case "setting", "settings", "config":
		return `Usage:
  fluxora-cli setting list
  fluxora-cli setting get [key]...
  fluxora-cli setting set <key=value>...
  fluxora-cli setting set <key> <value> [--string]
  fluxora-cli setting patch (<json-object> | --file <path|->)

Notes:
  - Values are parsed as JSON literals when valid (bool/int/array), falling back to strings.
  - Use key:=rawvalue or --string to force string interpretation.
  - High-risk keys (allowLan=true, externalController=open, forceLoopbackController=false,
    secret, authentication, vpn.networkFix=true) require --allow-unsafe.
`
	case "profile", "profiles":
		return `Usage:
  fluxora-cli profile list
  fluxora-cli profile current
  fluxora-cli profile use <id|label>
  fluxora-cli profile update [<id|label> | --all]
  fluxora-cli profile add (--url <url> | --file <path>) [--label L] [--age-key K | --age-key-file F] [--use]
  fluxora-cli profile delete <id|label>
  fluxora-cli profile reorder <id|label>...
  fluxora-cli profile edit [target] [--label L] [--url U] [--portal-url U] [--portal-label L]
                           [--auto-update true|false] [--auto-update-minutes N]
                           [--script <id|label|none>] [--use-script-override true|false]
                           [--join-aggregate true|false] [--aggregate-alias A]
                           [--group-switch <group>=true|false]... [--replace-group-switches]
                           [--age-key K | --age-key-file F]
  fluxora-cli profile export [target] [--name N] [--query Q] [--type T] [--out <file>] --show-secrets
  fluxora-cli profile age keygen
  fluxora-cli profile age pubkey [<secret-key> | --secret-key-file F | --secret-key-stdin]
  fluxora-cli profile yaml get [target] [--effective | --preview] [--out <file>] [--server-out <file>]
  fluxora-cli profile yaml set [target] (--file <path> | --content <yaml>) --allow-unsafe
  fluxora-cli profile nodes list [target] [--query Q] [--type T] [--limit N] [--verbose]
  fluxora-cli profile nodes add [--profile P] (--file <path> | --link <uri>... | <uri>...)
  fluxora-cli profile nodes remove [--profile P] <nodeName>...
  fluxora-cli profile nodes override --node <name> [--profile P] [--set k=v]... [--fields <json>] [--rename R] [--clear] [--replace]
  fluxora-cli profile chain get [target]
  fluxora-cli profile chain set [target] [--enable true|false] [--pre N | --clear-pre] [--landing N | --clear-landing]
`
	case "aggregate", "agg":
		return `Usage:
  fluxora-cli aggregate status
  fluxora-cli aggregate report
  fluxora-cli aggregate create --name <name> [--member <id|label>]... [--mode nodePool|full|custom] [--script-timing before|after] [--merge-nodes true|false] [--merge-groups true|false] [--merge-rules true|false] [--merge-rule-providers true|false] [--merge-member-scripts true|false] [--apply-node-overrides true|false] [--use]
  fluxora-cli aggregate update [target] [--name N] [--member M]... [--add-member M]... [--remove-member M]... [--mode ...]
  fluxora-cli aggregate use <id|name|none>
  fluxora-cli aggregate delete <id|name>
`
	case "provider", "providers":
		return `Usage:
  fluxora-cli provider list [--type proxy|rule]
  fluxora-cli provider update (<name> | --all)
  fluxora-cli provider sideload <name> --file <path> --allow-unsafe
`
	case "geo":
		return `Usage:
  fluxora-cli geo list
  fluxora-cli geo update [geosite|mmdb|asn|all]
`
	case "tunnel", "tunnels":
		return `Usage:
  fluxora-cli tunnel list
  fluxora-cli tunnel add (<spec> | --address <a:p> --target <t:p> [--network tcp/udp] [--proxy P]) [--override]
  fluxora-cli tunnel remove (--id ID | --index N | --all)
`
	case "rule", "rules":
		return `Usage:
  fluxora-cli rule list [--profile P | --aggregate <id|name|global>]
  fluxora-cli rule enable|disable [--profile P | --aggregate <id|name|global>] [--type override|added]
  fluxora-cli rule add <rule>... [--profile P | --aggregate <id|name|global>] [--position top|bottom] [--type override|added] [--no-enable]
  fluxora-cli rule remove (--id ID | --value RULE | --index N | --all) [--profile P | --aggregate <id|name|global>]
  fluxora-cli rule replace (<rule>... | --file <path|->) [--profile P | --aggregate <id|name|global>] [--type override|added] [--enable true|false]
`
	case "fixed":
		return `Usage:
  fluxora-cli fixed list
  fluxora-cli fixed catalog [--source <profileId|label|landing>]
  fluxora-cli fixed set --port <PORT> (--hop <source:node>... | --hops-json <json>) [--previous-port P] [--name N] [--enabled true|false]
  fluxora-cli fixed enable|disable|remove|retry <port>
  fluxora-cli fixed probe <port> [--url <test-url>] [--timeout-ms N]
`
	case "chain":
		return `Usage:
  fluxora-cli chain status
  fluxora-cli chain enable|disable|probe
  fluxora-cli chain set [--enable true|false] [--hop-mode twoHop|threeHop] [--dialer D] [--hop1 N] [--hop2 N] [--hop3 N] [--front-hops a,b] [--group-name G] [--auto-inject true|false] [--dedicated-group true|false] [--prevent-dns-leak true|false] [--prevent-webrtc-leak true|false]
  fluxora-cli chain landing list
  fluxora-cli chain landing add --server <host> --port <port> [--protocol socks5|http|ss|trojan|vless|vmess] [--name N] [--username U] [--password P | --password-file F | --password-stdin] [--cipher C] [--tls] [--sni S] [--no-udp] [--dialer D] [--disabled]
  fluxora-cli chain landing import (--file <path> | --text <lines> | <lines>) [--dialer D]
  fluxora-cli chain landing edit <id|name> [--name N] [--protocol P] [--server S] [--port P] [--username U] [--password P | --password-file F | --password-stdin] [--cipher C] [--tls true|false] [--sni S] [--udp true|false] [--dialer D] [--enable true|false]
  fluxora-cli chain landing remove|enable|disable <id|name>
  fluxora-cli chain landing prune
  fluxora-cli chain landing health [target | --all] [--include-disabled]
  fluxora-cli chain landing check-residential <id|name> [--expected-ip IP] [--timeout-ms N]
  fluxora-cli chain fallback list
  fluxora-cli chain fallback add|remove|enable|disable <node> --role <entry|relay|exit>
  fluxora-cli chain fallback role <node> --from <entry|relay|exit> --to <entry|relay|exit>
  fluxora-cli chain diagnostic export
  fluxora-cli chain support-package [--section summary|telemetry|intelligence|insight|decision|recoveryHistory]...
`
	case "warp":
		return `Usage:
  fluxora-cli warp status
  fluxora-cli warp enable|disable|probe
  fluxora-cli warp set [--enable true|false] [--mode googleAndAi|all|custom] [--routing warpOverProxy|proxyOverWarp] [--server S] [--port P] [--clean-ip IP] [--mtu N] [--udp true|false] [--remote-dns-resolve true|false] [--dialer D] [--proxy-name N] [--group-name G] [--license L] [--private-key K] [--public-key K] [--peer-public-key K] [--ip CIDR] [--ipv6 CIDR] [--reserved a,b,c] [--custom-rules "r1;r2"]
  fluxora-cli warp register [--license <key>]
  fluxora-cli warp scan [--limit N] [--candidate host:port]... [--apply-best]
  fluxora-cli warp noise [--count C] [--mode M] [--size S] [--delay D]
  fluxora-cli warp reset [--keys-only]
`
	case "diag", "diagnostics":
		return `Usage:
  fluxora-cli diag speedtest [--outbound O] [--timeout-sec N] [--no-wait | --status]
  fluxora-cli diag ip [explicit-ip] [--v4 | --v6 | --version auto|v4|v6] [--reputation] [--direct] [--cached]
  fluxora-cli diag unlock [platform]... [--platform P]... [--category C] [--all | --list]
`
	case "backup":
		return `Usage:
  fluxora-cli backup export <file> [--password P | --password-file F | --password-stdin]
  fluxora-cli backup restore <file> [--option all|onlyProfiles] [--password P | --password-file F | --password-stdin] --allow-unsafe

Notes:
  - Exporting an unencrypted backup without a password requires --show-secrets or --allow-unsafe.
  - Prefer --password-stdin or --password-file over --password in shared environments.
`
	case "webdav", "dav":
		return `Usage:
  fluxora-cli webdav status [--ping]
  fluxora-cli webdav set (--clear | --uri U --user U (--password P | --password-file F | --password-stdin) [--file-name N] [--test]) --allow-unsafe
  fluxora-cli webdav list
  fluxora-cli webdav backup [--password P | --password-file F | --password-stdin]
  fluxora-cli webdav restore [name] [--option all|onlyProfiles] [--password P | --password-file F | --password-stdin] --allow-unsafe
`
	case "script", "scripts":
		return `Usage:
  fluxora-cli script list
  fluxora-cli script get [target] [--out <file>]
  fluxora-cli script use <id|label|none> [--allow-unsafe]
  fluxora-cli script set --label <name> (--file <path> | --content <js>) [--use] --allow-unsafe
  fluxora-cli script sync ([target] | --url <url> [--label L] [--use]) --allow-unsafe
  fluxora-cli script options [target] [--set key=true|false]... [--clear] [--replace] [--allow-unsafe]
  fluxora-cli script delete <id|label> --allow-unsafe
`
	case "logs", "log":
		return `Usage:
  fluxora-cli logs [list] [--limit N] [--level info|warning|error|debug] [--query Q] [--follow] [--interval 1s]
  fluxora-cli logs clear
`
	case "system", "sys":
		return `Usage:
  fluxora-cli system helper [status | install | register | start | stop --allow-unsafe]
  fluxora-cli system loopback --allow-unsafe
`
	case "app":
		return `Usage:
  fluxora-cli app show
  fluxora-cli app restart
  fluxora-cli app exit
  fluxora-cli app launch [--exe <path>] [--wait] [--wait-timeout 20s]
  fluxora-cli app local-ip [--cached]
  fluxora-cli app check-update [--prerelease]
`
	case "rpc":
		return `Usage:
  fluxora-cli rpc <method> [json-params | --params <json> | --params-file <path|->]

Send a raw JSON-RPC method call directly to the running Fluxora instance.
Run "fluxora-cli schema" to inspect all available methods.
`
	case "completion":
		return `Usage:
  fluxora-cli completion <bash | zsh | fish | powershell>

Generate shell completion script for fluxora-cli.
Examples:
  Bash:       source <(fluxora-cli completion bash)
  Zsh:        fluxora-cli completion zsh > "${fpath[1]}/_fluxora-cli"
  Fish:       fluxora-cli completion fish > ~/.config/fish/completions/fluxora-cli.fish
  PowerShell: fluxora-cli completion powershell | Out-String | Invoke-Expression
`
	default:
		return fmt.Sprintf("Unknown help topic %q.\n\n%s", topic[0], rootHelpText())
	}
}
