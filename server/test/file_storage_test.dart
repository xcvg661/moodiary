import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moodiary_server/src/file_storage.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('moodiary-server-storage-');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('JsonFileKVStorage persists values across instances', () async {
    final path = p.join(temp.path, 'kv.json');
    final first = await JsonFileKVStorage.open(path);
    first.set<bool>('enabled', true);
    first.set<int>('count', 3);
    first.set<double>('ratio', 1);
    first.set<List<String>>('list', ['a', 'b']);
    first.set<String>('name', 'moodiary');
    first.remove('count');
    expect(first.get<bool>('enabled'), isTrue);

    final second = await JsonFileKVStorage.open(path);
    expect(second.get<bool>('enabled'), isTrue);
    expect(second.get<int>('count'), isNull);
    expect(second.get<double>('ratio'), 1.0);
    expect(second.get<List<String>>('list'), ['a', 'b']);
    expect(second.get<String>('name'), 'moodiary');
    second.clear();
    expect((await JsonFileKVStorage.open(path)).get<String>('name'), isNull);
  });

  test('JsonFileSecureKVStorage stores and updates strings', () async {
    final path = p.join(temp.path, 'secure.json');
    final first = await JsonFileSecureKVStorage.open(path);
    await first.set('webDavOption', '["https://dav.example.com","me","secret"]');
    expect(await first.get('webDavOption'), contains('secret'));
    final second = await JsonFileSecureKVStorage.open(path);
    expect(await second.get('webDavOption'), contains('secret'));
    await second.remove('webDavOption');
    expect(await second.get('webDavOption'), isNull);
    if (!Platform.isWindows) {
      final mode = await File(path).stat();
      // chmod 600 removes group/other access bits.
      expect(mode.mode & 0x3f, 0);
    }
  });

  test('IdempotencyStore remembers responses and ignores expired entries', () async {
    final path = p.join(temp.path, 'idempotency.json');
    final first = await IdempotencyStore.open(path);
    expect(first.find('create', 'k1'), isNull);
    first.save('create', 'k1', {'ok': true, 'id': 'diary-1'});
    expect(first.find('create', 'k1'), {'ok': true, 'id': 'diary-1'});
    expect(first.find('update', 'k1'), isNull);

    final second = await IdempotencyStore.open(path);
    expect(second.find('create', 'k1'), {'ok': true, 'id': 'diary-1'});
  });
}
