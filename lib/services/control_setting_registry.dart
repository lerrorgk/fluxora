import 'package:collection/collection.dart';
import 'package:fluxora/common/network_matcher.dart';
import 'package:fluxora/enum/enum.dart';
import 'package:fluxora/models/models.dart';

/// Structured error returned by the local control RPC layer.
class ControlRpcException implements Exception {
  const ControlRpcException(this.code, this.message, {this.hint});

  final String code;
  final String message;
  final String? hint;

  Map<String, Object?> toErrorJson() => {
    'code': code,
    'message': message,
    if (hint != null && hint!.isNotEmpty) 'hint': hint,
  };

  @override
  String toString() => 'ControlRpcException($code): $message';
}

/// Side effect required to make a setting change take effect in Fluxora.
enum SettingApplyEffect {
  saveOnly(0),
  updateClashConfig(1),
  applyProfile(2);

  const SettingApplyEffect(this.rank);
  final int rank;

  SettingApplyEffect merge(SettingApplyEffect other) =>
      other.rank > rank ? other : this;
}

/// Which top-level Riverpod provider slices were mutated by a setting patch.
enum ConfigSlice {
  patchClashConfig,
  networkProps,
  vpnProps,
  appSetting,
  proxiesStyle,
  windowProps,
  overrideDns,
  overrideNtp,
  overrideSniffer,
  overrideTunnel,
  overrideExperimental,
  overrideTestUrl,
  nodeExcludeFilter,
  healthCheckTimeout,
}

const _redactedPlaceholder = '<redacted>';

/// Redacts a secret string unless [showSecrets] is explicitly requested.
String redactSecret(String value, {required bool showSecrets}) {
  if (showSecrets || value.isEmpty) return value;
  return _redactedPlaceholder;
}

/// Redacts userinfo and query parameters from a subscription/portal URL unless
/// [showSecrets] is explicitly requested.
String redactUrl(String rawUrl, {required bool showSecrets}) {
  if (showSecrets || rawUrl.isEmpty) return rawUrl;
  final uri = Uri.tryParse(rawUrl);
  if (uri == null || !uri.hasScheme) return _redactedPlaceholder;
  final hasQuery = uri.hasQuery && uri.query.isNotEmpty;
  final hasUserInfo = uri.userInfo.isNotEmpty;
  final hasFragment = uri.hasFragment && uri.fragment.isNotEmpty;
  final path = uri.path.isEmpty ? '' : uri.path;
  final hostPart = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  final userPart = hasUserInfo ? '$_redactedPlaceholder@' : '';
  final queryPart = hasQuery ? '?$_redactedPlaceholder' : '';
  final fragmentPart = hasFragment ? '#$_redactedPlaceholder' : '';
  return '${uri.scheme}://$userPart$hostPart$path$queryPart$fragmentPart';
}

/// Definition for one typed setting key exposed to the CLI/RPC layer.
class ControlSettingDef {
  const ControlSettingDef({
    required this.key,
    required this.type,
    required this.description,
    required this.effect,
    required this.slice,
    required this.read,
    required this.write,
    this.enumValues,
    this.secret = false,
    this.unsafe = false,
    this.unsafePredicate,
    this.touchesSystemProxy = false,
  });

  final String key;
  final String type;
  final String description;
  final SettingApplyEffect effect;
  final ConfigSlice slice;
  final Object? Function(Config config) read;
  final Config Function(Config config, Object? parsedValue) write;
  final List<String>? enumValues;
  final bool secret;
  final bool unsafe;
  final bool Function(Object? parsedValue)? unsafePredicate;
  final bool touchesSystemProxy;

  bool requiresUnsafe(Object? parsedValue) {
    if (unsafePredicate != null) return unsafePredicate!(parsedValue);
    return unsafe;
  }

  Object? readForOutput(Config config, {required bool showSecrets}) {
    final value = read(config);
    if (!secret || showSecrets) return value;
    if (value == null) return null;
    if (value is String) {
      return value.isEmpty ? '' : _redactedPlaceholder;
    }
    if (value is List) {
      return value.map((_) => _redactedPlaceholder).toList();
    }
    return _redactedPlaceholder;
  }

  Map<String, Object?> toSchemaJson(
    Config? config, {
    required bool showSecrets,
  }) => {
    'key': key,
    'type': type,
    if (enumValues != null) 'enum': enumValues,
    'description': description,
    'effect': effect.name,
    'secret': secret,
    'unsafe': unsafe || unsafePredicate != null,
    if (config != null) 'value': readForOutput(config, showSecrets: showSecrets),
  };
}

class SettingChange {
  const SettingChange({
    required this.key,
    required this.before,
    required this.after,
    required this.changed,
    required this.effect,
  });

  final String key;
  final Object? before;
  final Object? after;
  final bool changed;
  final SettingApplyEffect effect;

  Map<String, Object?> toJson() => {
    'key': key,
    'before': before,
    'after': after,
    'changed': changed,
    'effect': effect.name,
  };
}

class SettingPatchResult {
  const SettingPatchResult({
    required this.config,
    required this.changes,
    required this.effect,
    required this.slices,
    required this.touchesSystemProxy,
  });

  final Config config;
  final List<SettingChange> changes;
  final SettingApplyEffect effect;
  final Set<ConfigSlice> slices;
  final bool touchesSystemProxy;

  bool get hasChanges => changes.any((c) => c.changed);
}

class ControlSettingRegistry {
  ControlSettingRegistry._() {
    for (final def in _buildDefs()) {
      _byKey[def.key] = def;
    }
  }

  static final ControlSettingRegistry instance = ControlSettingRegistry._();

  final Map<String, ControlSettingDef> _byKey = {};

  List<ControlSettingDef> get definitions =>
      List.unmodifiable(_byKey.values);

  ControlSettingDef? lookup(String key) => _byKey[key];

  List<Map<String, Object?>> describeAll(
    Config? config, {
    required bool showSecrets,
  }) => [
    for (final def in _byKey.values)
      def.toSchemaJson(config, showSecrets: showSecrets),
  ];

  /// Validates and computes an atomic multi-key patch against [initial].
  ///
  /// Nothing is mutated on error: every key, type, range, and unsafe gate is
  /// verified before returning the updated [Config].
  SettingPatchResult evaluatePatch(
    Config initial,
    Map<String, Object?> updates, {
    required bool allowUnsafe,
    required bool showSecrets,
  }) {
    if (updates.isEmpty) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'No setting updates were provided',
        hint: 'Pass one or more key=value pairs or a non-empty JSON object.',
      );
    }

    var current = initial;
    final changes = <SettingChange>[];
    var effect = SettingApplyEffect.saveOnly;
    final slices = <ConfigSlice>{};
    var touchesSystemProxy = false;

    for (final entry in updates.entries) {
      final key = entry.key.trim();
      final def = _byKey[key];
      if (def == null) {
        throw ControlRpcException(
          'UNKNOWN_SETTING',
          'Unknown setting key: "$key"',
          hint: 'Run "fluxora-cli setting list" to inspect all supported keys.',
        );
      }

      final parsed = _parseAndValidate(def, entry.value);
      if (def.requiresUnsafe(parsed) && !allowUnsafe) {
        throw ControlRpcException(
          'UNSAFE_OPERATION_DENIED',
          'Modifying "$key" requires the explicit --allow-unsafe flag',
          hint: 'Re-run with --allow-unsafe if you intentionally want this change.',
        );
      }

      final beforeRaw = def.read(current);
      final beforeOut = def.readForOutput(current, showSecrets: showSecrets);
      final next = def.write(current, parsed);
      final afterRaw = def.read(next);
      final afterOut = def.readForOutput(next, showSecrets: showSecrets);
      final changed = !const DeepCollectionEquality().equals(beforeRaw, afterRaw);

      changes.add(
        SettingChange(
          key: key,
          before: beforeOut,
          after: afterOut,
          changed: changed,
          effect: def.effect,
        ),
      );
      if (changed) {
        current = next;
        effect = effect.merge(def.effect);
        slices.add(def.slice);
        if (def.touchesSystemProxy) {
          touchesSystemProxy = true;
        }
      }
    }

    if (slices.contains(ConfigSlice.patchClashConfig)) {
      _validateInboundPortCollisions(current.patchClashConfig);
    }

    return SettingPatchResult(
      config: current,
      changes: changes,
      effect: effect,
      slices: slices,
      touchesSystemProxy: touchesSystemProxy,
    );
  }

  Object? _parseAndValidate(ControlSettingDef def, Object? raw) {
    switch (def.type) {
      case 'bool':
        return _parseBool(def.key, raw);
      case 'int':
        final v = _parseInt(def.key, raw);
        _validateIntRange(def.key, v);
        return v;
      case 'string':
        final v = _parseString(def.key, raw);
        _validateString(def.key, v);
        return v;
      case 'enum':
        final v = _parseString(def.key, raw);
        return _normalizeEnum(def, v);
      case 'stringList':
        final v = _parseStringList(def.key, raw);
        _validateStringList(def.key, v);
        return v;
      case 'stringMap':
        return _parseStringMap(def.key, raw);
      case 'sniffMap':
        return _parseSniffMap(def.key, raw);
      default:
        throw ControlRpcException(
          'INTERNAL_ERROR',
          'Unsupported setting type "${def.type}" for "${def.key}"',
        );
    }
  }

  static bool _parseBool(String key, Object? raw) {
    if (raw is bool) return raw;
    if (raw is String) {
      switch (raw.trim().toLowerCase()) {
        case 'true' || '1' || 'on' || 'yes':
          return true;
        case 'false' || '0' || 'off' || 'no':
          return false;
      }
    }
    throw ControlRpcException(
      'INVALID_VALUE',
      'Setting "$key" expects a boolean (true/false), got: $raw',
    );
  }

  static int _parseInt(String key, Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw == raw.toInt()) return raw.toInt();
    if (raw is String) {
      final parsed = int.tryParse(raw.trim());
      if (parsed != null) return parsed;
    }
    throw ControlRpcException(
      'INVALID_VALUE',
      'Setting "$key" expects an integer, got: $raw',
    );
  }

  static String _parseString(String key, Object? raw) {
    if (raw == null) return '';
    if (raw is String) return raw;
    if (raw is num || raw is bool) return raw.toString();
    throw ControlRpcException(
      'INVALID_VALUE',
      'Setting "$key" expects a string, got: ${raw.runtimeType}',
    );
  }

  static List<String> _parseStringList(String key, Object? raw) {
    if (raw is List) {
      return raw.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList();
    }
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return <String>[];
      return trimmed
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }
    throw ControlRpcException(
      'INVALID_VALUE',
      'Setting "$key" expects a string list (JSON array or comma-separated string)',
    );
  }

  static Map<String, String> _parseStringMap(String key, Object? raw) {
    if (raw is Map) {
      final result = <String, String>{};
      raw.forEach((k, v) {
        final ks = k.toString().trim();
        if (ks.isNotEmpty) {
          result[ks] = v?.toString() ?? '';
        }
      });
      return result;
    }
    throw ControlRpcException(
      'INVALID_VALUE',
      'Setting "$key" expects a JSON object mapping strings to strings',
    );
  }

  static Map<String, SnifferConfig> _parseSniffMap(String key, Object? raw) {
    if (raw is! Map) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Setting "$key" expects a JSON object mapping protocol names (e.g. HTTP, TLS, QUIC) to {"ports": [...], "override-destination": bool}',
      );
    }
    final result = <String, SnifferConfig>{};
    for (final entry in raw.entries) {
      final proto = entry.key.toString().trim();
      if (proto.isEmpty) continue;
      final value = entry.value;
      if (value is! Map) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Protocol "$proto" in "$key" must be a JSON object',
        );
      }
      final portsRaw = value['ports'];
      final ports = portsRaw == null
          ? <String>[]
          : _parseStringList('$key.$proto.ports', portsRaw);
      final rawOverride = value.containsKey('override-destination')
          ? value['override-destination']
          : value['overrideDest'];
      final overrideDest = rawOverride == null
          ? null
          : _parseBool('$key.$proto.override-destination', rawOverride);
      result[proto] = SnifferConfig(ports: ports, overrideDest: overrideDest);
    }
    return result;
  }

  static void _validateIntRange(String key, int value) {
    if (key == 'clash.mixedPort' ||
        key == 'clash.socksPort' ||
        key == 'clash.port' ||
        key == 'clash.redirPort' ||
        key == 'clash.tproxyPort') {
      if (value < 0 || value > 65535) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" must be between 0 and 65535 (got $value)',
        );
      }
      return;
    }
    if (key == 'clash.ntp.port') {
      if (value < 1 || value > 65535) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" must be between 1 and 65535 (got $value)',
        );
      }
      return;
    }
    if (key == 'clash.tun.mtu') {
      if (value < 1280 || value > 65535) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" must be between 1280 and 65535 (got $value)',
        );
      }
      return;
    }
    if (key == 'clash.keepAliveInterval') {
      if (value < 0 || value > 3600) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" must be between 0 and 3600 (got $value)',
        );
      }
      return;
    }
    if (key == 'clash.dns.fakeIpTtl' || key == 'clash.ntp.interval') {
      if (value < 1 || value > 86400) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" must be between 1 and 86400 (got $value)',
        );
      }
      return;
    }
    if (key == 'app.healthCheckTimeout') {
      if (value < 500 || value > 60000) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" must be between 500 and 60000 ms (got $value)',
        );
      }
      return;
    }
    if (key == 'proxies.concurrencyLimit') {
      if (value < 1 || value > 500) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" must be between 1 and 500 (got $value)',
        );
      }
    }
  }

  static void _validateInboundPortCollisions(ClashConfig clash) {
    final active = <int, String>{};
    final ports = <(String, int)>[
      ('clash.mixedPort', clash.mixedPort),
      ('clash.socksPort', clash.socksPort),
      ('clash.port', clash.port),
      ('clash.redirPort', clash.redirPort),
      ('clash.tproxyPort', clash.tproxyPort),
    ];
    for (final (key, port) in ports) {
      if (port <= 0) continue;
      final existing = active[port];
      if (existing != null) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Inbound port conflict: "$key" and "$existing" cannot both use port $port',
        );
      }
      active[port] = key;
    }
  }

  static void _validateString(String key, String value) {
    if (key == 'app.nodeExcludeFilter' && value.isNotEmpty) {
      try {
        RegExp(value);
      } catch (e) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" must be a valid regular expression: $e',
        );
      }
    }
    if (key == 'vpn.smartAutoStopNetworks' && value.trim().isNotEmpty) {
      final err = NetworkMatcher.getValidationError(value.trim());
      if (err != null) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" is invalid: $err',
        );
      }
    }
    if ((key == 'app.testUrl' ||
            key == 'app.networkDetectionUrl' ||
            key == 'clash.externalUiUrl' ||
            key == 'clash.geoXUrl.mmdb' ||
            key == 'clash.geoXUrl.asn' ||
            key == 'clash.geoXUrl.geosite') &&
        value.trim().isNotEmpty) {
      final uri = Uri.tryParse(value.trim());
      if (uri == null ||
          !{'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
          uri.host.isEmpty) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Setting "$key" must be an http(s) URL (got "$value")',
        );
      }
    }
  }

  static void _validateStringList(String key, List<String> values) {
    if (key == 'network.bypassDomain' && values.contains('::1')) {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'Bare "::1" is not allowed in network.bypassDomain (breaks Windows WinINet)',
        hint: 'Remove "::1"; use "localhost" or "127.*" instead.',
      );
    }
    if (key == 'clash.authentication') {
      for (final entry in values) {
        final idx = entry.indexOf(':');
        if (idx <= 0 || idx == entry.length - 1) {
          throw ControlRpcException(
            'INVALID_VALUE',
            'Each clash.authentication entry must be "user:password" (got invalid entry)',
          );
        }
      }
    }
    if (key == 'app.pinnedMediaPlatforms') {
      final allowed = MediaPlatform.values.map((e) => e.name.toLowerCase()).toSet();
      for (final entry in values) {
        final lower = entry.trim().toLowerCase();
        if (lower == 'chatgpt') continue;
        if (!allowed.contains(lower)) {
          throw ControlRpcException(
            'INVALID_VALUE',
            'Unknown media platform "$entry" in app.pinnedMediaPlatforms',
            hint: 'Allowed: ${MediaPlatform.values.map((e) => e.name).join(", ")}',
          );
        }
      }
    }
  }

  static String _normalizeEnum(ControlSettingDef def, String raw) {
    final trimmed = raw.trim();
    final allowed = def.enumValues ?? const <String>[];
    if (allowed.contains(trimmed)) return trimmed;

    // Support common kebab-case aliases like fake-ip / redir-host.
    final normalized = trimmed.toLowerCase().replaceAll('-', '').replaceAll('_', '');
    for (final candidate in allowed) {
      final cNorm = candidate.toLowerCase().replaceAll('-', '').replaceAll('_', '');
      if (cNorm == normalized) return candidate;
    }

    throw ControlRpcException(
      'INVALID_VALUE',
      'Invalid value "$raw" for "${def.key}". Allowed: ${allowed.join(", ")}',
    );
  }

  static List<ControlSettingDef> _buildDefs() => [
    // ── Clash Core Settings ────────────────────────────────────────────────
    ControlSettingDef(
      key: 'clash.mixedPort',
      type: 'int',
      description: 'Configured HTTP+SOCKS5 mixed inbound port (0 disables)',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      touchesSystemProxy: true,
      read: (c) => c.patchClashConfig.mixedPort,
      write: (c, v) => c.copyWith.patchClashConfig(mixedPort: v as int),
    ),
    ControlSettingDef(
      key: 'clash.socksPort',
      type: 'int',
      description: 'Dedicated SOCKS5 inbound port (0 disables)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.socksPort,
      write: (c, v) => c.copyWith.patchClashConfig(socksPort: v as int),
    ),
    ControlSettingDef(
      key: 'clash.port',
      type: 'int',
      description: 'Dedicated HTTP inbound port (0 disables)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.port,
      write: (c, v) => c.copyWith.patchClashConfig(port: v as int),
    ),
    ControlSettingDef(
      key: 'clash.redirPort',
      type: 'int',
      description: 'Transparent redirect inbound port (Linux/macOS, 0 disables)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.redirPort,
      write: (c, v) => c.copyWith.patchClashConfig(redirPort: v as int),
    ),
    ControlSettingDef(
      key: 'clash.tproxyPort',
      type: 'int',
      description: 'Transparent TPROXY inbound port (Linux, 0 disables)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tproxyPort,
      write: (c, v) => c.copyWith.patchClashConfig(tproxyPort: v as int),
    ),
    ControlSettingDef(
      key: 'clash.mode',
      type: 'enum',
      enumValues: Mode.values.map((e) => e.name).toList(),
      description: 'Outbound routing mode',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.mode.name,
      write: (c, v) => c.copyWith.patchClashConfig(
        mode: Mode.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'clash.allowLan',
      type: 'bool',
      description: 'Allow LAN devices to connect to proxy listeners',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      unsafePredicate: (v) => v == true,
      read: (c) => c.patchClashConfig.allowLan,
      write: (c, v) => c.copyWith.patchClashConfig(allowLan: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.authentication',
      type: 'stringList',
      description: 'LAN proxy credentials ("user:password" entries)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      secret: true,
      unsafe: true,
      read: (c) => c.patchClashConfig.authentication,
      write: (c, v) => c.copyWith.patchClashConfig(
        authentication: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.skipAuthPrefixes',
      type: 'stringList',
      description: 'CIDR prefixes exempt from LAN proxy authentication',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.skipAuthPrefixes,
      write: (c, v) => c.copyWith.patchClashConfig(
        skipAuthPrefixes: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.logLevel',
      type: 'enum',
      enumValues: LogLevel.values.map((e) => e.name).toList(),
      description: 'Mihomo core log verbosity',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.logLevel.name,
      write: (c, v) => c.copyWith.patchClashConfig(
        logLevel: LogLevel.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'clash.ipv6',
      type: 'bool',
      description: 'Enable IPv6 support in core',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.ipv6,
      write: (c, v) => c.copyWith.patchClashConfig(ipv6: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.findProcessMode',
      type: 'enum',
      enumValues: FindProcessMode.values.map((e) => e.name).toList(),
      description: 'Process matching mode (always or off)',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.findProcessMode.name,
      write: (c, v) => c.copyWith.patchClashConfig(
        findProcessMode: FindProcessMode.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'clash.keepAliveInterval',
      type: 'int',
      description: 'TCP keep-alive interval in seconds',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.keepAliveInterval,
      write: (c, v) => c.copyWith.patchClashConfig(keepAliveInterval: v as int),
    ),
    ControlSettingDef(
      key: 'clash.unifiedDelay',
      type: 'bool',
      description: 'Measure unified handshake-excluded delay',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.unifiedDelay,
      write: (c, v) => c.copyWith.patchClashConfig(unifiedDelay: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.tcpConcurrent',
      type: 'bool',
      description: 'Enable concurrent TCP dialing across resolved IPs',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tcpConcurrent,
      write: (c, v) => c.copyWith.patchClashConfig(tcpConcurrent: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.externalController',
      type: 'enum',
      enumValues: ExternalControllerStatus.values.map((e) => e.name).toList(),
      description: 'Expose Mihomo external controller API (close or open; auto-generates secret when opening if empty)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      unsafePredicate: (v) => v == ExternalControllerStatus.open.name,
      read: (c) => c.patchClashConfig.externalController.name,
      write: (c, v) => c.copyWith.patchClashConfig(
        externalController: ExternalControllerStatus.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'clash.secret',
      type: 'string',
      description: 'Bearer secret for Mihomo external controller API',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      secret: true,
      unsafe: true,
      read: (c) => c.patchClashConfig.secret ?? '',
      write: (c, v) {
        final s = (v as String).trim();
        return c.copyWith.patchClashConfig(secret: s.isEmpty ? null : s);
      },
    ),
    ControlSettingDef(
      key: 'clash.externalUiName',
      type: 'string',
      description: 'External Web UI directory name served by Mihomo controller',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.externalUiName ?? '',
      write: (c, v) {
        final s = (v as String).trim();
        return c.copyWith.patchClashConfig(
          externalUiName: s.isEmpty ? null : s,
        );
      },
    ),
    ControlSettingDef(
      key: 'clash.externalUiUrl',
      type: 'string',
      description: 'Download URL for external Web UI archive',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.externalUiUrl ?? '',
      write: (c, v) {
        final s = (v as String).trim();
        return c.copyWith.patchClashConfig(
          externalUiUrl: s.isEmpty ? null : s,
        );
      },
    ),
    ControlSettingDef(
      key: 'clash.globalUa',
      type: 'string',
      description: 'Override User-Agent used by Mihomo for subscriptions/providers',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.globalUa ?? '',
      write: (c, v) {
        final s = (v as String).trim();
        return c.copyWith.patchClashConfig(globalUa: s.isEmpty ? null : s);
      },
    ),
    ControlSettingDef(
      key: 'clash.geodataLoader',
      type: 'enum',
      enumValues: GeodataLoader.values.map((e) => e.name).toList(),
      description: 'GeoIP/GeoSite loader strategy',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.geodataLoader.name,
      write: (c, v) => c.copyWith.patchClashConfig(
        geodataLoader: GeodataLoader.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'clash.hosts',
      type: 'stringMap',
      description: 'Static DNS hosts map (hostname -> IP/target)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.hosts,
      write: (c, v) => c.copyWith.patchClashConfig(
        hosts: Map<String, String>.from(v as Map<String, String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.geoXUrl.mmdb',
      type: 'string',
      description: 'Download URL for GeoIP MMDB database',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.geoXUrl.mmdb,
      write: (c, v) => c.copyWith.patchClashConfig.geoXUrl(
        mmdb: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'clash.geoXUrl.asn',
      type: 'string',
      description: 'Download URL for GeoLite2 ASN database',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.geoXUrl.asn,
      write: (c, v) => c.copyWith.patchClashConfig.geoXUrl(
        asn: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'clash.geoXUrl.geosite',
      type: 'string',
      description: 'Download URL for GeoSite database',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.geoXUrl.geosite,
      write: (c, v) => c.copyWith.patchClashConfig.geoXUrl(
        geosite: (v as String).trim(),
      ),
    ),

    // ── TUN Settings ───────────────────────────────────────────────────────
    ControlSettingDef(
      key: 'clash.tun.enable',
      type: 'bool',
      description: 'Enable virtual TUN network interface',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tun.enable,
      write: (c, v) => c.copyWith.patchClashConfig.tun(enable: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.tun.stack',
      type: 'enum',
      enumValues: TunStack.values.map((e) => e.name).toList(),
      description: 'TUN TCP/IP stack implementation',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tun.stack.name,
      write: (c, v) => c.copyWith.patchClashConfig.tun(
        stack: TunStack.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'clash.tun.device',
      type: 'string',
      description: 'TUN interface name',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tun.device,
      write: (c, v) => c.copyWith.patchClashConfig.tun(
        device: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'clash.tun.dnsMode',
      type: 'enum',
      enumValues: const ['', 'disabled', 'native', 'hijack'],
      description: 'TUN system DNS handling mode',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tun.dnsMode,
      write: (c, v) => c.copyWith.patchClashConfig.tun(dnsMode: v as String),
    ),
    ControlSettingDef(
      key: 'clash.tun.dnsHijack',
      type: 'stringList',
      description: 'TUN DNS hijack endpoints (e.g. any:53)',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tun.dnsHijack,
      write: (c, v) => c.copyWith.patchClashConfig.tun(
        dnsHijack: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.tun.strictRoute',
      type: 'bool',
      description: 'Enable strict routing for TUN',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tun.strictRoute,
      write: (c, v) => c.copyWith.patchClashConfig.tun(strictRoute: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.tun.mtu',
      type: 'int',
      description: 'TUN interface MTU (1280..65535)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tun.mtu,
      write: (c, v) => c.copyWith.patchClashConfig.tun(mtu: v as int),
    ),
    ControlSettingDef(
      key: 'clash.tun.disableIcmpForwarding',
      type: 'bool',
      description: 'Disable ICMP forwarding on TUN',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tun.disableIcmpForwarding,
      write: (c, v) => c.copyWith.patchClashConfig.tun(
        disableIcmpForwarding: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.tun.endpointIndependentNat',
      type: 'bool',
      description: 'Enable endpoint-independent NAT for TUN',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.tun.endpointIndependentNat,
      write: (c, v) => c.copyWith.patchClashConfig.tun(
        endpointIndependentNat: v as bool,
      ),
    ),

    // ── DNS Settings ───────────────────────────────────────────────────────
    ControlSettingDef(
      key: 'clash.dns.enable',
      type: 'bool',
      description: 'Enable built-in DNS server (applies when override.dns=true)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.enable,
      write: (c, v) => c.copyWith.patchClashConfig.dns(enable: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.dns.listen',
      type: 'string',
      description: 'DNS listener address (host:port)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.listen,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        listen: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.enhancedMode',
      type: 'enum',
      enumValues: DnsMode.values.map((e) => e.name).toList(),
      description: 'DNS enhanced mode (normal, fakeIp, redirHost, hosts)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.enhancedMode.name,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        enhancedMode: DnsMode.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.ipv6',
      type: 'bool',
      description: 'Resolve IPv6 AAAA records in DNS',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.ipv6,
      write: (c, v) => c.copyWith.patchClashConfig.dns(ipv6: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.dns.preferH3',
      type: 'bool',
      description: 'Prefer HTTP/3 for DoH servers',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.preferH3,
      write: (c, v) => c.copyWith.patchClashConfig.dns(preferH3: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.dns.respectRules',
      type: 'bool',
      description: 'Route DNS upstream queries according to routing rules',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.respectRules,
      write: (c, v) => c.copyWith.patchClashConfig.dns(respectRules: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.dns.useHosts',
      type: 'bool',
      description: 'Use configured Clash hosts entries',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.useHosts,
      write: (c, v) => c.copyWith.patchClashConfig.dns(useHosts: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.dns.useSystemHosts',
      type: 'bool',
      description: 'Use OS hosts file',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.useSystemHosts,
      write: (c, v) => c.copyWith.patchClashConfig.dns(useSystemHosts: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.dns.fakeIpRange',
      type: 'string',
      description: 'IPv4 CIDR range for fake-ip',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fakeIpRange,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        fakeIpRange: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fakeIpFilterMode',
      type: 'enum',
      enumValues: FilterMode.values.map((e) => e.name).toList(),
      description: 'Fake-IP filter matching mode',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fakeIpFilterMode.name,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        fakeIpFilterMode: FilterMode.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fakeIpFilter',
      type: 'stringList',
      description: 'Fake-IP filter domain/geosite list',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fakeIpFilter,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        fakeIpFilter: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fakeIpTtl',
      type: 'int',
      description: 'Fake-IP DNS TTL in seconds',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fakeIpTtl,
      write: (c, v) => c.copyWith.patchClashConfig.dns(fakeIpTtl: v as int),
    ),
    ControlSettingDef(
      key: 'clash.dns.defaultNameserver',
      type: 'stringList',
      description: 'Bootstrap DNS servers for resolving DoH/DoT hostnames',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.defaultNameserver,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        defaultNameserver: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.nameserver',
      type: 'stringList',
      description: 'Primary DNS nameservers',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.nameserver,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        nameserver: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fallback',
      type: 'stringList',
      description: 'Fallback DNS nameservers',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fallback,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        fallback: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.proxyServerNameserver',
      type: 'stringList',
      description: 'DNS servers used to resolve proxy node domains',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.proxyServerNameserver,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        proxyServerNameserver: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.directNameserver',
      type: 'stringList',
      description: 'DNS servers used for DIRECT outbound queries',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.directNameserver,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        directNameserver: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.nameserverPolicy',
      type: 'stringMap',
      description: 'Domain/geosite -> DNS server policy map',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.nameserverPolicy,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        nameserverPolicy: Map<String, String>.from(v as Map<String, String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.cacheAlgorithm',
      type: 'enum',
      enumValues: CacheAlgorithm.values.map((e) => e.name).toList(),
      description: 'DNS cache eviction algorithm (arc or lru)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.cacheAlgorithm.name,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        cacheAlgorithm: CacheAlgorithm.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fakeIpRangeV6',
      type: 'string',
      description: 'IPv6 CIDR range for fake-ip (empty uses core default when IPv6 is on)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fakeIpRangeV6,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        fakeIpRangeV6: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.directNameserverFollowPolicy',
      type: 'bool',
      description: 'Apply nameserver-policy to direct-nameserver queries',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.directNameserverFollowPolicy,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        directNameserverFollowPolicy: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fallbackLazyQuery',
      type: 'bool',
      description: 'Query fallback DNS lazily only when primary result triggers fallback-filter',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fallbackLazyQuery,
      write: (c, v) => c.copyWith.patchClashConfig.dns(
        fallbackLazyQuery: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fallbackFilter.geoip',
      type: 'bool',
      description: 'Enable GeoIP filtering for fallback DNS',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fallbackFilter.geoip,
      write: (c, v) => c.copyWith.patchClashConfig.dns.fallbackFilter(
        geoip: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fallbackFilter.geoipCode',
      type: 'string',
      description: 'Country code treated as non-fallback by fallback-filter (e.g. CN)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fallbackFilter.geoipCode,
      write: (c, v) => c.copyWith.patchClashConfig.dns.fallbackFilter(
        geoipCode: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fallbackFilter.ipcidr',
      type: 'stringList',
      description: 'IP CIDRs that force fallback DNS resolution',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fallbackFilter.ipcidr,
      write: (c, v) => c.copyWith.patchClashConfig.dns.fallbackFilter(
        ipcidr: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.dns.fallbackFilter.domain',
      type: 'stringList',
      description: 'Domains that always use fallback DNS',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.dns.fallbackFilter.domain,
      write: (c, v) => c.copyWith.patchClashConfig.dns.fallbackFilter(
        domain: List<String>.from(v as List<String>),
      ),
    ),

    // ── Sniffer & NTP ──────────────────────────────────────────────────────
    ControlSettingDef(
      key: 'clash.sniffer.enable',
      type: 'bool',
      description: 'Enable protocol traffic sniffer',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.sniffer.enable,
      write: (c, v) => c.copyWith.patchClashConfig.sniffer(enable: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.sniffer.overrideDest',
      type: 'bool',
      description: 'Override connection destination with sniffed domain',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.sniffer.overrideDest,
      write: (c, v) => c.copyWith.patchClashConfig.sniffer(
        overrideDest: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.sniffer.forceDnsMapping',
      type: 'bool',
      description: 'Force DNS mapping during sniffing',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.sniffer.forceDnsMapping,
      write: (c, v) => c.copyWith.patchClashConfig.sniffer(
        forceDnsMapping: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.sniffer.parsePureIp',
      type: 'bool',
      description: 'Sniff pure IP connections',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.sniffer.parsePureIp,
      write: (c, v) => c.copyWith.patchClashConfig.sniffer(
        parsePureIp: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.sniffer.forceDomain',
      type: 'stringList',
      description: 'Domains always sniffed',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.sniffer.forceDomain,
      write: (c, v) => c.copyWith.patchClashConfig.sniffer(
        forceDomain: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.sniffer.skipDomain',
      type: 'stringList',
      description: 'Domains skipped by sniffer',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.sniffer.skipDomain,
      write: (c, v) => c.copyWith.patchClashConfig.sniffer(
        skipDomain: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.sniffer.skipSrcAddress',
      type: 'stringList',
      description: 'Source IP CIDRs skipped by sniffer',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.sniffer.skipSrcAddress,
      write: (c, v) => c.copyWith.patchClashConfig.sniffer(
        skipSrcAddress: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.sniffer.skipDstAddress',
      type: 'stringList',
      description: 'Destination IP CIDRs skipped by sniffer',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.sniffer.skipDstAddress,
      write: (c, v) => c.copyWith.patchClashConfig.sniffer(
        skipDstAddress: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.sniffer.sniff',
      type: 'sniffMap',
      description: 'Per-protocol sniffer port map (e.g. {"HTTP":{"ports":["80"],"override-destination":true}})',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => {
        for (final entry in c.patchClashConfig.sniffer.sniff.entries)
          entry.key: {
            'ports': entry.value.ports,
            'override-destination': ?entry.value.overrideDest,
          },
      },
      write: (c, v) => c.copyWith.patchClashConfig.sniffer(
        sniff: Map<String, SnifferConfig>.from(v as Map<String, SnifferConfig>),
      ),
    ),
    ControlSettingDef(
      key: 'clash.experimental.quicGoDisableGso',
      type: 'bool',
      description: 'Disable UDP GSO in quic-go (applies when override.experimental=true)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.experimental.quicGoDisableGso,
      write: (c, v) => c.copyWith.patchClashConfig.experimental(
        quicGoDisableGso: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.experimental.quicGoDisableEcn',
      type: 'bool',
      description: 'Disable ECN in quic-go (applies when override.experimental=true)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.experimental.quicGoDisableEcn,
      write: (c, v) => c.copyWith.patchClashConfig.experimental(
        quicGoDisableEcn: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.experimental.dialerIp4pConvert',
      type: 'bool',
      description: 'Enable IP4P dialer address conversion (applies when override.experimental=true)',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.experimental.dialerIp4pConvert,
      write: (c, v) => c.copyWith.patchClashConfig.experimental(
        dialerIp4pConvert: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'clash.ntp.enable',
      type: 'bool',
      description: 'Enable built-in NTP sync',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.ntp.enable,
      write: (c, v) => c.copyWith.patchClashConfig.ntp(enable: v as bool),
    ),
    ControlSettingDef(
      key: 'clash.ntp.server',
      type: 'string',
      description: 'NTP server hostname',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.ntp.server,
      write: (c, v) => c.copyWith.patchClashConfig.ntp(
        server: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'clash.ntp.port',
      type: 'int',
      description: 'NTP server port',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.ntp.port,
      write: (c, v) => c.copyWith.patchClashConfig.ntp(port: v as int),
    ),
    ControlSettingDef(
      key: 'clash.ntp.interval',
      type: 'int',
      description: 'NTP sync interval in minutes',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      read: (c) => c.patchClashConfig.ntp.interval,
      write: (c, v) => c.copyWith.patchClashConfig.ntp(interval: v as int),
    ),
    ControlSettingDef(
      key: 'clash.ntp.writeToSystem',
      type: 'bool',
      description: 'Write synced NTP time back to OS clock',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.patchClashConfig,
      unsafePredicate: (v) => v == true,
      read: (c) => c.patchClashConfig.ntp.writeToSystem,
      write: (c, v) => c.copyWith.patchClashConfig.ntp(
        writeToSystem: v as bool,
      ),
    ),

    // ── Override Toggles ───────────────────────────────────────────────────
    ControlSettingDef(
      key: 'override.dns',
      type: 'bool',
      description: 'Override profile DNS settings with Fluxora DNS config',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.overrideDns,
      read: (c) => c.overrideDns,
      write: (c, v) => c.copyWith(overrideDns: v as bool),
    ),
    ControlSettingDef(
      key: 'override.sniffer',
      type: 'bool',
      description: 'Override profile sniffer settings with Fluxora sniffer config',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.overrideSniffer,
      read: (c) => c.overrideSniffer,
      write: (c, v) => c.copyWith(overrideSniffer: v as bool),
    ),
    ControlSettingDef(
      key: 'override.ntp',
      type: 'bool',
      description: 'Override profile NTP settings',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.overrideNtp,
      read: (c) => c.overrideNtp,
      write: (c, v) => c.copyWith(overrideNtp: v as bool),
    ),
    ControlSettingDef(
      key: 'override.tunnel',
      type: 'bool',
      description: 'Override profile tunnels section',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.overrideTunnel,
      read: (c) => c.overrideTunnel,
      write: (c, v) => c.copyWith(overrideTunnel: v as bool),
    ),
    ControlSettingDef(
      key: 'override.experimental',
      type: 'bool',
      description: 'Override profile experimental settings',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.overrideExperimental,
      read: (c) => c.overrideExperimental,
      write: (c, v) => c.copyWith(overrideExperimental: v as bool),
    ),
    ControlSettingDef(
      key: 'override.testUrl',
      type: 'bool',
      description: 'Override profile proxy-group delay test URLs with app.testUrl',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.overrideTestUrl,
      read: (c) => c.overrideTestUrl,
      write: (c, v) => c.copyWith(overrideTestUrl: v as bool),
    ),

    // ── Network / Desktop System Proxy ─────────────────────────────────────
    ControlSettingDef(
      key: 'network.systemProxy',
      type: 'bool',
      description: 'Enable OS system proxy while core is running',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.networkProps,
      touchesSystemProxy: true,
      read: (c) => c.networkProps.systemProxy,
      write: (c, v) => c.copyWith.networkProps(systemProxy: v as bool),
    ),
    ControlSettingDef(
      key: 'network.bypassDomain',
      type: 'stringList',
      description: 'Domains/subnets bypassed by OS system proxy',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.networkProps,
      touchesSystemProxy: true,
      read: (c) => c.networkProps.bypassDomain,
      write: (c, v) => c.copyWith.networkProps(
        bypassDomain: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'network.bypassPrivateRoute',
      type: 'bool',
      description: 'Bypass private LAN IP ranges on TUN',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.networkProps,
      read: (c) => c.networkProps.bypassPrivateRoute,
      write: (c, v) => c.copyWith.networkProps(bypassPrivateRoute: v as bool),
    ),
    ControlSettingDef(
      key: 'network.bypassPrivateRouteAddress',
      type: 'stringList',
      description: 'Custom CIDR list bypassed by TUN (empty uses platform default)',
      effect: SettingApplyEffect.updateClashConfig,
      slice: ConfigSlice.networkProps,
      read: (c) => c.networkProps.bypassPrivateRouteAddress,
      write: (c, v) => c.copyWith.networkProps(
        bypassPrivateRouteAddress: List<String>.from(v as List<String>),
      ),
    ),
    ControlSettingDef(
      key: 'network.autoSetSystemDns',
      type: 'bool',
      description: 'Automatically configure system DNS (macOS/Linux)',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.networkProps,
      read: (c) => c.networkProps.autoSetSystemDns,
      write: (c, v) => c.copyWith.networkProps(autoSetSystemDns: v as bool),
    ),

    // ── VPN / Runtime Safeguards ───────────────────────────────────────────
    ControlSettingDef(
      key: 'vpn.portFallback',
      type: 'bool',
      description: 'Auto-select a free session mixed port when configured port is busy',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.portFallback,
      write: (c, v) => c.copyWith.vpnProps(portFallback: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.controllerPortFallback',
      type: 'bool',
      description: 'Auto-select a free session controller port when 9090 is busy',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.controllerPortFallback,
      write: (c, v) => c.copyWith.vpnProps(controllerPortFallback: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.portFallbackNotice',
      type: 'bool',
      description: 'Show notification when port fallback activates',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.portFallbackNotice,
      write: (c, v) => c.copyWith.vpnProps(portFallbackNotice: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.loopbackProtection',
      type: 'bool',
      description: 'Reject traffic looping back into Fluxora listener ports',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.loopbackProtection,
      write: (c, v) => c.copyWith.vpnProps(loopbackProtection: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.disableQuic',
      type: 'bool',
      description: 'Block QUIC UDP/443 traffic in rules',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.disableQuic,
      write: (c, v) => c.copyWith.vpnProps(disableQuic: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.excludeChina',
      type: 'bool',
      description: 'Direct-route China traffic',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.excludeChina,
      write: (c, v) => c.copyWith.vpnProps(excludeChina: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.smartAutoStop',
      type: 'bool',
      description: 'Automatically stop core when connected to matched networks',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.smartAutoStop,
      write: (c, v) => c.copyWith.vpnProps(smartAutoStop: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.smartAutoStopNetworks',
      type: 'string',
      description: 'Comma/newline-separated IP/CIDR/gateway match list for smart auto-stop',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.smartAutoStopNetworks,
      write: (c, v) => c.copyWith.vpnProps(
        smartAutoStopNetworks: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'vpn.storeFix',
      type: 'bool',
      description: 'Map services.googleapis.cn to services.googleapis.com in hosts',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.storeFix,
      write: (c, v) => c.copyWith.vpnProps(storeFix: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.networkFix',
      type: 'bool',
      description: 'Windows NlaSvc network indicator probe fix (modifies HKLM registry; requires --allow-unsafe)',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.vpnProps,
      unsafe: true,
      read: (c) => c.vpnProps.networkFix,
      write: (c, v) => c.copyWith.vpnProps(networkFix: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.trayEnhancement',
      type: 'bool',
      description: 'Enable enhanced desktop tray interaction',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.trayEnhancement,
      write: (c, v) => c.copyWith.vpnProps(trayEnhancement: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.enableTraySpeed',
      type: 'bool',
      description: 'Show live traffic speed in desktop tray/menu bar',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.enableTraySpeed,
      write: (c, v) => c.copyWith.vpnProps(enableTraySpeed: v as bool),
    ),
    ControlSettingDef(
      key: 'vpn.alwaysShowTitleBar',
      type: 'bool',
      description: 'Always keep the desktop window title bar visible',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.vpnProps,
      read: (c) => c.vpnProps.alwaysShowTitleBar,
      write: (c, v) => c.copyWith.vpnProps(alwaysShowTitleBar: v as bool),
    ),

    // ── App Settings ───────────────────────────────────────────────────────
    ControlSettingDef(
      key: 'app.locale',
      type: 'string',
      description: 'UI locale (e.g. system, en, zh_CN)',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.locale ?? 'system',
      write: (c, v) {
        final s = (v as String).trim();
        return c.copyWith.appSetting(locale: s.isEmpty ? 'system' : s);
      },
    ),
    ControlSettingDef(
      key: 'app.autoLaunch',
      type: 'bool',
      description: 'Launch Fluxora automatically on OS login',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.autoLaunch,
      write: (c, v) => c.copyWith.appSetting(autoLaunch: v as bool),
    ),
    ControlSettingDef(
      key: 'app.silentLaunch',
      type: 'bool',
      description: 'Start minimized to tray on launch',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.silentLaunch,
      write: (c, v) => c.copyWith.appSetting(silentLaunch: v as bool),
    ),
    ControlSettingDef(
      key: 'app.autoRun',
      type: 'bool',
      description: 'Automatically start core when Fluxora launches',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.autoRun,
      write: (c, v) => c.copyWith.appSetting(autoRun: v as bool),
    ),
    ControlSettingDef(
      key: 'app.openLogs',
      type: 'bool',
      description: 'Capture live core logs (session-scoped; resets to true on app restart)',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.openLogs,
      write: (c, v) => c.copyWith.appSetting(openLogs: v as bool),
    ),
    ControlSettingDef(
      key: 'app.closeConnections',
      type: 'bool',
      description: 'Close active connections when switching proxy nodes',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.closeConnections,
      write: (c, v) => c.copyWith.appSetting(closeConnections: v as bool),
    ),
    ControlSettingDef(
      key: 'app.testUrl',
      type: 'string',
      description: 'Default latency test URL',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.testUrl,
      write: (c, v) => c.copyWith.appSetting(testUrl: (v as String).trim()),
    ),
    ControlSettingDef(
      key: 'app.networkDetectionUrl',
      type: 'string',
      description: 'Outbound IP detection URL',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.networkDetectionUrl,
      write: (c, v) => c.copyWith.appSetting(
        networkDetectionUrl: (v as String).trim(),
      ),
    ),
    ControlSettingDef(
      key: 'app.ipReputationEnabled',
      type: 'bool',
      description: 'Opt-in third-party IP reputation lookup',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.ipReputationEnabled,
      write: (c, v) => c.copyWith.appSetting(ipReputationEnabled: v as bool),
    ),
    ControlSettingDef(
      key: 'app.tolerateRuleProviderErrors',
      type: 'bool',
      description: 'Keep applying profile when only rule-provider downloads fail',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.tolerateRuleProviderErrors,
      write: (c, v) => c.copyWith.appSetting(
        tolerateRuleProviderErrors: v as bool,
      ),
    ),
    ControlSettingDef(
      key: 'app.autoCheckUpdate',
      type: 'bool',
      description: 'Check for Fluxora updates automatically',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.autoCheckUpdate,
      write: (c, v) => c.copyWith.appSetting(autoCheckUpdate: v as bool),
    ),
    ControlSettingDef(
      key: 'app.developerMode',
      type: 'bool',
      description: 'Enable developer options in UI',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.developerMode,
      write: (c, v) => c.copyWith.appSetting(developerMode: v as bool),
    ),
    ControlSettingDef(
      key: 'app.nodeExcludeFilter',
      type: 'string',
      description: 'Regex filter excluding matching node names during profile build',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.nodeExcludeFilter,
      read: (c) => c.nodeExcludeFilter,
      write: (c, v) => c.copyWith(nodeExcludeFilter: (v as String).trim()),
    ),
    ControlSettingDef(
      key: 'app.healthCheckTimeout',
      type: 'int',
      description: 'Delay/health check timeout in milliseconds',
      effect: SettingApplyEffect.applyProfile,
      slice: ConfigSlice.healthCheckTimeout,
      read: (c) => c.healthCheckTimeout,
      write: (c, v) => c.copyWith(healthCheckTimeout: v as int),
    ),
    ControlSettingDef(
      key: 'app.recoveryStrategy',
      type: 'enum',
      enumValues: RecoveryStrategy.values.map((e) => e.name).toList(),
      description: 'Backup restore strategy (compatible merges profiles, override replaces)',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.recoveryStrategy.name,
      write: (c, v) => c.copyWith.appSetting(
        recoveryStrategy: RecoveryStrategy.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'app.enableHighPriority',
      type: 'bool',
      description: 'Raise Fluxora process priority on Windows',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.enableHighPriority,
      write: (c, v) => c.copyWith.appSetting(enableHighPriority: v as bool),
    ),
    ControlSettingDef(
      key: 'app.smartDelayLaunch',
      type: 'bool',
      description: 'Run delay test automatically after core starts',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.smartDelayLaunch,
      write: (c, v) => c.copyWith.appSetting(smartDelayLaunch: v as bool),
    ),
    ControlSettingDef(
      key: 'app.onlyStatisticsProxy',
      type: 'bool',
      description: 'Only count proxied traffic in statistics',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.onlyStatisticsProxy,
      write: (c, v) => c.copyWith.appSetting(onlyStatisticsProxy: v as bool),
    ),
    ControlSettingDef(
      key: 'app.pinnedMediaPlatforms',
      type: 'stringList',
      description: 'Default platforms checked by media/AI unlock diagnostics',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) =>
          c.appSetting.pinnedMediaPlatforms.map((e) => e.name).toList(),
      write: (c, v) {
        final list = <MediaPlatform>[];
        for (final item in (v as List<String>)) {
          final lower = item.trim().toLowerCase();
          final p = lower == 'chatgpt'
              ? MediaPlatform.openai
              : MediaPlatform.values.firstWhere(
                  (m) => m.name.toLowerCase() == lower,
                );
          if (!list.contains(p)) list.add(p);
        }
        return c.copyWith.appSetting(pinnedMediaPlatforms: list);
      },
    ),
    ControlSettingDef(
      key: 'app.mediaUnlockRefreshOnNodeChange',
      type: 'bool',
      description: 'Automatically re-check pinned media unlock status when node changes',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.appSetting,
      read: (c) => c.appSetting.mediaUnlockRefreshOnNodeChange,
      write: (c, v) => c.copyWith.appSetting(
        mediaUnlockRefreshOnNodeChange: v as bool,
      ),
    ),

    // ── Proxies & Window Preferences ───────────────────────────────────────
    ControlSettingDef(
      key: 'proxies.concurrencyLimit',
      type: 'int',
      description: 'Max concurrent node delay tests (1..500)',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.proxiesStyle,
      read: (c) => c.proxiesStyle.concurrencyLimit,
      write: (c, v) => c.copyWith.proxiesStyle(concurrencyLimit: v as int),
    ),
    ControlSettingDef(
      key: 'proxies.hideTimeoutProxies',
      type: 'bool',
      description: 'Hide timed-out nodes in proxy list',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.proxiesStyle,
      read: (c) => c.proxiesStyle.hideTimeoutProxies,
      write: (c, v) => c.copyWith.proxiesStyle(hideTimeoutProxies: v as bool),
    ),
    ControlSettingDef(
      key: 'proxies.showHiddenItems',
      type: 'bool',
      description: 'Show hidden proxy groups in UI',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.proxiesStyle,
      read: (c) => c.proxiesStyle.showHiddenItems,
      write: (c, v) => c.copyWith.proxiesStyle(showHiddenItems: v as bool),
    ),
    ControlSettingDef(
      key: 'proxies.sortType',
      type: 'enum',
      enumValues: ProxiesSortType.values.map((e) => e.name).toList(),
      description: 'Proxy node sorting mode',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.proxiesStyle,
      read: (c) => c.proxiesStyle.sortType.name,
      write: (c, v) => c.copyWith.proxiesStyle(
        sortType: ProxiesSortType.values.byName(v as String),
      ),
    ),
    ControlSettingDef(
      key: 'window.isPinned',
      type: 'bool',
      description: 'Keep desktop window always on top',
      effect: SettingApplyEffect.saveOnly,
      slice: ConfigSlice.windowProps,
      read: (c) => c.windowProps.isPinned,
      write: (c, v) => c.copyWith.windowProps(isPinned: v as bool),
    ),
  ];
}
