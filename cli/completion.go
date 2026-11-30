package main

import "strings"

func planCompletion(args []string) (*commandPlan, error) {
	pos, err := parsePositionalOnly(args)
	if err != nil {
		return nil, err
	}
	if len(pos) != 1 {
		return nil, usageErr("usage: fluxora-cli completion <bash|zsh|fish|powershell>")
	}
	switch strings.ToLower(pos[0]) {
	case "bash":
		return &commandPlan{RawOutput: bashCompletionScript}, nil
	case "zsh":
		return &commandPlan{RawOutput: zshCompletionScript}, nil
	case "fish":
		return &commandPlan{RawOutput: fishCompletionScript}, nil
	case "powershell", "pwsh", "ps":
		return &commandPlan{RawOutput: powershellCompletionScript}, nil
	default:
		return nil, usageErr("unsupported shell %q (expected bash, zsh, fish, or powershell)", pos[0])
	}
}

const bashCompletionScript = `# bash completion for fluxora-cli
_fluxora_cli_completions() {
  local cur prev cmd sub
  COMPREPLY=()
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev="${COMP_WORDS[COMP_CWORD-1]}"

  local global_flags="--json --text --compact --data-dir --identity --timeout --dry-run --show-secrets --allow-unsafe --version --help"
  local commands="status schema version help completion core mode sysproxy tun dns fakeip connections requests traffic proxy setting profile aggregate provider geo tunnel rule fixed chain warp diag backup webdav script logs system app rpc"

  if [[ "$cur" == -* ]]; then
    COMPREPLY=( $(compgen -W "$global_flags" -- "$cur") )
    return 0
  fi

  local i=1
  cmd=""
  sub=""
  while [[ $i -lt $COMP_CWORD ]]; do
    local w="${COMP_WORDS[$i]}"
    case "$w" in
      --data-dir|--identity|--timeout)
        i=$((i + 2))
        continue
        ;;
      -*)
        i=$((i + 1))
        continue
        ;;
    esac
    if [[ -z "$cmd" ]]; then
      cmd="$w"
    elif [[ -z "$sub" ]]; then
      sub="$w"
      break
    fi
    i=$((i + 1))
  done

  if [[ -z "$cmd" ]]; then
    COMPREPLY=( $(compgen -W "$commands" -- "$cur") )
    return 0
  fi

  if [[ -z "$sub" ]]; then
    local subs=""
    case "$cmd" in
      core) subs="start stop restart status health gc" ;;
      mode) subs="get set rule global direct" ;;
      sysproxy|tun) subs="get on off" ;;
      dns|fakeip) subs="flush" ;;
      connections|conn) subs="list close" ;;
      requests|request|req) subs="list clear" ;;
      traffic|stats) subs="get reset" ;;
      proxy) subs="groups list select delay" ;;
      setting|settings|config) subs="list get set patch" ;;
      profile|profiles) subs="list current use update add delete reorder edit export age yaml nodes chain" ;;
      aggregate|agg) subs="status report create update use delete" ;;
      provider|providers) subs="list update sideload" ;;
      geo) subs="list update" ;;
      tunnel|tunnels) subs="list add remove" ;;
      rule|rules) subs="list enable disable add remove replace" ;;
      fixed) subs="list catalog set enable disable remove retry probe" ;;
      chain) subs="status enable disable set landing fallback diagnostic support-package probe" ;;
      warp) subs="status enable disable set probe register scan noise reset" ;;
      diag|diagnostics) subs="speedtest ip unlock" ;;
      backup) subs="export restore" ;;
      webdav|dav) subs="status set list backup restore" ;;
      script|scripts) subs="list get use set sync options delete" ;;
      logs|log) subs="list clear" ;;
      system|sys) subs="helper loopback" ;;
      app) subs="show restart exit launch local-ip check-update" ;;
      completion) subs="bash zsh fish powershell" ;;
      help) subs="$commands" ;;
    esac
    COMPREPLY=( $(compgen -W "$subs" -- "$cur") )
    return 0
  fi
}
complete -F _fluxora_cli_completions fluxora-cli
`

const zshCompletionScript = `#compdef fluxora-cli

_fluxora-cli() {
  local -a commands global_opts
  global_opts=(
    '--json[Output structured JSON envelope]'
    '--text[Output human-readable text]'
    '--compact[Compact single-line JSON output]'
    '--data-dir[Override Fluxora data directory]:dir:_files -/'
    '--identity[Target identity]:identity:(release dev hosttest)'
    '--timeout[RPC timeout (e.g. 30s)]:duration:'
    '--dry-run[Validate and preview changes without applying]'
    '--show-secrets[Reveal redacted secrets]'
    '--allow-unsafe[Explicitly allow high-risk operations]'
    '(-v --version)'{-v,--version}'[Print CLI version]'
    '(-h --help)'{-h,--help}'[Show help]'
  )
  commands=(
    'status:Show runtime status'
    'schema:Dump machine-readable RPC schema'
    'version:Print CLI version'
    'help:Show command help'
    'completion:Generate shell completions'
    'core:Control Mihomo core lifecycle (start, stop, restart, status, health, gc)'
    'mode:Read or switch outbound routing mode'
    'sysproxy:Read or toggle desktop system proxy'
    'tun:Read or toggle TUN interface'
    'dns:Flush core DNS cache'
    'fakeip:Flush Fake-IP pool'
    'connections:Inspect, watch, or close active connections'
    'requests:Inspect, follow, or clear request tracker'
    'traffic:Read, watch, or reset traffic stats'
    'proxy:Manage proxy groups, selections, and delay tests'
    'setting:Inspect or update typed settings'
    'profile:Manage subscriptions, YAML, nodes, age keys, and per-profile chain'
    'aggregate:Manage multi-subscription aggregates'
    'provider:Inspect, update, or side-load external providers'
    'geo:Inspect or update Geo databases'
    'tunnel:Manage port-forwarding tunnels'
    'rule:Manage override rules'
    'fixed:Manage fixed local proxy routes'
    'chain:Manage chain proxy, landings, fallback pool, and diagnostics'
    'warp:Manage Cloudflare WARP'
    'diag:Run speedtest, IP, and unlock diagnostics'
    'backup:Export or restore local backups'
    'webdav:Configure and sync WebDAV backups'
    'script:Manage JS override scripts'
    'logs:Read, follow, or clear logs'
    'system:Inspect or manage Windows helper service and loopback'
    'app:Control desktop app window, launch, local IP, and updates'
    'rpc:Send raw JSON-RPC call'
  )

  _arguments -C $global_opts '1: :->cmd' '*::arg:->args'
  case $state in
    cmd)
      _describe 'command' commands
      ;;
    args)
      case $line[1] in
        core) _values 'subcommand' start stop restart status health gc ;;
        mode) _values 'subcommand' get set rule global direct ;;
        sysproxy|tun) _values 'subcommand' get on off ;;
        dns|fakeip) _values 'subcommand' flush ;;
        connections|conn) _values 'subcommand' list close ;;
        requests|request|req) _values 'subcommand' list clear ;;
        traffic|stats) _values 'subcommand' get reset ;;
        proxy) _values 'subcommand' groups list select delay ;;
        setting|settings|config) _values 'subcommand' list get set patch ;;
        profile|profiles) _values 'subcommand' list current use update add delete reorder edit export age yaml nodes chain ;;
        aggregate|agg) _values 'subcommand' status report create update use delete ;;
        provider|providers) _values 'subcommand' list update sideload ;;
        geo) _values 'subcommand' list update ;;
        tunnel|tunnels) _values 'subcommand' list add remove ;;
        rule|rules) _values 'subcommand' list enable disable add remove replace ;;
        fixed) _values 'subcommand' list catalog set enable disable remove retry probe ;;
        chain) _values 'subcommand' status enable disable set landing fallback diagnostic support-package probe ;;
        warp) _values 'subcommand' status enable disable set probe register scan noise reset ;;
        diag|diagnostics) _values 'subcommand' speedtest ip unlock ;;
        backup) _values 'subcommand' export restore ;;
        webdav|dav) _values 'subcommand' status set list backup restore ;;
        script|scripts) _values 'subcommand' list get use set sync options delete ;;
        logs|log) _values 'subcommand' list clear ;;
        system|sys) _values 'subcommand' helper loopback ;;
        app) _values 'subcommand' show restart exit launch local-ip check-update ;;
        completion) _values 'shell' bash zsh fish powershell ;;
      esac
      ;;
  esac
}

compdef _fluxora-cli fluxora-cli
`

const fishCompletionScript = `# fish completion for fluxora-cli
set -l fluxora_cmds status schema version help completion core mode sysproxy tun dns fakeip connections requests traffic proxy setting profile aggregate provider geo tunnel rule fixed chain warp diag backup webdav script logs system app rpc

complete -c fluxora-cli -f
complete -c fluxora-cli -l json -d 'Output structured JSON envelope'
complete -c fluxora-cli -l text -d 'Output human-readable text'
complete -c fluxora-cli -l compact -d 'Compact single-line JSON output'
complete -c fluxora-cli -l data-dir -r -d 'Override Fluxora data directory'
complete -c fluxora-cli -l identity -x -a 'release dev hosttest' -d 'Target identity'
complete -c fluxora-cli -l timeout -r -d 'RPC timeout'
complete -c fluxora-cli -l dry-run -d 'Validate and preview without applying'
complete -c fluxora-cli -l show-secrets -d 'Reveal redacted secrets'
complete -c fluxora-cli -l allow-unsafe -d 'Allow high-risk operations'
complete -c fluxora-cli -s h -l help -d 'Show help'
complete -c fluxora-cli -s v -l version -d 'Show version'

complete -c fluxora-cli -n "not __fish_seen_subcommand_from $fluxora_cmds" -a "$fluxora_cmds"
complete -c fluxora-cli -n '__fish_seen_subcommand_from core' -a 'start stop restart status health gc'
complete -c fluxora-cli -n '__fish_seen_subcommand_from mode' -a 'get set rule global direct'
complete -c fluxora-cli -n '__fish_seen_subcommand_from sysproxy tun' -a 'get on off'
complete -c fluxora-cli -n '__fish_seen_subcommand_from dns fakeip' -a 'flush'
complete -c fluxora-cli -n '__fish_seen_subcommand_from connections' -a 'list close'
complete -c fluxora-cli -n '__fish_seen_subcommand_from requests' -a 'list clear'
complete -c fluxora-cli -n '__fish_seen_subcommand_from traffic' -a 'get reset'
complete -c fluxora-cli -n '__fish_seen_subcommand_from proxy' -a 'groups list select delay'
complete -c fluxora-cli -n '__fish_seen_subcommand_from setting' -a 'list get set patch'
complete -c fluxora-cli -n '__fish_seen_subcommand_from profile' -a 'list current use update add delete reorder edit export age yaml nodes chain'
complete -c fluxora-cli -n '__fish_seen_subcommand_from aggregate' -a 'status report create update use delete'
complete -c fluxora-cli -n '__fish_seen_subcommand_from provider' -a 'list update sideload'
complete -c fluxora-cli -n '__fish_seen_subcommand_from geo' -a 'list update'
complete -c fluxora-cli -n '__fish_seen_subcommand_from tunnel' -a 'list add remove'
complete -c fluxora-cli -n '__fish_seen_subcommand_from rule' -a 'list enable disable add remove replace'
complete -c fluxora-cli -n '__fish_seen_subcommand_from fixed' -a 'list catalog set enable disable remove retry probe'
complete -c fluxora-cli -n '__fish_seen_subcommand_from chain' -a 'status enable disable set landing fallback diagnostic support-package probe'
complete -c fluxora-cli -n '__fish_seen_subcommand_from warp' -a 'status enable disable set probe register scan noise reset'
complete -c fluxora-cli -n '__fish_seen_subcommand_from diag' -a 'speedtest ip unlock'
complete -c fluxora-cli -n '__fish_seen_subcommand_from backup' -a 'export restore'
complete -c fluxora-cli -n '__fish_seen_subcommand_from webdav' -a 'status set list backup restore'
complete -c fluxora-cli -n '__fish_seen_subcommand_from script' -a 'list get use set sync options delete'
complete -c fluxora-cli -n '__fish_seen_subcommand_from logs' -a 'list clear'
complete -c fluxora-cli -n '__fish_seen_subcommand_from system' -a 'helper loopback'
complete -c fluxora-cli -n '__fish_seen_subcommand_from app' -a 'show restart exit launch local-ip check-update'
complete -c fluxora-cli -n '__fish_seen_subcommand_from completion' -a 'bash zsh fish powershell'
`

const powershellCompletionScript = `# PowerShell completion for fluxora-cli
Register-ArgumentCompleter -Native -CommandName @('fluxora-cli', 'fluxora-cli.exe') -ScriptBlock {
    param($wordToComplete, $commandAst, $cursorPosition)

    $globalFlags = @(
        '--json', '--text', '--compact', '--data-dir', '--identity', '--timeout',
        '--dry-run', '--show-secrets', '--allow-unsafe', '--version', '--help'
    )
    $subcommands = @{
        'core'        = @('start', 'stop', 'restart', 'status', 'health', 'gc')
        'mode'        = @('get', 'set', 'rule', 'global', 'direct')
        'sysproxy'    = @('get', 'on', 'off')
        'tun'         = @('get', 'on', 'off')
        'dns'         = @('flush')
        'fakeip'      = @('flush')
        'connections' = @('list', 'close')
        'requests'    = @('list', 'clear')
        'traffic'     = @('get', 'reset')
        'proxy'       = @('groups', 'list', 'select', 'delay')
        'setting'     = @('list', 'get', 'set', 'patch')
        'profile'     = @('list', 'current', 'use', 'update', 'add', 'delete', 'reorder', 'edit', 'export', 'age', 'yaml', 'nodes', 'chain')
        'aggregate'   = @('status', 'report', 'create', 'update', 'use', 'delete')
        'provider'    = @('list', 'update', 'sideload')
        'geo'         = @('list', 'update')
        'tunnel'      = @('list', 'add', 'remove')
        'rule'        = @('list', 'enable', 'disable', 'add', 'remove', 'replace')
        'fixed'       = @('list', 'catalog', 'set', 'enable', 'disable', 'remove', 'retry', 'probe')
        'chain'       = @('status', 'enable', 'disable', 'set', 'landing', 'fallback', 'diagnostic', 'support-package', 'probe')
        'warp'        = @('status', 'enable', 'disable', 'set', 'probe', 'register', 'scan', 'noise', 'reset')
        'diag'        = @('speedtest', 'ip', 'unlock')
        'backup'      = @('export', 'restore')
        'webdav'      = @('status', 'set', 'list', 'backup', 'restore')
        'script'      = @('list', 'get', 'use', 'set', 'sync', 'options', 'delete')
        'logs'        = @('list', 'clear')
        'system'      = @('helper', 'loopback')
        'app'         = @('show', 'restart', 'exit', 'launch', 'local-ip', 'check-update')
        'completion'  = @('bash', 'zsh', 'fish', 'powershell')
    }
    $rootCommands = @('status', 'schema', 'version', 'help', 'rpc') + $subcommands.Keys

    if ($wordToComplete -like '-*') {
        return $globalFlags | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
            [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterName', $_)
        }
    }

    $elements = $commandAst.CommandElements | Select-Object -Skip 1 | ForEach-Object { $_.Extent.Text }
    $positionals = @()
    $skipNext = $false
    foreach ($el in $elements) {
        if ($skipNext) { $skipNext = $false; continue }
        if ($el -in @('--data-dir', '--identity', '--timeout')) { $skipNext = $true; continue }
        if ($el -like '-*') { continue }
        if ($el -eq $wordToComplete -and $elements[-1] -eq $wordToComplete) { continue }
        $positionals += $el
    }

    $candidates = if ($positionals.Count -eq 0) {
        $rootCommands
    } elseif ($positionals.Count -eq 1 -and $subcommands.ContainsKey($positionals[0].ToLower())) {
        $subcommands[$positionals[0].ToLower()]
    } else {
        @()
    }

    $candidates | Sort-Object | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
        [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
    }
}
`
