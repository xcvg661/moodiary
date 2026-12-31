import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:moodiary_data/moodiary_data.dart';
import 'package:moodiary_server/src/config.dart';
import 'package:moodiary_server/src/runtime.dart';
import 'package:moodiary_server/src/sync_coordinator.dart';
import 'package:moodiary_storage/moodiary_storage.dart';
import 'package:moodiary_sync/moodiary_sync.dart';
import 'package:moodiary_sync/server.dart';
import 'package:path/path.dart' as p;

/// End-to-end test for the E2EE path against a real WebDAV server (rclone).
///
/// Skipped unless MOODIARY_TEST_WEBDAV_URL is provided:
///   rclone serve webdav /tmp/dav --addr 127.0.0.1:18081 --user moodiary --pass testpass
///   MOODIARY_TEST_WEBDAV_URL=http://127.0.0.1:18081/ \
///   MOODIARY_TEST_WEBDAV_USER=moodiary MOODIARY_TEST_WEBDAV_PASS=testpass \
///   flutter test server/test/e2ee_sync_test.dart
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  final url = Platform.environment['MOODIARY_TEST_WEBDAV_URL'];
  final user = Platform.environment['MOODIARY_TEST_WEBDAV_USER'] ?? '';
  final pass = Platform.environment['MOODIARY_TEST_WEBDAV_PASS'] ?? '';
  const syncPass = 'e2ee-test-passphrase';

  test(
    'unlocks an encrypted WebDAV directory with the passphrase and syncs new diaries',
    skip: url == null || url.isEmpty
        ? 'MOODIARY_TEST_WEBDAV_URL is not set'
        : false,
    () async {
      final temp = await Directory.systemTemp.createTemp('moodiary-e2ee-');
      ServerConfig config({String? passphrase}) => ServerConfig(
        host: '127.0.0.1',
        port: 0,
        apiToken: 'test-token',
        dataDir: temp.path,
        webDir: p.absolute('server/assets/web'),
        appVersion: 'test',
        publicBaseUrl: '',
        mcpEnabled: false,
        mcpPort: 0,
        publicHosts: const {},
        allowedOrigins: const {},
        webdavUrl: url,
        webdavUsername: user,
        webdavPassword: pass,
        syncPassphrase: passphrase,
        syncInterval: const Duration(seconds: 30),
        syncEnabled: true,
      );

      final runtime = await MoodiaryRuntime.create(config());
      SyncCoordinator coordinator({String? passphrase}) => SyncCoordinator(
        config: config(passphrase: passphrase),
        diaries: runtime.diaries,
        categories: runtime.categories,
        tags: runtime.tags,
        places: runtime.places,
        tombstones: runtime.tombstones,
        openDiaries: runtime.openDiaries,
        dirty: runtime.container.read(syncDirtyDiaryIdsProvider.notifier),
        pending: runtime.container.read(
          syncPendingStateProvider.notifier,
        ),
        guard: runtime.container.read(syncOperationGuardProvider),
      );

      Future<Uint8List> remoteGet(String path) async {
        final client = HttpClient();
        try {
          final req = await client.getUrl(Uri.parse('$url$path'));
          req.headers.set(
            HttpHeaders.authorizationHeader,
            'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
          );
          final res = await req.close();
          final bytes = await res.fold<List<int>>(
            [],
            (acc, chunk) => acc..addAll(chunk),
          );
          expect(res.statusCode, 200, reason: 'GET $path');
          return Uint8List.fromList(bytes);
        } finally {
          client.close(force: true);
        }
      }

      final first = coordinator();
      await first.init();
      final seed = await runtime.tool('create_diary')!.call({
        'items': [
          {'content': '# 明文种子\n\n这是开启端到端加密之前的日记。'},
        ],
      }, runtime.toolContext());
      expect(
        ((seed.data['results'] as List).first as Map)['ok'],
        isTrue,
      );
      final pushed = await first.syncNow(reason: 'test:seed');
      expect(pushed.ok, isTrue, reason: pushed.message);
      expect(
        utf8.decode(await remoteGet('moodiary/manifest.json')),
        contains('"version":5'),
      );

      // Simulate the phone enabling E2EE on the existing plaintext remote.
      final options = SecureOptions(
        MoodiarySecureKVs.webDavOption,
        SecureKVStore.instance,
      );
      expect((await options.read()).status, OptionStatus.valid);
      final backend = WebDavSyncBackend(options);
      final keyLog = await SyncLogger.create();
      final keyGuard = SyncOperationGuard();
      final operation = keyGuard.tryAcquire()!;
      try {
        final service = CloudKeyService(
          backend,
          operation,
          keyLog,
          configured: {options.id!},
        );
        final before = await service.read();
        expect(before.kind, CloudKind.plain);
        final upgraded = await service.enable(before, password: syncPass);
        expect(upgraded.failed, 0);
        expect((await service.read()).kind, CloudKind.encrypted);
      } finally {
        operation.release();
        await keyLog.dispose();
      }
      final encryptedManifest = await remoteGet('moodiary/manifest.json');
      expect(
        encryptedManifest.sublist(0, 10),
        utf8.encode('MD-ENC-V2\n'),
      );

      // Simulate a cold server start: no DEK cached, only the passphrase.
      await SyncKeyManager.clearDek();
      final locked = coordinator();
      await locked.init();
      final lockedResult = await locked.syncNow(reason: 'test:locked');
      expect(lockedResult.ok, isFalse);
      expect(lockedResult.message, contains('MOODIARY_SYNC_PASSPHRASE'));
      await locked.dispose();

      final wrong = coordinator(passphrase: 'definitely-not-the-passphrase');
      await wrong.init();
      final wrongResult = await wrong.syncNow(reason: 'test:wrong-pass');
      expect(wrongResult.ok, isFalse);
      await wrong.dispose();
      await SyncKeyManager.clearDek();

      final second = coordinator(passphrase: syncPass);
      await second.init();
      final unlocked = await second.syncNow(reason: 'test:unlock');
      expect(unlocked.ok, isTrue, reason: unlocked.message);
      expect(second.statusJson()['encrypted'], isTrue);
      expect(second.statusJson()['ready'], isTrue);

      final created = await runtime.tool('create_diary')!.call({
        'items': [
          {'content': '# 加密后的日记\n\n这段文字只应该以密文出现在 WebDAV 上。'},
        ],
      }, runtime.toolContext());
      final createdRow = (created.data['results'] as List).first as Map;
      expect(createdRow['ok'], isTrue);
      final newId = (createdRow['diary'] as Map)['id'] as String;
      final synced = await second.syncNow(reason: 'test:encrypted-push');
      expect(synced.ok, isTrue, reason: synced.message);

      final objectBytes = await remoteGet('moodiary/diary/$newId.json');
      expect(objectBytes.sublist(0, 10), utf8.encode('MD-ENC-V2\n'));
      final decoded = await (await SyncCipher.current()).decode(
        'diary/$newId.json',
        objectBytes,
      ) as Map<String, Object?>;
      expect(decoded['content'], contains('这段文字'));

      await second.dispose();
      await first.dispose();
      await runtime.dispose();
      await temp.delete(recursive: true);
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
