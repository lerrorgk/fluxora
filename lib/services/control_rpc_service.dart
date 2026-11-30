import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:fluxora/clash/clash.dart';
import 'package:fluxora/common/common.dart';
import 'package:fluxora/common/dav_client.dart';
import 'package:fluxora/common/external_control.dart';
import 'package:fluxora/common/node_overrides.dart';
import 'package:fluxora/controller.dart';
import 'package:fluxora/enum/enum.dart';
import 'package:fluxora/manager/chain_proxy_manager.dart';
import 'package:fluxora/manager/clash_manager.dart';
import 'package:fluxora/manager/fixed_proxy_routes.dart';
import 'package:fluxora/manager/profile_chain_manager.dart';
import 'package:fluxora/manager/warp_clean_ip_scanner.dart';
import 'package:fluxora/manager/warp_manager.dart';
import 'package:fluxora/models/chain_support_package.dart';
import 'package:fluxora/models/fixed_proxy_route.dart';
import 'package:fluxora/models/models.dart';
import 'package:fluxora/models/node_share_link.dart';
import 'package:fluxora/models/warp_config.dart';
import 'package:fluxora/providers/providers.dart';
import 'package:fluxora/services/chain_probe_service.dart';
import 'package:fluxora/services/chain_support_package_service.dart';
import 'package:fluxora/services/control_setting_registry.dart';
import 'package:fluxora/services/core_health_service.dart';
import 'package:fluxora/services/fixed_route_probe.dart';
import 'package:fluxora/services/ip_reputation_service.dart';
import 'package:fluxora/services/public_ip_service.dart';
import 'package:fluxora/services/residential_ip_check_service.dart';
import 'package:fluxora/services/system_proxy_readback.dart';
import 'package:fluxora/services/tun_readback.dart';
import 'package:fluxora/state.dart';
import 'package:path/path.dart' as p;
import 'package:synchronized/synchronized.dart';
import 'package:yaml/yaml.dart';

part 'control_rpc_extended.dart';

class _RpcFlags {
  const _RpcFlags({
    required this.dryRun,
    required this.showSecrets,
    required this.allowUnsafe,
  });

  final bool dryRun;
  final bool showSecrets;
  final bool allowUnsafe;

  factory _RpcFlags.fromRequest(Map<String, Object?> request) {
    final raw = request['flags'];
    if (raw is! Map) {
      return const _RpcFlags(
        dryRun: false,
        showSecrets: false,
        allowUnsafe: false,
      );
    }
    return _RpcFlags(
      dryRun: raw['dryRun'] == true,
      showSecrets: raw['showSecrets'] == true,
      allowUnsafe: raw['allowUnsafe'] == true,
    );
  }
}

/// Dispatches structured local-control RPC requests inside the running desktop
/// Fluxora instance, routing all state changes through [AppController],
/// Riverpod providers, and feature managers so UI, core, and persistence stay
/// in sync.
class ControlRpcService {
  ControlRpcService._();

  static final ControlRpcService instance = ControlRpcService._();

  static const int _maxProfileImportBytes = 16 * 1024 * 1024;
  static const int _maxScriptImportBytes = 2 * 1024 * 1024;

  final Lock _mutationLock = Lock();

  Future<Map<String, Object?>> handleRequest(
    Map<String, Object?> request,
  ) async {
    final id = request['id'];
    final method = request['method']?.toString().trim() ?? '';
    if (method.isEmpty) {
      return _error(
        id,
        const ControlRpcException(
          'INVALID_REQUEST',
          'Missing required "method" field',
        ),
      );
    }

    final rawParams = request['params'];
    final Map<String, Object?> params;
    if (rawParams == null) {
      params = const <String, Object?>{};
    } else if (rawParams is Map) {
      params = Map<String, Object?>.from(rawParams);
    } else {
      return _error(
        id,
        const ControlRpcException(
          'INVALID_PARAMS',
          '"params" must be a JSON object',
        ),
      );
    }

    final flags = _RpcFlags.fromRequest(request);

    try {
      final data = await _dispatch(method, params, flags);
      return {
        'v': ExternalControl.rpcProtocolVersion,
        'id': ?id,
        'ok': true,
        'data': data,
      };
    } on ControlRpcException catch (e) {
      return _error(id, e);
    } on FormatException catch (e) {
      return _error(
        id,
        ControlRpcException('INVALID_PARAMS', e.message),
      );
    } on Object catch (e) {
      return _error(
        id,
        ControlRpcException('RUNTIME_ERROR', e.formatError),
      );
    }
  }

  Map<String, Object?> _error(Object? id, ControlRpcException e) => {
    'v': ExternalControl.rpcProtocolVersion,
    'id': ?id,
    'ok': false,
    'error': e.toErrorJson(),
  };

  static const String _forceLoopbackSettingKey = 'clash.forceLoopbackController';

  Future<T> _withoutNeedSetupListener<T>(Future<T> Function() action) async {
    ClashManager.suppressNeedSetupListener = true;
    try {
      return await action();
    } finally {
      ClashManager.suppressNeedSetupListener = false;
    }
  }

  bool _shouldReloadForProfile(
    String profileId, {
    bool wasInAggregate = false,
  }) {
    final config = globalState.config;
    if (config.currentProfileId == profileId) return true;
    if (fixedProxyRoutes.usesSource(profileId)) return true;
    if (wasInAggregate) return true;
    final profile = config.profiles.getProfile(profileId);
    if (profile != null && profile.joinAggregate) return true;
    final activeAgg = config.currentAggregate;
    if (activeAgg != null && activeAgg.memberIds.contains(profileId)) {
      return true;
    }
    return false;
  }

  AppController _requireController() {
    if (!globalState.hasAppController) {
      throw const ControlRpcException(
        'APP_NOT_READY',
        'Fluxora UI controller is not initialized yet',
        hint: 'Wait a moment for Fluxora to finish starting and retry.',
      );
    }
    return globalState.appController;
  }

  Future<Object?> _dispatch(
    String method,
    Map<String, Object?> params,
    _RpcFlags flags,
  ) {
    if (flags.dryRun) {
      switch (method) {
        case 'core.gc':
        case 'dns.flush':
        case 'fakeip.flush':
        case 'requests.clear':
        case 'traffic.reset':
        case 'logs.clear':
        case 'app.show':
        case 'app.restart':
        case 'app.exit':
        case 'chain.diagnostic.export':
        case 'chain.supportPackage':
        case 'chain.probe':
        case 'chain.landing.health':
        case 'chain.landing.checkResidential':
        case 'fixed.probe':
        case 'warp.probe':
          return Future.value({'dryRun': true, 'action': method});
        case 'script.get':
          if ((_optionalString(params, 'outFile') ?? '').isNotEmpty) {
            return Future.value({'dryRun': true, 'action': method});
          }
      }
    }
    switch (method) {
      // Introspection & status
      case 'schema':
        return _handleSchema(flags);
      case 'status':
        return _handleStatus(flags);

      // Core lifecycle
      case 'core.start':
        return _mutationLock.synchronized(() => _handleCoreStart(flags));
      case 'core.stop':
        return _mutationLock.synchronized(() => _handleCoreStop(flags));
      case 'core.restart':
        return _mutationLock.synchronized(() => _handleCoreRestart(flags));
      case 'core.gc':
        return _handleCoreGc(params);
      case 'core.health':
        return _handleCoreHealth();

      // Mode / System proxy / TUN
      case 'mode.get':
        return _handleModeGet();
      case 'mode.set':
        return _mutationLock.synchronized(() => _handleModeSet(params, flags));
      case 'sysproxy.get':
        return _handleSysProxyGet();
      case 'sysproxy.set':
        return _mutationLock.synchronized(
          () => _handleSysProxySet(params, flags),
        );
      case 'tun.get':
        return _handleTunGet();
      case 'tun.set':
        return _mutationLock.synchronized(() => _handleTunSet(params, flags));

      // DNS / Connections
      case 'dns.flush':
        return _handleDnsFlush();
      case 'fakeip.flush':
        return _handleFakeIpFlush();
      case 'connections.list':
        return _handleConnectionsList(params);
      case 'connections.close':
        return _handleConnectionsClose(params, flags);

      // Proxies
      case 'proxy.groups':
        return _handleProxyGroups(params);
      case 'proxy.list':
        return _handleProxyList(params);
      case 'proxy.select':
        return _mutationLock.synchronized(
          () => _handleProxySelect(params, flags),
        );
      case 'proxy.delay':
        return _handleProxyDelay(params);

      // Settings
      case 'setting.list':
        return _handleSettingList(flags);
      case 'setting.get':
        return _handleSettingGet(params, flags);
      case 'setting.set':
        return _mutationLock.synchronized(
          () => _handleSettingSet(params, flags),
        );

      // Profiles
      case 'profile.list':
        return _handleProfileList(flags);
      case 'profile.current':
        return _handleProfileCurrent(flags);
      case 'profile.use':
        return _mutationLock.synchronized(
          () => _handleProfileUse(params, flags),
        );
      case 'profile.update':
        return _mutationLock.synchronized(
          () => _handleProfileUpdate(params, flags),
        );
      case 'profile.add':
        return _mutationLock.synchronized(
          () => _handleProfileAdd(params, flags),
        );
      case 'profile.delete':
        return _mutationLock.synchronized(
          () => _handleProfileDelete(params, flags),
        );
      case 'profile.edit':
        return _mutationLock.synchronized(
          () => _handleProfileEdit(params, flags),
        );
      case 'profile.reorder':
        return _mutationLock.synchronized(
          () => _handleProfileReorder(params, flags),
        );
      case 'profile.export':
        return _handleProfileExport(params, flags);
      case 'profile.age':
        return _handleProfileAge(params, flags);
      case 'profile.yaml.get':
        return _handleProfileYamlGet(params, flags);
      case 'profile.yaml.set':
        return _mutationLock.synchronized(
          () => _handleProfileYamlSet(params, flags),
        );
      case 'profile.nodes.list':
        return _handleProfileNodesList(params, flags);
      case 'profile.nodes.add':
        return _mutationLock.synchronized(
          () => _handleProfileNodesAdd(params, flags),
        );
      case 'profile.nodes.remove':
        return _mutationLock.synchronized(
          () => _handleProfileNodesRemove(params, flags),
        );
      case 'profile.nodes.override':
        return _mutationLock.synchronized(
          () => _handleProfileNodesOverride(params, flags),
        );
      case 'profile.chain.get':
        return _handleProfileChainGet(params);
      case 'profile.chain.set':
        return _mutationLock.synchronized(
          () => _handleProfileChainSet(params, flags),
        );

      // Multi-subscription aggregate
      case 'aggregate.status':
        return _handleAggregateStatus();
      case 'aggregate.report':
        return _handleAggregateReport();
      case 'aggregate.create':
        return _mutationLock.synchronized(
          () => _handleAggregateCreate(params, flags),
        );
      case 'aggregate.update':
        return _mutationLock.synchronized(
          () => _handleAggregateUpdate(params, flags),
        );
      case 'aggregate.use':
        return _mutationLock.synchronized(
          () => _handleAggregateUse(params, flags),
        );
      case 'aggregate.delete':
        return _mutationLock.synchronized(
          () => _handleAggregateDelete(params, flags),
        );

      // External providers & Geo databases
      case 'provider.list':
        return _handleProviderList(params);
      case 'provider.update':
        return _mutationLock.synchronized(
          () => _handleProviderUpdate(params, flags),
        );
      case 'provider.sideload':
        return _mutationLock.synchronized(
          () => _handleProviderSideload(params, flags),
        );
      case 'geo.list':
        return _handleGeoList();
      case 'geo.update':
        return _mutationLock.synchronized(
          () => _handleGeoUpdate(params, flags),
        );

      // Tunnels
      case 'tunnel.list':
        return _handleTunnelList();
      case 'tunnel.add':
        return _mutationLock.synchronized(
          () => _handleTunnelAdd(params, flags),
        );
      case 'tunnel.remove':
        return _mutationLock.synchronized(
          () => _handleTunnelRemove(params, flags),
        );

      // Observability & diagnostics
      case 'requests.list':
        return _handleRequestsList(params);
      case 'requests.clear':
        return _handleRequestsClear();
      case 'traffic.get':
        return _handleTrafficGet();
      case 'traffic.reset':
        return _handleTrafficReset();
      case 'diag.speedtest':
        return _handleDiagSpeedtest(params);
      case 'diag.ip':
        return _handleDiagIp(params);
      case 'diag.unlock':
        return _handleDiagUnlock(params);

      // Override rules
      case 'rule.list':
        return _handleRuleList(params);
      case 'rule.setEnabled':
        return _mutationLock.synchronized(
          () => _handleRuleSetEnabled(params, flags),
        );
      case 'rule.add':
        return _mutationLock.synchronized(() => _handleRuleAdd(params, flags));
      case 'rule.remove':
        return _mutationLock.synchronized(
          () => _handleRuleRemove(params, flags),
        );
      case 'rule.replace':
        return _mutationLock.synchronized(
          () => _handleRuleReplace(params, flags),
        );

      // Fixed proxy routes
      case 'fixed.list':
        return _handleFixedList();
      case 'fixed.catalog':
        return _handleFixedCatalog(params);
      case 'fixed.set':
        return _mutationLock.synchronized(() => _handleFixedSet(params, flags));
      case 'fixed.enable':
        return _mutationLock.synchronized(
          () => _handleFixedSetEnabled(params, enabled: true, flags: flags),
        );
      case 'fixed.disable':
        return _mutationLock.synchronized(
          () => _handleFixedSetEnabled(params, enabled: false, flags: flags),
        );
      case 'fixed.remove':
        return _mutationLock.synchronized(
          () => _handleFixedRemove(params, flags),
        );
      case 'fixed.retry':
        return _mutationLock.synchronized(
          () => _handleFixedRetry(params, flags),
        );
      case 'fixed.probe':
        return _handleFixedProbe(params);

      // Chain proxy
      case 'chain.status':
        return _handleChainStatus(flags);
      case 'chain.set':
        return _mutationLock.synchronized(() => _handleChainSet(params, flags));
      case 'chain.landing.list':
        return _handleChainLandingList(flags);
      case 'chain.landing.add':
        return _mutationLock.synchronized(
          () => _handleChainLandingAdd(params, flags),
        );
      case 'chain.landing.import':
        return _mutationLock.synchronized(
          () => _handleChainLandingImport(params, flags),
        );
      case 'chain.landing.remove':
        return _mutationLock.synchronized(
          () => _handleChainLandingRemove(params, flags),
        );
      case 'chain.landing.prune':
        return _mutationLock.synchronized(
          () => _handleChainLandingPrune(flags),
        );
      case 'chain.landing.setEnabled':
        return _mutationLock.synchronized(
          () => _handleChainLandingSetEnabled(params, flags),
        );
      case 'chain.landing.edit':
        return _mutationLock.synchronized(
          () => _handleChainLandingEdit(params, flags),
        );
      case 'chain.landing.health':
        return _handleChainLandingHealth(params);
      case 'chain.landing.checkResidential':
        return _handleChainLandingCheckResidential(params);
      case 'chain.fallback.list':
        return _handleChainFallbackList();
      case 'chain.fallback.add':
        return _mutationLock.synchronized(
          () => _handleChainFallbackAdd(params, flags),
        );
      case 'chain.fallback.remove':
        return _mutationLock.synchronized(
          () => _handleChainFallbackRemove(params, flags),
        );
      case 'chain.fallback.setEnabled':
        return _mutationLock.synchronized(
          () => _handleChainFallbackSetEnabled(params, flags),
        );
      case 'chain.fallback.setRole':
        return _mutationLock.synchronized(
          () => _handleChainFallbackSetRole(params, flags),
        );
      case 'chain.diagnostic.export':
        return _handleChainDiagnosticExport();
      case 'chain.supportPackage':
        return _handleChainSupportPackage(params);
      case 'chain.probe':
        return _handleChainProbe();

      // WARP
      case 'warp.status':
        return _handleWarpStatus(flags);
      case 'warp.set':
        return _mutationLock.synchronized(() => _handleWarpSet(params, flags));
      case 'warp.probe':
        return _handleWarpProbe();
      case 'warp.register':
        return _mutationLock.synchronized(
          () => _handleWarpRegister(params, flags),
        );
      case 'warp.scan':
        return params['applyBest'] == true
            ? _mutationLock.synchronized(() => _handleWarpScan(params, flags))
            : _handleWarpScan(params, flags);
      case 'warp.noise':
        return _mutationLock.synchronized(
          () => _handleWarpNoise(params, flags),
        );
      case 'warp.reset':
        return _mutationLock.synchronized(
          () => _handleWarpReset(params, flags),
        );

      // Backup & WebDAV
      case 'backup.export':
        return _mutationLock.synchronized(
          () => _handleBackupExport(params, flags),
        );
      case 'backup.restore':
        return _mutationLock.synchronized(
          () => _handleBackupRestore(params, flags),
        );
      case 'webdav.status':
        return _handleWebDavStatus(params, flags);
      case 'webdav.set':
        return _mutationLock.synchronized(
          () => _handleWebDavSet(params, flags),
        );
      case 'webdav.list':
        return _handleWebDavList();
      case 'webdav.backup':
        return _mutationLock.synchronized(
          () => _handleWebDavBackup(params, flags),
        );
      case 'webdav.restore':
        return _mutationLock.synchronized(
          () => _handleWebDavRestore(params, flags),
        );

      // System / Windows tools
      case 'system.helper':
        return _handleSystemHelper();
      case 'system.helper.action':
        return _mutationLock.synchronized(
          () => _handleSystemHelperAction(params, flags),
        );
      case 'system.loopback':
        return _handleSystemLoopback(flags);

      // Scripts
      case 'script.list':
        return _handleScriptList(flags);
      case 'script.get':
        return _handleScriptGet(params);
      case 'script.use':
        return _mutationLock.synchronized(
          () => _handleScriptUse(params, flags),
        );
      case 'script.set':
        return _mutationLock.synchronized(
          () => _handleScriptSet(params, flags),
        );
      case 'script.sync':
        return _mutationLock.synchronized(
          () => _handleScriptSync(params, flags),
        );
      case 'script.options':
        return _mutationLock.synchronized(
          () => _handleScriptOptions(params, flags),
        );
      case 'script.delete':
        return _mutationLock.synchronized(
          () => _handleScriptDelete(params, flags),
        );

      // Logs
      case 'logs.list':
        return _handleLogsList(params);
      case 'logs.clear':
        return _handleLogsClear();

      // App lifecycle & diagnostics
      case 'app.show':
        return _handleAppShow();
      case 'app.restart':
        return _handleAppRestart();
      case 'app.exit':
        return _handleAppExit();
      case 'app.localIp':
        return _handleAppLocalIp(params);
      case 'app.checkUpdate':
        return _handleAppCheckUpdate(params);

      default:
        throw ControlRpcException(
          'UNKNOWN_METHOD',
          'Unknown RPC method: "$method"',
          hint: 'Run "fluxora-cli schema" to list all supported methods.',
        );
    }
  }

  // ── Introspection & Status ───────────────────────────────────────────────

  Future<bool> _readForceLoopbackController() async {
    final prefs = await preferences.sharedPreferencesCompleter.future;
    return prefs?.getBool('force_loopback_controller') ?? true;
  }

  Map<String, Object?> _forceLoopbackSchemaJson(bool value) => {
    'key': _forceLoopbackSettingKey,
    'type': 'bool',
    'description': 'Keep loopback Mihomo controller open even when clash.externalController=close (disabling requires --allow-unsafe)',
    'effect': SettingApplyEffect.applyProfile.name,
    'secret': false,
    'unsafe': true,
    'value': value,
  };

  Future<Map<String, Object?>> _handleSchema(_RpcFlags flags) async {
    final config = globalState.hasConfig ? globalState.config : null;
    final forceLoopback = await _readForceLoopbackController();
    return {
      'protocolVersion': ExternalControl.rpcProtocolVersion,
      'appVersion': globalState.hasAppController
          ? globalState.packageInfo.version
          : AppIdentity.appVersion,
      'identity': WindowsHelperIdentity.kind.name,
      'flags': {
        'dryRun': 'Validate and preview changes without applying them',
        'showSecrets': 'Reveal redacted secrets, credentials, keys, and URL queries',
        'allowUnsafe': 'Explicitly allow high-risk operations (allowLan=true, externalController=open, secrets/auth writes, JS scripts, raw YAML, backup restore, WebDAV set, Windows service/network-fix)',
      },
      'methods': const [
        'schema',
        'status',
        'core.start',
        'core.stop',
        'core.restart',
        'core.gc',
        'core.health',
        'mode.get',
        'mode.set',
        'sysproxy.get',
        'sysproxy.set',
        'tun.get',
        'tun.set',
        'dns.flush',
        'fakeip.flush',
        'connections.list',
        'connections.close',
        'proxy.groups',
        'proxy.list',
        'proxy.select',
        'proxy.delay',
        'setting.list',
        'setting.get',
        'setting.set',
        'profile.list',
        'profile.current',
        'profile.use',
        'profile.update',
        'profile.add',
        'profile.delete',
        'profile.edit',
        'profile.reorder',
        'profile.export',
        'profile.age',
        'profile.yaml.get',
        'profile.yaml.set',
        'profile.nodes.list',
        'profile.nodes.add',
        'profile.nodes.remove',
        'profile.nodes.override',
        'profile.chain.get',
        'profile.chain.set',
        'aggregate.status',
        'aggregate.report',
        'aggregate.create',
        'aggregate.update',
        'aggregate.use',
        'aggregate.delete',
        'provider.list',
        'provider.update',
        'provider.sideload',
        'geo.list',
        'geo.update',
        'tunnel.list',
        'tunnel.add',
        'tunnel.remove',
        'requests.list',
        'requests.clear',
        'traffic.get',
        'traffic.reset',
        'diag.speedtest',
        'diag.ip',
        'diag.unlock',
        'rule.list',
        'rule.setEnabled',
        'rule.add',
        'rule.remove',
        'rule.replace',
        'fixed.list',
        'fixed.catalog',
        'fixed.set',
        'fixed.enable',
        'fixed.disable',
        'fixed.remove',
        'fixed.retry',
        'fixed.probe',
        'chain.status',
        'chain.set',
        'chain.landing.list',
        'chain.landing.add',
        'chain.landing.import',
        'chain.landing.edit',
        'chain.landing.remove',
        'chain.landing.prune',
        'chain.landing.setEnabled',
        'chain.landing.health',
        'chain.landing.checkResidential',
        'chain.fallback.list',
        'chain.fallback.add',
        'chain.fallback.remove',
        'chain.fallback.setEnabled',
        'chain.fallback.setRole',
        'chain.diagnostic.export',
        'chain.supportPackage',
        'chain.probe',
        'warp.status',
        'warp.set',
        'warp.probe',
        'warp.register',
        'warp.scan',
        'warp.noise',
        'warp.reset',
        'backup.export',
        'backup.restore',
        'webdav.status',
        'webdav.set',
        'webdav.list',
        'webdav.backup',
        'webdav.restore',
        'system.helper',
        'system.helper.action',
        'system.loopback',
        'script.list',
        'script.get',
        'script.use',
        'script.set',
        'script.sync',
        'script.options',
        'script.delete',
        'logs.list',
        'logs.clear',
        'app.show',
        'app.restart',
        'app.exit',
        'app.localIp',
        'app.checkUpdate',
      ],
      'settings': [
        ...ControlSettingRegistry.instance.describeAll(
          config,
          showSecrets: flags.showSecrets,
        ),
        _forceLoopbackSchemaJson(forceLoopback),
      ],
    };
  }

  Future<Map<String, Object?>> _handleStatus(_RpcFlags flags) async {
    final controller = _requireController();
    final ref = controller.ref;
    final config = globalState.config;
    final patch = ref.read(patchClashConfigProvider);
    final network = ref.read(networkSettingProvider);
    final currentProfile = ref.read(currentProfileProvider);
    final groups = ref.read(groupsProvider);

    final sysProxyReadback = await SystemProxyReadbackService.instance.read();
    final tunReadback = await TunReadbackService.instance.read();
    await fixedProxyRoutes.load();
    await chainProxyManager.init();
    await warpManager.init();

    final configuredMixed = patch.mixedPort;
    final effectiveMixed = controller.effectiveMixedPort;
    final prefs = await preferences.sharedPreferencesCompleter.future;
    final forceLoopback = prefs?.getBool('force_loopback_controller') ?? true;
    final effectiveController = resolveExternalControllerValue(
      configured: patch.externalController,
      forceLoopback: forceLoopback,
      sessionController: controller.effectiveExternalController,
      allowLan: patch.allowLan,
    );

    final startTime = globalState.startTime;
    final running = globalState.isStart;

    return {
      'initialized': ref.read(initProvider),
      'running': running,
      'coreProcessAlive': clashCore.hasLiveProcess,
      'startTime': startTime?.toUtc().toIso8601String(),
      'uptimeSeconds': running && startTime != null
          ? DateTime.now().difference(startTime).inSeconds
          : 0,
      'appVersion': globalState.packageInfo.version,
      'identity': WindowsHelperIdentity.kind.name,
      'dataDir': await appPath.homeDirPath,
      'isPortable': appPath.isPortable,
      'mode': patch.mode.name,
      'ports': {
        'configuredMixedPort': configuredMixed,
        'effectiveMixedPort': effectiveMixed,
        'mixedPortFallbackActive': effectiveMixed != configuredMixed,
        'socksPort': patch.socksPort,
        'httpPort': patch.port,
        'externalControllerConfigured': patch.externalController.name,
        'effectiveExternalController': effectiveController,
        'allowLan': patch.allowLan,
      },
      'systemProxy': _serializeSysProxy(
        desired: network.systemProxy,
        desiredPort: effectiveMixed,
        readback: sysProxyReadback,
      ),
      'tun': _serializeTun(
        desired: patch.tun.enable,
        readback: tunReadback,
      ),
      'currentProfile': currentProfile == null
          ? null
          : _serializeProfile(
              currentProfile,
              isCurrent: true,
              showSecrets: flags.showSecrets,
            ),
      'profilesCount': config.profiles.length,
      'groupsCount': groups.length,
      'fixedRoutes': {
        'total': fixedProxyRoutes.routes.length,
        'enabled': fixedProxyRoutes.routes.where((r) => r.enabled).length,
      },
      'chain': {
        'enabled': chainProxyManager.config.enable,
        'landingCount': chainProxyManager.config.landingProxies.length,
      },
      'warp': {
        'enabled': warpManager.config.enable,
        'mode': warpManager.config.mode.name,
      },
    };
  }

  // ── Core Lifecycle ───────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleCoreStart(_RpcFlags flags) async {
    final controller = _requireController();
    if (flags.dryRun) {
      return {'dryRun': true, 'running': globalState.isStart, 'target': true};
    }
    await controller.updateStatus(true);
    return _handleStatus(flags);
  }

  Future<Map<String, Object?>> _handleCoreStop(_RpcFlags flags) async {
    final controller = _requireController();
    if (flags.dryRun) {
      return {'dryRun': true, 'running': globalState.isStart, 'target': false};
    }
    await controller.updateStatus(false);
    return _handleStatus(flags);
  }

  Future<Map<String, Object?>> _handleCoreRestart(_RpcFlags flags) async {
    final controller = _requireController();
    if (flags.dryRun) {
      return {'dryRun': true, 'running': globalState.isStart, 'action': 'restart'};
    }
    await controller.restartCore();
    return _handleStatus(flags);
  }

  // ── Mode / System Proxy / TUN ────────────────────────────────────────────

  Future<Map<String, Object?>> _handleModeGet() async {
    final controller = _requireController();
    final configured = controller.ref.read(patchClashConfigProvider).mode;
    String? coreMode;
    if (clashCore.hasLiveProcess) {
      try {
        coreMode = (await clashCore.getMode()).name;
      } catch (_) {}
    }
    return {
      'mode': configured.name,
      'coreMode': ?coreMode,
    };
  }

  Future<Map<String, Object?>> _handleModeSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final rawMode = _requireString(params, 'mode').toLowerCase();
    final mode = Mode.values.where((m) => m.name == rawMode).firstOrNull;
    if (mode == null) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Invalid mode "$rawMode". Allowed: ${Mode.values.map((e) => e.name).join(", ")}',
      );
    }
    final before = controller.ref.read(patchClashConfigProvider).mode;
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'before': before.name,
        'after': mode.name,
        'changed': before != mode,
      };
    }
    debouncer.cancel(FunctionTag.updateClashConfig);
    await controller.changeMode(mode);
    if (clashCore.hasLiveProcess) {
      await controller.updateClashConfigStrict();
    }
    await controller.savePreferences();
    return {
      'before': before.name,
      'mode': mode.name,
      'changed': before != mode,
    };
  }

  Future<Map<String, Object?>> _handleSysProxyGet() async {
    final controller = _requireController();
    final desired = controller.ref.read(networkSettingProvider).systemProxy;
    final readback = await SystemProxyReadbackService.instance.read();
    return _serializeSysProxy(
      desired: desired,
      desiredPort: controller.effectiveMixedPort,
      readback: readback,
    );
  }

  Future<Map<String, Object?>> _handleSysProxySet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final enabled = _requireBool(params, 'enabled');
    final before = controller.ref.read(networkSettingProvider).systemProxy;
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'before': before,
        'desired': enabled,
        'changed': before != enabled,
      };
    }
    await controller.setSystemProxy(enabled);
    await controller.savePreferences();
    final readback = await SystemProxyReadbackService.instance.read();
    return {
      'before': before,
      ..._serializeSysProxy(
        desired: enabled,
        desiredPort: controller.effectiveMixedPort,
        readback: readback,
      ),
    };
  }

  Future<Map<String, Object?>> _handleTunGet() async {
    final controller = _requireController();
    final desired = controller.ref.read(patchClashConfigProvider).tun.enable;
    final readback = await TunReadbackService.instance.read();
    return _serializeTun(desired: desired, readback: readback);
  }

  Future<Map<String, Object?>> _handleTunSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final enabled = _requireBool(params, 'enabled');
    final before = controller.ref.read(patchClashConfigProvider).tun.enable;
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'before': before,
        'desired': enabled,
        'changed': before != enabled,
      };
    }
    controller.ref
        .read(patchClashConfigProvider.notifier)
        .updateState((s) => s.copyWith.tun(enable: enabled));
    debouncer.cancel(FunctionTag.updateClashConfig);
    if (clashCore.hasLiveProcess) {
      await controller.updateClashConfigStrict();
      if (enabled && !controller.ref.read(realTunEnableProvider)) {
        // Admin authorization failed or was cancelled; roll back desired state
        // so config stays consistent with the running core.
        controller.ref
            .read(patchClashConfigProvider.notifier)
            .updateState((s) => s.copyWith.tun(enable: before));
        await controller.savePreferences();
        throw const ControlRpcException(
          'TUN_PERMISSION_DENIED',
          'Failed to enable TUN (administrator elevation or helper authorization denied)',
          hint: 'Install/start the Windows helper service or authorize core elevation, then retry.',
        );
      }
    }
    await controller.savePreferences();
    if (system.isDesktop && clashCore.hasLiveProcess) {
      await Future<void>.delayed(const Duration(milliseconds: 600));
    }
    final readback = await TunReadbackService.instance.read();
    return {
      'before': before,
      ..._serializeTun(desired: enabled, readback: readback),
    };
  }

  // ── DNS / Connections ────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleDnsFlush() async {
    _requireController();
    await clashCore.flushDnsCache();
    return {'flushed': true};
  }

  Future<Map<String, Object?>> _handleFakeIpFlush() async {
    _requireController();
    await clashCore.flushFakeIP();
    return {'flushed': true};
  }

  Future<Map<String, Object?>> _handleConnectionsList(
    Map<String, Object?> params,
  ) async {
    _requireController();
    final limit = (_optionalInt(params, 'limit') ?? 100).clamp(1, 1000);
    final hostFilter = _optionalString(params, 'host')?.toLowerCase();
    final processFilter = _optionalString(params, 'process')?.toLowerCase();

    var connections = await clashCore.getConnections();
    if (hostFilter != null && hostFilter.isNotEmpty) {
      connections = connections.where((c) {
        final h = c.metadata.host.toLowerCase();
        final ip = c.metadata.destinationIP.toLowerCase();
        return h.contains(hostFilter) || ip.contains(hostFilter);
      }).toList();
    }
    if (processFilter != null && processFilter.isNotEmpty) {
      connections = connections
          .where((c) => c.metadata.process.toLowerCase().contains(processFilter))
          .toList();
    }
    final total = connections.length;
    final items = connections.take(limit).map((c) => {
      'id': c.id,
      'network': c.metadata.network,
      'host': c.metadata.host,
      'destinationIP': c.metadata.destinationIP,
      'destinationPort': c.metadata.destinationPort,
      'process': c.metadata.process,
      'chains': c.chains,
      'rule': c.rule,
      'rulePayload': c.rulePayload,
      'upload': c.upload,
      'download': c.download,
      'start': c.start.toUtc().toIso8601String(),
    }).toList();

    return {
      'total': total,
      'returned': items.length,
      'connections': items,
    };
  }

  Future<Map<String, Object?>> _handleConnectionsClose(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final all = params['all'] == true;
    final id = _optionalString(params, 'id');
    if (!all && (id == null || id.isEmpty)) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Provide either "id" or "all": true',
      );
    }
    if (flags.dryRun) {
      return {'dryRun': true, 'all': all, if (!all) 'id': id};
    }
    _requireController();
    if (all) {
      if (!await clashCore.clashInterface.closeConnections()) {
        throw const ControlRpcException(
          'CONNECTION_CLOSE_FAILED',
          'Failed to close active connections',
        );
      }
      return {'closedAll': true};
    }
    if (!await clashCore.clashInterface.closeConnection(id!)) {
      throw ControlRpcException(
        'CONNECTION_NOT_FOUND',
        'No active connection with ID "$id"',
      );
    }
    return {'closedId': id};
  }

  // ── Proxies ──────────────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleProxyGroups(
    Map<String, Object?> params,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final includeHidden = params['includeHidden'] == true;
    if (clashCore.hasLiveProcess && ref.read(groupsProvider).isEmpty) {
      await controller.updateGroups();
    }
    final groups = ref.read(groupsProvider);
    final selectedMap = ref.read(selectedMapProvider);
    final mode = ref.read(patchClashConfigProvider).mode;

    final filtered = groups.where((g) => includeHidden || g.hidden != true);
    return {
      'mode': mode.name,
      'groups': [
        for (final g in filtered)
          {
            'name': g.name,
            'type': g.type.name,
            'now': g.now ?? '',
            'selected': g.getCurrentSelectedName(selectedMap[g.name] ?? ''),
            if (g.fixed != null) 'fixed': g.fixed,
            'hidden': g.hidden == true,
            'count': g.all.length,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _handleProxyList(
    Map<String, Object?> params,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final groupName = _requireString(params, 'group');
    if (clashCore.hasLiveProcess && ref.read(groupsProvider).isEmpty) {
      await controller.updateGroups();
    }
    final groups = ref.read(groupsProvider);
    final group = groups.getGroup(groupName);
    if (group == null) {
      throw ControlRpcException(
        'GROUP_NOT_FOUND',
        'Proxy group "$groupName" not found',
        hint: 'Available groups: ${groups.map((g) => g.name).join(", ")}',
      );
    }
    final selectedMap = ref.read(selectedMapProvider);
    final delayMap = ref.read(delayDataSourceProvider);
    final testUrl = controller.getRealTestUrl(group.testUrl);
    final selected = group.getCurrentSelectedName(selectedMap[group.name] ?? '');

    return {
      'group': group.name,
      'type': group.type.name,
      'now': group.now ?? '',
      'selected': selected,
      'testUrl': testUrl,
      'proxies': [
        for (final proxy in group.all)
          {
            'name': proxy.name,
            'type': proxy.type,
            if (proxy.now != null) 'now': proxy.now,
            'selected': proxy.name == selected,
            'delayMs': delayMap[testUrl]?[proxy.name],
          },
      ],
    };
  }

  Future<Map<String, Object?>> _handleProxySelect(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final groupName = _requireString(params, 'group');
    final proxyName = _requireString(params, 'proxy');
    if (flags.dryRun) {
      final groups = controller.ref.read(groupsProvider);
      final group = groups.getGroup(groupName);
      if (group == null) {
        throw ControlRpcException(
          'GROUP_NOT_FOUND',
          'Proxy group "$groupName" not found',
        );
      }
      final exists = group.all.any((pItem) => pItem.name == proxyName);
      if (!exists) {
        throw ControlRpcException(
          'NODE_NOT_FOUND',
          'Proxy "$proxyName" not found in group "$groupName"',
        );
      }
      final selectedMap = controller.ref.read(selectedMapProvider);
      return {
        'dryRun': true,
        'group': groupName,
        'before': group.getCurrentSelectedName(selectedMap[group.name] ?? ''),
        'proxy': proxyName,
      };
    }
    await controller.changeProxy(groupName: groupName, proxyName: proxyName);
    await controller.savePreferences();
    final selection = await clashCore.readProxySelection(groupName);
    return {
      'group': groupName,
      'proxy': proxyName,
      'now': selection?.now ?? proxyName,
      if (selection?.fixed != null) 'fixed': selection!.fixed,
    };
  }

  Future<Map<String, Object?>> _handleProxyDelay(
    Map<String, Object?> params,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final groupName = _optionalString(params, 'group');
    final proxyName = _optionalString(params, 'proxy');
    final customUrl = _optionalString(params, 'url');

    if ((groupName == null || groupName.isEmpty) &&
        (proxyName == null || proxyName.isEmpty)) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Provide at least "group" or "proxy"',
      );
    }

    if (clashCore.hasLiveProcess && ref.read(groupsProvider).isEmpty) {
      await controller.updateGroups();
    }

    final groups = ref.read(groupsProvider);
    Group? group;
    if (groupName != null && groupName.isNotEmpty) {
      group = groups.getGroup(groupName);
      if (group == null) {
        throw ControlRpcException(
          'GROUP_NOT_FOUND',
          'Proxy group "$groupName" not found',
        );
      }
    }

    final testUrl = controller.getRealTestUrl(customUrl ?? group?.testUrl);
    final targets = <String>[];
    if (proxyName != null && proxyName.isNotEmpty) {
      targets.add(proxyName);
    } else if (group != null) {
      for (final pItem in group.all) {
        if (ChainProxyConfig.isSelectableProxy(
          name: pItem.name,
          type: pItem.type,
        )) {
          targets.add(pItem.name);
        }
      }
    }

    final concurrency = globalState.config.proxiesStyle.concurrencyLimit
        .clamp(1, maxConcurrentDelayTests);
    final results = <Map<String, Object?>>[];

    for (var i = 0; i < targets.length; i += concurrency) {
      final slice = targets.sublist(
        i,
        (i + concurrency) > targets.length ? targets.length : (i + concurrency),
      );
      final batchResults = await Future.wait(
        slice.map((name) async {
          try {
            final delay = await clashCore.getDelay(testUrl, name);
            final normalized = delay.copyWith(url: testUrl, name: name);
            controller.setDelay(normalized);
            final ms = normalized.value;
            return <String, Object?>{
              'name': name,
              'delayMs': ms,
              'ok': ms != null && ms > 0,
            };
          } catch (e) {
            controller.setDelay(Delay(url: testUrl, name: name, value: -1));
            return <String, Object?>{
              'name': name,
              'delayMs': -1,
              'ok': false,
              'error': e.formatError,
            };
          }
        }),
      );
      results.addAll(batchResults);
    }

    Map<String, Object?>? fastest;
    for (final item in results) {
      final ms = item['delayMs'] as int?;
      if (ms != null && ms > 0) {
        if (fastest == null || ms < (fastest['delayMs'] as int)) {
          fastest = item;
        }
      }
    }

    return {
      if (groupName != null && groupName.isNotEmpty) 'group': groupName,
      'testUrl': testUrl,
      'tested': results.length,
      'reachable': results.where((r) => r['ok'] == true).length,
      'fastest': fastest,
      'results': results,
    };
  }

  // ── Typed Settings ───────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleSettingList(_RpcFlags flags) async {
    _requireController();
    final forceLoopback = await _readForceLoopbackController();
    return {
      'settings': [
        ...ControlSettingRegistry.instance.describeAll(
          globalState.config,
          showSecrets: flags.showSecrets,
        ),
        _forceLoopbackSchemaJson(forceLoopback),
      ],
    };
  }

  Future<Map<String, Object?>> _handleSettingGet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    final registry = ControlSettingRegistry.instance;
    final config = globalState.config;
    final forceLoopback = await _readForceLoopbackController();

    final singleKey = _optionalString(params, 'key');
    final keysParam = params['keys'];
    if (singleKey != null && singleKey.isNotEmpty) {
      if (singleKey == _forceLoopbackSettingKey) {
        return _forceLoopbackSchemaJson(forceLoopback);
      }
      final def = registry.lookup(singleKey);
      if (def == null) {
        throw ControlRpcException(
          'UNKNOWN_SETTING',
          'Unknown setting key: "$singleKey"',
        );
      }
      return def.toSchemaJson(config, showSecrets: flags.showSecrets);
    }

    final requestedKeys = keysParam is List
        ? keysParam.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList()
        : null;

    if (requestedKeys != null && requestedKeys.isNotEmpty) {
      final map = <String, Object?>{};
      for (final key in requestedKeys) {
        if (key == _forceLoopbackSettingKey) {
          map[key] = forceLoopback;
          continue;
        }
        final def = registry.lookup(key);
        if (def == null) {
          throw ControlRpcException(
            'UNKNOWN_SETTING',
            'Unknown setting key: "$key"',
          );
        }
        map[key] = def.readForOutput(config, showSecrets: flags.showSecrets);
      }
      return {'values': map};
    }

    return {
      'values': {
        for (final def in registry.definitions)
          def.key: def.readForOutput(config, showSecrets: flags.showSecrets),
        _forceLoopbackSettingKey: forceLoopback,
      },
    };
  }

  Future<Map<String, Object?>> _handleSettingSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final rawValues = params['values'];
    if (rawValues is! Map) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        '"values" must be a JSON object mapping setting keys to values',
      );
    }
    final updates = Map<String, Object?>.from(rawValues);
    if (updates.isEmpty) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'No setting updates were provided',
        hint: 'Pass one or more key=value pairs or a non-empty JSON object.',
      );
    }

    // Handle SharedPreferences-backed clash.forceLoopbackController cleanly alongside Config keys.
    SettingChange? forceLoopbackChange;
    bool? nextForceLoopback;
    if (updates.containsKey(_forceLoopbackSettingKey)) {
      final rawFl = updates.remove(_forceLoopbackSettingKey);
      final parsedFl = _requireBool({_forceLoopbackSettingKey: rawFl}, _forceLoopbackSettingKey);
      if (!parsedFl && !flags.allowUnsafe) {
        throw const ControlRpcException(
          'UNSAFE_OPERATION_DENIED',
          'Disabling "clash.forceLoopbackController" requires the explicit --allow-unsafe flag',
          hint: 'Re-run with --allow-unsafe if you intentionally want this change.',
        );
      }
      final prevFl = await _readForceLoopbackController();
      nextForceLoopback = parsedFl;
      forceLoopbackChange = SettingChange(
        key: _forceLoopbackSettingKey,
        before: prevFl,
        after: parsedFl,
        changed: prevFl != parsedFl,
        effect: SettingApplyEffect.applyProfile,
      );
    }

    final SettingPatchResult? result = updates.isEmpty
        ? null
        : ControlSettingRegistry.instance.evaluatePatch(
            globalState.config,
            updates,
            allowUnsafe: flags.allowUnsafe,
            showSecrets: flags.showSecrets,
          );

    final allChanges = <SettingChange>[
      if (result != null) ...result.changes,
      ?forceLoopbackChange,
    ];
    final hasChanges =
        (result?.hasChanges ?? false) || (forceLoopbackChange?.changed ?? false);
    var effectiveEffect = result?.effect ?? SettingApplyEffect.saveOnly;
    if (forceLoopbackChange?.changed == true) {
      effectiveEffect = effectiveEffect.merge(SettingApplyEffect.applyProfile);
    }

    if (flags.dryRun || !hasChanges) {
      return {
        'dryRun': flags.dryRun,
        'applied': false,
        'hasChanges': hasChanges,
        'effect': effectiveEffect.name,
        'changes': allChanges.map((c) => c.toJson()).toList(),
      };
    }

    final ref = controller.ref;
    final next = result?.config ?? globalState.config;
    final slices = result?.slices ?? const <ConfigSlice>{};
    final changes = result?.changes ?? const <SettingChange>[];
    final modeChanged = changes.any((c) => c.key == 'clash.mode' && c.changed);
    final autoLaunchChanged = changes.any(
      (c) => c.key == 'app.autoLaunch' && c.changed,
    );
    final highPriorityChanged = changes.any(
      (c) => c.key == 'app.enableHighPriority' && c.changed,
    );
    final storeFixChanged = changes.any(
      (c) => c.key == 'vpn.storeFix' && c.changed,
    );
    final networkFixChanged = changes.any(
      (c) => c.key == 'vpn.networkFix' && c.changed,
    );
    final explicitHostsChanged = changes.any(
      (c) => c.key == 'clash.hosts' && c.changed,
    );
    final externalControllerOpened = changes.any(
      (c) =>
          c.key == 'clash.externalController' &&
          c.changed &&
          c.after == ExternalControllerStatus.open.name,
    );
    final explicitSecretChanged = changes.any(
      (c) => c.key == 'clash.secret' && c.changed,
    );
    final windowPinChanged = changes.any(
      (c) => c.key == 'window.isPinned' && c.changed,
    );

    final generatedSecret =
        externalControllerOpened &&
        !explicitSecretChanged &&
        (next.patchClashConfig.secret ?? '').isEmpty;
    var effectivePatchClash = next.patchClashConfig;
    if (generatedSecret) {
      effectivePatchClash = effectivePatchClash.copyWith(
        secret: utils.generateSecret(),
      );
    }
    if (storeFixChanged && !explicitHostsChanged) {
      final hosts = Map<String, String>.from(effectivePatchClash.hosts);
      if (next.vpnProps.storeFix) {
        hosts['services.googleapis.cn'] = 'services.googleapis.com';
      } else {
        hosts.remove('services.googleapis.cn');
      }
      effectivePatchClash = effectivePatchClash.copyWith(hosts: hosts);
    }

    final touchesSystemProxy = result?.touchesSystemProxy ?? false;
    final prevSystemProxy = ref.read(networkSettingProvider).systemProxy;

    await _withoutNeedSetupListener(() async {
      // Commit only touched slices to Riverpod providers so UI listeners stay in sync.
      if (slices.contains(ConfigSlice.patchClashConfig) ||
          generatedSecret ||
          (storeFixChanged && !explicitHostsChanged)) {
        ref
            .read(patchClashConfigProvider.notifier)
            .updateState((_) => effectivePatchClash);
      }
      if (slices.contains(ConfigSlice.networkProps)) {
        // Keep systemProxy untouched until after core applies new ports so
        // `controller.setSystemProxy()` observes the true delta and binds the
        // updated `effectiveMixedPort`.
        final stagedNetwork = touchesSystemProxy
            ? next.networkProps.copyWith(systemProxy: prevSystemProxy)
            : next.networkProps;
        ref
            .read(networkSettingProvider.notifier)
            .updateState((_) => stagedNetwork);
      }
      if (slices.contains(ConfigSlice.vpnProps)) {
        ref.read(vpnSettingProvider.notifier).updateState((_) => next.vpnProps);
      }
      if (slices.contains(ConfigSlice.appSetting)) {
        ref
            .read(appSettingProvider.notifier)
            .updateState((_) => next.appSetting);
      }
      if (slices.contains(ConfigSlice.proxiesStyle)) {
        ref
            .read(proxiesStyleSettingProvider.notifier)
            .updateState((_) => next.proxiesStyle);
      }
      if (slices.contains(ConfigSlice.windowProps)) {
        ref
            .read(windowSettingProvider.notifier)
            .updateState((_) => next.windowProps);
      }
      if (slices.contains(ConfigSlice.overrideDns)) {
        ref.read(overrideDnsProvider.notifier).value = next.overrideDns;
      }
      if (slices.contains(ConfigSlice.overrideNtp)) {
        ref.read(overrideNtpProvider.notifier).value = next.overrideNtp;
      }
      if (slices.contains(ConfigSlice.overrideSniffer)) {
        ref.read(overrideSnifferProvider.notifier).value = next.overrideSniffer;
      }
      if (slices.contains(ConfigSlice.overrideTunnel)) {
        ref.read(overrideTunnelProvider.notifier).value = next.overrideTunnel;
      }
      if (slices.contains(ConfigSlice.overrideExperimental)) {
        ref.read(overrideExperimentalProvider.notifier).value =
            next.overrideExperimental;
      }
      if (slices.contains(ConfigSlice.overrideTestUrl)) {
        ref.read(overrideTestUrlProvider.notifier).value = next.overrideTestUrl;
      }
      if (slices.contains(ConfigSlice.nodeExcludeFilter)) {
        ref
            .read(nodeExcludeFilterProvider.notifier)
            .updateState((_) => next.nodeExcludeFilter);
      }
      if (slices.contains(ConfigSlice.healthCheckTimeout)) {
        ref
            .read(healthCheckTimeoutProvider.notifier)
            .updateState((_) => next.healthCheckTimeout);
      }
    });

    if (forceLoopbackChange?.changed == true && nextForceLoopback != null) {
      final prefs = await preferences.sharedPreferencesCompleter.future;
      await prefs?.setBool('force_loopback_controller', nextForceLoopback);
    }

    // Cancel pending debouncers since we apply and persist synchronously below.
    debouncer.cancel(FunctionTag.updateClashConfig);
    debouncer.cancel(FunctionTag.savePreferences);

    if (modeChanged) {
      await controller.changeMode(effectivePatchClash.mode);
    }

    if (autoLaunchChanged) {
      debouncer.cancel(FunctionTag.autoLaunch);
      await autoLaunch?.updateStatus(next.appSetting.autoLaunch);
    }

    if (windowPinChanged) {
      await window?.setAlwaysOnTop(next.windowProps.isPinned);
    }

    if (highPriorityChanged && system.isWindows) {
      await controller.setProcessPriority(next.appSetting.enableHighPriority);
    }

    if (networkFixChanged && system.isWindows) {
      _applyWindowsNetworkFix(next.vpnProps.networkFix);
    }

    await controller.savePreferences();

    if (clashCore.hasLiveProcess) {
      switch (effectiveEffect) {
        case SettingApplyEffect.applyProfile:
          if (ref.read(currentProfileProvider) != null) {
            await controller.applyProfile(silence: true);
          }
        case SettingApplyEffect.updateClashConfig:
          await controller.updateClashConfigStrict();
        case SettingApplyEffect.saveOnly:
          break;
      }
    }

    // Apply OS system proxy AFTER core config/ports have settled.
    if (touchesSystemProxy) {
      await controller.setSystemProxy(next.networkProps.systemProxy);
      await controller.savePreferences();
    }

    return {
      'dryRun': false,
      'applied': true,
      'hasChanges': true,
      'effect': effectiveEffect.name,
      if (generatedSecret) 'generatedExternalControllerSecret': true,
      'changes': allChanges.map((c) => c.toJson()).toList(),
    };
  }

  void _applyWindowsNetworkFix(bool enable) {
    const regPath =
        r'HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters\Internet';
    final commands = enable
        ? [
            'reg add "$regPath" /v ActiveDnsProbeContent /t REG_SZ /d "131.107.255.255" /f',
            'reg add "$regPath" /v ActiveDnsProbeContentV6 /t REG_SZ /d "fd3e:4f5a:5b81::1" /f',
            'reg add "$regPath" /v ActiveDnsProbeHost /t REG_SZ /d "dns.msftncsi.com" /f',
            'reg add "$regPath" /v ActiveDnsProbeHostV6 /t REG_SZ /d "dns.msftncsi.com" /f',
            'reg add "$regPath" /v ActiveWebProbeContent /t REG_SZ /d "" /f',
            'reg add "$regPath" /v ActiveWebProbeContentV6 /t REG_SZ /d "" /f',
            'reg add "$regPath" /v ActiveWebProbeHost /t REG_SZ /d "dns.alidns.com" /f',
            'reg add "$regPath" /v ActiveWebProbeHostV6 /t REG_SZ /d "dns.alidns.com" /f',
            'reg add "$regPath" /v ActiveWebProbePath /t REG_SZ /d "dns-query" /f',
            'reg add "$regPath" /v ActiveWebProbePathV6 /t REG_SZ /d "dns-query" /f',
            'reg add "$regPath" /v CaptivePortalTimer /t REG_DWORD /d 0x00000000 /f',
            'reg add "$regPath" /v CaptivePortalTimerBackOffIncrementsInSeconds /t REG_DWORD /d 0x00000001 /f',
            'reg add "$regPath" /v CaptivePortalTimerMaxInSeconds /t REG_DWORD /d 0x0000001e /f',
            'reg add "$regPath" /v EnableActiveProbing /t REG_DWORD /d 0x00000001 /f',
            'reg add "$regPath" /v PassivePollPeriod /t REG_DWORD /d 0x0000000f /f',
            'reg add "$regPath" /v StaleThreshold /t REG_DWORD /d 0x0000001e /f',
            'reg add "$regPath" /v WebTimeout /t REG_DWORD /d 0x00000023 /f',
          ]
        : [
            'reg add "$regPath" /v ActiveDnsProbeContent /t REG_SZ /d "131.107.255.255" /f',
            'reg add "$regPath" /v ActiveDnsProbeContentV6 /t REG_SZ /d "fd3e:4f5a:5b81::1" /f',
            'reg add "$regPath" /v ActiveDnsProbeHost /t REG_SZ /d "dns.msftncsi.com" /f',
            'reg add "$regPath" /v ActiveDnsProbeHostV6 /t REG_SZ /d "dns.msftncsi.com" /f',
            'reg add "$regPath" /v ActiveWebProbeContent /t REG_SZ /d "Microsoft NCSI" /f',
            'reg add "$regPath" /v ActiveWebProbeContentV6 /t REG_SZ /d "Microsoft NCSI" /f',
            'reg add "$regPath" /v ActiveWebProbeHost /t REG_SZ /d "www.msftncsi.com" /f',
            'reg add "$regPath" /v ActiveWebProbeHostV6 /t REG_SZ /d "ipv6.msftncsi.com" /f',
            'reg add "$regPath" /v ActiveWebProbePath /t REG_SZ /d "ncsi.txt" /f',
            'reg add "$regPath" /v ActiveWebProbePathV6 /t REG_SZ /d "ncsi.txt" /f',
            'reg add "$regPath" /v CaptivePortalTimer /t REG_DWORD /d 0x00000000 /f',
            'reg add "$regPath" /v CaptivePortalTimerBackOffIncrementsInSeconds /t REG_DWORD /d 0x00000001 /f',
            'reg add "$regPath" /v CaptivePortalTimerMaxInSeconds /t REG_DWORD /d 0x0000001e /f',
            'reg add "$regPath" /v EnableActiveProbing /t REG_DWORD /d 0x00000001 /f',
            'reg add "$regPath" /v PassivePollPeriod /t REG_DWORD /d 0x0000000f /f',
            'reg add "$regPath" /v StaleThreshold /t REG_DWORD /d 0x0000001e /f',
            'reg add "$regPath" /v WebTimeout /t REG_DWORD /d 0x00000023 /f',
          ];
    for (final cmd in commands) {
      windows?.runas(cmd, '', showWindow: false);
    }
  }

  // ── Profiles ─────────────────────────────────────────────────────────────

  Profile _resolveProfile(String target) {
    final profiles = globalState.config.profiles;
    final byId = profiles.where((pr) => pr.id == target).firstOrNull;
    if (byId != null) return byId;

    final exactLabel = profiles.where((pr) => pr.label == target).toList();
    if (exactLabel.length == 1) return exactLabel.first;
    if (exactLabel.length > 1) {
      throw ControlRpcException(
        'AMBIGUOUS_PROFILE',
        'Multiple profiles match label "$target"; specify the profile ID instead',
      );
    }

    final lower = target.toLowerCase();
    final ciLabel = profiles
        .where((pr) => (pr.label ?? '').toLowerCase() == lower)
        .toList();
    if (ciLabel.length == 1) return ciLabel.first;
    if (ciLabel.length > 1) {
      throw ControlRpcException(
        'AMBIGUOUS_PROFILE',
        'Multiple profiles match label "$target"; specify the profile ID instead',
      );
    }

    throw ControlRpcException(
      'PROFILE_NOT_FOUND',
      'Profile "$target" not found',
      hint: 'Run "fluxora-cli profile list" to see available profile IDs and labels.',
    );
  }

  Future<Map<String, Object?>> _handleProfileList(_RpcFlags flags) async {
    final controller = _requireController();
    final currentId = controller.ref.read(currentProfileIdProvider);
    final profiles = controller.ref.read(profilesProvider);
    return {
      'currentProfileId': currentId,
      'profiles': [
        for (final pr in profiles)
          _serializeProfile(
            pr,
            isCurrent: pr.id == currentId,
            showSecrets: flags.showSecrets,
          ),
      ],
    };
  }

  Future<Map<String, Object?>> _handleProfileCurrent(_RpcFlags flags) async {
    final controller = _requireController();
    final current = controller.ref.read(currentProfileProvider);
    return {
      'profile': current == null
          ? null
          : _serializeProfile(
              current,
              isCurrent: true,
              showSecrets: flags.showSecrets,
            ),
    };
  }

  Future<Map<String, Object?>> _handleProfileUse(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final target = _requireString(params, 'target');
    final profile = _resolveProfile(target);
    final prevId = controller.ref.read(currentProfileIdProvider);

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'previousProfileId': prevId,
        'targetProfileId': profile.id,
        'targetLabel': profile.label ?? profile.id,
      };
    }

    await _withoutNeedSetupListener(() async {
      controller.ref.read(currentProfileIdProvider.notifier).value = profile.id;
    });
    await controller.handleChangeProfile(previousProfileId: prevId);
    if (controller.ref.read(currentProfileIdProvider) != profile.id) {
      throw ControlRpcException(
        'PROFILE_SWITCH_FAILED',
        'Failed to apply profile "${profile.label ?? profile.id}"; previous profile was restored',
      );
    }
    await controller.savePreferences();
    return {
      'previousProfileId': prevId,
      'profile': _serializeProfile(
        controller.ref.read(currentProfileProvider) ?? profile,
        isCurrent: true,
        showSecrets: flags.showSecrets,
      ),
    };
  }

  Future<Map<String, Object?>> _handleProfileUpdate(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final all = params['all'] == true;
    final target = _optionalString(params, 'target');

    final List<Profile> targets;
    if (all) {
      targets = controller.ref
          .read(profilesProvider)
          .where((pr) => pr.type == ProfileType.url)
          .toList();
    } else if (target != null && target.isNotEmpty) {
      final pr = _resolveProfile(target);
      if (pr.type != ProfileType.url) {
        throw ControlRpcException(
          'INVALID_OPERATION',
          'Profile "${pr.label ?? pr.id}" is a local file profile and cannot be fetched from URL',
        );
      }
      targets = [pr];
    } else {
      final current = controller.ref.read(currentProfileProvider);
      if (current == null) {
        throw const ControlRpcException(
          'PROFILE_NOT_FOUND',
          'No active profile selected',
        );
      }
      if (current.type != ProfileType.url) {
        throw ControlRpcException(
          'INVALID_OPERATION',
          'Current profile "${current.label ?? current.id}" is a local file profile',
        );
      }
      targets = [current];
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'targets': [
          for (final pr in targets) {'id': pr.id, 'label': pr.label ?? pr.id},
        ],
      };
    }

    final results = <Map<String, Object?>>[];
    var needsApply = false;
    for (final pr in targets) {
      try {
        await controller.updateProfile(pr, applyAfterUpdate: false);
        final refreshed =
            controller.ref.read(profilesProvider).getProfile(pr.id) ?? pr;
        if (_shouldReloadForProfile(refreshed.id)) {
          needsApply = true;
        }
        results.add({
          'id': refreshed.id,
          'label': refreshed.label ?? refreshed.id,
          'ok': true,
          'lastUpdateDate': refreshed.lastUpdateDate?.toUtc().toIso8601String(),
        });
      } on Object catch (e) {
        results.add({
          'id': pr.id,
          'label': pr.label ?? pr.id,
          'ok': false,
          'error': e.formatError,
        });
      }
    }
    await controller.savePreferences();
    if (needsApply && clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }

    final failed = results.where((r) => r['ok'] != true).length;
    if (!all && failed > 0) {
      throw ControlRpcException(
        'PROFILE_UPDATE_FAILED',
        results.first['error']?.toString() ?? 'Profile update failed',
      );
    }

    return {
      'updated': results.length - failed,
      'failed': failed,
      'results': results,
    };
  }

  Future<Map<String, Object?>> _handleProfileAdd(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final url = _optionalString(params, 'url');
    final filePath = _optionalString(params, 'file');
    final label = _optionalString(params, 'label');
    final ageSecretKey = _optionalString(params, 'ageSecretKey');
    final switchTo = params['use'] == true;

    final hasUrl = url != null && url.isNotEmpty;
    final hasFile = filePath != null && filePath.isNotEmpty;
    if (hasUrl == hasFile) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Specify exactly one of "url" or "file"',
      );
    }

    if (hasUrl) {
      final uri = Uri.tryParse(url);
      if (uri == null ||
          !{'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
          uri.host.isEmpty) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Profile URL must be a valid http(s) URL',
        );
      }
    } else {
      final file = File(filePath!);
      if (!await file.exists()) {
        throw ControlRpcException(
          'FILE_NOT_FOUND',
          'Profile file does not exist: $filePath',
        );
      }
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Profile path is not a regular file: $filePath',
        );
      }
      if (stat.size <= 0 || stat.size > _maxProfileImportBytes) {
        throw ControlRpcException(
          'INVALID_VALUE',
          'Profile file size must be between 1 byte and ${_maxProfileImportBytes ~/ (1024 * 1024)} MiB',
        );
      }
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'type': hasUrl ? 'url' : 'file',
        if (label != null && label.isNotEmpty) 'label': label,
        'use': switchTo,
      };
    }

    final Profile created;
    if (hasUrl) {
      created = await Profile.normal(
        label: (label != null && label.isNotEmpty) ? label : null,
        url: url,
        ageSecretKey: ageSecretKey,
      ).update();
    } else {
      final bytes = await File(filePath!).readAsBytes();
      final effectiveLabel = (label != null && label.isNotEmpty)
          ? label
          : p.basename(filePath);
      created = await Profile.normal(
        label: effectiveLabel,
        ageSecretKey: ageSecretKey,
      ).saveFile(bytes);
    }

    final prevId = controller.ref.read(currentProfileIdProvider);
    await _withoutNeedSetupListener(() async {
      await controller.addProfile(created);
      if (switchTo &&
          controller.ref.read(currentProfileIdProvider) != created.id) {
        controller.ref.read(currentProfileIdProvider.notifier).value =
            created.id;
      }
    });
    if (switchTo || prevId == null) {
      await controller.handleChangeProfile(previousProfileId: prevId);
    }
    await controller.savePreferences();

    final saved =
        controller.ref.read(profilesProvider).getProfile(created.id) ?? created;
    return {
      'profile': _serializeProfile(
        saved,
        isCurrent: controller.ref.read(currentProfileIdProvider) == saved.id,
        showSecrets: flags.showSecrets,
      ),
    };
  }

  Future<Map<String, Object?>> _handleProfileDelete(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final target = _requireString(params, 'target');
    final profile = _resolveProfile(target);
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'id': profile.id,
        'label': profile.label ?? profile.id,
      };
    }
    final wasCurrent = controller.ref.read(currentProfileIdProvider) == profile.id;
    final wasNeeded = _shouldReloadForProfile(profile.id);
    await _withoutNeedSetupListener(() async {
      await controller.deleteProfile(profile.id);
    });
    // Clean up per-profile side artifacts & stale aggregate member references.
    try {
      final manualFile = File(await appPath.getManualProxiesPath(profile.id));
      if (await manualFile.exists()) await manualFile.delete();
    } catch (_) {}
    try {
      await NodeOverrideStore.instance.ensureLoaded();
      await NodeOverrideStore.instance.clearProfile(profile.id);
    } catch (_) {}
    try {
      await profileChainManager.init();
      await profileChainManager.removeChain(profile.id);
    } catch (_) {}
    final updatedAggs = globalState.config.aggregates
        .map(
          (a) => a.memberIds.contains(profile.id)
              ? a.copyWith(
                  memberIds: a.memberIds.where((id) => id != profile.id).toList(),
                )
              : a,
        )
        .toList();
    globalState.config = globalState.config.copyWith(aggregates: updatedAggs);
    await controller.savePreferences();
    final nextCurrentId = controller.ref.read(currentProfileIdProvider);
    if (wasCurrent) {
      if (nextCurrentId != null) {
        await controller.handleChangeProfile(previousProfileId: profile.id);
      } else if (clashCore.hasLiveProcess) {
        await controller.updateStatus(false);
      }
    } else if (wasNeeded && clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }
    return {
      'deletedId': profile.id,
      'deletedLabel': profile.label ?? profile.id,
      'currentProfileId': controller.ref.read(currentProfileIdProvider),
    };
  }

  // ── Override Rules ───────────────────────────────────────────────────────

  ({
    String scope,
    String id,
    String label,
    OverrideData data,
    Profile? profile,
    AggregateProfile? aggregate,
  })
  _resolveRuleTarget(Map<String, Object?> params) {
    final aggTarget = _optionalString(params, 'aggregate');
    if (aggTarget != null && aggTarget.isNotEmpty) {
      if (aggTarget.toLowerCase() == 'global' ||
          aggTarget.toLowerCase() == 'default') {
        return (
          scope: 'aggregate-global',
          id: 'global',
          label: 'aggregate:global',
          data: globalState.config.aggregateOverrideData,
          profile: null,
          aggregate: null,
        );
      }
      final agg = _resolveAggregate(aggTarget);
      return (
        scope: 'aggregate',
        id: agg.id,
        label: agg.name,
        data: agg.overrideData ?? const OverrideData(),
        profile: null,
        aggregate: agg,
      );
    }
    final profile = _resolveRuleProfile(params);
    return (
      scope: 'profile',
      id: profile.id,
      label: profile.label ?? profile.id,
      data: profile.overrideData,
      profile: profile,
      aggregate: null,
    );
  }

  Future<void> _commitRuleTarget(
    ({
      String scope,
      String id,
      String label,
      OverrideData data,
      Profile? profile,
      AggregateProfile? aggregate,
    })
    target,
    OverrideData nextData, {
    required AppController controller,
  }) async {
    if (target.profile != null) {
      final updated = target.profile!.copyWith(overrideData: nextData);
      await _commitProfileRules(updated, controller: controller);
      return;
    }
    if (target.aggregate != null) {
      final agg = target.aggregate!.copyWith(overrideData: nextData);
      final nextList = [
        for (final item in globalState.config.aggregates)
          if (item.id == agg.id) agg else item,
      ];
      globalState.config = globalState.config.copyWith(aggregates: nextList);
      await preferences.saveConfig(globalState.config);
      if (globalState.config.currentAggregateId == agg.id &&
          clashCore.hasLiveProcess) {
        await controller.applyProfile(silence: true);
      }
      return;
    }
    globalState.config = globalState.config.copyWith(
      aggregateOverrideData: nextData,
    );
    await preferences.saveConfig(globalState.config);
    if (clashCore.hasLiveProcess &&
        (globalState.config.currentAggregateId != null ||
            globalState.config.profiles.any((p) => p.joinAggregate))) {
      await controller.applyProfile(silence: true);
    }
  }

  Profile _resolveRuleProfile(Map<String, Object?> params) {
    final target = _optionalString(params, 'profile');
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

  OverrideRuleType _parseOverrideRuleType(String? raw, OverrideRuleType fallback) {
    if (raw == null || raw.isEmpty) return fallback;
    final match = OverrideRuleType.values
        .where((t) => t.name.toLowerCase() == raw.toLowerCase())
        .firstOrNull;
    if (match == null) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Invalid rule mode "$raw". Allowed: override, added',
      );
    }
    return match;
  }

  String _validateRuleValue(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const ControlRpcException('INVALID_VALUE', 'Rule cannot be empty');
    }
    final upper = trimmed.toUpperCase();
    final firstComma = trimmed.indexOf(',');
    final actionToken = (firstComma == -1 ? upper : upper.substring(0, firstComma)).trim();
    final known = RuleAction.values.any((a) => a.value == actionToken);
    if (!known) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Unrecognized Mihomo rule action "$actionToken" in rule "$trimmed"',
        hint: 'Example: DOMAIN-SUFFIX,example.com,DIRECT or IP-CIDR,1.1.1.1/32,Proxy,no-resolve',
      );
    }
    if (actionToken != 'MATCH' && firstComma == -1) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Rule "$trimmed" is missing payload and target',
      );
    }
    return trimmed;
  }

  Future<void> _commitProfileRules(
    Profile updated, {
    required AppController controller,
  }) async {
    controller.ref.read(profilesProvider.notifier).setProfile(updated);
    debouncer.cancel(FunctionTag.savePreferences);
    await controller.savePreferences();
    if (_shouldReloadForProfile(updated.id) && clashCore.hasLiveProcess) {
      await controller.applyProfile(silence: true);
    }
  }

  Future<Map<String, Object?>> _handleRuleList(
    Map<String, Object?> params,
  ) async {
    _requireController();
    final target = _resolveRuleTarget(params);
    final od = target.data;
    return {
      'scope': target.scope,
      'profileId': target.id,
      'profileLabel': target.label,
      'enable': od.enable,
      'type': od.rule.type.name,
      'count': od.rule.rules.length,
      'rules': [
        for (var i = 0; i < od.rule.rules.length; i++)
          {
            'index': i,
            'id': od.rule.rules[i].id,
            'value': od.rule.rules[i].value,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _handleRuleSetEnabled(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final target = _resolveRuleTarget(params);
    final enabled = _requireBool(params, 'enabled');
    final type = _parseOverrideRuleType(
      _optionalString(params, 'type'),
      target.data.rule.type,
    );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'scope': target.scope,
        'profileId': target.id,
        'enable': enabled,
        'type': type.name,
      };
    }

    final nextData = target.data.copyWith(
      enable: enabled,
      rule: target.data.rule.copyWith(type: type),
    );
    await _commitRuleTarget(target, nextData, controller: controller);
    return {
      'scope': target.scope,
      'profileId': target.id,
      'enable': nextData.enable,
      'type': nextData.rule.type.name,
      'count': nextData.rule.rules.length,
    };
  }

  Future<Map<String, Object?>> _handleRuleAdd(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final target = _resolveRuleTarget(params);
    final rawRules = params['rules'];
    if (rawRules is! List || rawRules.isEmpty) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        '"rules" must be a non-empty list of rule strings',
      );
    }
    final validated = rawRules.map((e) => _validateRuleValue(e.toString())).toList();
    final position = (_optionalString(params, 'position') ?? 'top').toLowerCase();
    if (position != 'top' && position != 'bottom') {
      throw const ControlRpcException(
        'INVALID_VALUE',
        '"position" must be "top" or "bottom"',
      );
    }
    final enable = params.containsKey('enable')
        ? _requireBool(params, 'enable')
        : true;
    final type = _parseOverrideRuleType(
      _optionalString(params, 'type'),
      target.data.rule.type,
    );

    final newRules = validated.map(Rule.value).toList();
    final nextRuleObj = target.data.rule.copyWith(type: type).updateRules(
      (existing) => position == 'top'
          ? [...newRules, ...existing]
          : [...existing, ...newRules],
    );
    final nextData = target.data.copyWith(
      enable: enable,
      rule: nextRuleObj,
    );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'scope': target.scope,
        'profileId': target.id,
        'added': validated,
        'enable': enable,
        'type': type.name,
        'totalAfter': nextData.rule.rules.length,
      };
    }

    await _commitRuleTarget(target, nextData, controller: controller);
    return {
      'scope': target.scope,
      'profileId': target.id,
      'added': [
        for (final r in newRules) {'id': r.id, 'value': r.value},
      ],
      'enable': nextData.enable,
      'type': nextData.rule.type.name,
      'count': nextData.rule.rules.length,
    };
  }

  Future<Map<String, Object?>> _handleRuleRemove(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final target = _resolveRuleTarget(params);
    final all = params['all'] == true;
    final id = _optionalString(params, 'id');
    final value = _optionalString(params, 'value');
    final index = _optionalInt(params, 'index');

    if (!all &&
        (id == null || id.isEmpty) &&
        (value == null || value.isEmpty) &&
        index == null) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Specify one of "id", "value", "index", or "all": true',
      );
    }

    final existing = target.data.rule.rules;
    final removed = <Rule>[];
    final kept = <Rule>[];
    for (var i = 0; i < existing.length; i++) {
      final item = existing[i];
      final match = all ||
          (id != null && id.isNotEmpty && item.id == id) ||
          (value != null && value.isNotEmpty && item.value == value) ||
          (index != null && i == index);
      if (match) {
        removed.add(item);
      } else {
        kept.add(item);
      }
    }

    if (removed.isEmpty && !all) {
      throw const ControlRpcException(
        'RULE_NOT_FOUND',
        'No matching rule found to remove',
      );
    }

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'scope': target.scope,
        'profileId': target.id,
        'removedCount': removed.length,
        'remainingCount': kept.length,
      };
    }

    final nextData = target.data.copyWith(
      rule: target.data.rule.updateRules((_) => kept),
    );
    await _commitRuleTarget(target, nextData, controller: controller);
    return {
      'scope': target.scope,
      'profileId': target.id,
      'removedCount': removed.length,
      'remainingCount': kept.length,
    };
  }

  Future<Map<String, Object?>> _handleRuleReplace(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final target = _resolveRuleTarget(params);
    final rawRules = params['rules'];
    if (rawRules is! List) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        '"rules" must be a list of rule strings',
      );
    }
    final validated = rawRules.map((e) => _validateRuleValue(e.toString())).toList();
    final type = _parseOverrideRuleType(
      _optionalString(params, 'type'),
      target.data.rule.type,
    );
    final enable = params.containsKey('enable')
        ? _requireBool(params, 'enable')
        : target.data.enable;
    final newRules = validated.map(Rule.value).toList();

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'scope': target.scope,
        'profileId': target.id,
        'enable': enable,
        'type': type.name,
        'count': newRules.length,
      };
    }

    final nextData = target.data.copyWith(
      enable: enable,
      rule: target.data.rule.copyWith(type: type).updateRules((_) => newRules),
    );
    await _commitRuleTarget(target, nextData, controller: controller);
    return {
      'scope': target.scope,
      'profileId': target.id,
      'enable': nextData.enable,
      'type': nextData.rule.type.name,
      'count': newRules.length,
    };
  }

  // ── Fixed Proxy Routes ───────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleFixedList() async {
    _requireController();
    await fixedProxyRoutes.load();
    await fixedProxyRoutes.refreshBindings();
    return {
      'routes': [
        for (final r in fixedProxyRoutes.routes) _serializeFixedRoute(r),
      ],
    };
  }

  Future<Map<String, Object?>> _handleFixedCatalog(
    Map<String, Object?> params,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final sourceFilter = _optionalString(params, 'source');
    Set<String>? sources;
    if (sourceFilter != null && sourceFilter.isNotEmpty) {
      if (sourceFilter == 'landing') {
        sources = {''};
      } else {
        sources = {_resolveProfile(sourceFilter).id};
      }
    }
    final nodes = await fixedProxyRoutes.catalog(sources: sources);
    final profilesById = {
      for (final pr in globalState.config.profiles) pr.id: pr.label ?? pr.id,
    };
    final landingById = {
      for (final lp in chainProxyManager.config.landingProxies) lp.id: lp.name,
    };
    return {
      'count': nodes.length,
      'nodes': [
        for (final entry in nodes.entries)
          {
            'source': entry.key.source,
            'sourceLabel': entry.key.source.isEmpty
                ? 'landing'
                : (profilesById[entry.key.source] ?? entry.key.source),
            'node': entry.key.node,
            'displayName': entry.key.source.isEmpty
                ? (landingById[entry.key.node] ?? entry.key.node)
                : entry.key.node,
            'type': entry.value['type']?.toString() ?? '',
          },
      ],
    };
  }

  FixedHop _resolveFixedHop(Object? rawHop) {
    if (rawHop is! Map) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Each hop must be an object {"source": "...", "node": "..."}',
      );
    }
    final rawSource = rawHop['source']?.toString().trim() ?? '';
    final rawNode = rawHop['node']?.toString().trim() ?? '';
    if (rawNode.isEmpty) {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Hop "node" cannot be empty',
      );
    }
    if (rawSource.isEmpty || rawSource.toLowerCase() == 'landing') {
      final landing = chainProxyManager.config.landingProxies
          .where((lp) => lp.id == rawNode || lp.name == rawNode)
          .firstOrNull;
      if (landing == null) {
        throw ControlRpcException(
          'NODE_NOT_FOUND',
          'Landing proxy "$rawNode" not found',
        );
      }
      return (source: '', node: landing.id);
    }
    final profile = _resolveProfile(rawSource);
    return (source: profile.id, node: rawNode);
  }

  Future<Map<String, Object?>> _handleFixedSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await fixedProxyRoutes.load();
    await chainProxyManager.init();

    final port = _requireInt(params, 'port');
    final previousPort = _optionalInt(params, 'previousPort') ??
        (fixedProxyRoutes.routes.any((r) => r.port == port) ? port : null);
    final existing = previousPort == null
        ? null
        : fixedProxyRoutes.routes
            .where((r) => r.port == previousPort)
            .firstOrNull;
    final name = _optionalString(params, 'name') ?? existing?.name ?? '';
    final enabled = params.containsKey('enabled')
        ? _requireBool(params, 'enabled')
        : (existing?.enabled ?? true);

    final rawHops = params['hops'];
    final List<FixedHop> hops;
    if (rawHops is List && rawHops.isNotEmpty) {
      hops = rawHops.map(_resolveFixedHop).toList();
    } else if (existing != null && rawHops == null) {
      hops = existing.hops;
    } else {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        '"hops" must be a non-empty list of {"source", "node"} objects',
      );
    }

    final route = FixedProxyRoute(port, hops, name: name, enabled: enabled);
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'previousPort': previousPort,
        'route': route.toJson(),
      };
    }

    await fixedProxyRoutes.change(previousPort: previousPort, route: route);
    await fixedProxyRoutes.refreshBindings();
    final saved = fixedProxyRoutes.routes.firstWhere((r) => r.port == port);
    return {'route': _serializeFixedRoute(saved)};
  }

  Future<Map<String, Object?>> _handleFixedSetEnabled(
    Map<String, Object?> params, {
    required bool enabled,
    required _RpcFlags flags,
  }) async {
    _requireController();
    await fixedProxyRoutes.load();
    final port = _requireInt(params, 'port');
    final existing = fixedProxyRoutes.routes
        .where((r) => r.port == port)
        .firstOrNull;
    if (existing == null) {
      throw ControlRpcException(
        'FIXED_ROUTE_NOT_FOUND',
        'No fixed proxy route found on port $port',
      );
    }
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'port': port,
        'before': existing.enabled,
        'enabled': enabled,
      };
    }
    await fixedProxyRoutes.change(
      previousPort: port,
      route: existing.withEnabled(enabled),
    );
    await fixedProxyRoutes.refreshBindings();
    final saved = fixedProxyRoutes.routes.firstWhere((r) => r.port == port);
    return {'route': _serializeFixedRoute(saved)};
  }

  Future<Map<String, Object?>> _handleFixedRemove(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await fixedProxyRoutes.load();
    final port = _requireInt(params, 'port');
    final existing = fixedProxyRoutes.routes
        .where((r) => r.port == port)
        .firstOrNull;
    if (existing == null) {
      throw ControlRpcException(
        'FIXED_ROUTE_NOT_FOUND',
        'No fixed proxy route found on port $port',
      );
    }
    if (flags.dryRun) {
      return {'dryRun': true, 'removedPort': port};
    }
    await fixedProxyRoutes.change(previousPort: port, route: null);
    await fixedProxyRoutes.refreshBindings();
    return {'removedPort': port};
  }

  Future<Map<String, Object?>> _handleFixedProbe(
    Map<String, Object?> params,
  ) async {
    final controller = _requireController();
    await fixedProxyRoutes.load();
    final port = _requireInt(params, 'port');
    final existing = fixedProxyRoutes.routes
        .where((r) => r.port == port)
        .firstOrNull;
    if (existing == null) {
      throw ControlRpcException(
        'FIXED_ROUTE_NOT_FOUND',
        'No fixed proxy route found on port $port',
      );
    }
    final timeoutMs = (_optionalInt(params, 'timeoutMs') ?? 5000).clamp(
      1000,
      30000,
    );
    final testUrl = controller.getRealTestUrl(_optionalString(params, 'testUrl'));
    final report = await FixedRouteProbe(
      port,
      timeout: Duration(milliseconds: timeoutMs),
    ).run(testUrl);
    fixedProxyRoutes.recordCheck(port, report);
    return {
      'port': port,
      'time': report.time.toUtc().toIso8601String(),
      'latencyMs': report.latencyMs,
      'latencyError': report.latencyError?.name,
      'exitError': report.exitError?.name,
      'exit': report.exit == null
          ? null
          : {
              'ip': report.exit!.ip,
              'countryCode': report.exit!.countryCode,
              'country': report.exit!.country,
              'city': report.exit!.city,
              'isp': report.exit!.isp,
              'asn': report.exit!.asn,
            },
    };
  }

  // ── Chain Proxy ──────────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleChainStatus(_RpcFlags flags) async {
    _requireController();
    await chainProxyManager.init();
    return _serializeChainConfig(
      chainProxyManager.config,
      showSecrets: flags.showSecrets,
    );
  }

  @visibleForTesting
  static ChainHopMode parseChainHopModeStrict(String raw) {
    final lower = raw.trim().toLowerCase().replaceAll('-', '_');
    return switch (lower) {
      'twohop' || '2hop' || 'two_hop' || 'two' => ChainHopMode.twoHop,
      'threehop' || '3hop' || 'three_hop' || 'three' => ChainHopMode.threeHop,
      _ => throw ControlRpcException(
        'INVALID_VALUE',
        'Invalid chain hopMode "$raw". Allowed: twoHop, threeHop',
      ),
    };
  }

  @visibleForTesting
  static ChainProxyProtocol parseChainProtocolStrict(String raw) {
    final lower = raw.trim().toLowerCase();
    return switch (lower) {
      'socks5' || 'socks' || 'socks5h' => ChainProxyProtocol.socks5,
      'http' || 'https' => ChainProxyProtocol.http,
      'ss' || 'shadowsocks' => ChainProxyProtocol.ss,
      'trojan' => ChainProxyProtocol.trojan,
      'vless' => ChainProxyProtocol.vless,
      'vmess' => ChainProxyProtocol.vmess,
      _ => throw ControlRpcException(
        'INVALID_VALUE',
        'Invalid landing protocol "$raw". Allowed: socks5, http, ss, trojan, vless, vmess',
      ),
    };
  }

  @visibleForTesting
  static WarpMode parseWarpModeStrict(String raw) {
    final lower = raw.trim().toLowerCase().replaceAll('-', '').replaceAll('_', '');
    return switch (lower) {
      'googleandai' || 'smart' || 'default' => WarpMode.googleAndAi,
      'all' || 'global' => WarpMode.all,
      'custom' => WarpMode.custom,
      _ => throw ControlRpcException(
        'INVALID_VALUE',
        'Invalid WARP mode "$raw". Allowed: googleAndAi, all, custom',
      ),
    };
  }

  @visibleForTesting
  static WarpRoutingMode parseWarpRoutingModeStrict(String raw) {
    final lower = raw.trim().toLowerCase().replaceAll('-', '').replaceAll('_', '');
    return switch (lower) {
      'warpoverproxy' => WarpRoutingMode.warpOverProxy,
      'proxyoverwarp' || 'warpasentry' => WarpRoutingMode.proxyOverWarp,
      _ => throw ControlRpcException(
        'INVALID_VALUE',
        'Invalid WARP routingMode "$raw". Allowed: warpOverProxy, proxyOverWarp',
      ),
    };
  }

  Future<Map<String, Object?>> _handleChainSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final current = chainProxyManager.config;

    final enable = params.containsKey('enable')
        ? _requireBool(params, 'enable')
        : null;
    final hopModeRaw = _optionalString(params, 'hopMode');
    ChainHopMode? hopMode;
    if (hopModeRaw != null && hopModeRaw.isNotEmpty) {
      hopMode = parseChainHopModeStrict(hopModeRaw);
    }
    var defaultDialerProxy = _optionalString(params, 'defaultDialerProxy');
    var hop1Node = _optionalString(params, 'hop1Node');
    var hop2Node = _optionalString(params, 'hop2Node');
    var hop3Node = _optionalString(params, 'hop3Node');
    final dedicatedGroupName = _optionalString(params, 'dedicatedGroupName');
    final autoInjectGroups = params.containsKey('autoInjectGroups')
        ? _requireBool(params, 'autoInjectGroups')
        : null;
    final createDedicatedGroup = params.containsKey('createDedicatedGroup')
        ? _requireBool(params, 'createDedicatedGroup')
        : null;
    final preventDnsLeak = params.containsKey('preventDnsLeak')
        ? _requireBool(params, 'preventDnsLeak')
        : null;
    final preventWebRtcLeak = params.containsKey('preventWebRtcLeak')
        ? _requireBool(params, 'preventWebRtcLeak')
        : null;
    List<String>? frontHops;
    if (params.containsKey('frontHops')) {
      final raw = params['frontHops'];
      if (raw is! List) {
        throw const ControlRpcException(
          'INVALID_PARAMS',
          '"frontHops" must be a list of proxy names',
        );
      }
      frontHops = raw
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toList();
      // Mirror ChainProxyManager.setFrontHops() sync of hop1Node/defaultDialerProxy.
      hop1Node ??= frontHops.isNotEmpty ? frontHops.first : '';
      if (defaultDialerProxy == null && frontHops.isNotEmpty) {
        defaultDialerProxy = frontHops.first;
      }
    }

    // Mirror ChainProxyManager.setHopMode() exit-node migration when switching hopMode.
    if (hopMode != null && hopMode != current.hopMode) {
      if (hopMode == ChainHopMode.threeHop &&
          hop3Node == null &&
          current.hop3Node.isEmpty &&
          current.hop2Node.isNotEmpty) {
        hop3Node = current.hop2Node;
        hop2Node ??= '';
      } else if (hopMode == ChainHopMode.twoHop &&
          hop2Node == null &&
          current.hop3Node.isNotEmpty) {
        hop2Node = current.hop3Node;
      }
    }

    if (flags.dryRun) {
      final preview = current.copyWith(
        enable: enable,
        hopMode: hopMode,
        defaultDialerProxy: defaultDialerProxy,
        hop1Node: hop1Node,
        frontHops: frontHops,
        hop2Node: hop2Node,
        hop3Node: hop3Node,
        dedicatedGroupName: dedicatedGroupName,
        autoInjectGroups: autoInjectGroups,
        createDedicatedGroup: createDedicatedGroup,
        preventDnsLeak: preventDnsLeak,
        preventWebRtcLeak: preventWebRtcLeak,
      );
      return {
        'dryRun': true,
        'chain': _serializeChainConfig(preview, showSecrets: flags.showSecrets),
      };
    }

    final hasNonEnableChanges =
        hopMode != null ||
        defaultDialerProxy != null ||
        hop1Node != null ||
        frontHops != null ||
        hop2Node != null ||
        hop3Node != null ||
        dedicatedGroupName != null ||
        autoInjectGroups != null ||
        createDedicatedGroup != null ||
        preventDnsLeak != null ||
        preventWebRtcLeak != null;

    if (hasNonEnableChanges) {
      await chainProxyManager.updateConfig(
        (c) => c.copyWith(
          hopMode: hopMode,
          defaultDialerProxy: defaultDialerProxy,
          hop1Node: hop1Node,
          frontHops: frontHops,
          hop2Node: hop2Node,
          hop3Node: hop3Node,
          dedicatedGroupName: dedicatedGroupName,
          autoInjectGroups: autoInjectGroups,
          createDedicatedGroup: createDedicatedGroup,
          preventDnsLeak: preventDnsLeak,
          preventWebRtcLeak: preventWebRtcLeak,
        ),
        reloadCore: enable == null,
      );
    }

    if (enable != null) {
      final prevEnable = chainProxyManager.config.enable;
      final ok = await chainProxyManager.setEnable(enable);
      if (!ok) {
        if (chainProxyManager.config.enable != prevEnable) {
          await chainProxyManager.updateConfig(
            (c) => c.copyWith(enable: prevEnable),
            reloadCore: false,
          );
        }
        throw const ControlRpcException(
          'CHAIN_APPLY_FAILED',
          'Failed to apply chain proxy enable state',
        );
      }
    }

    return _serializeChainConfig(
      chainProxyManager.config,
      showSecrets: flags.showSecrets,
    );
  }

  Future<Map<String, Object?>> _handleChainLandingList(_RpcFlags flags) async {
    _requireController();
    await chainProxyManager.init();
    return {
      'landings': [
        for (final lp in chainProxyManager.config.landingProxies)
          _serializeLandingProxy(lp, showSecrets: flags.showSecrets),
      ],
    };
  }

  Future<Map<String, Object?>> _handleChainLandingAdd(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final server = _requireString(params, 'server');
    final port = _requireInt(params, 'port');
    if (port < 1 || port > 65535) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'Landing proxy port must be between 1 and 65535 (got $port)',
      );
    }
    final protocol = parseChainProtocolStrict(
      _optionalString(params, 'protocol') ?? 'socks5',
    );
    final tls = params.containsKey('tls') ? _requireBool(params, 'tls') : false;
    final udp = params.containsKey('udp') ? _requireBool(params, 'udp') : true;
    final enable = params.containsKey('enable')
        ? _requireBool(params, 'enable')
        : true;
    final landing = LandingProxy.create(
      name: _optionalString(params, 'name'),
      protocol: protocol,
      server: server,
      port: port,
      username: _optionalString(params, 'username') ?? '',
      password: _optionalString(params, 'password') ?? '',
      cipher: _optionalString(params, 'cipher'),
      tls: tls,
      sni: _optionalString(params, 'sni'),
      udp: udp,
      dialerProxy: _optionalString(params, 'dialerProxy'),
      enable: enable,
    );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'landing': _serializeLandingProxy(
          landing,
          showSecrets: flags.showSecrets,
        ),
      };
    }

    final added = await chainProxyManager.addLandingProxies([landing]);
    if (added == 0) {
      throw ControlRpcException(
        'DUPLICATE_LANDING',
        'Landing proxy "${landing.name}" ($server:$port) already exists',
      );
    }
    return {
      'added': added,
      'landing': _serializeLandingProxy(
        landing,
        showSecrets: flags.showSecrets,
      ),
    };
  }

  LandingProxy _resolveLanding(String target) {
    final list = chainProxyManager.config.landingProxies;
    final match = list
        .where((lp) => lp.id == target || lp.name == target)
        .firstOrNull;
    if (match == null) {
      throw ControlRpcException(
        'LANDING_NOT_FOUND',
        'Landing proxy "$target" not found',
      );
    }
    return match;
  }

  Future<Map<String, Object?>> _handleChainLandingRemove(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final landing = _resolveLanding(_requireString(params, 'target'));
    if (flags.dryRun) {
      return {'dryRun': true, 'id': landing.id, 'name': landing.name};
    }
    await chainProxyManager.deleteLandingProxy(landing.id);
    return {'deletedId': landing.id, 'deletedName': landing.name};
  }

  Future<Map<String, Object?>> _handleChainLandingSetEnabled(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await chainProxyManager.init();
    final landing = _resolveLanding(_requireString(params, 'target'));
    final enabled = _requireBool(params, 'enabled');
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'id': landing.id,
        'name': landing.name,
        'enabled': enabled,
      };
    }
    await chainProxyManager.toggleLandingProxy(landing.id, enabled);
    return {'id': landing.id, 'name': landing.name, 'enabled': enabled};
  }

  Future<Map<String, Object?>> _handleChainProbe() async {
    _requireController();
    await chainProxyManager.init();
    final ChainProbeReport report = await chainProxyManager.probeCurrentChain();
    return {
      'mode': report.mode.name,
      'isOverallHealthy': report.isOverallHealthy,
      'healthStatus': report.healthStatus.name,
      'totalChainLatencyMs': report.totalChainLatencyMs,
      'failureHop': report.failureHop,
      'errorCode': report.errorCode,
      'rootCauseAnalysis': report.rootCauseAnalysis,
      'timestamp': report.timestamp.toUtc().toIso8601String(),
      'hops': [
        for (final h in report.hops)
          {
            'role': h.role.name,
            'nodeName': h.nodeName,
            'status': h.status.name,
            'latencyMs': h.latencyMs,
            'errorMessage': h.errorMessage,
          },
      ],
    };
  }

  // ── WARP ─────────────────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleWarpStatus(_RpcFlags flags) async {
    _requireController();
    await warpManager.init();
    final c = warpManager.config;
    final report = warpManager.latestReport;
    return {
      'config': _serializeWarpConfig(c, showSecrets: flags.showSecrets),
      'latestReport': report == null ? null : _serializeWarpReport(report),
    };
  }

  Future<Map<String, Object?>> _handleWarpSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await warpManager.init();

    final enable = params.containsKey('enable')
        ? _requireBool(params, 'enable')
        : null;
    final modeRaw = _optionalString(params, 'mode');
    final mode = (modeRaw != null && modeRaw.isNotEmpty)
        ? parseWarpModeStrict(modeRaw)
        : null;
    final routingRaw = _optionalString(params, 'routingMode');
    final routingMode = (routingRaw != null && routingRaw.isNotEmpty)
        ? parseWarpRoutingModeStrict(routingRaw)
        : null;
    final server = _optionalString(params, 'server');
    final port = _optionalInt(params, 'port');
    if (port != null && (port < 0 || port > 65535)) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'WARP port must be between 0 and 65535 (got $port)',
      );
    }
    final cleanIp = _optionalString(params, 'cleanIp');
    final mtu = _optionalInt(params, 'mtu');
    if (mtu != null && (mtu < 576 || mtu > 65535)) {
      throw ControlRpcException(
        'INVALID_VALUE',
        'WARP MTU must be between 576 and 65535 (got $mtu)',
      );
    }
    final defaultDialerProxy = _optionalString(params, 'defaultDialerProxy');
    final licenseKey = _optionalString(params, 'licenseKey');
    final proxyName = _optionalString(params, 'proxyName');
    final dedicatedGroupName = _optionalString(params, 'dedicatedGroupName');
    final udp = params.containsKey('udp') ? _requireBool(params, 'udp') : null;
    final remoteDnsResolve = params.containsKey('remoteDnsResolve')
        ? _requireBool(params, 'remoteDnsResolve')
        : null;
    final privateKey = _optionalString(params, 'privateKey');
    final publicKey = _optionalString(params, 'publicKey');
    final peerPublicKey = _optionalString(params, 'peerPublicKey');
    final ip = _optionalString(params, 'ip');
    final ipv6 = _optionalString(params, 'ipv6');
    List<int>? reserved;
    if (params.containsKey('reserved')) {
      final rawRes = params['reserved'];
      if (rawRes is List) {
        reserved = rawRes.map((e) {
          final n = e is int ? e : int.tryParse(e.toString().trim());
          if (n == null || n < 0 || n > 255) {
            throw ControlRpcException(
              'INVALID_VALUE',
              'Each WARP reserved byte must be an integer 0..255 (got $e)',
            );
          }
          return n;
        }).toList();
      } else {
        throw const ControlRpcException(
          'INVALID_PARAMS',
          '"reserved" must be a list of 3 byte integers (0..255)',
        );
      }
      if (reserved.length != 3) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          '"reserved" must contain exactly 3 bytes',
        );
      }
    }
    List<String>? customRules;
    if (params.containsKey('customRules')) {
      final raw = params['customRules'];
      if (raw is! List) {
        throw const ControlRpcException(
          'INVALID_PARAMS',
          '"customRules" must be a list of strings',
        );
      }
      customRules = raw
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }

    final preview = warpManager.config.copyWith(
      enable: enable,
      mode: mode,
      routingMode: routingMode,
      proxyName: proxyName,
      dedicatedGroupName: dedicatedGroupName,
      server: server,
      port: port,
      cleanIp: cleanIp,
      mtu: mtu,
      udp: udp,
      remoteDnsResolve: remoteDnsResolve,
      privateKey: privateKey,
      publicKey: publicKey,
      peerPublicKey: peerPublicKey,
      ip: ip,
      ipv6: ipv6,
      reserved: reserved,
      defaultDialerProxy: defaultDialerProxy,
      licenseKey: licenseKey,
      customRules: customRules,
    );

    if (flags.dryRun) {
      return {
        'dryRun': true,
        'config': _serializeWarpConfig(preview, showSecrets: flags.showSecrets),
      };
    }

    await warpManager.updateConfig((_) => preview);
    if (enable == true && warpManager.config.privateKey.trim().isEmpty) {
      final registered = await warpManager.registerCloudflareAccount();
      if (!registered) {
        throw const ControlRpcException(
          'WARP_REGISTER_FAILED',
          'WARP config saved, but automatic Cloudflare WARP account registration failed',
          hint: 'Retry with "fluxora-cli warp register" or supply keys explicitly.',
        );
      }
    }
    return {
      'config': _serializeWarpConfig(
        warpManager.config,
        showSecrets: flags.showSecrets,
      ),
    };
  }

  Future<Map<String, Object?>> _handleWarpProbe() async {
    _requireController();
    await warpManager.init();
    final report = await warpManager.checkWarpStatus();
    return _serializeWarpReport(report);
  }

  Future<Map<String, Object?>> _handleWarpRegister(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    _requireController();
    await warpManager.init();
    final license = _optionalString(params, 'license');
    if (flags.dryRun) {
      return {'dryRun': true, 'hasLicense': license != null && license.isNotEmpty};
    }
    final ok = await warpManager.registerCloudflareAccount(license: license);
    if (!ok) {
      throw const ControlRpcException(
        'WARP_REGISTER_FAILED',
        'Cloudflare WARP account registration failed',
      );
    }
    return {
      'registered': true,
      'config': _serializeWarpConfig(
        warpManager.config,
        showSecrets: flags.showSecrets,
      ),
    };
  }

  // ── Scripts (unsafe-gated for execution/writes) ──────────────────────────

  Future<Map<String, Object?>> _handleScriptList(_RpcFlags flags) async {
    final controller = _requireController();
    final scriptProps = controller.ref.read(scriptStateProvider);
    return {
      'currentId': scriptProps.realId,
      'scripts': [
        for (final s in scriptProps.scripts)
          {
            'id': s.id,
            'label': s.label,
            'isCurrent': s.id == scriptProps.realId,
            if (s.url != null && s.url!.isNotEmpty)
              'url': redactUrl(s.url!, showSecrets: flags.showSecrets),
            'compatible': s.compatible,
            'digest': s.digest,
          },
      ],
    };
  }

  Script _resolveScript(ScriptProps props, String target) {
    final match = props.scripts
        .where((s) => s.id == target || s.label == target)
        .firstOrNull;
    if (match == null) {
      throw ControlRpcException(
        'SCRIPT_NOT_FOUND',
        'Script "$target" not found',
      );
    }
    return match;
  }

  Future<Map<String, Object?>> _handleScriptUse(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    final controller = _requireController();
    final ref = controller.ref;
    final target = _optionalString(params, 'target') ?? '';
    final props = ref.read(scriptStateProvider);

    if (target.isEmpty || target.toLowerCase() == 'none') {
      if (flags.dryRun) {
        return {'dryRun': true, 'currentId': null};
      }
      await _withoutNeedSetupListener(() async {
        if (props.currentId != null) {
          ref.read(scriptStateProvider.notifier).setId(props.currentId!);
        }
      });
      await controller.savePreferences();
      if (clashCore.hasLiveProcess && ref.read(currentProfileProvider) != null) {
        await controller.applyProfile(silence: true);
      }
      return {'currentId': null};
    }

    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Activating a JavaScript override script requires --allow-unsafe',
        hint: 'Re-run with --allow-unsafe to enable script execution.',
      );
    }

    final script = _resolveScript(props, target);
    if (flags.dryRun) {
      return {'dryRun': true, 'currentId': script.id, 'label': script.label};
    }
    await _withoutNeedSetupListener(() async {
      if (props.currentId != script.id) {
        ref.read(scriptStateProvider.notifier).setId(script.id);
      }
    });
    await controller.savePreferences();
    if (clashCore.hasLiveProcess && ref.read(currentProfileProvider) != null) {
      await controller.applyProfile(silence: true);
    }
    return {'currentId': script.id, 'label': script.label};
  }

  Future<Map<String, Object?>> _handleScriptSet(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Creating or modifying JavaScript override scripts requires --allow-unsafe',
        hint: 'Re-run with --allow-unsafe if you intentionally trust this script.',
      );
    }
    final controller = _requireController();
    final ref = controller.ref;
    final label = _requireString(params, 'label');
    final filePath = _optionalString(params, 'file');
    final inlineContent = _optionalString(params, 'content');
    final use = params['use'] == true;

    final String content;
    if (filePath != null && filePath.isNotEmpty) {
      final file = File(filePath);
      if (!await file.exists()) {
        throw ControlRpcException(
          'FILE_NOT_FOUND',
          'Script file does not exist: $filePath',
        );
      }
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size > _maxScriptImportBytes) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          'Script file must be a regular file under 2 MiB',
        );
      }
      content = await file.readAsString();
    } else if (inlineContent != null && inlineContent.isNotEmpty) {
      if (utf8.encode(inlineContent).length > _maxScriptImportBytes) {
        throw const ControlRpcException(
          'INVALID_VALUE',
          'Script content exceeds 2 MiB limit',
        );
      }
      content = inlineContent;
    } else {
      throw const ControlRpcException(
        'INVALID_PARAMS',
        'Provide either "file" or "content"',
      );
    }

    final contentBytes = utf8.encode(content).length;
    if (flags.dryRun) {
      return {
        'dryRun': true,
        'label': label,
        'bytes': contentBytes,
        'use': use,
      };
    }

    final props = ref.read(scriptStateProvider);
    final existing = props.scripts.where((s) => s.label == label).firstOrNull;
    if (existing != null) {
      final oldContent = await existing.readContent();
      if (oldContent.isNotEmpty && oldContent != content) {
        JavaScriptRuntimeManager.invalidateCachedOptions(oldContent);
      }
    }
    final base = existing ?? Script.create(label: label);
    final stored = await base.writeContent(content);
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
      'id': stored.id,
      'label': stored.label,
      'digest': stored.digest,
      'isCurrent': ref.read(scriptStateProvider).currentId == stored.id,
    };
  }

  Future<Map<String, Object?>> _handleScriptDelete(
    Map<String, Object?> params,
    _RpcFlags flags,
  ) async {
    if (!flags.allowUnsafe) {
      throw const ControlRpcException(
        'UNSAFE_OPERATION_DENIED',
        'Deleting override scripts requires --allow-unsafe',
      );
    }
    final controller = _requireController();
    final ref = controller.ref;
    final target = _requireString(params, 'target');
    final props = ref.read(scriptStateProvider);
    final script = _resolveScript(props, target);
    if (flags.dryRun) {
      return {'dryRun': true, 'id': script.id, 'label': script.label};
    }
    final wasCurrent = props.currentId == script.id;
    await _withoutNeedSetupListener(() async {
      await ref.read(scriptStateProvider.notifier).del(script.label);
    });
    await controller.savePreferences();
    if (wasCurrent &&
        clashCore.hasLiveProcess &&
        ref.read(currentProfileProvider) != null) {
      await controller.applyProfile(silence: true);
    }
    return {'deletedId': script.id, 'deletedLabel': script.label};
  }

  // ── Logs ─────────────────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleLogsList(
    Map<String, Object?> params,
  ) async {
    _requireController();
    final limit = (_optionalInt(params, 'limit') ?? 100).clamp(1, 1000);
    final levelFilter = _optionalString(params, 'level')?.toLowerCase();
    final query = _optionalString(params, 'query')?.toLowerCase();

    final coreLogs = clashCore.hasLiveProcess
        ? await clashCore.getLogs()
        : const <Log>[];
    final appLogs = List<Log>.from(globalState.appState.logs.list);
    final seen = <String>{};
    var logs = <Log>[];
    for (final entry in [...coreLogs, ...appLogs]) {
      final key = '${entry.dateTime}|${entry.logLevel.name}|${entry.payload}';
      if (seen.add(key)) {
        logs.add(entry);
      }
    }
    logs.sort((a, b) => a.dateTime.compareTo(b.dateTime));
    if (levelFilter != null && levelFilter.isNotEmpty) {
      logs = logs
          .where((l) => l.logLevel.name.toLowerCase() == levelFilter)
          .toList();
    }
    if (query != null && query.isNotEmpty) {
      logs = logs
          .where((l) => l.payload.toLowerCase().contains(query))
          .toList();
    }
    final total = logs.length;
    final tail = logs.length > limit ? logs.sublist(logs.length - limit) : logs;
    return {
      'total': total,
      'returned': tail.length,
      'logs': [
        for (final l in tail)
          {
            'time': l.dateTime,
            'level': l.logLevel.name,
            'payload': l.payload,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _handleLogsClear() async {
    final controller = _requireController();
    clashCore.clearLogs();
    controller.ref.read(logsProvider.notifier).clearLogs();
    return {'cleared': true};
  }

  // ── App Lifecycle ────────────────────────────────────────────────────────

  Future<Map<String, Object?>> _handleAppShow() async {
    final target = window;
    if (target == null) {
      throw const ControlRpcException(
        'WINDOW_UNAVAILABLE',
        'Desktop window manager is not available',
      );
    }
    await target.show();
    return {'shown': true};
  }

  Future<Map<String, Object?>> _handleAppRestart() async {
    final controller = _requireController();
    unawaited(
      Future<void>.delayed(
        const Duration(milliseconds: 50),
        controller.restartApp,
      ),
    );
    return {'restarting': true};
  }

  Future<Map<String, Object?>> _handleAppExit() async {
    final controller = _requireController();
    unawaited(
      Future<void>.delayed(
        const Duration(milliseconds: 50),
        controller.handleExit,
      ),
    );
    return {'exiting': true};
  }

  // ── Serializers & Param Helpers ──────────────────────────────────────────

  static Map<String, Object?> _serializeSysProxy({
    required bool desired,
    required int desiredPort,
    required SystemProxyReadback readback,
  }) => {
    'desired': desired,
    'desiredPort': desiredPort,
    'actual': readback.actualState.name,
    'host': readback.host,
    'port': readback.port,
    'matched': readback.matchesDesired(
      desiredEnabled: desired,
      desiredPort: desiredPort,
    ),
    'unsupported': readback.unsupported,
    if (readback.error != null) 'error': readback.error,
  };

  static Map<String, Object?> _serializeTun({
    required bool desired,
    required TunReadback readback,
  }) => {
    'desired': desired,
    'actual': readback.actualState.name,
    'interfaceName': readback.interfaceName,
    'matched': readback.matchesDesired(desiredEnabled: desired),
    'unsupported': readback.unsupported,
    if (readback.error != null) 'error': readback.error,
  };

  static Map<String, Object?> _serializeProfile(
    Profile profile, {
    required bool isCurrent,
    required bool showSecrets,
  }) => {
    'id': profile.id,
    'label': profile.label ?? profile.id,
    'type': profile.type.name,
    'isCurrent': isCurrent,
    if (profile.url.isNotEmpty)
      'url': redactUrl(profile.url, showSecrets: showSecrets),
    if (profile.portalUrl.isNotEmpty)
      'portalUrl': redactUrl(profile.portalUrl, showSecrets: showSecrets),
    if (profile.portalLabel.isNotEmpty) 'portalLabel': profile.portalLabel,
    if (profile.portalSource != ProfilePortalSource.unset)
      'portalSource': profile.portalSource.name,
    'autoUpdate': profile.autoUpdate,
    'autoUpdateMinutes': profile.autoUpdateDuration.inMinutes,
    'lastUpdateDate': profile.lastUpdateDate?.toUtc().toIso8601String(),
    'overrideRulesEnabled': profile.overrideData.enable,
    'overrideRulesType': profile.overrideData.rule.type.name,
    'overrideRulesCount': profile.overrideData.rule.rules.length,
    'hasAgeSecretKey': (profile.ageSecretKey ?? '').isNotEmpty,
    if (showSecrets && (profile.ageSecretKey ?? '').isNotEmpty)
      'ageSecretKey': profile.ageSecretKey,
    'useScriptOverride': profile.useScriptOverride,
    'scriptId': ?profile.scriptId,
    'joinAggregate': profile.joinAggregate,
    if (profile.aggregateAlias.isNotEmpty)
      'aggregateAlias': profile.aggregateAlias,
    if (profile.groupSwitches.isNotEmpty)
      'groupSwitches': profile.groupSwitches,
    if (profile.subscriptionInfo != null)
      'subscriptionInfo': {
        'upload': profile.subscriptionInfo!.upload,
        'download': profile.subscriptionInfo!.download,
        'total': profile.subscriptionInfo!.total,
        'expire': profile.subscriptionInfo!.expire,
      },
  };

  static Map<String, Object?> _serializeFixedRoute(FixedProxyRoute r) {
    final last = fixedProxyRoutes.lastCheck(r.port);
    return {
      'port': r.port,
      'name': r.name,
      'enabled': r.enabled,
      'listener': r.listener,
      'hops': [
        for (final h in r.hops) {'source': h.source, 'node': h.node},
      ],
      'issue': fixedProxyRoutes.issueFor(r.port),
      if (last != null)
        'lastCheck': {
          'time': last.time.toUtc().toIso8601String(),
          'latencyMs': last.latencyMs,
          'latencyError': last.latencyError?.name,
          'exitError': last.exitError?.name,
          'exitIp': last.exit?.ip,
          'exitCountry': last.exit?.countryCode,
        },
    };
  }

  static Map<String, Object?> _serializeLandingProxy(
    LandingProxy lp, {
    required bool showSecrets,
  }) => {
    'id': lp.id,
    'name': lp.name,
    'protocol': lp.protocol.name,
    'server': lp.server,
    'port': lp.port,
    'username': lp.username,
    'password': redactSecret(lp.password, showSecrets: showSecrets),
    if (lp.cipher != null && lp.cipher!.isNotEmpty) 'cipher': lp.cipher,
    'tls': lp.tls,
    if (lp.sni != null && lp.sni!.isNotEmpty) 'sni': lp.sni,
    'udp': lp.udp,
    if (lp.dialerProxy != null && lp.dialerProxy!.isNotEmpty)
      'dialerProxy': lp.dialerProxy,
    'enable': lp.enable,
  };

  static Map<String, Object?> _serializeChainConfig(
    ChainProxyConfig c, {
    required bool showSecrets,
  }) => {
    'enable': c.enable,
    'hopMode': c.hopMode.name,
    'defaultDialerProxy': c.defaultDialerProxy,
    'hop1Node': c.hop1Node,
    'frontHops': c.frontHops,
    'effectiveFrontHops': c.effectiveFrontHops,
    'hop2Node': c.hop2Node,
    'hop3Node': c.hop3Node,
    'effectiveExitNode': c.effectiveExitNode,
    'dedicatedGroupName': c.dedicatedGroupName,
    'autoInjectGroups': c.autoInjectGroups,
    'createDedicatedGroup': c.createDedicatedGroup,
    'preventDnsLeak': c.preventDnsLeak,
    'preventWebRtcLeak': c.preventWebRtcLeak,
    'landingProxies': [
      for (final lp in c.landingProxies)
        _serializeLandingProxy(lp, showSecrets: showSecrets),
    ],
  };

  static Map<String, Object?> _serializeWarpConfig(
    WarpConfig c, {
    required bool showSecrets,
  }) => {
    'enable': c.enable,
    'mode': c.mode.name,
    'routingMode': c.routingMode.name,
    'proxyName': c.proxyName,
    'dedicatedGroupName': c.dedicatedGroupName,
    'server': c.server,
    'port': c.port,
    'cleanIp': c.cleanIp,
    'effectiveServer': c.effectiveServer,
    'effectivePort': c.effectivePort,
    'mtu': c.mtu,
    'udp': c.udp,
    'remoteDnsResolve': c.remoteDnsResolve,
    'defaultDialerProxy': c.defaultDialerProxy,
    'accountType': c.accountType,
    'hasKeys': c.privateKey.isNotEmpty,
    'privateKey': redactSecret(c.privateKey, showSecrets: showSecrets),
    'publicKey': c.publicKey,
    'peerPublicKey': c.peerPublicKey,
    'ip': c.ip,
    'ipv6': c.ipv6,
    'reserved': c.reserved,
    'noise': {
      'count': c.noiseCount,
      'mode': c.noiseMode,
      'size': c.noiseSize,
      'delay': c.noiseDelay,
    },
    'accountId': c.accountId,
    'accountToken': redactSecret(c.accountToken, showSecrets: showSecrets),
    'licenseKey': redactSecret(c.licenseKey, showSecrets: showSecrets),
    'customRules': c.customRules,
  };

  static Map<String, Object?> _serializeWarpReport(WarpStatusReport report) => {
    'isSuccess': report.isSuccess,
    'isWarpActive': report.isWarpActive,
    'warpType': report.warpType,
    'ip': report.ip,
    'colo': report.colo,
    'loc': report.loc,
    'latencyMs': report.latencyMs,
    'isGoogleAntiRedirect': report.isGoogleAntiRedirect,
    'googleStatus': report.googleStatus,
    'testedAt': report.testedAt.toUtc().toIso8601String(),
  };

  @visibleForTesting
  static Future<String> redactYamlText(String raw) =>
      _ControlRpcExtended.redactYamlTextStatic(raw);

  @visibleForTesting
  static Map<String, Object?> redactProxyMap(
    Map<String, dynamic> map, {
    required bool showSecrets,
  }) => _ControlRpcExtended.redactProxyMapStatic(
    map,
    showSecrets: showSecrets,
  );

  static String _requireString(Map<String, Object?> params, String key) {
    final value = params[key]?.toString().trim() ?? '';
    if (value.isEmpty) {
      throw ControlRpcException(
        'INVALID_PARAMS',
        'Missing required parameter "$key"',
      );
    }
    return value;
  }

  static String? _optionalString(Map<String, Object?> params, String key) {
    if (!params.containsKey(key) || params[key] == null) return null;
    return params[key].toString().trim();
  }

  static bool _requireBool(Map<String, Object?> params, String key) {
    final raw = params[key];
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
      'INVALID_PARAMS',
      'Parameter "$key" must be a boolean (true/false)',
    );
  }

  static int _requireInt(Map<String, Object?> params, String key) {
    final v = _optionalInt(params, key);
    if (v == null) {
      throw ControlRpcException(
        'INVALID_PARAMS',
        'Missing or invalid integer parameter "$key"',
      );
    }
    return v;
  }

  static int? _optionalInt(Map<String, Object?> params, String key) {
    if (!params.containsKey(key) || params[key] == null) return null;
    final raw = params[key];
    if (raw is int) return raw;
    if (raw is num && raw == raw.toInt()) return raw.toInt();
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return null;
      final parsed = int.tryParse(trimmed);
      if (parsed != null) return parsed;
    }
    throw ControlRpcException(
      'INVALID_PARAMS',
      'Parameter "$key" must be an integer',
    );
  }
}

final controlRpcService = ControlRpcService.instance;
