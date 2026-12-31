import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moodiary_server/src/api_server.dart';
import 'package:moodiary_server/src/config.dart';
import 'package:moodiary_server/src/runtime.dart';
import 'package:path/path.dart' as p;

const _token = 'test-token-0123456789';

class _Reply {
  _Reply(this.status, this.json, this.text, this.headers);
  final int status;
  final Map<String, dynamic>? json;
  final String text;
  final HttpHeaders headers;
}

Future<_Reply> _request(
  int port,
  String method,
  String path, {
  Map<String, Object?>? body,
  Map<String, String> headers = const {},
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:$port$path'),
    );
    headers.forEach(request.headers.set);
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    Map<String, dynamic>? parsed;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) parsed = decoded.cast<String, dynamic>();
    } catch (_) {}
    return _Reply(response.statusCode, parsed, text, response.headers);
  } finally {
    client.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test replaces HttpClient with a 400-returning fake by default.
  // These tests exercise a real loopback HTTP server, so restore dart:io.
  HttpOverrides.global = null;
  late Directory temp;
  late MoodiaryRuntime runtime;
  late ApiServer server;
  late int port;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('moodiary-server-api-');
    final webDir = Directory('server/assets/web').existsSync()
        ? p.absolute('server/assets/web')
        : p.absolute('assets/web');
    final config = ServerConfig(
      host: '127.0.0.1',
      port: 0,
      apiToken: _token,
      dataDir: temp.path,
      webDir: webDir,
      appVersion: 'test',
      publicBaseUrl: '',
      mcpEnabled: false,
      mcpPort: 0,
      publicHosts: const {},
      allowedOrigins: const {},
      webdavUrl: null,
      webdavUsername: '',
      webdavPassword: '',
      syncPassphrase: null,
      syncInterval: const Duration(seconds: 30),
      syncEnabled: false,
    );
    runtime = await MoodiaryRuntime.create(config);
    server = ApiServer(runtime: runtime, config: config);
    await server.start();
    port = server.port;
  });

  tearDownAll(() async {
    await server.stop();
    await runtime.dispose();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Map<String, String> auth([Map<String, String> extra = const {}]) => {
    'Authorization': 'Bearer $_token',
    ...extra,
  };

  test('health is public; API requires token; web shell is served', () async {
    final health = await _request(port, 'GET', '/health');
    expect(health.status, 200);
    expect(health.json?['ok'], isTrue);

    final unauthorized = await _request(port, 'GET', '/api/v1/info');
    expect(unauthorized.status, 401);
    expect(unauthorized.json?['error']?['code'], 'unauthorized');

    final info = await _request(port, 'GET', '/api/v1/info', headers: auth());
    expect(info.status, 200);
    expect(info.json?['ok'], isTrue);
    expect(info.json?['sync']?['enabled'], isFalse);
    expect(info.json?['tools'], contains('create_diary'));

    final page = await _request(port, 'GET', '/');
    expect(page.status, 200);
    expect(page.headers.contentType?.mimeType, 'text/html');
    expect(page.text, contains('Moodiary'));
    expect(page.text, contains('随机回顾'));

    final script = await _request(port, 'GET', '/app.js');
    expect(script.status, 200);
    expect(script.text, contains('/api/v1/diaries/random'));
  });

  test('create, search, read, append, update, random, idempotency', () async {
    final createdAt = DateTime.now().toUtc();
    final created = await _request(
      port,
      'POST',
      '/api/v1/diaries',
      headers: auth({'Idempotency-Key': 'idem-create-1'}),
      body: {
        'markdown': '# 2026年的第一场雪\n\n今天下雪了，很安静。',
        'mood': 'good',
        'tags': ['AI总结', '测试'],
        'time': '2026-12-31 08:30',
      },
    );
    expect(created.status, 200, reason: created.text);
    expect(created.json?['ok'], isTrue);
    final ids = (created.json?['diaryIds'] as List).cast<String>();
    expect(ids, hasLength(1));
    final id = ids.single;

    final replay = await _request(
      port,
      'POST',
      '/api/v1/diaries',
      headers: auth({'Idempotency-Key': 'idem-create-1'}),
      body: {
        'markdown': '# 重复\n\n不应该再创建一篇。',
      },
    );
    expect(replay.status, 200);
    expect(replay.json?['replayed'], isTrue);
    expect(replay.json?['diaryIds'], [id]);

    final search = await _request(
      port,
      'GET',
      '/api/v1/diaries?query=${Uri.encodeQueryComponent('下雪')}',
      headers: auth(),
    );
    expect(search.status, 200);
    expect(search.json?['total'], 1);
    final hit = (search.json?['hits'] as List).single as Map;
    expect(hit['id'], id);
    expect(hit['tags'], contains('AI总结'));

    final read = await _request(
      port,
      'GET',
      '/api/v1/diaries/$id?contentFormat=markdown',
      headers: auth(),
    );
    expect(read.status, 200);
    final diary = (read.json?['diaries'] as List).single as Map;
    expect(diary['content'], contains('第一场雪'));
    expect(diary['content'], contains('今天下雪了'));
    expect(diary['mood'], 'good');
    expect(diary['tags'], contains('AI总结'));

    final appended = await _request(
      port,
      'POST',
      '/api/v1/diaries/$id/append',
      headers: auth(),
      body: {'markdown': '补记：雪停了。'},
    );
    expect(appended.status, 200, reason: appended.text);
    final afterAppend = await _request(
      port,
      'GET',
      '/api/v1/diaries/$id',
      headers: auth(),
    );
    final appendedDiary =
        (afterAppend.json?['diaries'] as List).single as Map;
    expect(appendedDiary['content'], contains('今天下雪了'));
    expect(appendedDiary['content'], contains('雪停了'));

    final patched = await _request(
      port,
      'PATCH',
      '/api/v1/diaries/$id',
      headers: auth(),
      body: {'mood': 'great'},
    );
    expect(patched.status, 200, reason: patched.text);
    final afterPatch = await _request(
      port,
      'GET',
      '/api/v1/diaries/$id',
      headers: auth(),
    );
    expect(
      ((afterPatch.json?['diaries'] as List).single as Map)['mood'],
      'great',
    );

    final random = await _request(
      port,
      'GET',
      '/api/v1/diaries/random',
      headers: auth(),
    );
    expect(random.status, 200, reason: random.text);
    expect(random.json?['diary'], isNotNull);
    expect(random.json?['diary']?['id'], id);
    expect(random.json?['diary']?['markdown'], contains('第一场雪'));

    final excluded = await _request(
      port,
      'GET',
      '/api/v1/diaries/random?excludeIds=$id',
      headers: auth(),
    );
    expect(excluded.status, 200);
    expect(excluded.json?['diary'], isNull);

    final createdSecond = await _request(
      port,
      'POST',
      '/api/v1/diaries',
      headers: auth(),
      body: {'markdown': '# 第二篇\n\n另一段记忆。', 'mood': 'okay'},
    );
    expect(createdSecond.status, 200);
    final randomized = await _request(
      port,
      'GET',
      '/api/v1/diaries/random?excludeIds=$id',
      headers: auth(),
    );
    expect(randomized.json?['diary']?['id'], isNot(id));
    expect(
      createdAt.isBefore(DateTime.now().toUtc()),
      isTrue,
      reason: 'test clock sanity',
    );
  });

  test('invalid arguments, 404 and soft delete behave as JSON errors', () async {
    final bad = await _request(
      port,
      'POST',
      '/api/v1/diaries',
      headers: auth(),
      body: {'markdown': ''},
    );
    expect(bad.status, 422);

    final missing = await _request(
      port,
      'GET',
      '/api/v1/diaries/does-not-exist',
      headers: auth(),
    );
    expect(missing.status, 404);

    final list = await _request(port, 'GET', '/api/v1/diaries', headers: auth());
    final firstId = ((list.json?['hits'] as List).first as Map)['id'] as String;
    final deleted = await _request(
      port,
      'DELETE',
      '/api/v1/diaries/$firstId',
      headers: auth(),
    );
    expect(deleted.status, 200, reason: deleted.text);
    final gone = await _request(
      port,
      'GET',
      '/api/v1/diaries/$firstId',
      headers: auth(),
    );
    expect(gone.status, 404);

    final unknown = await _request(
      port,
      'POST',
      '/api/v1/tools/not_a_real_tool',
      headers: auth(),
      body: {},
    );
    expect(unknown.status, 404);
  });
}
