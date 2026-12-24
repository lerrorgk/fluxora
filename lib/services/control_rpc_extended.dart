part of 'control_rpc_service.dart';

/// Tier 1 and Tier 2 local-control RPC handlers kept in a dedicated part file
/// so [ControlRpcService] stays readable while sharing serialization and
/// parameter helpers.
extension _ControlRpcExtended on ControlRpcService {
  static const int _maxInlineYamlBytes = 2 * 1024 * 1024;
  static const int _maxBackupBytes = 64 * 1024 * 1024;


  static final RegExp _yamlUrlPattern = RegExp(
    r'''https?://[^\s"'`}\],]+''',
    caseSensitive: false,
  );


  static const Set<String> _sensitiveProxyKeys = {
    'password',
    'uuid',
    'private-key',
    'private_key',
    'secret',
    'token',
    'authorization',
    'auth',
    'auth-str',
    'auth_str',
    'obfs-password',
    'obfs_password',
    'pre-shared-key',
    'pre_shared_key',
    'preshared-key',
    'preshared_key',
    'age-secret-key',
    'age_secret_key',
    'psk',
    'username',
  };

  // ── Profile Deep Operations ──────────────────────────────────────────────

  Profile _resolveTargetProfile(Map<String, Object?> params) {
    final target = ControlRpcService._optionalString(params, 'target') ??
        ControlRpcService._optionalString(params, 'profile');
    if (target != null && target.isNotEmpty) {
      return _resolveProfile(target);
    }
    final current = _requireController().ref.read(currentProfileProvider);
    if (current == null) {
      throw const ControlRpcException(
        'PROFILE_NOT_FOUND',
        'No active profile selected',
        hint: 'Pass --profile <id|label> or activate a profile first.',
      );
    }
    return current;
  }

  Future<Map<String, Object?>> _handleProfileEdit(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final profile = _resolveTargetProfile(params);

    var next = profile;
    var needsApply = false;
    final changedFields = <String>[];

    if (params.containsKey('label')) {
      final label = ControlRpcService._optionalString(params, 'label') ?? '';
      if (label.isEmpty) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          'Profile label cannot be empty',
        );
      }
      if (next.label != label) {
        next = next.copyWith(label: label);
        changedFields.add('label');
      }
    }

    if (params.containsKey('url')) {
      final url = ControlRpcService._optionalString(params, 'url') ?? '';
      if (url.isNotEmpty) {
        final uri = Uri.tryParse(url);
        if (uri == null ||
            !{'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
            uri.host.isEmpty) {
          throw const ControlRpcException(
            'INVALID_VALUE',
            'Profile URL must be a valid http(s) URL',
          );
        }
      }
      if (next.url != url) {
        next = next.copyWith(url: url);
        changedFields.add('url');
      }
    }

    if (params.containsKey('autoUpdate')) {
      final autoUpdate = ControlRpcService._requireBool(params, 'autoUpdate');
      if (next.autoUpdate != autoUpdate) {
        next = next.copyWith(autoUpdate: autoUpdate);
        changedFields.add('autoUpdate');
      }
    }

    if (params.containsKey('autoUpdateMinutes')) {
      final minutes = ControlRpcService._requireInt(
        params,
        'autoUpdateMinutes',
      );
      if (minutes < 1 || minutes > 525600) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'autoUpdateMinutes must be between 1 and 525600 (got $minutes)',
        );
      }
      final duration = Duration(minutes: minutes);
      if (next.autoUpdateDuration != duration) {
        next = next.copyWith(autoUpdateDuration: duration);
        changedFields.add('autoUpdateMinutes');
      }
    }

    if (params.containsKey('useScriptOverride')) {
      final useScript = ControlRpcService._requireBool(
        params,
        'useScriptOverride',
      );
      if (useScript && !next.useScriptOverride && !flags.allowUnsafe) {
        throw const ControlRpcException(
          'UNSAFE_OPERATION_DENIED',
          'Enabling script override on a profile requires --allow-unsafe',
          hint: 'Re-run with --allow-unsafe to allow JavaScript override execution.',
        );
      }
      if (next.useScriptOverride != useScript) {
        next = next.copyWith(useScriptOverride: useScript);
        changedFields.add('useScriptOverride');
        needsApply = true;
      }
    }

    if (params.containsKey('scriptId')) {
      final rawScript =
          ControlRpcService._optionalString(params, 'scriptId') ?? '';
      String? resolvedId;
      if (rawScript.isNotEmpty && rawScript.toLowerCase() != 'none') {
        if (!flags.allowUnsafe) {
          throw const ControlRpcException(
            'UNSAFE_OPERATION_DENIED',
            'Assigning a JavaScript override script to a profile requires --allow-unsafe',
            hint: 'Re-run with --allow-unsafe to allow script execution.',
          );
        }
        final props = ref.read(scriptStateProvider);
        final script = _resolveScript(props, rawScript);
        resolvedId = script.id;
      }
      if (next.scriptId != resolvedId) {
        next = next.copyWith(scriptId: resolvedId);
        changedFields.add('scriptId');
        needsApply = true;
      }
    }

    if (params.containsKey('portalUrl')) {
      final portalUrl =
          ControlRpcService._optionalString(params, 'portalUrl') ?? '';
      if (portalUrl.isNotEmpty) {
        final uri = Uri.tryParse(portalUrl);
        if (uri == null ||
            !{'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
            uri.host.isEmpty) {
          throw const ControlRpcException(
            'INVALID_VALUE',
            'portalUrl must be a valid http(s) URL',
          );
        }
      }
      if (next.portalUrl != portalUrl) {
        next = next.copyWith(
          portalUrl: portalUrl,
          portalSource: portalUrl.isEmpty
              ? ProfilePortalSource.unset
              : ProfilePortalSource.manual,
        );
        changedFields.add('portalUrl');
      }
    }

    if (params.containsKey('portalLabel')) {
      final portalLabel =
          ControlRpcService._optionalString(params, 'portalLabel') ?? '';
      if (next.portalLabel != portalLabel) {
        next = next.copyWith(portalLabel: portalLabel);
        changedFields.add('portalLabel');
      }
    }

    if (params.containsKey('joinAggregate')) {
      final join = ControlRpcService._requireBool(params, 'joinAggregate');
      if (next.joinAggregate != join) {
        next = next.copyWith(joinAggregate: join);
        changedFields.add('joinAggregate');
        needsApply = true;
      }
    }

    if (params.containsKey('aggregateAlias')) {
      final alias =
          ControlRpcService._optionalString(params, 'aggregateAlias') ?? '';
      if (next.aggregateAlias != alias) {
        final oldAlias = next.aggregateAlias.isNotEmpty
            ? next.aggregateAlias
            : (next.label ?? next.id);
        final newAlias = alias.isNotEmpty ? alias : (next.label ?? next.id);
        final oldPrefix = '[$oldAlias] ';
        final currentGroup = next.currentGroupName;
        next = next.copyWith(
          aggregateAlias: alias,
          selectedMap: remapAggregateSelection(
            next.selectedMap,
            oldAlias: oldAlias,
            newAlias: newAlias,
          ),
          currentGroupName:
              currentGroup != null && currentGroup.startsWith(oldPrefix)
              ? '[$newAlias] ${currentGroup.substring(oldPrefix.length)}'
              : currentGroup,
        );
        changedFields.add('aggregateAlias');
        needsApply = true;
      }
    }

    if (params.containsKey('groupSwitches')) {
      final rawSwitches = params['groupSwitches'];
      if (rawSwitches is! Map) {
        throw const ControlRpcException(
          'INVALID_PARAMS',
          '"groupSwitches" must be a JSON object mapping group name to boolean',
        );
      }
      final replace = params['replaceGroupSwitches'] == true;
      final merged = replace
          ? <String, bool>{}
          : Map<String, bool>.from(next.groupSwitches);
      for (final entry in rawSwitches.entries) {
        final key = entry.key.toString().trim();
        if (key.isEmpty) continue;
        final val = entry.value;
        if (val is bool) {
          merged[key] = val;
        } else if (val is String) {
          final lower = val.trim().toLowerCase();
          if (lower == 'true' || lower == '1' || lower == 'on') {
            merged[key] = true;
          } else if (lower == 'false' || lower == '0' || lower == 'off') {
            merged[key] = false;
          } else {
            throw ControlRpcException(
              'INVALID_VALUE',
              'groupSwitches["$key"] expects a boolean, got "$val"',
            );
          }
        } else {
          throw ControlRpcException(
            'INVALID_VALUE',
            'groupSwitches["$key"] expects a boolean',
          );
        }
      }
      if (!const DeepCollectionEquality().equals(next.groupSwitches, merged)) {
        next = next.copyWith(groupSwitches: merged);
        changedFields.add('groupSwitches');
        needsApply = true;
      }
    }

    if (params.containsKey('ageSecretKey')) {
      final rawKey =
          ControlRpcService._optionalString(params, 'ageSecretKey') ?? '';
      final normalized = rawKey.isEmpty ? null : rawKey;
      if (next.ageSecretKey != normalized) {
        next = next.copyWith(ageSecretKey: normalized);
        changedFields.add('ageSecretKey');
        needsApply = true;
      }
    }

    if (changedFields.isEmpty) {
      return {
        'dryRun': flags.dryRun,
        'changed': false,
        'changedFields': const <String>[],
        'profile': ControlRpcService._serializeProfile(
          profile,
          isCurrent: ref.read(currentProfileIdProvider) == profile.id,
          showSecrets: flags.showSecrets,
        ),
      };
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'changed': true,
        'changedFields': changedFields,
        'profile': ControlRpcService._serializeProfile(
          next,
          isCurrent: ref.read(currentProfileIdProvider) == next.id,
          showSecrets: flags.showSecrets,
        ),
      };
    }

    final wasInAggregate = profile.joinAggregate;
    ref.read(profilesProvider.notifier).setProfile(next);
    debouncer.cancel(FunctionTag.savePreferences);
    await controller.savePreferences();
    if (needsApply && clashCore.hasLiveProcess) {
      if (_shouldReloadForProfile(next.id, wasInAggregate: wasInAggregate)) {
        await controller.applyProfile(silence: true);
      }
    }

    final saved = ref.read(profilesProvider).getProfile(next.id) ?? next;
    return {
      'changed': true,
      'changedFields': changedFields,
      'profile': ControlRpcService._serializeProfile(
        saved,
        isCurrent: ref.read(currentProfileIdProvider) == saved.id,
        showSecrets: flags.showSecrets,
      ),
    };
  }

  static Future<String> redactYamlTextStatic(String raw) async {
    final YamlNode root;
    try {
      root = loadYamlNode(raw);
    } on YamlException {
      // YAML parser errors include excerpts of the unredacted input.
      throw const ControlRpcException(
        'INVALID_YAML',
        'Could not parse the profile YAML for redaction.',
      );
    }

    // Aliases refer to the same YamlNode as their anchors. Mark secret nodes
    // first so an alias cannot expose the original value under a different key.
    final sensitive = Set<YamlNode>.identity();
    final visited = Set<YamlNode>.identity();
    void markSecrets(YamlNode node, {bool secret = false}) {
      if (!(secret ? sensitive : visited).add(node)) return;
      if (node is YamlMap) {
        for (final entry in node.nodes.entries) {
          final key = entry.key as YamlNode;
          if (key is! YamlScalar) {
            throw const ControlRpcException(
              'INVALID_YAML',
              'Profile YAML mapping keys must be scalars.',
            );
          }
          final lower = key.value.toString().toLowerCase();
          markSecrets(
            entry.value,
            secret: secret ||
                lower == 'authentication' ||
                _sensitiveProxyKeys.contains(lower),
          );
        }
      } else if (node is YamlList) {
        for (final item in node.nodes) {
          markSecrets(item, secret: secret);
        }
      }
    }
    markSecrets(root);

    // Bound expansion of repeated aliases when rendering the redacted copy.
    var remaining = raw.length + ControlRpcService._maxProfileImportBytes;
    Object? redact(YamlNode node) {
      final value = node.value;
      remaining -= value is String ? value.length + 1 : 1;
      if (remaining < 0) {
        throw const ControlRpcException(
          'RESPONSE_TOO_LARGE',
          'The expanded YAML exceeds the redaction size limit.',
        );
      }
      if (sensitive.contains(node)) {
        if (node is YamlList) {
          return [for (final item in node.nodes) redact(item)];
        }
        return value == null || value == '' ? value : '<redacted>';
      }
      if (node is YamlMap) {
        return {
          for (final entry in node.nodes.entries)
            redact(entry.key as YamlNode): redact(entry.value),
        };
      }
      if (node is YamlList) return [for (final item in node.nodes) redact(item)];
      if (value is String) {
        return value.replaceAllMapped(_yamlUrlPattern, (match) {
          return redactUrl(match.group(0)!, showSecrets: false);
        });
      }
      return value;
    }

    return encodeYamlTask(redact(root));
  }

  Future<Map<String, Object?>> _handleProfileYamlGet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    final effective = params['effective'] == true;
    final preview = params['preview'] == true;
    final outFile = ControlRpcService._optionalString(params, 'outFile');
    if (outFile != null && outFile.isNotEmpty && !flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Writing profile YAML directly from the Fluxora process to "outFile" requires --allow-unsafe',
        hint: 'Use "fluxora-cli profile yaml get --out <file>" (which writes client-side) or pass --allow-unsafe.',
      );
    }

    String? sourcePath;
    String? profileId;
    String? profileLabel;
    final String rawContent;
    if (preview) {
      final profile = _resolveTargetProfile(params);
      profileId = profile.id;
      profileLabel = profile.label ?? profile.id;
      final runtimeConfig = await globalState.patchRawConfig(
        patchConfig: globalState.config.patchClashConfig,
        profile: profile,
      );
      rawContent = await encodeYamlTask(runtimeConfig);
    } else {
      if (effective) {
        sourcePath = await appPath.configFilePath;
      } else {
        final profile = _resolveTargetProfile(params);
        profileId = profile.id;
        profileLabel = profile.label ?? profile.id;
        sourcePath = await appPath.getProfilePath(profile.id);
      }

      final file = File(sourcePath);
      if (!await file.exists()) {
        throw ControlRpcException(
          'FILE_NOT_FOUND',
          effective
              ? 'Effective config.yaml does not exist yet (apply a profile first)'
              : 'Profile YAML file does not exist: $sourcePath',
        );
      }
      rawContent = await file.readAsString();
    }

    final content =
        flags.showSecrets ? rawContent : await redactYamlTextStatic(rawContent);
    final bytes = utf8.encode(content).length;

    if (outFile != null && outFile.isNotEmpty) {
      final dest = File(outFile);
      if (!flags.dryRun) {
        await dest.parent.create(recursive: true);
        await dest.writeAsString(content, flush: true);
      }
      return {
        if (flags.dryRun) 'dryRun': true,
        'effective': effective,
        'preview': preview,
        'profileId': ?profileId,
        'profileLabel': ?profileLabel,
        'sourcePath': ?sourcePath,
        'outFile': dest.path,
        'bytes': bytes,
        'redacted': !flags.showSecrets,
      };
    }

    if (bytes > _maxInlineYamlBytes) {
      throw ControlRpcException(
        'RESPONSE_TOO_LARGE',
        'YAML content is $bytes bytes, exceeding the ${_maxInlineYamlBytes ~/ (1024 * 1024)} MiB inline RPC limit',
        hint: 'Pass --server-out <file> --allow-unsafe to write large YAML directly to disk.',
      );
    }

    return {
      'effective': effective,
      'preview': preview,
      'profileId': ?profileId,
      'profileLabel': ?profileLabel,
      'sourcePath': ?sourcePath,
      'bytes': bytes,
      'redacted': !flags.showSecrets,
      'content': content,
    };
  }

  Future<Map<String, Object?>> _handleProfileYamlSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Overwriting raw profile YAML requires the explicit --allow-unsafe flag',
        hint: 'Re-run with --allow-unsafe if you intentionally want to replace profile YAML.',
      );
    }
    final controller = _requireController();
    final ref = controller.ref;
    final profile = _resolveTargetProfile(params);

    final filePath = ControlRpcService._optionalString(params, 'file');
    final inline = params['content']?.toString();
    final hasFile = filePath != null && filePath.isNotEmpty;
    final hasInline = inline != null && inline.isNotEmpty;
    if (hasFile == hasInline) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Specify exactly one of "file" or "content"',
      );
    }

    final String content;
    if (hasFile) {
      final file = File(filePath);
      if (!await file.exists()) {
        throw ControlRpcException(
          'FILE_NOT_FOUND',
          'YAML file does not exist: $filePath',
        );
      }
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Path is not a regular file: $filePath',
        );
      }
      if (stat.size <= 0 || stat.size > ControlRpcService._maxProfileImportBytes) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          'Profile YAML must be between 1 byte and 16 MiB',
        );
      }
      content = await file.readAsString();
    } else {
      if (utf8.encode(inline!).length > ControlRpcService._maxProfileImportBytes) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          'Profile YAML exceeds 16 MiB limit',
        );
      }
      content = inline;
    }

    if (flags.dryRun) {
      var candidate = content;
      final ageKey = profile.ageSecretKey;
      if (ageKey != null && ageKey.isNotEmpty) {
        try {
          final decrypted = await clashCore.decryptAgeConfig(candidate, ageKey);
          if (decrypted.isNotEmpty) candidate = decrypted;
        } catch (_) {}
      }
      candidate = utils.patchYamlConfig(candidate);
      var validationMessage = await clashCore.validateConfig(
        candidate,
        ageSecretKey: ageKey,
      );
      if (validationMessage.isNotEmpty) {
        final patched = utils.patchValidateConfig(candidate);
        if (patched != candidate) {
          final retryMsg = await clashCore.validateConfig(
            patched,
            ageSecretKey: ageKey,
          );
          if (retryMsg.isEmpty) validationMessage = '';
        }
      }
      return {
        'dryRun': true,
        'profileId': profile.id,
        'profileLabel': profile.label ?? profile.id,
        'bytes': utf8.encode(content).length,
        'valid': validationMessage.isEmpty,
        if (validationMessage.isNotEmpty) 'validationError': validationMessage,
      };
    }

    final updated = await profile.saveFileWithString(content);
    ref.read(profilesProvider.notifier).setProfile(updated);
    debouncer.cancel(FunctionTag.savePreferences);
    await controller.savePreferences();
    if (_shouldReloadForProfile(updated.id) && clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }

    return {
      'profileId': updated.id,
      'profileLabel': updated.label ?? updated.id,
      'bytes': utf8.encode(content).length,
      'lastUpdateDate': updated.lastUpdateDate?.toUtc().toIso8601String(),
    };
  }

  Map<String, Object?> _redactProxyMap(
    Map<String, dynamic> map, {
    required bool showSecrets,
  }) => redactProxyMapStatic(map, showSecrets: showSecrets);

  static Object? _redactProxyValueStatic(
    Object? value, {
    required bool showSecrets,
  }) {
    if (value is Map) {
      return redactProxyMapStatic(
        Map<String, dynamic>.from(value),
        showSecrets: showSecrets,
      );
    }
    if (value is List) {
      return [
        for (final item in value)
          _redactProxyValueStatic(item, showSecrets: showSecrets),
      ];
    }
    return value;
  }

  static Map<String, Object?> redactProxyMapStatic(
    Map<String, dynamic> map, {
    required bool showSecrets,
  }) {
    final out = <String, Object?>{};
    map.forEach((k, v) {
      if (!showSecrets && _sensitiveProxyKeys.contains(k.toLowerCase())) {
        if (v is String && v.isNotEmpty) {
          out[k] = '<redacted>';
        } else if (v != null && v.toString().isNotEmpty) {
          out[k] = '<redacted>';
        } else {
          out[k] = v;
        }
      } else {
        out[k] = _redactProxyValueStatic(v, showSecrets: showSecrets);
      }
    });
    return out;
  }

  Future<Map<String, Object?>> _handleProfileNodesList(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    final profile = _resolveTargetProfile(params);
    final query =
        ControlRpcService._optionalString(params, 'query')?.toLowerCase();
    final typeFilter =
        ControlRpcService._optionalString(params, 'type')?.toLowerCase();
    final verbose = params['verbose'] == true;
    final limit =
        (ControlRpcService._optionalInt(params, 'limit') ?? 500).clamp(1, 2000);

    await NodeOverrideStore.instance.ensureLoaded();
    var proxies = await ManualProxyHelper.getProfileProxies(profile);

    if (query != null && query.isNotEmpty) {
      proxies = proxies.where((pItem) {
        final name = (pItem['name']?.toString() ?? '').toLowerCase();
        final server = (pItem['server']?.toString() ?? '').toLowerCase();
        final renamed = (NodeOverrideStore.instance.renameFor(
                  profile.id,
                  pItem['name']?.toString() ?? '',
                ) ??
                '')
            .toLowerCase();
        return name.contains(query) ||
            server.contains(query) ||
            renamed.contains(query);
      }).toList();
    }
    if (typeFilter != null && typeFilter.isNotEmpty) {
      proxies = proxies
          .where(
            (pItem) =>
                (pItem['type']?.toString() ?? '').toLowerCase() == typeFilter,
          )
          .toList();
    }

    final total = proxies.length;
    final items = proxies.take(limit).map((proxy) {
      final name = proxy['name']?.toString() ?? '';
      final rename = NodeOverrideStore.instance.renameFor(profile.id, name);
      final overrides = NodeOverrideStore.instance.overridesFor(
        profile.id,
        name,
      );
      return <String, Object?>{
        'name': name,
        'type': proxy['type']?.toString() ?? '',
        'server': proxy['server']?.toString() ?? '',
        'port': proxy['port'],
        'renamedTo': ?rename,
        'hasOverride': overrides != null && overrides.isNotEmpty,
        if (overrides != null && overrides.isNotEmpty)
          'overrides': _redactProxyMap(
            overrides,
            showSecrets: flags.showSecrets,
          ),
        if (verbose)
          'config': _redactProxyMap(proxy, showSecrets: flags.showSecrets),
      };
    }).toList();

    return {
      'profileId': profile.id,
      'profileLabel': profile.label ?? profile.id,
      'total': total,
      'returned': items.length,
      'nodes': items,
    };
  }

  Future<Map<String, Object?>> _handleProfileNodesAdd(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final profile = _resolveTargetProfile(params);

    final filePath = ControlRpcService._optionalString(params, 'file');
    final rawLinks = params['links'];
    final String sourceText;
    if (filePath != null && filePath.isNotEmpty) {
      final file = File(filePath);
      if (!await file.exists()) {
        throw ControlRpcException(
          'FILE_NOT_FOUND',
          'Node links file does not exist: $filePath',
        );
      }
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size <= 0 ||
          stat.size > ControlRpcService._maxProfileImportBytes) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          'Node links file must be a regular file between 1 byte and 16 MiB',
        );
      }
      sourceText = await file.readAsString();
    } else if (rawLinks is List) {
      sourceText = rawLinks.map((e) => e.toString()).join('\n');
    } else if (rawLinks is String && rawLinks.trim().isNotEmpty) {
      sourceText = rawLinks;
    } else {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Provide "links" (string or list of proxy URIs/YAML) or "file"',
      );
    }

    final parsed = ManualProxyHelper.parseMultipleLinks(sourceText);
    if (parsed.isEmpty) {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'No valid Mihomo-compatible proxy nodes could be parsed from input',
      );
    }

    final summary = [
      for (final node in parsed)
        {
          'name': node['name']?.toString() ?? '',
          'type': node['type']?.toString() ?? '',
          'server': node['server']?.toString() ?? '',
          'port': node['port'],
        },
    ];

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'profileId': profile.id,
        'parsedCount': parsed.length,
        'nodes': summary,
      };
    }

    final updated = await ManualProxyHelper.addOrUpdateProxiesToProfile(
      profile,
      parsed,
    );
    ref.read(profilesProvider.notifier).setProfile(updated);
    debouncer.cancel(FunctionTag.savePreferences);
    await controller.savePreferences();
    if (_shouldReloadForProfile(updated.id) && clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }

    return {
      'profileId': updated.id,
      'addedOrUpdated': parsed.length,
      'nodes': summary,
    };
  }

  Future<Map<String, Object?>> _handleProfileNodesRemove(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final profile = _resolveTargetProfile(params);

    final rawNames = params['names'];
    final Set<String> names;
    if (rawNames is List) {
      names = rawNames
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toSet();
    } else if (rawNames is String && rawNames.trim().isNotEmpty) {
      names = {rawNames.trim()};
    } else {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Provide non-empty "names" list of node names to delete',
      );
    }
    if (names.isEmpty) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        '"names" must contain at least one node name',
      );
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'profileId': profile.id,
        'names': names.toList(),
      };
    }

    final result = await ManualProxyHelper.deleteProxiesFromProfile(
      profile,
      names,
    );
    if (result.removed > 0) {
      ref.read(profilesProvider.notifier).setProfile(result.profile);
      debouncer.cancel(FunctionTag.savePreferences);
      await controller.savePreferences();
      if (_shouldReloadForProfile(result.profile.id) &&
          clashCore.hasLiveProcess) {
        await controller.applyProfile(silence: true);
      }
    }

    return {
      'profileId': profile.id,
      'requested': names.length,
      'removed': result.removed,
    };
  }

  Future<Map<String, Object?>> _handleProfileNodesOverride(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final profile = _resolveTargetProfile(params);
    final nodeName = ControlRpcService._requireString(params, 'node');
    final clear = params['clear'] == true;
    final replace = params['replace'] == true;
    final hasRename = params.containsKey('rename');
    final rename = ControlRpcService._optionalString(params, 'rename') ?? '';
    final rawFields = params['fields'];

    if (!clear && !hasRename && rawFields == null) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Provide at least one of "fields", "rename", or "clear": true',
      );
    }

    Map<String, dynamic>? parsedFields;
    if (rawFields != null) {
      if (rawFields is! Map) {
        throw const ControlRpcException(
          'INVALID_PARAMS',
          '"fields" must be a JSON object of Clash proxy override fields',
        );
      }
      parsedFields = Map<String, dynamic>.from(rawFields);
    }

    await NodeOverrideStore.instance.ensureLoaded();
    final existingFields = Map<String, dynamic>.from(
      NodeOverrideStore.instance.overridesFor(profile.id, nodeName) ?? const {},
    );
    final nextFields = clear
        ? <String, dynamic>{}
        : (parsedFields == null
              ? existingFields
              : (replace
                    ? parsedFields
                    : {...existingFields, ...parsedFields}));

    final existingRename = NodeOverrideStore.instance.renameFor(
      profile.id,
      nodeName,
    );
    final nextRename = clear
        ? null
        : (hasRename
              ? (rename.isEmpty || rename == nodeName ? null : rename)
              : existingRename);

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'profileId': profile.id,
        'node': nodeName,
        'renamedTo': ?nextRename,
        'overrides': _redactProxyMap(
          nextFields,
          showSecrets: flags.showSecrets,
        ),
      };
    }

    if (clear) {
      await NodeOverrideStore.instance.clear(profile.id, nodeName);
      await NodeOverrideStore.instance.setRename(profile.id, nodeName, '');
    } else {
      if (parsedFields != null) {
        await NodeOverrideStore.instance.setOverride(
          profile.id,
          nodeName,
          nextFields,
        );
      }
      if (hasRename) {
        await NodeOverrideStore.instance.setRename(
          profile.id,
          nodeName,
          rename,
        );
      }
    }

    if (_shouldReloadForProfile(profile.id) && clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }

    return {
      'profileId': profile.id,
      'node': nodeName,
      'renamedTo': ?NodeOverrideStore.instance.renameFor(profile.id, nodeName),
      'overrides': _redactProxyMap(
        NodeOverrideStore.instance.overridesFor(profile.id, nodeName) ??
            const {},
        showSecrets: flags.showSecrets,
      ),
    };
  }

  Future<Map<String, Object?>> _handleProfileChainGet(
    Map<String, Object?> params,
  ) async {
    _requireController();
    final profile = _resolveTargetProfile(params);
    await profileChainManager.init();
    final chain = profileChainManager.getChain(profile.id);
    return {
      'profileId': profile.id,
      'profileLabel': profile.label ?? profile.id,
      'enable': chain.enable,
      'preProxy': ?chain.preProxy,
      'landingProxy': ?chain.landingProxy,
      'hasActiveChains': chain.hasActiveChains,
    };
  }

  Future<Map<String, Object?>> _handleProfileChainSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final profile = _resolveTargetProfile(params);
    await profileChainManager.init();

    final current = profileChainManager.getChain(profile.id);
    final enable = params.containsKey('enable')
        ? ControlRpcService._requireBool(params, 'enable')
        : null;
    final clearPre = params['clearPreProxy'] == true;
    final clearLanding = params['clearLandingProxy'] == true;
    final preProxy = ControlRpcService._optionalString(params, 'preProxy');
    final landingProxy = ControlRpcService._optionalString(
      params,
      'landingProxy',
    );

    final preview = current.copyWith(
      enable: enable,
      preProxy: (preProxy != null && preProxy.isNotEmpty) ? preProxy : null,
      landingProxy: (landingProxy != null && landingProxy.isNotEmpty)
          ? landingProxy
          : null,
      clearPreProxy: clearPre || (params.containsKey('preProxy') && (preProxy ?? '').isEmpty),
      clearLandingProxy:
          clearLanding ||
          (params.containsKey('landingProxy') && (landingProxy ?? '').isEmpty),
    );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'profileId': profile.id,
        'profileLabel': profile.label ?? profile.id,
        'enable': preview.enable,
        'preProxy': ?preview.preProxy,
        'landingProxy': ?preview.landingProxy,
        'hasActiveChains': preview.hasActiveChains,
      };
    }

    await profileChainManager.updateChain(
      profile.id,
      (_) => preview,
      reloadCore: false,
    );
    if (_shouldReloadForProfile(profile.id) && clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }

    final saved = profileChainManager.getChain(profile.id);
    return {
      'profileId': profile.id,
      'profileLabel': profile.label ?? profile.id,
      'enable': saved.enable,
      'preProxy': ?saved.preProxy,
      'landingProxy': ?saved.landingProxy,
      'hasActiveChains': saved.hasActiveChains,
    };
  }

  // ── Multi-Subscription Aggregate ─────────────────────────────────────────

  AggregateMode _parseAggregateMode(String raw) {
    final norm = raw.trim().toLowerCase().replaceAll('-', '').replaceAll('_', '');
    for (final mode in AggregateMode.values) {
      if (mode.name.toLowerCase() == norm) return mode;
    }
    throw ControlRpcException(
      'INVALID_VALUE',
      'Invalid aggregate mode "$raw". Allowed: ${AggregateMode.values.map((e) => e.name).join(", ")}',
    );
  }

  AggregateScriptTiming _parseAggregateScriptTiming(String raw) {
    final norm = raw.trim().toLowerCase();
    for (final timing in AggregateScriptTiming.values) {
      if (timing.name.toLowerCase() == norm) return timing;
    }
    throw ControlRpcException(
      'INVALID_VALUE',
      'Invalid script timing "$raw". Allowed: ${AggregateScriptTiming.values.map((e) => e.name).join(", ")}',
    );
  }

  AggregateProfile _resolveAggregate(String target) {
    final aggregates = globalState.config.aggregates;
    final byId = aggregates.where((a) => a.id == target).firstOrNull;
    if (byId != null) return byId;

    final exact = aggregates.where((a) => a.name == target).toList();
    if (exact.length == 1) return exact.first;
    if (exact.length > 1) {
      throw ControlRpcException(
        'AMBIGUOUS_AGGREGATE',
        'Multiple aggregates match "$target"; specify the aggregate ID instead',
      );
    }

    final lower = target.toLowerCase();
    final ci = aggregates
        .where((a) => a.name.toLowerCase() == lower)
        .toList();
    if (ci.length == 1) return ci.first;
    if (ci.length > 1) {
      throw ControlRpcException(
        'AMBIGUOUS_AGGREGATE',
        'Multiple aggregates match "$target"; specify the aggregate ID instead',
      );
    }

    throw ControlRpcException(
      'AGGREGATE_NOT_FOUND',
      'Aggregate "$target" not found',
      hint: 'Run "fluxora-cli aggregate status" to list configured aggregates.',
    );
  }

  List<String> _resolveProfileIdList(Object? raw) {
    if (raw is! List) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Member list must be a JSON array of profile IDs or labels',
      );
    }
    final seen = <String>{};
    final ids = <String>[];
    for (final entry in raw) {
      final token = entry.toString().trim();
      if (token.isEmpty) continue;
      final profile = _resolveProfile(token);
      if (seen.add(profile.id)) {
        ids.add(profile.id);
      }
    }
    return ids;
  }

  Map<String, Object?> _serializeAggregate(
    AggregateProfile agg, {
    required bool isCurrent,
  }) {
    final profiles = globalState.config.profiles;
    return {
      'id': agg.id,
      'name': agg.name,
      'isCurrent': isCurrent,
      'memberIds': agg.memberIds,
      'members': [
        for (final id in agg.memberIds)
          {
            'id': id,
            'label': profiles.getProfile(id)?.label ?? id,
          },
      ],
      'mode': ?agg.mode?.name,
      'scriptTiming': ?agg.scriptTiming?.name,
      'mergeNodes': ?agg.mergeNodes,
      'mergeGroups': ?agg.mergeGroups,
      'mergeRules': ?agg.mergeRules,
      'mergeRuleProviders': ?agg.mergeRuleProviders,
      'mergeMemberScripts': ?agg.mergeMemberScripts,
      'applyNodeOverrides': ?agg.applyNodeOverrides,
    };
  }

  Future<Map<String, Object?>> _handleAggregateStatus() async {
    _requireController();
    final config = globalState.config;
    final currentId = config.currentAggregateId;
    return {
      'currentAggregateId': currentId,
      'effective': {
        'mode': config.effectiveAggregateMode.name,
        'scriptTiming': config.effectiveScriptTiming.name,
        'mergeNodes': config.effectiveMergeNodes,
        'mergeGroups': config.effectiveMergeGroups,
        'mergeRules': config.effectiveMergeRules,
        'mergeRuleProviders': config.effectiveMergeRuleProviders,
        'mergeMemberScripts':
            config.currentAggregate?.mergeMemberScripts ??
            config.aggregateMergeMemberScripts,
        'applyNodeOverrides': config.effectiveApplyNodeOverrides,
      },
      'globalDefaults': {
        'mode': config.aggregateMode.name,
        'scriptTiming': config.aggregateScriptTiming.name,
        'mergeNodes': config.aggregateMergeNodes,
        'mergeGroups': config.aggregateMergeGroups,
        'mergeRules': config.aggregateMergeRules,
        'mergeRuleProviders': config.aggregateMergeRuleProviders,
        'mergeMemberScripts': config.aggregateMergeMemberScripts,
        'applyNodeOverrides': config.aggregateApplyNodeOverrides,
      },
      'joinedProfiles': [
        for (final pr in config.profiles.where((p) => p.joinAggregate))
          {
            'id': pr.id,
            'label': pr.label ?? pr.id,
            'alias': pr.aggregateAlias,
          },
      ],
      'aggregates': [
        for (final agg in config.aggregates)
          _serializeAggregate(agg, isCurrent: agg.id == currentId),
      ],
    };
  }

  Future<Map<String, Object?>> _handleAggregateCreate(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final name = ControlRpcService._requireString(params, 'name');
    final memberIds = params.containsKey('members')
        ? _resolveProfileIdList(params['members'])
        : <String>[];
    final mode = params.containsKey('mode')
        ? _parseAggregateMode(ControlRpcService._requireString(params, 'mode'))
        : null;
    final timing = params.containsKey('scriptTiming')
        ? _parseAggregateScriptTiming(
            ControlRpcService._requireString(params, 'scriptTiming'),
          )
        : null;
    final use = params['use'] == true;

    final created = AggregateProfile(
      id: utils.uuidV4,
      name: name,
      memberIds: memberIds,
      mode: mode,
      scriptTiming: timing,
      mergeNodes: params.containsKey('mergeNodes')
          ? ControlRpcService._requireBool(params, 'mergeNodes')
          : null,
      mergeGroups: params.containsKey('mergeGroups')
          ? ControlRpcService._requireBool(params, 'mergeGroups')
          : null,
      mergeRules: params.containsKey('mergeRules')
          ? ControlRpcService._requireBool(params, 'mergeRules')
          : null,
      mergeRuleProviders: params.containsKey('mergeRuleProviders')
          ? ControlRpcService._requireBool(params, 'mergeRuleProviders')
          : null,
      mergeMemberScripts: params.containsKey('mergeMemberScripts')
          ? ControlRpcService._requireBool(params, 'mergeMemberScripts')
          : null,
      applyNodeOverrides: params.containsKey('applyNodeOverrides')
          ? ControlRpcService._requireBool(params, 'applyNodeOverrides')
          : null,
    );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'use': use,
        'aggregate': _serializeAggregate(created, isCurrent: use),
      };
    }

    final config = globalState.config;
    globalState.config = config.copyWith(
      aggregates: [...config.aggregates, created],
      currentAggregateId: use ? created.id : config.currentAggregateId,
    );
    await preferences.saveConfig(globalState.config);
    if (use && clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }

    return {
      'aggregate': _serializeAggregate(
        created,
        isCurrent: globalState.config.currentAggregateId == created.id,
      ),
    };
  }

  Future<Map<String, Object?>> _handleAggregateUpdate(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final target =
        ControlRpcService._optionalString(params, 'target') ?? 'global';
    final config = globalState.config;

    if (target.toLowerCase() == 'global') {
      final next = config.copyWith(
        aggregateMode: params.containsKey('mode')
            ? _parseAggregateMode(
                ControlRpcService._requireString(params, 'mode'),
              )
            : config.aggregateMode,
        aggregateScriptTiming: params.containsKey('scriptTiming')
            ? _parseAggregateScriptTiming(
                ControlRpcService._requireString(params, 'scriptTiming'),
              )
            : config.aggregateScriptTiming,
        aggregateMergeNodes: params.containsKey('mergeNodes')
            ? ControlRpcService._requireBool(params, 'mergeNodes')
            : config.aggregateMergeNodes,
        aggregateMergeGroups: params.containsKey('mergeGroups')
            ? ControlRpcService._requireBool(params, 'mergeGroups')
            : config.aggregateMergeGroups,
        aggregateMergeRules: params.containsKey('mergeRules')
            ? ControlRpcService._requireBool(params, 'mergeRules')
            : config.aggregateMergeRules,
        aggregateMergeRuleProviders: params.containsKey('mergeRuleProviders')
            ? ControlRpcService._requireBool(params, 'mergeRuleProviders')
            : config.aggregateMergeRuleProviders,
        aggregateMergeMemberScripts: params.containsKey('mergeMemberScripts')
            ? ControlRpcService._requireBool(params, 'mergeMemberScripts')
            : config.aggregateMergeMemberScripts,
        aggregateApplyNodeOverrides: params.containsKey('applyNodeOverrides')
            ? ControlRpcService._requireBool(params, 'applyNodeOverrides')
            : config.aggregateApplyNodeOverrides,
      );

      if (flags.dryRun) {
        return {
          'dryRun': true,
          'scope': 'global',
          'globalDefaults': {
            'mode': next.aggregateMode.name,
            'scriptTiming': next.aggregateScriptTiming.name,
            'mergeNodes': next.aggregateMergeNodes,
            'mergeGroups': next.aggregateMergeGroups,
            'mergeRules': next.aggregateMergeRules,
            'mergeRuleProviders': next.aggregateMergeRuleProviders,
            'mergeMemberScripts': next.aggregateMergeMemberScripts,
            'applyNodeOverrides': next.aggregateApplyNodeOverrides,
          },
        };
      }

      globalState.config = next;
      await preferences.saveConfig(globalState.config);
      if (clashCore.hasLiveProcess &&
          (next.currentAggregateId != null ||
              next.profiles.any((p) => p.joinAggregate))) {
        await controller.applyProfile(silence: true);
      }
      return _handleAggregateStatus();
    }

    final existing = _resolveAggregate(target);
    var members = List<String>.from(existing.memberIds);
    if (params.containsKey('members')) {
      members = _resolveProfileIdList(params['members']);
    }
    if (params.containsKey('addMembers')) {
      for (final id in _resolveProfileIdList(params['addMembers'])) {
        if (!members.contains(id)) members.add(id);
      }
    }
    if (params.containsKey('removeMembers')) {
      final toRemove = _resolveProfileIdList(params['removeMembers']).toSet();
      members.removeWhere(toRemove.contains);
    }

    final updated = existing.copyWith(
      name: params.containsKey('name')
          ? ControlRpcService._requireString(params, 'name')
          : existing.name,
      memberIds: members,
      mode: params.containsKey('mode')
          ? _parseAggregateMode(
              ControlRpcService._requireString(params, 'mode'),
            )
          : existing.mode,
      scriptTiming: params.containsKey('scriptTiming')
          ? _parseAggregateScriptTiming(
              ControlRpcService._requireString(params, 'scriptTiming'),
            )
          : existing.scriptTiming,
      mergeNodes: params.containsKey('mergeNodes')
          ? ControlRpcService._requireBool(params, 'mergeNodes')
          : existing.mergeNodes,
      mergeGroups: params.containsKey('mergeGroups')
          ? ControlRpcService._requireBool(params, 'mergeGroups')
          : existing.mergeGroups,
      mergeRules: params.containsKey('mergeRules')
          ? ControlRpcService._requireBool(params, 'mergeRules')
          : existing.mergeRules,
      mergeRuleProviders: params.containsKey('mergeRuleProviders')
          ? ControlRpcService._requireBool(params, 'mergeRuleProviders')
          : existing.mergeRuleProviders,
      mergeMemberScripts: params.containsKey('mergeMemberScripts')
          ? ControlRpcService._requireBool(params, 'mergeMemberScripts')
          : existing.mergeMemberScripts,
      applyNodeOverrides: params.containsKey('applyNodeOverrides')
          ? ControlRpcService._requireBool(params, 'applyNodeOverrides')
          : existing.applyNodeOverrides,
    );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'aggregate': _serializeAggregate(
          updated,
          isCurrent: config.currentAggregateId == updated.id,
        ),
      };
    }

    final nextList = [
      for (final item in config.aggregates)
        if (item.id == updated.id) updated else item,
    ];
    globalState.config = config.copyWith(aggregates: nextList);
    await preferences.saveConfig(globalState.config);
    if (globalState.config.currentAggregateId == updated.id &&
        clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }

    return {
      'aggregate': _serializeAggregate(
        updated,
        isCurrent: globalState.config.currentAggregateId == updated.id,
      ),
    };
  }

  Future<Map<String, Object?>> _handleAggregateUse(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final rawTarget = ControlRpcService._requireString(params, 'target');
    final clearing = rawTarget.toLowerCase() == 'none' || rawTarget == 'off';
    final AggregateProfile? target = clearing ? null : _resolveAggregate(rawTarget);
    final prevId = globalState.config.currentAggregateId;

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'previousAggregateId': prevId,
        'targetAggregateId': target?.id,
        'targetName': ?target?.name,
      };
    }

    globalState.config = globalState.config.copyWith(
      currentAggregateId: target?.id,
    );
    await preferences.saveConfig(globalState.config);
    if (clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }
    return {
      'previousAggregateId': prevId,
      'currentAggregateId': globalState.config.currentAggregateId,
      if (target != null)
        'aggregate': _serializeAggregate(target, isCurrent: true),
    };
  }

  Future<Map<String, Object?>> _handleAggregateDelete(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final target = _resolveAggregate(
      ControlRpcService._requireString(params, 'target'),
    );
    final wasCurrent = globalState.config.currentAggregateId == target.id;

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'id': target.id,
        'name': target.name,
        'wasCurrent': wasCurrent,
      };
    }

    final remaining = globalState.config.aggregates
        .where((a) => a.id != target.id)
        .toList();
    globalState.config = globalState.config.copyWith(
      aggregates: remaining,
      currentAggregateId: wasCurrent
          ? null
          : globalState.config.currentAggregateId,
    );
    await preferences.saveConfig(globalState.config);
    if (wasCurrent && clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }

    return {
      'deletedId': target.id,
      'deletedName': target.name,
      'currentAggregateId': globalState.config.currentAggregateId,
    };
  }

  // ── Providers & Geo Databases ────────────────────────────────────────────

  Map<String, Object?> _serializeExternalProvider(ExternalProvider pr) => {
    'name': pr.name,
    'type': pr.type,
    'vehicleType': pr.vehicleType,
    'count': pr.count,
    'path': ?pr.path,
    'isUpdating': pr.isUpdating,
    'updateAt': pr.updateAt.toUtc().toIso8601String(),
    if (pr.subscriptionInfo != null)
      'subscriptionInfo': {
        'upload': pr.subscriptionInfo!.upload,
        'download': pr.subscriptionInfo!.download,
        'total': pr.subscriptionInfo!.total,
        'expire': pr.subscriptionInfo!.expire,
      },
  };

  Future<Map<String, Object?>> _handleProviderList(
    Map<String, Object?> params,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final typeFilter =
        ControlRpcService._optionalString(params, 'type')?.toLowerCase();

    var providers = clashCore.hasLiveProcess
        ? await clashCore.getExternalProviders()
        : ref.read(providersProvider);
    if (clashCore.hasLiveProcess) {
      ref.read(providersProvider.notifier).value = providers;
    }
    if (typeFilter != null && typeFilter.isNotEmpty) {
      providers = providers
          .where((pr) => pr.type.toLowerCase() == typeFilter)
          .toList();
    }
    return {
      'count': providers.length,
      'providers': [
        for (final pr in providers) _serializeExternalProvider(pr),
      ],
    };
  }

  Future<Map<String, Object?>> _handleProviderUpdate(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    if (!clashCore.hasLiveProcess) {
      throw const ControlRpcException(
        'CORE_NOT_RUNNING',
        'Core must be running to update external providers',
      );
    }

    final all = params['all'] == true;
    final name = ControlRpcService._optionalString(params, 'name');
    final live = await clashCore.getExternalProviders();

    final List<ExternalProvider> targets;
    if (all) {
      targets = live;
    } else if (name != null && name.isNotEmpty) {
      final match = live.where((pr) => pr.name == name).firstOrNull;
      if (match == null) {
        throw ControlRpcException(
          'PROVIDER_NOT_FOUND',
          'External provider "$name" not found',
          hint: 'Available providers: ${live.map((e) => e.name).join(", ")}',
        );
      }
      targets = [match];
    } else {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Specify either "name" or "all": true',
      );
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'targets': [
          for (final pr in targets) {'name': pr.name, 'type': pr.type},
        ],
      };
    }

    final results = <Map<String, Object?>>[];
    for (final pr in targets) {
      try {
        final msg = await clashCore.updateExternalProvider(
          providerName: pr.name,
        );
        final ok = msg.isEmpty;
        results.add({
          'name': pr.name,
          'type': pr.type,
          'ok': ok,
          if (!ok) 'error': msg,
        });
      } on Object catch (e) {
        results.add({
          'name': pr.name,
          'type': pr.type,
          'ok': false,
          'error': e.formatError,
        });
      }
    }

    final refreshed = await clashCore.getExternalProviders();
    ref.read(providersProvider.notifier).value = refreshed;
    await controller.updateGroups(preloadedProviders: refreshed);
    final updatedRuleProvider = targets.any(
      (t) =>
          t.type.toLowerCase() == 'rule' &&
          results.any((r) => r['name'] == t.name && r['ok'] == true),
    );
    if (updatedRuleProvider && ref.read(currentProfileProvider) != null) {
      await controller.applyProfile(silence: true);
    }

    final failed = results.where((r) => r['ok'] != true).length;
    if (!all && failed > 0) {
      throw ControlRpcException(
        'PROVIDER_UPDATE_FAILED',
        results.first['error']?.toString() ?? 'Provider update failed',
      );
    }

    return {
      'updated': results.length - failed,
      'failed': failed,
      'results': results,
    };
  }

  Future<Map<String, Object?>> _handleProviderSideload(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Side-loading external provider files requires --allow-unsafe',
      );
    }
    final controller = _requireController();
    final ref = controller.ref;
    if (!clashCore.hasLiveProcess) {
      throw const ControlRpcException(
        'CORE_NOT_RUNNING',
        'Core must be running to side-load an external provider',
      );
    }
    final name = ControlRpcService._requireString(params, 'name');
    final filePath = ControlRpcService._requireString(params, 'file');
    final file = File(filePath);
    if (!await file.exists()) {
      throw ControlRpcException(
        'FILE_NOT_FOUND',
        'Provider file does not exist: $filePath',
      );
    }
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size <= 0 ||
        stat.size > ControlRpcService._maxProfileImportBytes) {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'Provider file must be a regular file between 1 byte and 16 MiB',
      );
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'name': name,
        'file': filePath,
        'bytes': stat.size,
      };
    }

    final bytes = await file.readAsBytes();
    final String content;
    try {
      content = utf8.decode(bytes);
    } on FormatException {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'Provider file must be valid UTF-8 text',
      );
    }
    final msg = await clashCore.sideLoadExternalProvider(
      providerName: name,
      data: content,
    );
    if (msg.isNotEmpty) {
      throw ControlRpcException('PROVIDER_SIDELOAD_FAILED', msg);
    }
    final refreshed = await clashCore.getExternalProviders();
    ref.read(providersProvider.notifier).value = refreshed;
    await controller.updateGroups(preloadedProviders: refreshed);
    final loadedProvider = refreshed
        .where((pItem) => pItem.name == name)
        .firstOrNull;
    if (loadedProvider != null &&
        loadedProvider.type.toLowerCase() == 'rule' &&
        ref.read(currentProfileProvider) != null) {
      await controller.applyProfile(silence: true);
    }

    return {
      'name': name,
      'bytes': bytes.length,
      'loaded': true,
    };
  }

  static const _geoCatalog = <({String key, String label, String fileName, bool updatable})>[
    (key: 'geosite', label: 'GeoSite', fileName: geoSiteFileName, updatable: true),
    (key: 'mmdb', label: 'MMDB', fileName: mmdbFileName, updatable: true),
    (key: 'asn', label: 'ASN', fileName: asnFileName, updatable: true),
    (key: 'mrs', label: 'MRS', fileName: bundleMRSFileName, updatable: false),
  ];

  Future<Map<String, Object?>> _handleGeoList() async {
    final controller = _requireController();
    final homeDir = await appPath.homeDirPath;
    final patch = controller.ref.read(patchClashConfigProvider);
    final urls = {
      'geosite': patch.geoXUrl.geosite,
      'mmdb': patch.geoXUrl.mmdb,
      'asn': patch.geoXUrl.asn,
    };

    final items = <Map<String, Object?>>[];
    for (final entry in _geoCatalog) {
      final path = p.join(homeDir, entry.fileName);
      final file = File(path);
      final exists = await file.exists();
      int? size;
      String? modified;
      if (exists) {
        final stat = await file.stat();
        size = stat.size;
        modified = stat.modified.toUtc().toIso8601String();
      }
      items.add({
        'key': entry.key,
        'label': entry.label,
        'fileName': entry.fileName,
        'path': path,
        'exists': exists,
        'sizeBytes': ?size,
        'lastModified': ?modified,
        'updatable': entry.updatable,
        'url': ?urls[entry.key],
      });
    }

    return {
      'geodataLoader': patch.geodataLoader.name,
      'files': items,
    };
  }

  Future<Map<String, Object?>> _handleGeoUpdate(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    if (!clashCore.hasLiveProcess) {
      throw const ControlRpcException(
        'CORE_NOT_RUNNING',
        'Core must be running to update Geo databases',
      );
    }

    final rawTarget =
        (ControlRpcService._optionalString(params, 'target') ?? 'all')
            .toLowerCase();
    final updatable = _geoCatalog.where((e) => e.updatable).toList();
    final targets = rawTarget == 'all'
        ? updatable
        : updatable.where((e) => e.key == rawTarget || e.label.toLowerCase() == rawTarget).toList();

    if (targets.isEmpty) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Unknown or non-updatable geo target "$rawTarget". Allowed: geosite, mmdb, asn, all',
      );
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'targets': [for (final t in targets) t.key],
      };
    }

    final results = <Map<String, Object?>>[];
    for (final item in targets) {
      try {
        final msg = await clashCore.updateGeoData(
          UpdateGeoDataParams(geoName: item.fileName, geoType: item.label),
        );
        final ok = msg.isEmpty;
        results.add({
          'key': item.key,
          'label': item.label,
          'fileName': item.fileName,
          'ok': ok,
          if (!ok) 'error': msg,
        });
      } on Object catch (e) {
        results.add({
          'key': item.key,
          'label': item.label,
          'fileName': item.fileName,
          'ok': false,
          'error': e.formatError,
        });
      }
    }

    final failed = results.where((r) => r['ok'] != true).length;
    if (rawTarget != 'all' && failed > 0) {
      throw ControlRpcException(
        'GEO_UPDATE_FAILED',
        results.first['error']?.toString() ?? 'Geo update failed',
      );
    }

    return {
      'updated': results.length - failed,
      'failed': failed,
      'results': results,
    };
  }

  // ── Tunnels ──────────────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleTunnelList() async {
    final controller = _requireController();
    final ref = controller.ref;
    final tunnels = ref.read(patchClashConfigProvider).tunnels;
    final overrideEnabled = ref.read(overrideTunnelProvider);
    return {
      'overrideTunnel': overrideEnabled,
      'count': tunnels.length,
      'tunnels': [
        for (var i = 0; i < tunnels.length; i++)
          {
            'index': i,
            'id': tunnels[i].id,
            'network': tunnels[i].network ?? const <String>[],
            'address': tunnels[i].address ?? '',
            'target': tunnels[i].target ?? '',
            'proxyName': ?tunnels[i].proxyName,
            'display': tunnels[i].displayValue,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _handleTunnelAdd(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final spec = ControlRpcService._optionalString(params, 'spec');
    final enableOverride = params.containsKey('enableOverride')
        ? ControlRpcService._requireBool(params, 'enableOverride')
        : false;

    final TunnelEntry entry;
    if (spec != null && spec.isNotEmpty) {
      entry = TunnelEntry.fromString(spec);
    } else {
      final rawNet = params['network'];
      final List<String> networks;
      if (rawNet is List) {
        networks = rawNet
            .map((e) => e.toString().trim().toLowerCase())
            .where((e) => e.isNotEmpty)
            .toList();
      } else if (rawNet is String && rawNet.trim().isNotEmpty) {
        networks = rawNet
            .split(RegExp(r'[/,]'))
            .map((e) => e.trim().toLowerCase())
            .where((e) => e.isNotEmpty)
            .toList();
      } else {
        networks = const ['tcp', 'udp'];
      }
      final address = ControlRpcService._requireString(params, 'address');
      final target = ControlRpcService._requireString(params, 'target');
      final proxyName = ControlRpcService._optionalString(params, 'proxyName');
      entry = TunnelEntry(
        id: utils.uuidV4,
        network: networks,
        address: address,
        target: target,
        proxyName: (proxyName != null && proxyName.isNotEmpty)
            ? proxyName
            : null,
      );
    }

    final networks = entry.network ?? const <String>[];
    if (networks.isEmpty ||
        networks.any((n) => n != 'tcp' && n != 'udp') ||
        (entry.address ?? '').isEmpty ||
        (entry.target ?? '').isEmpty) {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'Invalid tunnel entry: network must be tcp/udp and address/target must be non-empty',
        hint: 'Example spec: "tcp/udp,127.0.0.1:6553,114.114.114.114:53,Proxy"',
      );
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'enableOverride': enableOverride,
        'tunnel': {
          'id': entry.id,
          'network': networks,
          'address': entry.address,
          'target': entry.target,
          'proxyName': ?entry.proxyName,
          'display': entry.displayValue,
        },
      };
    }

    ref.read(patchClashConfigProvider.notifier).updateState(
      (s) => s.copyWith(tunnels: [...s.tunnels, entry]),
    );
    if (enableOverride && !ref.read(overrideTunnelProvider)) {
      ref.read(overrideTunnelProvider.notifier).value = true;
    }
    debouncer.cancel(FunctionTag.savePreferences);
    await controller.savePreferences();
    if (clashCore.hasLiveProcess && ref.read(currentProfileProvider) != null) {
      await controller.applyProfile(silence: true);
    }

    return _handleTunnelList();
  }

  Future<Map<String, Object?>> _handleTunnelRemove(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final current = ref.read(patchClashConfigProvider).tunnels;

    final all = params['all'] == true;
    final id = ControlRpcService._optionalString(params, 'id');
    final index = ControlRpcService._optionalInt(params, 'index');

    final List<TunnelEntry> next;
    if (all) {
      next = const [];
    } else if (id != null && id.isNotEmpty) {
      next = current.where((t) => t.id != id).toList();
    } else if (index != null) {
      if (index < 0 || index >= current.length) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Tunnel index $index out of range (0..${current.length - 1})',
        );
      }
      next = List<TunnelEntry>.from(current)..removeAt(index);
    } else {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Provide "id", "index", or "all": true',
      );
    }

    final removed = current.length - next.length;
    if (!all && id != null && id.isNotEmpty && removed == 0) {
      throw ControlRpcException(
        'TUNNEL_NOT_FOUND',
        'Tunnel "$id" not found',
        hint: 'Run "fluxora-cli tunnel list" to inspect configured tunnel IDs.',
      );
    }
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'removed': removed,
        'remaining': next.length,
      };
    }

    if (removed > 0) {
      ref.read(patchClashConfigProvider.notifier).updateState(
        (s) => s.copyWith(tunnels: next),
      );
      debouncer.cancel(FunctionTag.savePreferences);
      await controller.savePreferences();
      if (clashCore.hasLiveProcess && ref.read(currentProfileProvider) != null) {
        await controller.applyProfile(silence: true);
      }
    }

    return {
      'removed': removed,
      'remaining': next.length,
    };
  }

  // ── Observability & Diagnostics ──────────────────────────────────────────

  Future<Map<String, Object?>> _handleRequestsList(
    Map<String, Object?> params,
  ) async {
    _requireController();
    final limit =
        (ControlRpcService._optionalInt(params, 'limit') ?? 100).clamp(1, 1000);
    final hostFilter =
        ControlRpcService._optionalString(params, 'host')?.toLowerCase();
    final processFilter =
        ControlRpcService._optionalString(params, 'process')?.toLowerCase();
    final ruleFilter =
        ControlRpcService._optionalString(params, 'rule')?.toLowerCase();

    var items = List<TrackerInfo>.from(globalState.appState.requests.list);
    if (hostFilter != null && hostFilter.isNotEmpty) {
      items = items.where((r) {
        final h = r.metadata.host.toLowerCase();
        final ip = r.metadata.destinationIP.toLowerCase();
        return h.contains(hostFilter) || ip.contains(hostFilter);
      }).toList();
    }
    if (processFilter != null && processFilter.isNotEmpty) {
      items = items
          .where((r) => r.metadata.process.toLowerCase().contains(processFilter))
          .toList();
    }
    if (ruleFilter != null && ruleFilter.isNotEmpty) {
      items = items
          .where(
            (r) =>
                r.rule.toLowerCase().contains(ruleFilter) ||
                r.rulePayload.toLowerCase().contains(ruleFilter),
          )
          .toList();
    }

    final total = items.length;
    final tail = items.length > limit
        ? items.sublist(items.length - limit)
        : items;

    return {
      'total': total,
      'returned': tail.length,
      'requests': [
        for (final r in tail)
          {
            'id': r.id,
            'network': r.metadata.network,
            'host': r.metadata.host,
            'destinationIP': r.metadata.destinationIP,
            'destinationPort': r.metadata.destinationPort,
            'process': r.metadata.process,
            'chains': r.chains,
            'rule': r.rule,
            'rulePayload': r.rulePayload,
            'upload': r.upload,
            'download': r.download,
            'start': r.start.toUtc().toIso8601String(),
          },
      ],
    };
  }

  Future<Map<String, Object?>> _handleRequestsClear() async {
    final controller = _requireController();
    controller.ref.read(requestsProvider.notifier).clearRequests();
    return {'cleared': true};
  }

  Future<Map<String, Object?>> _handleTrafficGet() async {
    _requireController();
    final alive = clashCore.hasLiveProcess;
    if (!alive) {
      return {
        'running': false,
        'upBps': 0,
        'downBps': 0,
        'totalUpBytes': 0,
        'totalDownBytes': 0,
        'memoryBytes': 0,
      };
    }

    final traffic = await clashCore.getTraffic();
    final total = await clashCore.getTotalTraffic();
    final memory = await clashCore.getMemory();
    CoreStatus? coreStatus;
    try {
      coreStatus = await clashCore.getCoreStatus();
    } catch (_) {}

    return {
      'running': true,
      'upBps': traffic.up.value,
      'downBps': traffic.down.value,
      'totalUpBytes': total.up.value,
      'totalDownBytes': total.down.value,
      'memoryBytes': memory,
      if (coreStatus != null)
        'coreStatus': {
          'physicalBytes': coreStatus.physical,
          'inUseBytes': coreStatus.inUse,
          'reclaimableBytes': coreStatus.reclaimable,
          'goroutines': coreStatus.goroutines,
          'heapObjects': coreStatus.heapObjects,
          'rules': coreStatus.rules,
          'proxies': coreStatus.proxies,
          'proxyGroups': coreStatus.proxyGroups,
          'ruleProviders': coreStatus.ruleProviders,
          'proxyProviders': coreStatus.proxyProviders,
          'geodataUse': coreStatus.geodataUse,
        },
    };
  }

  Future<Map<String, Object?>> _handleTrafficReset() async {
    final controller = _requireController();
    clashCore.resetTraffic();
    controller.ref.read(trafficsProvider.notifier).clear();
    controller.ref.read(totalTrafficProvider.notifier).value = Traffic();
    return {'reset': true};
  }

  Map<String, Object?> _serializeSpeedTest(SpeedTestProgress p) => {
    'phase': p.phase,
    'isRunning': p.isRunning,
    'isDone': p.isDone,
    'isFailed': p.isFailed,
    'percent': p.percent,
    'latencyMs': p.latencyMs,
    'jitterMs': p.jitterMs,
    'downMbps': p.downMbps,
    'upMbps': p.upMbps,
    'serverName': p.serverName,
    'error': ?p.error,
  };

  Future<Map<String, Object?>> _handleDiagSpeedtest(
    Map<String, Object?> params,
  ) async {
    _requireController();
    final statusOnly = params['statusOnly'] == true;
    if (statusOnly) {
      final status = await clashCore.speedTestStatus();
      return _serializeSpeedTest(status);
    }

    if (!clashCore.hasLiveProcess) {
      throw const ControlRpcException(
        'CORE_NOT_RUNNING',
        'Start the core before running a speed test',
      );
    }

    final outbound = ControlRpcService._optionalString(params, 'outbound') ?? '';
    final wait = params.containsKey('wait')
        ? ControlRpcService._requireBool(params, 'wait')
        : true;
    final timeoutSec =
        (ControlRpcService._optionalInt(params, 'timeoutSec') ?? 60)
            .clamp(5, 180);

    final beforeStatus = await clashCore.speedTestStatus();
    if (beforeStatus.isRunning) {
      throw const ControlRpcException(
        'SPEEDTEST_BUSY',
        'A speed test is already in progress',
        hint: 'Poll with "fluxora-cli diag speedtest --status" until it finishes.',
      );
    }

    await clashCore.speedTest(outbound: outbound);
    if (!wait) {
      final status = await clashCore.speedTestStatus();
      return _serializeSpeedTest(status);
    }

    final deadline = DateTime.now().add(Duration(seconds: timeoutSec));
    var status = await clashCore.speedTestStatus();
    while (DateTime.now().isBefore(deadline)) {
      if (status.isDone || status.isFailed) break;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      status = await clashCore.speedTestStatus();
    }

    return {
      ..._serializeSpeedTest(status),
      'timedOut': status.isRunning,
    };
  }

  Map<String, Object?> _serializeIpReputation(IpReputation rep) => {
    'status': rep.status.name,
    'ip': rep.ip,
    'failureReason': ?rep.failureReason,
    'queriedAt': ?rep.queriedAt?.toUtc().toIso8601String(),
    'source': ?rep.source,
    'stale': rep.stale,
    'asn': ?rep.asn,
    'asnOrg': ?rep.asnOrg,
    'usageType': ?rep.usageType,
    'nativeType': ?rep.nativeType,
    'abuseScore': ?rep.abuseScore,
    'abuseReports': ?rep.abuseReports,
    'blocklistsHit': rep.blocklistsHit,
    'markers': [
      for (final m in rep.markers)
        {
          'id': m.id,
          'state': m.state.name,
          'detail': ?m.detail,
        },
    ],
    if (rep.risk != null)
      'risk': {
        'purity': ?rep.risk!.purity,
        'riskPoints': ?rep.risk!.riskPoints,
        'level': ?rep.risk!.level,
        'label': ?rep.risk!.label,
        'verdict': ?rep.risk!.verdict,
        'factors': [
          for (final f in rep.risk!.factors)
            {
              'id': f.id,
              'label': f.label,
              'points': f.points,
              'category': ?f.category,
              'detail': ?f.detail,
            },
        ],
      },
    'scenarios': [
      for (final s in rep.scenarios)
        {
          'id': s.id,
          'score': ?s.score,
          'levelLabel': ?s.levelLabel,
          'reason': ?s.reason,
        },
    ],
    'unknownNotes': rep.unknownNotes,
    'reportUrl': ?rep.reportUrl,
  };

  Future<Map<String, Object?>> _handleDiagIp(
    Map<String, Object?> params,
  ) async {
    final controller = _requireController();
    final explicitIp = ControlRpcService._optionalString(params, 'ip');
    final versionRaw =
        ControlRpcService._optionalString(params, 'version') ?? 'auto';
    final forceRefresh = params.containsKey('forceRefresh')
        ? ControlRpcService._requireBool(params, 'forceRefresh')
        : true;
    final direct = params['direct'] == true;
    final includeReputation = params['reputation'] == true;

    final proxyPort = (!direct && clashCore.hasLiveProcess)
        ? controller.effectiveMixedPort
        : 0;

    PublicIpInfo? info;
    String? resolvedIp = explicitIp;

    if (resolvedIp == null || resolvedIp.isEmpty) {
      final version = _parseIpVersionStrict(versionRaw);
      final res = await publicIpService.fetchPublicIp(
        proxyPort: proxyPort,
        targetVersion: version,
        forceRefresh: forceRefresh,
      );
      if (res.isError || res.data == null) {
        throw ControlRpcException(
          'IP_CHECK_FAILED',
          res.message.isNotEmpty ? res.message : 'Failed to fetch public IP',
        );
      }
      info = res.data!;
      resolvedIp = info.ip;
    }

    IpReputation? reputation;
    if (includeReputation) {
      reputation = await IpReputationService().lookup(resolvedIp);
    }

    return {
      'ip': resolvedIp,
      'viaProxyPort': proxyPort,
      if (info != null) 'publicIp': info.toJson(),
      if (reputation != null) 'reputation': _serializeIpReputation(reputation),
    };
  }

  static IpVersion _parseIpVersionStrict(String raw) {
    switch (raw.trim().toLowerCase()) {
      case '' || 'auto':
        return IpVersion.unknown;
      case 'v4' || 'ipv4' || '4':
        return IpVersion.v4;
      case 'v6' || 'ipv6' || '6':
        return IpVersion.v6;
      default:
        throw ControlRpcException(
          'INVALID_VALUE',
          'Unknown IP version "$raw"',
          hint: 'Use one of: auto, v4, v6.',
        );
    }
  }

  Future<Map<String, Object?>> _handleDiagUnlock(
    Map<String, Object?> params,
  ) async {
    _requireController();
    if (params['listOnly'] == true) {
      return {
        'categories': MediaCategory.values.map((c) => c.name).toList(),
        'platforms': [
          for (final pItem in MediaPlatform.values)
            {'name': pItem.name, 'category': pItem.category.name},
        ],
      };
    }

    final all = params['all'] == true;
    final categoryRaw = ControlRpcService._optionalString(params, 'category');
    final rawPlatforms = params['platforms'];

    final List<MediaPlatform> targets;
    if (all) {
      targets = MediaPlatform.values;
    } else if (rawPlatforms is List && rawPlatforms.isNotEmpty) {
      final list = <MediaPlatform>[];
      for (final item in rawPlatforms) {
        final token = item.toString().trim().toLowerCase();
        if (token.isEmpty) continue;
        if (token == 'all') {
          list
            ..clear()
            ..addAll(MediaPlatform.values);
          break;
        }
        final match = MediaPlatform.values
            .where((pItem) => pItem.name.toLowerCase() == token)
            .firstOrNull;
        if (match == null) {
          throw ControlRpcException(
            'INVALID_VALUE',
            'Unknown media unlock platform "$token"',
            hint: 'Run "fluxora-cli diag unlock --list" to see supported platform names.',
          );
        }
        if (!list.contains(match)) list.add(match);
      }
      targets = list;
    } else if (categoryRaw != null && categoryRaw.isNotEmpty) {
      final cat = MediaCategory.values
          .where((c) => c.name.toLowerCase() == categoryRaw.toLowerCase())
          .firstOrNull;
      if (cat == null) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Unknown category "$categoryRaw". Allowed: ${MediaCategory.values.map((c) => c.name).join(", ")}',
        );
      }
      targets = MediaPlatform.values
          .where((pItem) => pItem.category == cat)
          .toList();
    } else {
      targets = globalState.config.appSetting.pinnedMediaPlatforms;
    }

    final checker = MediaUnlockChecker();
    final resultsMap = await checker.checkAll(platforms: targets);
    final results = [
      for (final pItem in targets)
        if (resultsMap[pItem] case final r?)
          {
            'platform': r.platform.name,
            'category': r.platform.category.name,
            'status': r.status.name,
            'region': ?r.region,
            'latencyMs': ?r.latency,
            'colo': ?r.colo,
            'ip': ?r.ip,
            'isWarp': r.isWarp,
          },
    ];

    return {
      'checked': results.length,
      'unlocked': results.where((r) => r['status'] == 'unlocked').length,
      'results': results,
    };
  }

  // ── Chain Proxy Tier 2 ───────────────────────────────────────────────────

  FallbackCandidateRole _parseFallbackRole(String raw) {
    final lower = raw.trim().toLowerCase();
    return switch (lower) {
      'entry' || 'hop1' || 'dialer' => FallbackCandidateRole.entry,
      'relay' || 'hop2' || 'transit' => FallbackCandidateRole.relay,
      'exit' || 'hop3' || 'landing' => FallbackCandidateRole.exit,
      _ => throw ControlRpcException(
        'INVALID_VALUE',
        'Invalid fallback role "$raw". Allowed: entry, relay, exit',
      ),
    };
  }

  LandingProxy _resolveLandingProxy(String target) {
    final list = chainProxyManager.config.landingProxies;
    final lp = list
        .where((pItem) => pItem.id == target || pItem.name == target)
        .firstOrNull;
    if (lp == null) {
      throw ControlRpcException(
        'LANDING_NOT_FOUND',
        'Landing proxy "$target" not found',
        hint: 'Run "fluxora-cli chain landing list" to inspect landing proxy IDs and names.',
      );
    }
    return lp;
  }

  Future<Map<String, Object?>> _handleChainLandingEdit(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final target = ControlRpcService._requireString(params, 'target');
    final existing = _resolveLandingProxy(target);

    final nextPort = params.containsKey('port')
        ? ControlRpcService._requireInt(params, 'port')
        : existing.port;
    if (nextPort < 1 || nextPort > 65535) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Landing proxy port must be 1..65535 (got $nextPort)',
      );
    }

    final updated = existing.copyWith(
      name: params.containsKey('name')
          ? ControlRpcService._requireString(params, 'name')
          : existing.name,
      protocol: params.containsKey('protocol')
          ? ControlRpcService.parseChainProtocolStrict(
              ControlRpcService._requireString(params, 'protocol'),
            )
          : existing.protocol,
      server: params.containsKey('server')
          ? ControlRpcService._requireString(params, 'server')
          : existing.server,
      port: nextPort,
      username: params.containsKey('username')
          ? (ControlRpcService._optionalString(params, 'username') ?? '')
          : existing.username,
      password: params.containsKey('password')
          ? (ControlRpcService._optionalString(params, 'password') ?? '')
          : existing.password,
      cipher: params.containsKey('cipher')
          ? ControlRpcService._optionalString(params, 'cipher')
          : existing.cipher,
      tls: params.containsKey('tls')
          ? ControlRpcService._requireBool(params, 'tls')
          : existing.tls,
      sni: params.containsKey('sni')
          ? ControlRpcService._optionalString(params, 'sni')
          : existing.sni,
      udp: params.containsKey('udp')
          ? ControlRpcService._requireBool(params, 'udp')
          : existing.udp,
      dialerProxy: params.containsKey('dialerProxy')
          ? ControlRpcService._optionalString(params, 'dialerProxy')
          : existing.dialerProxy,
      enable: params.containsKey('enable')
          ? ControlRpcService._requireBool(params, 'enable')
          : existing.enable,
    );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'landingProxy': ControlRpcService._serializeLandingProxy(
          updated,
          showSecrets: flags.showSecrets,
        ),
      };
    }

    final ok = await chainProxyManager.updateLandingProxy(updated);
    if (!ok) {
      throw ControlRpcException(
        'UPDATE_FAILED',
        'Failed to update landing proxy "${updated.name}" (duplicate name or missing entry)',
      );
    }
    return {
      'landingProxy': ControlRpcService._serializeLandingProxy(
        updated,
        showSecrets: flags.showSecrets,
      ),
    };
  }

  Map<String, Object?> _serializeHealthReport(ProxyHealthReport report) => {
    'proxyId': report.proxyId,
    'proxyName': report.proxyName,
    'status': report.status.name,
    'diagnosticTips': report.diagnosticTips,
    'testedAt': report.testedAt.toUtc().toIso8601String(),
    'minDelayMs': ?report.minDelay,
    'avgDelayMs': ?report.avgDelay,
    'targets': [
      for (final t in report.targets)
        {
          'service': t.service.name,
          'isSuccess': t.isSuccess,
          'delayMs': ?t.delay,
          'error': ?t.error,
        },
    ],
  };

  Future<Map<String, Object?>> _handleChainLandingHealth(
    Map<String, Object?> params,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final target = ControlRpcService._optionalString(params, 'target');
    final includeDisabled = params['includeDisabled'] == true;

    final List<LandingProxy> targets;
    if (target != null && target.isNotEmpty) {
      targets = [_resolveLandingProxy(target)];
    } else {
      final all = chainProxyManager.config.landingProxies;
      targets = includeDisabled ? all : all.where((p) => p.enable).toList();
    }

    final reports = await Future.wait(
      targets.map(chainProxyManager.checkProxyHealth),
    );
    return {
      'checked': reports.length,
      'reports': [for (final r in reports) _serializeHealthReport(r)],
    };
  }

  Map<String, Object?> _serializeFallbackCandidate(ChainFallbackCandidate c) => {
    'nodeName': c.nodeName,
    'role': c.role.name,
    'enabled': c.enabled,
    'priority': c.priority,
    'health': c.health.name,
    'latencyMs': ?(c.nodeLatency?.latencyMs ?? c.latencyMs),
    'failureCount': c.failureCount,
    'successCount': c.successCount,
  };

  Future<Map<String, Object?>> _handleChainFallbackList() async {
    _requireController();
    await chainProxyManager.init();
    final pool = chainProxyManager.fallbackPool;
    return {
      'entry': [
        for (final c in pool.entryCandidates) _serializeFallbackCandidate(c),
      ],
      'relay': [
        for (final c in pool.relayCandidates) _serializeFallbackCandidate(c),
      ],
      'exit': [
        for (final c in pool.exitCandidates) _serializeFallbackCandidate(c),
      ],
    };
  }

  Future<Map<String, Object?>> _handleChainFallbackAdd(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final node = ControlRpcService._requireString(params, 'node');
    final role = _parseFallbackRole(
      ControlRpcService._requireString(params, 'role'),
    );
    if (flags.dryRun) {
      return {'dryRun': true, 'node': node, 'role': role.name};
    }
    await chainProxyManager.addFallbackCandidate(nodeName: node, role: role);
    return _handleChainFallbackList();
  }

  Future<Map<String, Object?>> _handleChainFallbackRemove(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final node = ControlRpcService._requireString(params, 'node');
    final role = _parseFallbackRole(
      ControlRpcService._requireString(params, 'role'),
    );
    if (flags.dryRun) {
      return {'dryRun': true, 'node': node, 'role': role.name};
    }
    await chainProxyManager.removeFallbackCandidate(nodeName: node, role: role);
    return _handleChainFallbackList();
  }

  Future<Map<String, Object?>> _handleChainFallbackSetEnabled(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final node = ControlRpcService._requireString(params, 'node');
    final role = _parseFallbackRole(
      ControlRpcService._requireString(params, 'role'),
    );
    final enabled = ControlRpcService._requireBool(params, 'enabled');
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'node': node,
        'role': role.name,
        'enabled': enabled,
      };
    }
    await chainProxyManager.setFallbackCandidateEnabled(
      nodeName: node,
      role: role,
      enabled: enabled,
    );
    return _handleChainFallbackList();
  }

  Future<Map<String, Object?>> _handleChainFallbackSetRole(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final node = ControlRpcService._requireString(params, 'node');
    final fromRole = _parseFallbackRole(
      ControlRpcService._requireString(params, 'fromRole'),
    );
    final toRole = _parseFallbackRole(
      ControlRpcService._requireString(params, 'toRole'),
    );
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'node': node,
        'fromRole': fromRole.name,
        'toRole': toRole.name,
      };
    }
    await chainProxyManager.setFallbackCandidateRole(
      nodeName: node,
      fromRole: fromRole,
      toRole: toRole,
    );
    return _handleChainFallbackList();
  }

  Future<Map<String, Object?>> _handleChainDiagnosticExport() async {
    _requireController();
    await chainProxyManager.init();
    final file = await chainProxyManager.exportChainDiagnosticReport();
    if (file == null || !await file.exists()) {
      throw const ControlRpcException(
        'EXPORT_FAILED',
        'Failed to export chain diagnostic report',
      );
    }
    final stat = await file.stat();
    return {
      'path': file.path,
      'bytes': stat.size,
    };
  }

  // ── WARP Tier 2 ──────────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleWarpScan(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await warpManager.init();
    final limit =
        (ControlRpcService._optionalInt(params, 'limit') ?? 10).clamp(1, 120);
    final applyBest = params['applyBest'] == true;
    final rawCandidates = params['candidates'];

    final List<String> candidates;
    if (rawCandidates is List && rawCandidates.isNotEmpty) {
      candidates = rawCandidates
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toList();
    } else {
      candidates = WarpCleanIpScanner.defaultCandidates();
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'candidateCount': candidates.length,
        'applyBest': applyBest,
      };
    }

    final results = await warpCleanIpScanner.scan(candidates);
    final reachable = results.where((r) => r.ok).toList();
    final best = reachable.isNotEmpty ? reachable.first : null;
    var applied = false;
    if (applyBest && best != null) {
      await warpManager.setCleanIp(best.ip);
      applied = true;
    }

    return {
      'tested': results.length,
      'reachable': reachable.length,
      'appliedBest': applied,
      if (best != null) 'best': {'ip': best.ip, 'latencyMs': best.latencyMs},
      'results': [
        for (final r in results.take(limit))
          {
            'ip': r.ip,
            'ok': r.ok,
            'latencyMs': ?r.latencyMs,
            'error': ?r.error,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _handleWarpNoise(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await warpManager.init();
    final current = warpManager.config;
    final count = params.containsKey('count')
        ? (ControlRpcService._optionalString(params, 'count') ?? '')
        : current.noiseCount;
    final mode = params.containsKey('mode')
        ? (ControlRpcService._optionalString(params, 'mode') ?? '')
        : current.noiseMode;
    final size = params.containsKey('size')
        ? (ControlRpcService._optionalString(params, 'size') ?? '')
        : current.noiseSize;
    final delay = params.containsKey('delay')
        ? (ControlRpcService._optionalString(params, 'delay') ?? '')
        : current.noiseDelay;

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'noise': {
          'count': count,
          'mode': mode,
          'size': size,
          'delay': delay,
        },
      };
    }

    await warpManager.setNoise(
      count: count,
      mode: mode,
      size: size,
      delay: delay,
    );
    final updated = warpManager.config;
    return {
      'noise': {
        'count': updated.noiseCount,
        'mode': updated.noiseMode,
        'size': updated.noiseSize,
        'delay': updated.noiseDelay,
      },
    };
  }

  Future<Map<String, Object?>> _handleWarpReset(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await warpManager.init();
    final regenKeysOnly = params['regenKeysOnly'] == true;
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'action': regenKeysOnly ? 'generateNewKeys' : 'resetConfig',
      };
    }
    if (regenKeysOnly) {
      await warpManager.generateNewKeys();
    } else {
      await warpManager.resetConfig();
    }
    return {
      'action': regenKeysOnly ? 'generateNewKeys' : 'resetConfig',
      'config': ControlRpcService._serializeWarpConfig(
        warpManager.config,
        showSecrets: flags.showSecrets,
      ),
    };
  }

  // ── Backup & WebDAV ──────────────────────────────────────────────────────

  RecoveryOption _parseRecoveryOption(String? raw) {
    if (raw == null || raw.isEmpty) return RecoveryOption.all;
    final norm = raw.trim().toLowerCase().replaceAll('-', '').replaceAll('_', '');
    return switch (norm) {
      'all' => RecoveryOption.all,
      'onlyprofiles' || 'profiles' => RecoveryOption.onlyProfiles,
      _ => throw ControlRpcException(
        'INVALID_VALUE',
        'Invalid recovery option "$raw". Allowed: all, onlyProfiles',
      ),
    };
  }

  bool _hasBackupCryptoHeader(List<int> bytes) {
    if (bytes.length < kBackupCryptoMagic.length) return false;
    final header = String.fromCharCodes(
      bytes.sublist(0, kBackupCryptoMagic.length),
    );
    return header == kBackupCryptoMagic;
  }

  Future<List<int>> _prepareRestoreBytes(
    List<int> rawBytes, {
    String? password,
  }) async {
    if (!_hasBackupCryptoHeader(rawBytes)) return rawBytes;
    if (password == null || password.isEmpty) {
      throw const ControlRpcException(
        'BACKUP_PASSWORD_REQUIRED',
        'Backup payload is AES-256-GCM encrypted (FLXENC01); provide --password to decrypt',
      );
    }
    try {
      return await BackupCrypto.decrypt(Uint8List.fromList(rawBytes), password);
    } catch (e) {
      throw ControlRpcException(
        'BACKUP_DECRYPT_FAILED',
        'Failed to decrypt backup payload (wrong password or corrupted archive): $e',
      );
    }
  }

  Future<Map<String, Object?>> _handleBackupExport(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final filePath = ControlRpcService._requireString(params, 'file');
    final password = ControlRpcService._optionalString(params, 'password');
    final encrypted = password != null && password.isNotEmpty;
    if (!encrypted && !flags.showSecrets && !flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Exporting an unencrypted backup containing plaintext subscriptions and credentials requires --password, --show-secrets, or --allow-unsafe',
        hint: 'Provide --password <secret> for an encrypted backup, or re-run with --show-secrets / --allow-unsafe.',
      );
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'file': filePath,
        'encrypted': encrypted,
      };
    }

    final payload = await controller.backupData(
      password: encrypted ? password : null,
      allowUnencryptedSensitiveContent: !encrypted,
    );
    if (payload.length > _maxBackupBytes) {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'Backup exceeds the 64 MiB restore limit.',
      );
    }

    final dest = File(filePath);
    await dest.parent.create(recursive: true);
    final temp = File('${dest.path}.${utils.uuidV4}.tmp');
    try {
      await temp.writeAsBytes(payload, flush: true);
      await temp.rename(dest.path);
    } catch (_) {
      if (await temp.exists()) await temp.delete();
      rethrow;
    }

    return {
      'file': dest.path,
      'bytes': payload.length,
      'encrypted': encrypted,
    };
  }

  Future<Map<String, Object?>> _handleBackupRestore(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Restoring a backup replaces local profiles/configuration and requires --allow-unsafe',
      );
    }
    final controller = _requireController();
    final filePath = ControlRpcService._requireString(params, 'file');
    final option = _parseRecoveryOption(
      ControlRpcService._optionalString(params, 'option'),
    );
    final password = ControlRpcService._optionalString(params, 'password');

    final file = File(filePath);
    if (!await file.exists()) {
      throw ControlRpcException(
        'FILE_NOT_FOUND',
        'Backup file does not exist: $filePath',
      );
    }
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size <= 0 ||
        stat.size > _maxBackupBytes) {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'Backup file must be a regular file between 1 byte and 64 MiB',
      );
    }

    if (flags.dryRun) {
      final head = await file.openRead(0, 8).fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      return {
        'dryRun': true,
        'file': filePath,
        'bytes': stat.size,
        'encrypted': _hasBackupCryptoHeader(head),
        'option': option.name,
      };
    }

    final rawBytes = await file.readAsBytes();
    final zipBytes = await _prepareRestoreBytes(rawBytes, password: password);
    await controller.recoveryData(zipBytes, option);

    return {
      'restored': true,
      'file': filePath,
      'option': option.name,
      'profilesCount': globalState.config.profiles.length,
    };
  }

  DAV _requireDav() {
    final dav = _requireController().ref.read(appDAVSettingProvider);
    if (dav == null || dav.uri.trim().isEmpty) {
      throw const ControlRpcException(
        'WEBDAV_NOT_CONFIGURED',
        'WebDAV is not configured yet',
        hint: 'Configure it with "fluxora-cli webdav set --uri ... --user ... --password ... --allow-unsafe".',
      );
    }
    return dav;
  }

  Map<String, Object?> _serializeDav(DAV dav, {required bool showSecrets}) => {
    'uri': redactUrl(dav.uri, showSecrets: showSecrets),
    'user': dav.user,
    'password': redactSecret(dav.password, showSecrets: showSecrets),
    'fileName': dav.fileName,
  };

  Future<Map<String, Object?>> _handleWebDavStatus(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final dav = controller.ref.read(appDAVSettingProvider);
    final ping = params['ping'] == true;
    if (dav == null || dav.uri.trim().isEmpty) {
      return {'configured': false};
    }
    bool? reachable;
    if (ping) {
      final client = DAVClient(dav);
      reachable = await client.pingCompleter.future;
    }
    return {
      'configured': true,
      ..._serializeDav(dav, showSecrets: flags.showSecrets),
      'reachable': ?reachable,
    };
  }

  Future<Map<String, Object?>> _handleWebDavSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Modifying WebDAV sync credentials requires --allow-unsafe',
      );
    }
    final controller = _requireController();
    final ref = controller.ref;
    final clear = params['clear'] == true;

    if (clear) {
      if (flags.dryRun) {
        return {'dryRun': true, 'configured': false};
      }
      ref.read(appDAVSettingProvider.notifier).value = null;
      debouncer.cancel(FunctionTag.savePreferences);
      await controller.savePreferences();
      return {'configured': false};
    }

    final existing = ref.read(appDAVSettingProvider);
    final uri =
        ControlRpcService._optionalString(params, 'uri') ?? existing?.uri ?? '';
    final user =
        ControlRpcService._optionalString(params, 'user') ??
        existing?.user ??
        '';
    final password =
        ControlRpcService._optionalString(params, 'password') ??
        existing?.password ??
        '';
    final fileName =
        ControlRpcService._optionalString(params, 'fileName') ??
        existing?.fileName ??
        defaultDavFileName;

    final parsedUri = Uri.tryParse(uri);
    if (parsedUri == null ||
        !{'http', 'https'}.contains(parsedUri.scheme.toLowerCase()) ||
        parsedUri.host.isEmpty) {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'WebDAV "uri" must be a valid http(s) URL',
      );
    }

    final next = DAV(
      uri: uri,
      user: user,
      password: password,
      fileName: fileName.isEmpty ? defaultDavFileName : fileName,
    );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'configured': true,
        ..._serializeDav(next, showSecrets: flags.showSecrets),
      };
    }

    bool? reachable;
    if (params['test'] == true) {
      final client = DAVClient(next);
      reachable = await client.pingCompleter.future;
      if (reachable != true) {
        throw const ControlRpcException(
          'WEBDAV_UNREACHABLE',
          'WebDAV connection test failed; existing configuration was not modified',
          hint: 'Verify --uri, --user, and --password, or omit --test to save without probing.',
        );
      }
    }

    ref.read(appDAVSettingProvider.notifier).value = next;
    debouncer.cancel(FunctionTag.savePreferences);
    await controller.savePreferences();

    return {
      'configured': true,
      ..._serializeDav(next, showSecrets: flags.showSecrets),
      'reachable': ?reachable,
    };
  }

  Future<Map<String, Object?>> _handleWebDavList() async {
    final dav = _requireDav();
    final client = DAVClient(dav);
    final entries = await client.getBackupEntries();
    return {
      'count': entries.length,
      'entries': [
        for (final e in entries)
          {
            'name': e.name,
            'kind': e.kind.name,
            'timestamp': ?e.timestamp?.toUtc().toIso8601String(),
            'sequence': e.sequence,
            'isEncrypted': e.isEncrypted,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _handleWebDavBackup(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final dav = _requireDav();
    final password = ControlRpcService._optionalString(params, 'password');
    final encrypted = password != null && password.isNotEmpty;

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'uri': redactUrl(dav.uri, showSecrets: flags.showSecrets),
        'encrypted': encrypted,
      };
    }

    final uploadBytes = await controller.backupData(
      password: encrypted ? password : null,
      allowUnencryptedSensitiveContent: !encrypted,
    );
    final client = DAVClient(dav);
    final ok = await client.backup(uploadBytes);
    if (!ok) {
      throw const ControlRpcException(
        'WEBDAV_BACKUP_FAILED',
        'Failed to upload backup to WebDAV server',
      );
    }
    return {
      'uploaded': true,
      'bytes': uploadBytes.length,
      'encrypted': encrypted,
    };
  }

  Future<Map<String, Object?>> _handleWebDavRestore(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Restoring from WebDAV replaces local profiles/configuration and requires --allow-unsafe',
      );
    }
    final controller = _requireController();
    final dav = _requireDav();
    final option = _parseRecoveryOption(
      ControlRpcService._optionalString(params, 'option'),
    );
    final password = ControlRpcService._optionalString(params, 'password');
    var targetName = ControlRpcService._optionalString(params, 'name');

    final client = DAVClient(dav);
    if (targetName == null || targetName.isEmpty) {
      final entries = await client.getBackupEntries();
      targetName = entries.isNotEmpty ? entries.first.name : dav.fileName;
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'name': targetName,
        'option': option.name,
        'isEncryptedName': BackupCrypto.isEncryptedName(targetName),
      };
    }

    final rawBytes = await client.recovery(targetName);
    final zipBytes = await _prepareRestoreBytes(rawBytes, password: password);
    await controller.recoveryData(zipBytes, option);

    return {
      'restored': true,
      'name': targetName,
      'option': option.name,
      'profilesCount': globalState.config.profiles.length,
    };
  }

  // ── System / Windows Tools ───────────────────────────────────────────────

  Future<Map<String, Object?>> _handleSystemHelper() async {
    _requireController();
    if (system.isWindows) {
      await globalState.ensureCoreSha();
      final status = await windows?.checkService();
      final helperPath = appPath.helperPath;
      final corePath = appPath.corePath;
      final protectedCore = appPath.protectedCorePath;
      return {
        'platform': 'windows',
        'identity': WindowsHelperIdentity.kind.name,
        'serviceName': appHelperService,
        'pipeName': WindowsHelperIdentity.pipeName,
        'status': status?.name ?? 'unknown',
        'isElevated': windows?.isElevated ?? false,
        'helperPath': helperPath,
        'helperExists': await File(helperPath).exists(),
        'corePath': corePath,
        'coreExists': await File(corePath).exists(),
        'protectedCorePath': ?protectedCore,
        'coreSha256': ?globalState.coreSHA256,
      };
    }

    final corePath = appPath.corePath;
    return {
      'platform': Platform.operatingSystem,
      'corePath': corePath,
      'coreExists': await File(corePath).exists(),
      'helperApplicable': false,
    };
  }

  Future<Map<String, Object?>> _handleSystemHelperAction(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    if (!system.isWindows) {
      throw const ControlRpcException(
        'UNSUPPORTED_PLATFORM',
        'Windows helper service actions are only available on Windows',
      );
    }
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Installing, starting, or stopping the Windows helper service requires --allow-unsafe',
        hint: 'Re-run with --allow-unsafe to manage the Windows helper service.',
      );
    }

    final action = ControlRpcService._requireString(
      params,
      'action',
    ).toLowerCase();
    if (action != 'install' &&
        action != 'register' &&
        action != 'start' &&
        action != 'stop') {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Unknown helper service action "$action"',
        hint: 'Use one of: install, register, start, stop.',
      );
    }

    final before = await windows?.checkService();
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'action': action,
        'serviceName': appHelperService,
        'currentStatus': before?.name ?? 'unknown',
      };
    }

    if (action == 'stop') {
      final outcome = await windows?.stopHelperService();
      final after = await windows?.checkService();
      return {
        'action': 'stop',
        'serviceName': appHelperService,
        'outcome': outcome?.name ?? 'unknown',
        'stopped': outcome == HelperStopOutcome.stopped,
        'status': after?.name ?? 'unknown',
      };
    }

    final ok = await windows?.registerService() ?? false;
    final after = await windows?.checkService();
    return {
      'action': action,
      'serviceName': appHelperService,
      'registered': ok,
      'status': after?.name ?? 'unknown',
    };
  }

  Future<Map<String, Object?>> _handleSystemLoopback(_RpcFlags flags) async {
    _requireController();
    if (!system.isWindows) {
      throw const ControlRpcException(
        'UNSUPPORTED_PLATFORM',
        'UWP loopback exemption manager is only available on Windows',
      );
    }
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Launching the elevated UWP loopback manager requires --allow-unsafe',
      );
    }

    final exePath = p.join(
      p.dirname(Platform.resolvedExecutable),
      'FluxoraLoopbackManager.exe',
    );
    if (!await File(exePath).exists()) {
      throw ControlRpcException(
        'FILE_NOT_FOUND',
        'FluxoraLoopbackManager.exe not found at $exePath',
      );
    }
    if (flags.dryRun) {
      return {'dryRun': true, 'executable': exePath};
    }

    final launched =
        windows?.runas('"$exePath"', '', showWindow: true) ?? false;
    return {
      'launched': launched,
      'executable': exePath,
    };
  }

  // ── Core GC & Health ─────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleCoreGc(
    Map<String, Object?> params,
  ) async {
    _requireController();
    if (!clashCore.hasLiveProcess) {
      throw const ControlRpcException(
        'CORE_NOT_RUNNING',
        'Mihomo core is not running',
      );
    }
    final forceFreeOSMemory = params.containsKey('forceFreeOSMemory')
        ? ControlRpcService._requireBool(params, 'forceFreeOSMemory')
        : false;
    await clashCore.requestGc(forceFreeOSMemory: forceFreeOSMemory);
    return {
      'gcRequested': true,
      'forceFreeOSMemory': forceFreeOSMemory,
    };
  }

  Future<Map<String, Object?>> _handleCoreHealth() async {
    _requireController();
    final result = await CoreHealthService.instance.check();
    return {
      'state': result.state.name,
      'isRunning': result.isRunning,
      'checkedAt': result.checkedAt.toUtc().toIso8601String(),
      if (result.latencyMs != null) 'latencyMs': result.latencyMs,
      if (result.error != null) 'error': result.error,
    };
  }

  // ── Profile Reorder / Share-Link Export / Age Keys ───────────────────────

  Future<Map<String, Object?>> _handleProfileReorder(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final rawOrder = params['order'];
    if (rawOrder is! List || rawOrder.isEmpty) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        '"order" must be a non-empty list of profile IDs or labels',
      );
    }
    final existing = ref.read(profilesProvider);
    final reordered = <Profile>[];
    final seenIds = <String>{};
    for (final entry in rawOrder) {
      final target = entry?.toString().trim() ?? '';
      if (target.isEmpty) {
        throw const ControlRpcException(
          'INVALID_PARAMS',
          '"order" cannot contain empty entries',
        );
      }
      final match = existing
          .where((pItem) => pItem.id == target || pItem.label == target)
          .firstOrNull;
      if (match == null) {
        throw ControlRpcException(
          'PROFILE_NOT_FOUND',
          'Profile "$target" not found',
        );
      }
      if (!seenIds.add(match.id)) {
        throw ControlRpcException(
          'INVALID_PARAMS',
          'Duplicate profile "${match.label ?? match.id}" in "order"',
        );
      }
      reordered.add(match);
    }
    for (final pItem in existing) {
      if (seenIds.add(pItem.id)) {
        reordered.add(pItem);
      }
    }

    final summary = [
      for (final pItem in reordered)
        {'id': pItem.id, 'label': pItem.label ?? pItem.id},
    ];
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'count': reordered.length,
        'order': summary,
      };
    }

    controller.setProfiles(reordered);
    debouncer.cancel(FunctionTag.savePreferences);
    await controller.savePreferences();
    return {
      'reordered': true,
      'count': reordered.length,
      'order': summary,
    };
  }

  Future<Map<String, Object?>> _handleProfileExport(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    if (!flags.showSecrets && !flags.allowUnsafe) {
      throw const ControlRpcException(
        'SECRETS_REDACTED',
        'Exporting node share links includes raw credentials and requires --show-secrets',
        hint: 'Re-run with --show-secrets to export share links.',
      );
    }
    final profile = _resolveTargetProfile(params);
    final query =
        ControlRpcService._optionalString(params, 'query')?.toLowerCase();
    final typeFilter =
        ControlRpcService._optionalString(params, 'type')?.toLowerCase();
    final exactName = ControlRpcService._optionalString(params, 'name');
    final outFile = ControlRpcService._optionalString(params, 'outFile');

    var proxies = await ManualProxyHelper.getProfileProxies(profile);
    if (exactName != null && exactName.isNotEmpty) {
      proxies = proxies
          .where((pItem) => (pItem['name']?.toString() ?? '') == exactName)
          .toList();
    }
    if (query != null && query.isNotEmpty) {
      proxies = proxies.where((pItem) {
        final name = (pItem['name']?.toString() ?? '').toLowerCase();
        final server = (pItem['server']?.toString() ?? '').toLowerCase();
        return name.contains(query) || server.contains(query);
      }).toList();
    }
    if (typeFilter != null && typeFilter.isNotEmpty) {
      proxies = proxies
          .where(
            (pItem) =>
                (pItem['type']?.toString() ?? '').toLowerCase() == typeFilter,
          )
          .toList();
    }

    final links = <String>[];
    final skipped = <String>[];
    for (final proxy in proxies) {
      final link = NodeShareLink.fromProxy(proxy);
      if (link != null && link.isNotEmpty) {
        links.add(link);
      } else {
        skipped.add(proxy['name']?.toString() ?? proxy['type']?.toString() ?? 'unknown');
      }
    }
    final content = links.join('\n');

    if (outFile != null && outFile.isNotEmpty) {
      if (!flags.allowUnsafe) {
        throw const ControlRpcException(
          'UNSAFE_OPERATION_DENIED',
          'Writing exported share links directly from the Fluxora process requires --allow-unsafe',
          hint: 'Pass --allow-unsafe or let fluxora-cli write --out locally.',
        );
      }
      final file = File(outFile);
      await file.parent.create(recursive: true);
      await file.writeAsString(content);
      return {
        'profileId': profile.id,
        'profileLabel': profile.label ?? profile.id,
        'exportedCount': links.length,
        'skippedCount': skipped.length,
        'outFile': file.path,
        'bytes': utf8.encode(content).length,
      };
    }

    return {
      'profileId': profile.id,
      'profileLabel': profile.label ?? profile.id,
      'exportedCount': links.length,
      'skippedCount': skipped.length,
      if (skipped.isNotEmpty) 'skipped': skipped,
      'links': links,
      'content': content,
    };
  }

  Future<Map<String, Object?>> _handleProfileAge(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    final action = ControlRpcService._requireString(
      params,
      'action',
    ).toLowerCase();
    if (action == 'keygen') {
      final keyPair = await clashCore.generateAgeKeyPair();
      final secretKey = keyPair['secret-key'] ?? keyPair['secretKey'] ?? '';
      final publicKey = keyPair['public-key'] ?? keyPair['publicKey'] ?? '';
      if (secretKey.isEmpty || publicKey.isEmpty) {
        throw const ControlRpcException(
          'AGE_KEYGEN_FAILED',
          'Core failed to generate an Age key pair',
        );
      }
      return {
        'action': 'keygen',
        'publicKey': publicKey,
        'secretKey': secretKey,
      };
    }
    if (action == 'pubkey') {
      final secretKey = ControlRpcService._requireString(params, 'secretKey');
      final res = await clashCore.convertAgeSecretKeyToPublicKey(secretKey);
      if (res.isError || (res.data ?? '').isEmpty) {
        throw ControlRpcException(
          'INVALID_VALUE',
          res.message.isNotEmpty
              ? res.message
              : 'Failed to derive Age public key from secret key',
        );
      }
      return {
        'action': 'pubkey',
        'publicKey': res.data!,
      };
    }
    throw ControlRpcException(
      'INVALID_VALUE',
      'Unknown profile.age action "$action"',
      hint: 'Use one of: keygen, pubkey.',
    );
  }

  // ── Aggregate Merge Report ───────────────────────────────────────────────

  Future<Map<String, Object?>> _handleAggregateReport() async {
    _requireController();
    final report = globalState.lastAggregateMergeReport;
    if (report == null) {
      return {
        'hasReport': false,
        'isEmpty': true,
        'groupRenames': const <Object>[],
        'droppedRules': const <String>[],
        'droppedGroupProxies': const <String>[],
        'skippedProviders': const <String>[],
      };
    }
    return {
      'hasReport': true,
      'isEmpty': report.isEmpty,
      'groupRenames': [
        for (final r in report.groupRenames)
          {'alias': r.alias, 'from': r.from, 'to': r.to},
      ],
      'droppedRules': report.droppedRules,
      'droppedGroupProxies': report.droppedGroupProxies,
      'skippedProviders': report.skippedProviders,
    };
  }

  // ── Fixed Route Retry ────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleFixedRetry(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await fixedProxyRoutes.load();
    final port = ControlRpcService._requireInt(params, 'port');
    final route = fixedProxyRoutes.routes
        .where((r) => r.port == port)
        .firstOrNull;
    if (route == null) {
      throw ControlRpcException(
        'FIXED_ROUTE_NOT_FOUND',
        'No fixed route configured on port $port',
      );
    }
    if (!route.enabled) {
      throw ControlRpcException(
        'INVALID_OPERATION',
        'Fixed route on port $port is disabled; enable it before retrying',
      );
    }
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'port': port,
        'route': ControlRpcService._serializeFixedRoute(route),
      };
    }
    await fixedProxyRoutes.retry(port);
    final updated = fixedProxyRoutes.routes
        .where((r) => r.port == port)
        .firstOrNull;
    return {
      'retried': true,
      'port': port,
      'route': ControlRpcService._serializeFixedRoute(updated ?? route),
    };
  }

  // ── Chain Landing Import / Prune / Residential Check / Support Package ───

  Future<Map<String, Object?>> _handleChainLandingImport(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final filePath = ControlRpcService._optionalString(params, 'file');
    final inlineText = params['text']?.toString();
    final dialerProxy = ControlRpcService._optionalString(
      params,
      'dialerProxy',
    );
    final hasFile = filePath != null && filePath.isNotEmpty;
    final hasText = inlineText != null && inlineText.trim().isNotEmpty;
    if (hasFile == hasText) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Specify exactly one of "file" or "text"',
      );
    }

    final String rawInput;
    if (hasFile) {
      final file = File(filePath);
      if (!await file.exists()) {
        throw ControlRpcException(
          'FILE_NOT_FOUND',
          'Landing proxy import file does not exist: $filePath',
        );
      }
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size > ControlRpcService._maxScriptImportBytes) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          'Import file must be a regular file under 2 MiB',
        );
      }
      rawInput = await file.readAsString();
    } else {
      if (utf8.encode(inlineText!).length >
          ControlRpcService._maxScriptImportBytes) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          'Import text exceeds 2 MiB limit',
        );
      }
      rawInput = inlineText;
    }

    final parsed = LandingProxyParser.parseText(
      rawInput,
      dialerProxy: dialerProxy,
    );
    if (parsed.isEmpty) {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'No valid landing proxy entries could be parsed from input',
      );
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'parsedCount': parsed.length,
        'landings': [
          for (final lp in parsed)
            ControlRpcService._serializeLandingProxy(
              lp,
              showSecrets: flags.showSecrets,
            ),
        ],
      };
    }

    final added = await chainProxyManager.addLandingProxies(parsed);
    return {
      'parsedCount': parsed.length,
      'added': added,
      'skippedDuplicates': parsed.length - added,
      'totalLandings': chainProxyManager.config.landingProxies.length,
    };
  }

  Future<Map<String, Object?>> _handleChainLandingPrune(
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final invalidIds = chainProxyManager.healthReports.entries
        .where((e) => e.value.status == HealthStatus.error)
        .map((e) => e.key)
        .toSet();
    final toRemove = chainProxyManager.config.landingProxies
        .where((lp) => invalidIds.contains(lp.id))
        .toList();

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'wouldRemove': toRemove.length,
        'targets': [
          for (final lp in toRemove) {'id': lp.id, 'name': lp.name},
        ],
      };
    }

    final removed = await chainProxyManager.clearInvalidProxies();
    return {
      'removed': removed,
      'remaining': chainProxyManager.config.landingProxies.length,
    };
  }

  Future<Map<String, Object?>> _handleChainLandingCheckResidential(
    Map<String, Object?> params,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final landing = _resolveLanding(
      ControlRpcService._requireString(params, 'target'),
    );
    final expectedIp = ControlRpcService._optionalString(params, 'expectedIp');
    final timeoutMs =
        (ControlRpcService._optionalInt(params, 'timeoutMs') ?? 10000).clamp(
          1000,
          60000,
        );
    final service = ResidentialIpCheckService(
      timeout: Duration(milliseconds: timeoutMs),
    );
    final result = await service.check(
      landing,
      expectedIp: (expectedIp == null || expectedIp.isEmpty)
          ? null
          : expectedIp,
    );
    return {
      'id': landing.id,
      'name': landing.name,
      'verdict': result.verdict.name,
      'isUsable': result.isUsable,
      'message': result.message,
      'looksHosted': result.looksHosted,
      if (result.exitIp != null) 'exitIp': result.exitIp,
      if (result.country != null) 'country': result.country,
      if (result.isp != null) 'isp': result.isp,
      if (result.latencyMs != null) 'latencyMs': result.latencyMs,
    };
  }

  Future<Map<String, Object?>> _handleChainSupportPackage(
    Map<String, Object?> params,
  ) async {
    _requireController();
    await chainProxyManager.init();
    List<ChainSupportSection>? sections;
    final rawSections = params['sections'];
    if (rawSections is List && rawSections.isNotEmpty) {
      sections = <ChainSupportSection>[];
      for (final item in rawSections) {
        final name = item?.toString().trim() ?? '';
        final parsed = ChainSupportSection.values
            .where((s) => s.name.toLowerCase() == name.toLowerCase())
            .firstOrNull;
        if (parsed == null) {
          throw ControlRpcException(
            'INVALID_VALUE',
            'Unknown support package section "$name"',
            hint:
                'Valid sections: ${ChainSupportSection.values.map((s) => s.name).join(', ')}.',
          );
        }
        if (!sections.contains(parsed)) {
          sections.add(parsed);
        }
      }
    }

    final service = ChainSupportPackageService();
    final pkg = await service.createPackage(
      chainProxyManager,
      sections: sections,
    );
    final zipFile = await service.exportPackage(pkg);
    final size = await zipFile.length();
    return {
      'id': pkg.id,
      'createdAt': pkg.createdAt.toUtc().toIso8601String(),
      'path': zipFile.path,
      'bytes': size,
      'sections': [for (final s in pkg.includedSections) s.name],
    };
  }

  // ── Script Get / Sync / Options ──────────────────────────────────────────

  Future<Map<String, Object?>> _handleScriptGet(
    Map<String, Object?> params,
  ) async {
    final controller = _requireController();
    final props = controller.ref.read(scriptStateProvider);
    final target = ControlRpcService._optionalString(params, 'target');
    final Script script;
    if (target == null || target.isEmpty) {
      final current = props.currentScript;
      if (current == null) {
        throw const ControlRpcException(
          'SCRIPT_NOT_FOUND',
          'No active script selected; specify "target" by ID or label',
        );
      }
      script = current;
    } else {
      script = _resolveScript(props, target);
    }
    final content = await script.readContent();
    final bytes = utf8.encode(content).length;
    if (bytes > ControlRpcService._maxScriptImportBytes) {
      throw const ControlRpcException(
        'PAYLOAD_TOO_LARGE',
        'Script content exceeds 2 MiB inline RPC limit',
      );
    }
    return {
      'id': script.id,
      'label': script.label,
      'isCurrent': script.id == props.realId,
      'compatible': script.compatible,
      'digest': script.digest,
      'bytes': bytes,
      'content': content,
    };
  }

  Future<Map<String, Object?>> _handleScriptSync(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Syncing or importing remote JavaScript override scripts requires --allow-unsafe',
        hint: 'Re-run with --allow-unsafe if you intentionally trust this remote script.',
      );
    }
    final controller = _requireController();
    final ref = controller.ref;
    final target = ControlRpcService._optionalString(params, 'target');
    final url = ControlRpcService._optionalString(params, 'url');
    final labelParam = ControlRpcService._optionalString(params, 'label');
    final use = params['use'] == true;

    final props = ref.read(scriptStateProvider);
    if ((target == null || target.isEmpty) && (url == null || url.isEmpty)) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Specify either "target" (existing remote script) or "url" (download new/updated script)',
      );
    }

    if (target != null && target.isNotEmpty && (url == null || url.isEmpty)) {
      final existing = _resolveScript(props, target);
      final scriptUrl = existing.url ?? '';
      if (scriptUrl.isEmpty) {
        throw ControlRpcException(
          'INVALID_OPERATION',
          'Script "${existing.label}" has no remote URL configured',
        );
      }
      if (flags.dryRun) {
        return {
          'dryRun': true,
          'mode': 'sync',
          'id': existing.id,
          'label': existing.label,
          'url': redactUrl(scriptUrl, showSecrets: flags.showSecrets),
        };
      }
      final res = await request.getTextResponseForUrl(scriptUrl);
      if (!JavaScriptRuntimeManager.looksLikeScript(res.data)) {
        throw const ControlRpcException(
          'INVALID_SCRIPT',
          'Downloaded content does not look like JavaScript (received HTML/empty body)',
        );
      }
      final bytes = utf8.encode(res.data).length;
      if (bytes > ControlRpcService._maxScriptImportBytes) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          'Downloaded script exceeds 2 MiB limit',
        );
      }
      final oldContent = await existing.readContent();
      if (oldContent.isNotEmpty && oldContent != res.data) {
        JavaScriptRuntimeManager.invalidateCachedOptions(oldContent);
      }
      final updated = await existing.writeContent(res.data);
      await _withoutNeedSetupListener(() async {
        ref.read(scriptStateProvider.notifier).setScript(updated);
        if (use && ref.read(scriptStateProvider).currentId != updated.id) {
          ref.read(scriptStateProvider.notifier).setId(updated.id);
        }
      });
      await controller.savePreferences();
      if ((use || ref.read(scriptStateProvider).currentId == updated.id) &&
          clashCore.hasLiveProcess &&
          ref.read(currentProfileProvider) != null) {
        await controller.applyProfile(silence: true);
      }
      return {
        'synced': true,
        'id': updated.id,
        'label': updated.label,
        'digest': updated.digest,
        'bytes': bytes,
        'isCurrent': ref.read(scriptStateProvider).currentId == updated.id,
      };
    }

    final parsedUrl = Uri.tryParse(url!);
    if (parsedUrl == null ||
        (parsedUrl.scheme != 'http' && parsedUrl.scheme != 'https') ||
        parsedUrl.host.isEmpty) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Invalid remote script URL "$url"',
      );
    }

    final existing = (target != null && target.isNotEmpty)
        ? _resolveScript(props, target)
        : (labelParam != null && labelParam.isNotEmpty
              ? props.scripts.where((s) => s.label == labelParam).firstOrNull
              : null);
    final resolvedLabel = (labelParam != null && labelParam.isNotEmpty)
        ? labelParam
        : existing?.label ??
              ref
                  .read(scriptStateProvider.notifier)
                  .getAvailableLabel(
                    parsedUrl.pathSegments.isNotEmpty &&
                            parsedUrl.pathSegments.last.trim().isNotEmpty
                        ? parsedUrl.pathSegments.last.trim()
                        : 'remote-script.js',
                  );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'mode': existing == null ? 'import' : 'update',
        'label': resolvedLabel,
        'url': redactUrl(url, showSecrets: flags.showSecrets),
        'use': use,
      };
    }

    final res = await request.getTextResponseForUrl(url);
    if (!JavaScriptRuntimeManager.looksLikeScript(res.data)) {
      throw const ControlRpcException(
        'INVALID_SCRIPT',
        'Downloaded content does not look like JavaScript (received HTML/empty body)',
      );
    }
    final bytes = utf8.encode(res.data).length;
    if (bytes > ControlRpcService._maxScriptImportBytes) {
      throw const ControlRpcException(
        'INVALID_VALUE',
        'Downloaded script exceeds 2 MiB limit',
      );
    }
    if (existing != null) {
      final oldContent = await existing.readContent();
      if (oldContent.isNotEmpty && oldContent != res.data) {
        JavaScriptRuntimeManager.invalidateCachedOptions(oldContent);
      }
    }
    final base = (existing ?? Script.create(label: resolvedLabel, url: url))
        .copyWith(label: resolvedLabel, url: url);
    final stored = await base.writeContent(res.data);
    await _withoutNeedSetupListener(() async {
      ref.read(scriptStateProvider.notifier).setScript(stored);
      if (use && ref.read(scriptStateProvider).currentId != stored.id) {
        ref.read(scriptStateProvider.notifier).setId(stored.id);
      }
    });
    await controller.savePreferences();
    if ((use || ref.read(scriptStateProvider).currentId == stored.id) &&
        clashCore.hasLiveProcess &&
        ref.read(currentProfileProvider) != null) {
      await controller.applyProfile(silence: true);
    }
    return {
      'synced': true,
      'id': stored.id,
      'label': stored.label,
      'digest': stored.digest,
      'bytes': bytes,
      'isCurrent': ref.read(scriptStateProvider).currentId == stored.id,
    };
  }

  Future<Map<String, Object?>> _handleScriptOptions(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final props = ref.read(scriptStateProvider);
    final target = ControlRpcService._optionalString(params, 'target');
    final Script script;
    if (target == null || target.isEmpty) {
      final current = props.currentScript;
      if (current == null) {
        throw const ControlRpcException(
          'SCRIPT_NOT_FOUND',
          'No active script selected; specify "target" by ID or label',
        );
      }
      script = current;
    } else {
      script = _resolveScript(props, target);
    }

    final hasSet = params.containsKey('set') && params['set'] != null;
    final clear = params['clear'] == true;
    final replace = params['replace'] == true;

    final content = await script.readContent();
    final extracted = content.isEmpty
        ? const <String, dynamic>{}
        : await JavaScriptRuntimeManager.extractScriptOptions(content);

    if (!hasSet && !clear) {
      return {
        'id': script.id,
        'label': script.label,
        'extracted': extracted,
        'customOptions': script.customOptions ?? const <String, bool>{},
      };
    }

    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Modifying script custom options requires --allow-unsafe',
      );
    }

    final nextOptions = (clear || replace)
        ? <String, bool>{}
        : Map<String, bool>.from(script.customOptions ?? const {});
    if (hasSet) {
      final rawSet = params['set'];
      if (rawSet is! Map) {
        throw const ControlRpcException(
          'INVALID_PARAMS',
          '"set" must be a JSON object mapping option keys to booleans',
        );
      }
      for (final entry in rawSet.entries) {
        final key = entry.key.toString().trim();
        if (key.isEmpty) continue;
        final val = entry.value;
        if (val is bool) {
          nextOptions[key] = val;
        } else if (val is String) {
          final lower = val.trim().toLowerCase();
          if (lower == 'true' || lower == '1' || lower == 'on') {
            nextOptions[key] = true;
          } else if (lower == 'false' || lower == '0' || lower == 'off') {
            nextOptions[key] = false;
          } else {
            throw ControlRpcException(
              'INVALID_VALUE',
              'Script option "$key" expects a boolean, got "$val"',
            );
          }
        } else {
          throw ControlRpcException(
            'INVALID_VALUE',
            'Script option "$key" expects a boolean',
          );
        }
      }
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'id': script.id,
        'label': script.label,
        'customOptions': nextOptions,
      };
    }

    final updated = script.copyWith(
      customOptions: nextOptions.isEmpty ? null : nextOptions,
    );
    await _withoutNeedSetupListener(() async {
      ref.read(scriptStateProvider.notifier).setScript(updated);
    });
    await controller.savePreferences();
    if (props.currentId == updated.id &&
        clashCore.hasLiveProcess &&
        ref.read(currentProfileProvider) != null) {
      await controller.applyProfile(silence: true);
    }
    return {
      'id': updated.id,
      'label': updated.label,
      'extracted': extracted,
      'customOptions': updated.customOptions ?? const <String, bool>{},
    };
  }

  // ── App Local IP & Update Check ──────────────────────────────────────────

  Future<Map<String, Object?>> _handleAppLocalIp(
    Map<String, Object?> params,
  ) async {
    final controller = _requireController();
    final refresh = params.containsKey('refresh')
        ? ControlRpcService._requireBool(params, 'refresh')
        : true;
    if (refresh) {
      await controller.updateLocalIp();
    }
    final ip = globalState.appState.localIp ?? '';
    return {
      'localIp': ip,
      'refreshed': refresh,
    };
  }

  Future<Map<String, Object?>> _handleAppCheckUpdate(
    Map<String, Object?> params,
  ) async {
    _requireController();
    final includePrerelease = params.containsKey('prerelease')
        ? ControlRpcService._requireBool(params, 'prerelease')
        : false;
    final currentVersion = globalState.packageInfo.version;
    final update = await request.checkForUpdate(
      includePrerelease: includePrerelease,
    );
    return {
      'currentVersion': currentVersion,
      'includePrerelease': includePrerelease,
      'hasUpdate': update != null,
      if (update != null) 'latestTag': update['tag_name'],
      if (update != null) 'releaseUrl': update['html_url'],
      if (update != null) 'releaseNotes': update['body'],
    };
  }
}
