import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxora/common/common.dart';
import 'package:fluxora/common/external_control.dart';
import 'package:fluxora/services/control_rpc_service.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _WirePathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _WirePathProvider(this.dir);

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

bool _isGoAvailable() {
  try {
    final res = Process.runSync('go', ['version']);
    return res.exitCode == 0;
  } catch (_) {
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final hasGo = _isGoAvailable();
  late Directory sandbox;
  late Directory binDir;
  late String cliBinary;

  setUpAll(() async {
    sandbox = Directory.systemTemp.createTempSync('fluxora_cli_wire_data_');
    PathProviderPlatform.instance = _WirePathProvider(sandbox);

    if (!hasGo) return;
    binDir = Directory.systemTemp.createTempSync('fluxora_cli_wire_bin_');
    final exeName = Platform.isWindows ? 'fluxora-cli.exe' : 'fluxora-cli';
    cliBinary = p.join(binDir.path, exeName);
    final build = await Process.run(
      'go',
      ['build', '-o', cliBinary, '.'],
      workingDirectory: p.join(Directory.current.path, 'cli'),
      environment: {'CGO_ENABLED': '0'},
    );
    if (build.exitCode != 0) {
      fail('Failed to build fluxora-cli: ${build.stderr}\n${build.stdout}');
    }
  });

  tearDownAll(() async {
    await ExternalControl.stop();
    try {
      await sandbox.delete(recursive: true);
    } catch (_) {}
    if (hasGo) {
      try {
        await binDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  tearDown(() async {
    ExternalControl.onRpcForTest = null;
    await ExternalControl.stop();
  });

  test(
    'real Go fluxora-cli communicates with live Dart ExternalControl + ControlRpcService',
    () async {
      ExternalControl.onRpcForTest = controlRpcService.handleRequest;
      await ExternalControl.start();
      final dataDir = await appPath.homeDirPath;

      // 1. Live schema round-trip through real Dart ControlRpcService.
      final schemaRes = await Process.run(cliBinary, [
        'schema',
        '--data-dir',
        dataDir,
        '--json',
      ]);
      expect(
        schemaRes.exitCode,
        0,
        reason: 'stdout=${schemaRes.stdout}\nstderr=${schemaRes.stderr}',
      );
      final schemaJson =
          jsonDecode(schemaRes.stdout as String) as Map<String, dynamic>;
      expect(schemaJson['ok'], isTrue);
      final schemaData = schemaJson['data'] as Map<String, dynamic>;
      expect(schemaData['protocolVersion'], ExternalControl.rpcProtocolVersion);
      final methods = (schemaData['methods'] as List).cast<String>();
      expect(methods, contains('core.health'));
      expect(methods, contains('profile.age'));
      expect(methods, contains('script.sync'));

      final identity = (schemaData['identity'] as String).toLowerCase();
      final matchingRes = await Process.run(cliBinary, [
        '--identity', identity, '--data-dir', dataDir, '--json', 'schema',
      ]);
      expect(matchingRes.exitCode, 0, reason: matchingRes.stdout as String);

      final reachedMethods = <Object?>[];
      ExternalControl.onRpcForTest = (req) {
        reachedMethods.add(req['method']);
        return controlRpcService.handleRequest(req);
      };
      final wrongIdentity = identity == 'dev' ? 'release' : 'dev';
      final mismatchRes = await Process.run(cliBinary, [
        '--identity', wrongIdentity, '--data-dir', dataDir, '--json',
        'connections', 'close', '--all', '--dry-run',
      ]);
      expect(mismatchRes.exitCode, 4);
      expect((jsonDecode(mismatchRes.stdout as String) as Map)['error'],
          containsPair('code', 'IDENTITY_MISMATCH'));
      expect(reachedMethods, ['schema']);
      ExternalControl.onRpcForTest = controlRpcService.handleRequest;

      for (final command in [
        ['connections', 'close', '--all'],
        ['requests', 'clear'],
        ['traffic', 'reset'],
        ['logs', 'clear'],
        ['app', 'exit'],
        ['app', 'restart'],
      ]) {
        final preview = await Process.run(cliBinary, [
          '--data-dir', dataDir, '--json', '--dry-run', ...command,
        ]);
        expect(preview.exitCode, 0, reason: preview.stdout as String);
        expect(
          (jsonDecode(preview.stdout as String) as Map)['data'],
          containsPair('dryRun', true),
        );
      }

      // 2. APP_NOT_READY maps to exit code 3 (not running / not ready).
      final statusRes = await Process.run(cliBinary, [
        'status',
        '--data-dir',
        dataDir,
        '--json',
      ]);
      expect(statusRes.exitCode, 3);
      final statusJson =
          jsonDecode(statusRes.stdout as String) as Map<String, dynamic>;
      expect(statusJson['ok'], isFalse);
      expect((statusJson['error'] as Map)['code'], 'APP_NOT_READY');

      // 3. UNKNOWN_METHOD maps to exit code 2 (usage / validation error).
      final unknownRes = await Process.run(cliBinary, [
        'rpc',
        'no.such.method',
        '--data-dir',
        dataDir,
        '--json',
      ]);
      expect(unknownRes.exitCode, 2);
      final unknownJson =
          jsonDecode(unknownRes.stdout as String) as Map<String, dynamic>;
      expect((unknownJson['error'] as Map)['code'], 'UNKNOWN_METHOD');

      // 4. Flag & params propagation over the real wire.
      Map<String, Object?>? captured;
      ExternalControl.onRpcForTest = (req) async {
        captured = req;
        return {'ok': true, 'data': {'dryRun': true, 'echo': req['method']}};
      };
      final setRes = await Process.run(cliBinary, [
        'setting',
        'set',
        'clash.allowLan=true',
        '--dry-run',
        '--allow-unsafe',
        '--data-dir',
        dataDir,
        '--json',
      ]);
      expect(setRes.exitCode, 0);
      expect(captured, isNotNull);
      expect(captured!['method'], 'setting.set');
      expect((captured!['flags'] as Map)['dryRun'], isTrue);
      expect((captured!['flags'] as Map)['allowUnsafe'], isTrue);
      expect(((captured!['params'] as Map)['values'] as Map)['clash.allowLan'], isTrue);

      // 5. Wrong TCP session token on Windows maps to exit code 4 (UNAUTHORIZED).
      if (Platform.isWindows) {
        final portFile = File(await appPath.controlPortFilePath);
        final lines = portFile.readAsLinesSync();
        portFile.writeAsStringSync('${lines.first}\nbad-session-token\n');

        final authRes = await Process.run(cliBinary, [
          'schema',
          '--data-dir',
          dataDir,
          '--json',
        ]);
        expect(authRes.exitCode, 4);
        final authJson =
            jsonDecode(authRes.stdout as String) as Map<String, dynamic>;
        expect((authJson['error'] as Map)['code'], 'UNAUTHORIZED');
      }
    },
    skip: !hasGo ? 'go toolchain not installed' : false,
  );
}
