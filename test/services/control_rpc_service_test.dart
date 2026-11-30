import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxora/common/external_control.dart';
import 'package:fluxora/common/node_overrides.dart';
import 'package:fluxora/models/models.dart';
import 'package:fluxora/models/warp_config.dart';
import 'package:fluxora/providers/config.dart';
import 'package:fluxora/services/control_rpc_service.dart';
import 'package:fluxora/services/control_setting_registry.dart';
import 'package:fluxora/state.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _TestPathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _TestPathProvider(this.dir);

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
    sandbox = Directory.systemTemp.createTempSync('fluxora_rpc_svc_test_');
    PathProviderPlatform.instance = _TestPathProvider(sandbox);
  });

  tearDownAll(() async {
    try {
      await sandbox.delete(recursive: true);
    } catch (_) {}
  });

  group('ControlRpcService envelope, schema, and validation', () {
    test('rejects empty method, non-map params, unknown method, and uninitialized controller', () async {
      final emptyMethod = await controlRpcService.handleRequest({
        'id': '1',
        'method': '',
      });
      expect(emptyMethod['ok'], isFalse);
      expect((emptyMethod['error'] as Map)['code'], 'INVALID_REQUEST');

      final badParams = await controlRpcService.handleRequest({
        'id': '2',
        'method': 'status',
        'params': ['not-a-map'],
      });
      expect(badParams['ok'], isFalse);
      expect((badParams['error'] as Map)['code'], 'INVALID_PARAMS');

      final unknown = await controlRpcService.handleRequest({
        'id': '3',
        'method': 'does.not.exist',
      });
      expect(unknown['ok'], isFalse);
      expect((unknown['error'] as Map)['code'], 'UNKNOWN_METHOD');

      final notReady = await controlRpcService.handleRequest({
        'id': '4',
        'method': 'status',
      });
      expect(notReady['ok'], isFalse);
      expect((notReady['error'] as Map)['code'], 'APP_NOT_READY');
    });

    test('schema lists all RPC methods including new additions and forceLoopback setting', () async {
      final res = await controlRpcService.handleRequest({
        'id': 'schema-1',
        'method': 'schema',
      });
      expect(res['v'], ExternalControl.rpcProtocolVersion);
      expect(res['ok'], isTrue);
      final data = res['data'] as Map<String, Object?>;
      final methods = (data['methods'] as List).cast<String>();
      for (final expected in const [
        'core.gc',
        'core.health',
        'profile.reorder',
        'profile.export',
        'profile.age',
        'aggregate.report',
        'fixed.retry',
        'chain.landing.import',
        'chain.landing.prune',
        'chain.landing.checkResidential',
        'chain.supportPackage',
        'script.get',
        'script.sync',
        'script.options',
        'system.helper.action',
        'app.localIp',
        'app.checkUpdate',
      ]) {
        expect(methods, contains(expected));
      }
      final settings = (data['settings'] as List).cast<Map<String, Object?>>();
      final keys = settings.map((s) => s['key']).toSet();
      expect(keys, contains('clash.forceLoopbackController'));
      expect(keys, contains('vpn.networkFix'));
      expect(keys, contains('proxies.concurrencyLimit'));
      expect(keys, contains('window.isPinned'));
    });
  });

  group('Secret redaction (YAML & proxy maps)', () {
    test('redacts block-style, flow-style, authentication lists, and URL credentials in YAML', () async {
      const yaml = '''
secret: "my-api-secret"
authentication:
  - "alice:hunter2"
  - bob:secretpass
proxies:
  - {name: FlowNode, type: vless, server: 1.2.3.4, port: 443, uuid: "11111111-2222-3333-4444-555555555555", password: inlineSecret, token: tok123}
  - name: BlockNode
    type: wireguard
    private-key: wg-priv-key-value
proxy-providers:
  sub:
    url: https://user:pass@sub.example.com/get?token=abc123#frag
''';

      final redacted = await ControlRpcService.redactYamlText(yaml);
      expect(redacted, isNot(contains('my-api-secret')));
      expect(redacted, isNot(contains('hunter2')));
      expect(redacted, isNot(contains('secretpass')));
      expect(redacted, isNot(contains('11111111-2222-3333-4444-555555555555')));
      expect(redacted, isNot(contains('inlineSecret')));
      expect(redacted, isNot(contains('tok123')));
      expect(redacted, isNot(contains('wg-priv-key-value')));
      expect(redacted, isNot(contains('user:pass')));
      expect(redacted, isNot(contains('token=abc123')));
      expect(redacted, contains('FlowNode'));
      expect(redacted, contains('BlockNode'));
      expect(redacted, contains('<redacted>'));
    });

    test('redacts quoted keys, indentless lists, and shared credential aliases', () async {
      const yaml = '''
shared: &credential "name:secret-inline"
first:
  "authentication": [*credential]
second:
  authentication:
  - "name:secret-indentless"
  "private-key": |
    secret-first-line
    secret-next-line
  server: localhost
''';
      final redacted = await ControlRpcService.redactYamlText(yaml);
      expect(redacted, isNot(contains('secret-')));
      expect(redacted, contains('localhost'));
      expect(redacted, contains('<redacted>'));
    });

    test('refuses malformed YAML without echoing its credentials', () async {
      await expectLater(
        ControlRpcService.redactYamlText('authentication: [name:raw-password'),
        throwsA(isA<ControlRpcException>()
            .having((e) => e.code, 'code', 'INVALID_YAML')
            .having((e) => e.message, 'message', isNot(contains('raw-password')))),
      );
    });

    test('redacts nested maps and lists inside proxy maps unless showSecrets is true', () {
      final raw = <String, dynamic>{
        'name': 'WG-1',
        'type': 'wireguard',
        'password': 'pw',
        'peers': [
          {
            'server': '1.2.3.4',
            'pre-shared-key': 'psk-secret',
            'token': 'tok-secret',
          },
        ],
        'ws-opts': {
          'headers': {'Authorization': 'Bearer abc'},
        },
      };

      final redacted = ControlRpcService.redactProxyMap(raw, showSecrets: false);
      expect(redacted['password'], '<redacted>');
      final peers = redacted['peers'] as List;
      final peer0 = peers.first as Map;
      expect(peer0['server'], '1.2.3.4');
      expect(peer0['pre-shared-key'], '<redacted>');
      expect(peer0['token'], '<redacted>');
      final headers = ((redacted['ws-opts'] as Map)['headers'] as Map);
      expect(headers['Authorization'], '<redacted>');

      final revealed = ControlRpcService.redactProxyMap(raw, showSecrets: true);
      expect(revealed['password'], 'pw');
      expect(((revealed['peers'] as List).first as Map)['pre-shared-key'], 'psk-secret');
    });
  });

  group('Strict enum parsers', () {
    test('parseChainHopModeStrict accepts valid aliases and rejects unknown values', () {
      expect(ControlRpcService.parseChainHopModeStrict('twoHop'), ChainHopMode.twoHop);
      expect(ControlRpcService.parseChainHopModeStrict('2hop'), ChainHopMode.twoHop);
      expect(ControlRpcService.parseChainHopModeStrict('threeHop'), ChainHopMode.threeHop);
      expect(ControlRpcService.parseChainHopModeStrict('3hop'), ChainHopMode.threeHop);
      expect(
        () => ControlRpcService.parseChainHopModeStrict('bogus'),
        throwsA(isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE')),
      );
    });

    test('parseChainProtocolStrict, parseWarpModeStrict, parseWarpRoutingModeStrict reject unknown values', () {
      expect(ControlRpcService.parseChainProtocolStrict('socks5'), ChainProxyProtocol.socks5);
      expect(ControlRpcService.parseChainProtocolStrict('shadowsocks'), ChainProxyProtocol.ss);
      expect(
        () => ControlRpcService.parseChainProtocolStrict('invalid-proto'),
        throwsA(isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE')),
      );

      expect(ControlRpcService.parseWarpModeStrict('googleAndAi'), WarpMode.googleAndAi);
      expect(ControlRpcService.parseWarpModeStrict('smart'), WarpMode.googleAndAi);
      expect(ControlRpcService.parseWarpModeStrict('all'), WarpMode.all);
      expect(ControlRpcService.parseWarpModeStrict('custom'), WarpMode.custom);
      expect(
        () => ControlRpcService.parseWarpModeStrict('invalid-mode'),
        throwsA(isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE')),
      );

      expect(ControlRpcService.parseWarpRoutingModeStrict('warpOverProxy'), WarpRoutingMode.warpOverProxy);
      expect(ControlRpcService.parseWarpRoutingModeStrict('proxyOverWarp'), WarpRoutingMode.proxyOverWarp);
      expect(
        () => ControlRpcService.parseWarpRoutingModeStrict('invalid-routing'),
        throwsA(isA<ControlRpcException>().having((e) => e.code, 'code', 'INVALID_VALUE')),
      );
    });
  });

  group('Core state bug regressions', () {
    test('NodeOverrideStore.apply applies renames even with zero field overrides and clearProfile cleans both', () async {
      const profileId = 'test-rename-only-profile';
      await NodeOverrideStore.instance.ensureLoaded();
      await NodeOverrideStore.instance.clearProfile(profileId);
      await NodeOverrideStore.instance.setRename(profileId, 'OldName', 'NewName');

      final config = <String, dynamic>{
        'proxies': [
          {'name': 'OldName', 'type': 'ss', 'server': '1.2.3.4', 'port': 443},
        ],
        'proxy-groups': [
          {
            'name': 'Proxy',
            'type': 'select',
            'proxies': ['OldName'],
          },
        ],
      };

      NodeOverrideStore.instance.apply(profileId, config);
      expect((config['proxies'] as List).first['name'], 'NewName');
      expect(((config['proxy-groups'] as List).first['proxies'] as List).first, 'NewName');

      await NodeOverrideStore.instance.clearProfile(profileId);
      expect(NodeOverrideStore.instance.renameFor(profileId, 'OldName'), isNull);
    });

    test('ScriptState.del clears currentId when deleted script UUID matches currentId', () async {
      final script = Script.create(label: 'my-script.js');
      globalState.config = Config(
        themeProps: defaultThemeProps,
        scriptProps: ScriptProps(
          currentId: script.id,
          scripts: [script],
        ),
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final sub = container.listen(scriptStateProvider, (_, _) {});
      addTearDown(sub.close);

      expect(container.read(scriptStateProvider).currentId, script.id);
      await container.read(scriptStateProvider.notifier).del('my-script.js');
      final after = container.read(scriptStateProvider);
      expect(after.scripts, isEmpty);
      expect(after.currentId, isNull);
    });
  });
}
