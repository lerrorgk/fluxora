import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxora/common/common.dart';
import 'package:fluxora/common/external_control.dart';
import 'package:fluxora/enum/enum.dart';
import 'package:fluxora/models/models.dart';
import 'package:fluxora/services/control_setting_registry.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.dir);

  final Directory dir;

  @override
  Future<String?> getTemporaryPath() async => dir.path;

  @override
  Future<String?> getApplicationSupportPath() async => dir.path;

  @override
  Future<String?> getLibraryPath() async => dir.path;

  @override
  Future<String?> getApplicationDocumentsPath() async => dir.path;

  @override
  Future<String?> getExternalStoragePath() async => dir.path;

  @override
  Future<List<String>?> getExternalCachePaths() async => [dir.path];

  @override
  Future<List<String>?> getExternalStoragePaths({
    StorageDirectory? type,
  }) async => [dir.path];

  @override
  Future<String?> getDownloadsPath() async => dir.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory sandbox;

  setUpAll(() {
    sandbox = Directory.systemTemp.createTempSync('fluxora_rpc_test_');
    PathProviderPlatform.instance = _FakePathProviderPlatform(sandbox);
  });

  tearDownAll(() async {
    try {
      await sandbox.delete(recursive: true);
    } catch (_) {}
  });

  group('ExternalControl RPC transport', () {
    setUp(() {
      ExternalControl.onRpcForTest = null;
      ExternalControl.onCommandRoutedForTest = null;
    });

    tearDown(() async {
      ExternalControl.onRpcForTest = null;
      ExternalControl.onCommandRoutedForTest = null;
      await ExternalControl.stop();
    });

    test('round-trips JSON-RPC request over authenticated control channel', () async {
      ExternalControl.onRpcForTest = (req) async => {
        'ok': true,
        'data': {
          'echoMethod': req['method'],
          'echoParams': req['params'],
        },
      };

      await ExternalControl.start();
      final res = await ExternalControl.sendRpc({
        'id': 'req-1',
        'method': 'status',
        'params': {'detail': true},
      });

      expect(res['v'], ExternalControl.rpcProtocolVersion);
      expect(res['id'], 'req-1');
      expect(res['ok'], isTrue);
      final data = res['data'] as Map<String, Object?>;
      expect(data['echoMethod'], 'status');
      expect((data['echoParams'] as Map)['detail'], isTrue);
    });

    test('rejects unsupported protocol version cleanly', () async {
      ExternalControl.onRpcForTest = (req) async => {'ok': true, 'data': {}};

      await ExternalControl.start();
      final res = await ExternalControl.sendRpc({
        'v': 99,
        'id': 'bad-ver',
        'method': 'status',
      });

      expect(res['ok'], isFalse);
      final err = res['error'] as Map<String, Object?>;
      expect(err['code'], 'UNSUPPORTED_VERSION');
    });

    test('rejects unauthenticated TCP RPC request', () async {
      final previousDataDir = appPath.dataDir;
      if (!Platform.isWindows) {
        // A path beyond the Unix socket length limit forces the TCP fallback.
        final dir = await Directory(
          '${sandbox.path}/${List.filled(150, 'x').join()}',
        ).create();
        appPath.dataDir = Completer<Directory>()..complete(dir);
        addTearDown(() async {
          await ExternalControl.stop();
          appPath.dataDir = previousDataDir;
        });
      }
      ExternalControl.onRpcForTest = (req) async => {'ok': true, 'data': {}};

      await ExternalControl.start();
      final portFile = File(await appPath.controlPortFilePath);
      if (!Platform.isWindows) {
        expect(portFile.statSync().mode & 0x1ff, 0x180); // 0600
      }
      final authorized = await ExternalControl.sendRpc({
        'id': '1',
        'method': 'status',
      });
      expect(authorized['ok'], isTrue);
      final lines = portFile.readAsLinesSync();
      portFile.writeAsStringSync('${lines.first}\nwrong-token\n');

      await expectLater(
        ExternalControl.sendRpc({'id': '1', 'method': 'status'}),
        throwsA(
          isA<ExternalControlException>()
              .having((e) => e.failure, 'failure', ExternalControlFailure.rejected)
              .having((e) => e.detail, 'detail', contains('unauthorized')),
        ),
      );
    });

    test('rejects invalid JSON, invalid requests, unavailable RPC, and oversized lines cleanly', () async {
      await ExternalControl.start();

      // 1. No RPC handler registered -> RPC_UNAVAILABLE.
      final unavailable = await ExternalControl.sendRpc({
        'id': 'u1',
        'method': 'status',
      });
      expect(unavailable['ok'], isFalse);
      expect((unavailable['error'] as Map)['code'], 'RPC_UNAVAILABLE');

      // 2. Register handler that throws -> INTERNAL_ERROR.
      ExternalControl.onRpcForTest = (req) async {
        if (req['method'] == 'boom') {
          throw StateError('simulated crash');
        }
        return {'ok': true, 'data': {'echo': req['method']}};
      };

      final boom = await ExternalControl.sendRpc({'id': 'b1', 'method': 'boom'});
      expect(boom['ok'], isFalse);
      expect((boom['error'] as Map)['code'], 'INTERNAL_ERROR');

      // 3. Raw oversized line (>4 MiB) -> PAYLOAD_TOO_LARGE, and server stays healthy after.
      Future<String> sendRawLine(String rawLine) async {
        if (Platform.isWindows) {
          final portFile = File(await appPath.controlPortFilePath);
          final lines = portFile.readAsLinesSync();
          final port = int.parse(lines[0].trim());
          final token = lines[1].trim();
          final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
          try {
            socket.write('$token $rawLine\n');
            await socket.flush();
            final bytes = <int>[];
            await for (final chunk in socket) {
              bytes.addAll(chunk);
              if (chunk.contains(10)) break;
            }
            return String.fromCharCodes(bytes).trim();
          } finally {
            await socket.close();
          }
        } else {
          final sockPath = await appPath.controlSocketPath;
          final socket = await Socket.connect(
            InternetAddress(sockPath, type: InternetAddressType.unix),
            0,
          );
          try {
            socket.write('$rawLine\n');
            await socket.flush();
            final bytes = <int>[];
            await for (final chunk in socket) {
              bytes.addAll(chunk);
              if (chunk.contains(10)) break;
            }
            return String.fromCharCodes(bytes).trim();
          } finally {
            await socket.close();
          }
        }
      }

      final badJsonReply = await sendRawLine('rpc {not-json');
      expect(badJsonReply, contains('INVALID_JSON'));

      final oversized = 'rpc {"v":1,"id":"big","method":"status","params":{"pad":"${'a' * (ExternalControl.maxRpcLineLength + 512)}"}}';
      final tooLargeReply = await sendRawLine(oversized);
      expect(tooLargeReply, contains('PAYLOAD_TOO_LARGE'));

      // Server remains usable after rejecting an oversized line.
      final healthy = await ExternalControl.sendRpc({'id': 'ok1', 'method': 'ping'});
      expect(healthy['ok'], isTrue);
      expect((healthy['data'] as Map)['echo'], 'ping');
    });
  });

  group('ControlSettingRegistry', () {
    final baseConfig = Config(themeProps: defaultThemeProps);
    final registry = ControlSettingRegistry.instance;

    test('applies atomic multi-key batch and computes highest effect', () {
      final result = registry.evaluatePatch(
        baseConfig,
        {
          'clash.mixedPort': 17890,
          'clash.mode': 'global',
          'clash.dns.enhancedMode': 'fake-ip',
          'override.dns': true,
        },
        allowUnsafe: false,
        showSecrets: false,
      );

      expect(result.hasChanges, isTrue);
      expect(result.effect, SettingApplyEffect.applyProfile);
      expect(result.config.patchClashConfig.mixedPort, 17890);
      expect(result.config.patchClashConfig.mode, Mode.global);
      expect(result.config.patchClashConfig.dns.enhancedMode, DnsMode.fakeIp);
      expect(result.config.overrideDns, isTrue);
    });

    test('denies unsafe operations without --allow-unsafe and allows with flag', () {
      expect(
        () => registry.evaluatePatch(
          baseConfig,
          {'clash.allowLan': true},
          allowUnsafe: false,
          showSecrets: false,
        ),
        throwsA(
          isA<ControlRpcException>().having(
            (e) => e.code,
            'code',
            'UNSAFE_OPERATION_DENIED',
          ),
        ),
      );

      final allowed = registry.evaluatePatch(
        baseConfig,
        {'clash.allowLan': true},
        allowUnsafe: true,
        showSecrets: false,
      );
      expect(allowed.config.patchClashConfig.allowLan, isTrue);

      // Disabling allowLan is safe even without --allow-unsafe.
      final disable = registry.evaluatePatch(
        allowed.config,
        {'clash.allowLan': false},
        allowUnsafe: false,
        showSecrets: false,
      );
      expect(disable.config.patchClashConfig.allowLan, isFalse);
    });

    test('redacts secrets unless --show-secrets is set', () {
      final withSecret = baseConfig.copyWith.patchClashConfig(
        secret: 'top-secret-token',
        authentication: ['alice:supersecret'],
      );
      final secretDef = registry.lookup('clash.secret')!;
      final authDef = registry.lookup('clash.authentication')!;

      expect(
        secretDef.readForOutput(withSecret, showSecrets: false),
        '<redacted>',
      );
      expect(
        secretDef.readForOutput(withSecret, showSecrets: true),
        'top-secret-token',
      );
      expect(
        authDef.readForOutput(withSecret, showSecrets: false),
        ['<redacted>'],
      );
      expect(
        redactUrl(
          'https://user:pass@sub.example.com/api/v1?token=secret123#frag',
          showSecrets: false,
        ),
        'https://<redacted>@sub.example.com/api/v1?<redacted>#<redacted>',
      );
    });

    test('rejects bare ::1 in network.bypassDomain and invalid regex', () {
      expect(
        () => registry.evaluatePatch(
          baseConfig,
          {'network.bypassDomain': ['localhost', '::1']},
          allowUnsafe: false,
          showSecrets: false,
        ),
        throwsA(
          isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE'),
        ),
      );

      expect(
        () => registry.evaluatePatch(
          baseConfig,
          {'app.nodeExcludeFilter': '[unclosed'},
          allowUnsafe: false,
          showSecrets: false,
        ),
        throwsA(
          isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE'),
        ),
      );
    });

    test('applies Tier 2 sniffer, DNS fallbackFilter, experimental, geoXUrl and app settings', () {
      final result = registry.evaluatePatch(
        baseConfig,
        {
          'clash.redirPort': 7892,
          'clash.tproxyPort': 7893,
          'clash.geoXUrl.mmdb': 'https://example.com/geoip.metadb',
          'clash.dns.cacheAlgorithm': 'lru',
          'clash.dns.fakeIpRangeV6': 'fc00::/18',
          'clash.dns.directNameserverFollowPolicy': true,
          'clash.dns.fallbackLazyQuery': true,
          'clash.dns.fallbackFilter.geoip': true,
          'clash.dns.fallbackFilter.geoipCode': 'JP',
          'clash.dns.fallbackFilter.ipcidr': ['240.0.0.0/4'],
          'clash.dns.fallbackFilter.domain': ['+.google.com'],
          'clash.sniffer.skipSrcAddress': ['10.0.0.0/8'],
          'clash.sniffer.skipDstAddress': ['192.168.0.0/16'],
          'clash.sniffer.sniff': {
            'HTTP': {
              'ports': ['80', '8080-8880'],
              'override-destination': true,
            },
            'TLS': {
              'ports': ['443'],
            },
          },
          'clash.experimental.quicGoDisableGso': false,
          'clash.experimental.quicGoDisableEcn': false,
          'clash.experimental.dialerIp4pConvert': true,
          'vpn.smartAutoStop': true,
          'vpn.smartAutoStopNetworks': '192.168.1.0/24,gateway:10.0.0.1',
          'vpn.storeFix': true,
          'app.recoveryStrategy': 'override',
          'app.enableHighPriority': true,
        },
        allowUnsafe: false,
        showSecrets: false,
      );

      expect(result.hasChanges, isTrue);
      expect(result.effect, SettingApplyEffect.applyProfile);
      final clash = result.config.patchClashConfig;
      expect(clash.redirPort, 7892);
      expect(clash.tproxyPort, 7893);
      expect(clash.geoXUrl.mmdb, 'https://example.com/geoip.metadb');
      expect(clash.dns.cacheAlgorithm, CacheAlgorithm.lru);
      expect(clash.dns.fakeIpRangeV6, 'fc00::/18');
      expect(clash.dns.directNameserverFollowPolicy, isTrue);
      expect(clash.dns.fallbackLazyQuery, isTrue);
      expect(clash.dns.fallbackFilter.geoip, isTrue);
      expect(clash.dns.fallbackFilter.geoipCode, 'JP');
      expect(clash.dns.fallbackFilter.ipcidr, ['240.0.0.0/4']);
      expect(clash.dns.fallbackFilter.domain, ['+.google.com']);
      expect(clash.sniffer.skipSrcAddress, ['10.0.0.0/8']);
      expect(clash.sniffer.sniff['HTTP']?.overrideDest, isTrue);
      expect(clash.sniffer.sniff['TLS']?.ports, ['443']);
      expect(clash.experimental.quicGoDisableGso, isFalse);
      expect(clash.experimental.dialerIp4pConvert, isTrue);
      expect(result.config.vpnProps.smartAutoStop, isTrue);
      expect(result.config.vpnProps.storeFix, isTrue);
      expect(result.config.appSetting.recoveryStrategy, RecoveryStrategy.override);
      expect(result.config.appSetting.enableHighPriority, isTrue);
    });

    test('validates Tier 2 URLs, ports, and smartAutoStopNetworks rules', () {
      expect(
        () => registry.evaluatePatch(
          baseConfig,
          {'clash.geoXUrl.geosite': 'ftp://invalid.example/geosite.dat'},
          allowUnsafe: false,
          showSecrets: false,
        ),
        throwsA(
          isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE'),
        ),
      );

      expect(
        () => registry.evaluatePatch(
          baseConfig,
          {'clash.tproxyPort': 70000},
          allowUnsafe: false,
          showSecrets: false,
        ),
        throwsA(
          isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE'),
        ),
      );

      expect(
        () => registry.evaluatePatch(
          baseConfig,
          {'vpn.smartAutoStopNetworks': 'not-an-ip-cidr'},
          allowUnsafe: false,
          showSecrets: false,
        ),
        throwsA(
          isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE'),
        ),
      );
    });

    test('validates new settings, unsafe guards, port collisions, and apply effects', () {
      // Unsafe guards on externalController=open, secret, authentication, vpn.networkFix=true
      for (final patch in <Map<String, Object?>>[
        {'clash.externalController': 'open'},
        {'clash.secret': 'new-secret'},
        {'clash.authentication': ['u:p']},
        {'vpn.networkFix': true},
      ]) {
        expect(
          () => registry.evaluatePatch(
            baseConfig,
            patch,
            allowUnsafe: false,
            showSecrets: false,
          ),
          throwsA(
            isA<ControlRpcException>().having(
              (e) => e.code,
              'code',
              'UNSAFE_OPERATION_DENIED',
            ),
          ),
          reason: 'Expected UNSAFE_OPERATION_DENIED for $patch',
        );
      }

      // Inbound port collision detection
      expect(
        () => registry.evaluatePatch(
          baseConfig,
          {'clash.mixedPort': 18080, 'clash.socksPort': 18080},
          allowUnsafe: false,
          showSecrets: false,
        ),
        throwsA(
          isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE'),
        ),
      );

      // TUN MTU minimum 1280 and effect == applyProfile
      expect(
        () => registry.evaluatePatch(
          baseConfig,
          {'clash.tun.mtu': 1200},
          allowUnsafe: false,
          showSecrets: false,
        ),
        throwsA(
          isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE'),
        ),
      );

      for (final key in [
        'clash.tun.mtu',
        'clash.tun.dnsMode',
        'clash.tun.endpointIndependentNat',
        'clash.externalController',
        'vpn.controllerPortFallback',
        'app.healthCheckTimeout',
      ]) {
        expect(
          registry.lookup(key)?.effect,
          SettingApplyEffect.applyProfile,
          reason: 'Expected applyProfile effect for $key',
        );
      }
      expect(registry.lookup('clash.mixedPort')?.touchesSystemProxy, isTrue);

      // New settings patch cleanly
      final next = registry.evaluatePatch(
        baseConfig,
        {
          'clash.externalUiName': 'metacubexd',
          'clash.externalUiUrl': 'https://example.com/ui.zip',
          'vpn.networkFix': true,
          'vpn.trayEnhancement': true,
          'vpn.enableTraySpeed': false,
          'vpn.alwaysShowTitleBar': true,
          'app.pinnedMediaPlatforms': ['Netflix', 'ChatGPT'],
          'app.mediaUnlockRefreshOnNodeChange': true,
          'proxies.concurrencyLimit': 64,
          'proxies.hideTimeoutProxies': true,
          'proxies.showHiddenItems': true,
          'proxies.sortType': 'delay',
          'window.isPinned': true,
        },
        allowUnsafe: true,
        showSecrets: false,
      );
      expect(next.config.patchClashConfig.externalUiName, 'metacubexd');
      expect(next.config.patchClashConfig.externalUiUrl, 'https://example.com/ui.zip');
      expect(next.config.vpnProps.networkFix, isTrue);
      expect(next.config.vpnProps.trayEnhancement, isTrue);
      expect(next.config.vpnProps.enableTraySpeed, isFalse);
      expect(next.config.vpnProps.alwaysShowTitleBar, isTrue);
      expect(next.config.appSetting.pinnedMediaPlatforms, [
        MediaPlatform.netflix,
        MediaPlatform.openai,
      ]);
      expect(next.config.appSetting.mediaUnlockRefreshOnNodeChange, isTrue);
      expect(next.config.proxiesStyle.concurrencyLimit, 64);
      expect(next.config.proxiesStyle.hideTimeoutProxies, isTrue);
      expect(next.config.proxiesStyle.showHiddenItems, isTrue);
      expect(next.config.proxiesStyle.sortType, ProxiesSortType.delay);
      expect(next.config.windowProps.isPinned, isTrue);

      // Batch atomicity: invalid key rejects entire batch without mutating baseConfig
      expect(
        () => registry.evaluatePatch(
          baseConfig,
          {
            'proxies.concurrencyLimit': 100,
            'proxies.sortType': 'nonexistent_sort',
          },
          allowUnsafe: false,
          showSecrets: false,
        ),
        throwsA(
          isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE'),
        ),
      );
      expect(baseConfig.proxiesStyle.concurrencyLimit, isNot(100));
    });
  });
}
