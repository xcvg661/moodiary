import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:moodiary_mcp/server.dart';
import 'package:moodiary_tools/moodiary_tools.dart';
import 'package:path/path.dart' as p;

import 'config.dart';
import 'runtime.dart';
import 'sync_coordinator.dart';

class ApiError implements Exception {
  const ApiError(this.status, this.code, this.message);
  final int status;
  final String code;
  final String message;
}

/// REST + static web UI + MCP (separate port) for the NAS companion service.
class ApiServer {
  ApiServer({required this.runtime, required this.config})
    : webDir = config.resolveWebDir();

  final MoodiaryRuntime runtime;
  final ServerConfig config;
  final String webDir;

  HttpServer? _http;
  McpHttpEndpoint? _mcp;
  bool _mcpRunning = false;
  String? _mcpError;
  Timer? _keepAlive;

  int get port => _http?.port ?? config.port;
  bool get mcpRunning => _mcpRunning;
  String? get mcpError => _mcpError;

  Future<void> start() async {
    _http = await HttpServer.bind(config.host, config.port);
    _http!.listen((request) async {
      try {
        await _handle(request);
      } catch (error, stack) {
        debugPrint('[http] unhandled error: $error\n$stack');
        try {
          request.response.statusCode = HttpStatus.internalServerError;
          request.response.write('Internal Server Error');
        } catch (_) {}
        try {
          await request.response.close();
        } catch (_) {}
      }
    });
    debugPrint(
      '[http] REST + web UI listening on http://${config.host}:$port '
      '(webDir=$webDir)',
    );
    runtime.sync.start();
    await _startMcp();
  }

  Future<void> _startMcp() async {
    if (!config.mcpEnabled) {
      debugPrint('[mcp] disabled by configuration');
      return;
    }
    final token = config.apiToken.isEmpty ? 'moodiary-server' : config.apiToken;
    final endpoint = McpHttpEndpoint(
      serverFactory: (iconUri) => buildMoodiaryServer(
        diaries: runtime.diaries,
        categories: runtime.categories,
        tags: runtime.tags,
        insights: runtime.insights,
        appVersion: config.appVersion,
        iconUri: iconUri,
      ),
      listLanHosts: _lanHosts,
      allowedHosts: config.publicHosts,
      allowedOrigins: config.allowedOrigins,
      // Docker bridge containers do not see the NAS LAN address, so accept
      // literal private-network Host headers (token still required).
      allowPrivateNetworkHosts: true,
    );
    try {
      await endpoint.start(
        port: config.mcpPort,
        allowLan: true,
        token: token,
      );
      _mcp = endpoint;
      _mcpRunning = true;
      debugPrint(
        '[mcp] Streamable HTTP listening on http://0.0.0.0:${config.mcpPort}/mcp',
      );
      // McpHttpEndpoint normally refreshes LAN hosts from network events of
      // the UI app. A light timer keeps container IP changes reflected too.
      _keepAlive = Timer.periodic(const Duration(seconds: 60), (_) {
        unawaited(endpoint.refreshLanHosts());
      });
    } catch (error) {
      _mcpRunning = false;
      _mcpError = '$error';
      debugPrint('[mcp] failed to start on port ${config.mcpPort}: $error');
    }
  }

  Future<List<String>> _lanHosts() async {
    final hosts = <String>{...config.publicHosts};
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          hosts.add(address.address);
        }
      }
    } catch (_) {}
    return hosts.toList(growable: false);
  }

  Future<void> stop() async {
    _keepAlive?.cancel();
    _keepAlive = null;
    await _mcp?.stop();
    _mcp = null;
    await _http?.close(force: true);
    _http = null;
  }

  // ---------------------------------------------------------------------------
  // Request entry

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    try {
      if (request.method == 'GET' && path == '/health') {
        return _json(request.response, 200, {
          'ok': true,
          'service': 'moodiary-server',
          'version': config.appVersion,
          'time': DateTime.now().toUtc().toIso8601String(),
        });
      }
      if (path == '/openapi.json' || path == '/api/v1/openapi.json') {
        return _json(request.response, 200, _openApi());
      }
      if (!path.startsWith('/api/')) {
        return await _serveStatic(request, path);
      }
      if (!_authorized(request)) {
        throw const ApiError(401, 'unauthorized', 'Missing or invalid API token');
      }
      return await _dispatchApi(request);
    } on ApiError catch (error) {
      return _json(request.response, error.status, {
        'ok': false,
        'error': {'code': error.code, 'message': error.message},
      });
    } on FormatException catch (error) {
      return _json(request.response, 400, {
        'ok': false,
        'error': {'code': 'bad_request', 'message': error.message},
      });
    } catch (error, stack) {
      debugPrint('[http] ${request.method} $path failed: $error\n$stack');
      return _json(request.response, 500, {
        'ok': false,
        'error': {'code': 'internal_error', 'message': '$error'},
      });
    }
  }

  bool _authorized(HttpRequest request) {
    if (!config.authEnabled) return true;
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    String? supplied;
    if (header != null && header.toLowerCase().startsWith('bearer ')) {
      supplied = header.substring(7).trim();
    }
    supplied ??= request.headers.value('x-api-key')?.trim();
    if (supplied == null) return false;
    return _constantTimeEquals(supplied, config.apiToken);
  }

  static bool _constantTimeEquals(String a, String b) {
    final x = utf8.encode(a), y = utf8.encode(b);
    var diff = x.length ^ y.length;
    for (var i = 0; i < x.length && i < y.length; i++) {
      diff |= x[i] ^ y[i];
    }
    return diff == 0;
  }

  // ---------------------------------------------------------------------------
  // REST routes

  Future<void> _dispatchApi(HttpRequest request) async {
    final method = request.method;
    final seg = request.uri.pathSegments;
    // All API routes start with api/v1.
    if (seg.length < 3 || seg[0] != 'api' || seg[1] != 'v1') {
      throw const ApiError(404, 'not_found', 'Unknown API route');
    }
    final parts = seg.sublist(2);
    final query = request.uri.queryParameters;

    if (parts.length == 1 && parts[0] == 'info' && method == 'GET') {
      return _json(request.response, 200, {
        'ok': true,
        'service': 'moodiary-server',
        'version': config.appVersion,
        'time': DateTime.now().toUtc().toIso8601String(),
        'sync': runtime.sync.statusJson(),
        'mcp': {
          'enabled': config.mcpEnabled,
          'running': _mcpRunning,
          'port': config.mcpPort,
          'path': '/mcp',
          if (_mcpError != null) 'error': _mcpError,
        },
        'features': {
          'rest': true,
          'mcp': _mcpRunning,
          'webUi': true,
          'randomReview': runtime.tool('get_random_diary') != null,
        },
        'tools': [for (final tool in runtime.tools) tool.name],
      });
    }

    if (parts.length == 1 && parts[0] == 'guide' && method == 'GET') {
      return _text(
        request.response,
        200,
        _agentGuide(),
        'text/markdown; charset=utf-8',
      );
    }

    if (parts.length == 1 && parts[0] == 'sync' && method == 'POST') {
      final result = await _syncWithTimeout('api:sync');
      return _json(request.response, 200, {
        'ok': result.toJson()['ok'],
        'result': result.toJson(),
        'sync': runtime.sync.statusJson(),
      });
    }

    if (parts.length == 1 && parts[0] == 'stats' && method == 'GET') {
      final result = await _invoke('get_stats', {});
      return _json(request.response, 200, {'ok': true, ...result.data});
    }

    if (parts.length == 1 && parts[0] == 'tags' && method == 'GET') {
      final args = <String, Object?>{
        if (query['limit'] != null) 'limit': _int(query['limit']!, 'limit'),
      };
      final result = await _invoke('list_tags', args);
      return _json(request.response, 200, {'ok': true, ...result.data});
    }

    if (parts.length == 1 && parts[0] == 'categories' && method == 'GET') {
      final result = await _invoke('list_categories', {});
      return _json(request.response, 200, {'ok': true, ...result.data});
    }

    if (parts.length == 1 && parts[0] == 'diaries') {
      if (method == 'GET') return _searchDiaries(request, query);
      if (method == 'POST') return _createDiaries(request);
    }

    if (parts.length == 2 && parts[0] == 'diaries' && method == 'GET') {
      if (parts[1] == 'random') return _randomDiary(request, query);
      return _getDiary(request, parts[1], query);
    }

    if (parts.length == 2 && parts[0] == 'diaries') {
      if (method == 'PATCH') return _updateDiary(request, parts[1]);
      if (method == 'DELETE') return _deleteDiary(request, parts[1]);
    }

    if (parts.length == 3 &&
        parts[0] == 'diaries' &&
        parts[2] == 'append' &&
        method == 'POST') {
      return _appendDiary(request, parts[1]);
    }

    if (parts.length == 2 &&
        parts[0] == 'tools' &&
        method == 'POST') {
      return _callTool(request, parts[1]);
    }

    throw ApiError(404, 'not_found', 'No route for $method ${request.uri.path}');
  }

  Future<void> _searchDiaries(
    HttpRequest request,
    Map<String, String> query,
  ) async {
    final args = <String, Object?>{};
    void putText(String q, String key) {
      final value = query[q];
      if (value != null && value.isNotEmpty) args[key] = value;
    }

    putText('query', 'query');
    putText('q', 'query');
    putText('mode', 'mode');
    putText('tag', 'tag');
    putText('mood', 'mood');
    putText('categoryId', 'categoryId');
    putText('startDate', 'startDate');
    putText('endDate', 'endDate');
    putText('sort', 'sort');
    putText('excerpt', 'excerpt');
    if (query['limit'] != null) args['limit'] = _int(query['limit']!, 'limit');
    if (query['offset'] != null) args['offset'] = _int(query['offset']!, 'offset');
    final result = await _invoke('search_diaries', args);
    return _json(request.response, 200, {'ok': true, ...result.data});
  }

  Future<void> _randomDiary(
    HttpRequest request,
    Map<String, String> query,
  ) async {
    final args = <String, Object?>{};
    final exclude = <String>{
      for (final value in request.uri.queryParametersAll['excludeIds'] ?? const [])
        for (final id in value.split(','))
          if (id.trim().isNotEmpty) id.trim(),
    };
    if (exclude.isNotEmpty) args['excludeIds'] = exclude.toList();
    if (query['olderThanDays'] != null) {
      args['olderThanDays'] = _int(query['olderThanDays']!, 'olderThanDays');
    }
    if (query['onThisDay'] != null) args['onThisDay'] = _bool(query['onThisDay']!);
    final result = await _invoke('get_random_diary', args);
    return _json(request.response, 200, {'ok': true, ...result.data});
  }

  Future<void> _getDiary(
    HttpRequest request,
    String id,
    Map<String, String> query,
  ) async {
    final args = <String, Object?>{
      'ids': [id],
      'contentFormat': query['contentFormat'] ?? 'markdown',
      'linkStyle': query['linkStyle'] ?? 'uri',
      if (query['includeLinks'] != null)
        'includeLinks': _bool(query['includeLinks']!),
    };
    final result = await _invoke('get_diary', args);
    final missing = result.data['missing'];
    final exists = missing is! List || missing.isEmpty;
    return _json(request.response, exists ? 200 : 404, {
      'ok': exists,
      ...result.data,
    });
  }

  Future<void> _createDiaries(HttpRequest request) async {
    final body = await _readJson(request);
    final rawItems =
        body['items'] is List
            ? [for (final item in body['items'] as List) _asMap(item)]
            : [body];
    final items = [for (final item in rawItems) _createItem(item)];
    final key = _idempotencyKey(request, body);
    await runtime.writeLock.synchronized(() async {
      if (key != null) {
        final cached = runtime.idempotency.find('create_diary', key);
        if (cached != null) return _json(request.response, 200, {...cached, 'replayed': true});
      }
      final result = await _invoke('create_diary', {'items': items});
      final ok = _batchOk(result.data);
      final sync = await _syncWithTimeout('api:create');
      final response = <String, Object?>{
        'ok': ok,
        ...result.data,
        'diaryIds': _resultIds(result.data),
        'sync': sync.toJson(),
      };
      if (key != null && ok) runtime.idempotency.save('create_diary', key, response);
      return _json(request.response, ok ? 200 : 422, response);
    });
  }

  Future<void> _updateDiary(HttpRequest request, String id) async {
    final body = await _readJson(request);
    final key = _idempotencyKey(request, body);
    await runtime.writeLock.synchronized(() async {
      if (key != null) {
        final cached = runtime.idempotency.find('update_diary', key);
        if (cached != null) return _json(request.response, 200, {...cached, 'replayed': true});
      }
      final item = _updateItem(id, body);
      final result = await _invoke('update_diary', {'items': [item]});
      final ok = _batchOk(result.data);
      final sync = await _syncWithTimeout('api:update');
      final response = <String, Object?>{
        'ok': ok,
        ...result.data,
        'diaryIds': _resultIds(result.data),
        'sync': sync.toJson(),
      };
      if (key != null && ok) runtime.idempotency.save('update_diary', key, response);
      return _json(request.response, ok ? 200 : 422, response);
    });
  }

  Future<void> _appendDiary(HttpRequest request, String id) async {
    final body = await _readJson(request);
    final text = body['markdown'] ?? body['content'] ?? body['append'];
    if (text is! String || text.trim().isEmpty) {
      throw const ApiError(400, 'invalid_arguments', 'markdown is required');
    }
    final item = <String, Object?>{
      'id': id,
      'append': text,
      if (body['contentFormat'] != null) 'contentFormat': body['contentFormat'],
    };
    final key = _idempotencyKey(request, body);
    await runtime.writeLock.synchronized(() async {
      if (key != null) {
        final cached = runtime.idempotency.find('append_diary', key);
        if (cached != null) return _json(request.response, 200, {...cached, 'replayed': true});
      }
      final result = await _invoke('update_diary', {'items': [item]});
      final ok = _batchOk(result.data);
      final sync = await _syncWithTimeout('api:append');
      final response = <String, Object?>{
        'ok': ok,
        ...result.data,
        'diaryIds': _resultIds(result.data),
        'sync': sync.toJson(),
      };
      if (key != null && ok) runtime.idempotency.save('append_diary', key, response);
      return _json(request.response, ok ? 200 : 422, response);
    });
  }

  Future<void> _deleteDiary(HttpRequest request, String id) async {
    await runtime.writeLock.synchronized(() async {
      final result = await _invoke('delete_diary', {
        'ids': [id],
      });
      final ok = _batchOk(result.data);
      final sync = await _syncWithTimeout('api:delete');
      return _json(request.response, ok ? 200 : 422, {
        'ok': ok,
        ...result.data,
        'sync': sync.toJson(),
      });
    });
  }

  Future<void> _callTool(HttpRequest request, String name) async {
    final def = runtime.tool(name);
    if (def == null) {
      throw ApiError(404, 'unknown_tool', 'No tool named "$name"');
    }
    final body = await _readJson(request);
    if (def.effect == ToolEffect.read) {
      final result = await _invoke(name, body);
      return _json(request.response, 200, {
        'ok': true,
        ...result.data,
      });
    }
    final key = _idempotencyKey(request, body);
    await runtime.writeLock.synchronized(() async {
      if (key != null) {
        final cached = runtime.idempotency.find('tool:$name', key);
        if (cached != null) return _json(request.response, 200, {...cached, 'replayed': true});
      }
      final result = await _invoke(name, body);
      final ok = _batchOk(result.data);
      final sync = await _syncWithTimeout('api:tool:$name');
      final response = <String, Object?>{
        'ok': ok,
        ...result.data,
        'diaryIds': _resultIds(result.data),
        'sync': sync.toJson(),
      };
      if (key != null && ok) runtime.idempotency.save('tool:$name', key, response);
      return _json(request.response, ok ? 200 : 422, response);
    });
  }

  // ---------------------------------------------------------------------------
  // Tool + body helpers

  Future<ToolResult> _invoke(
    String name,
    Map<String, Object?> args,
  ) async {
    final def = runtime.tool(name);
    if (def == null) {
      throw ApiError(404, 'unknown_tool', 'Tool "$name" is not available');
    }
    try {
      return await def.call(args, runtime.toolContext());
    } on ToolArgumentException catch (error) {
      throw ApiError(400, 'invalid_arguments', error.message);
    } on ToolFailure catch (error) {
      throw ApiError(422, 'tool_failed', error.message);
    }
  }

  Future<SyncRunResult> _syncWithTimeout(String reason) async {
    try {
      return await runtime.sync
          .syncNow(reason: reason)
          .timeout(
            const Duration(seconds: 20),
            onTimeout: () => const SyncRunResult(
              ok: false,
              message: 'Sync is still running; it will finish in the background.',
            ),
          );
    } catch (error) {
      return SyncRunResult(ok: false, message: 'Sync failed: $error');
    }
  }

  static Map<String, Object?> _asMap(Object? value) {
    if (value is Map) return value.cast<String, Object?>();
    throw const ApiError(400, 'invalid_arguments', 'Each item must be a JSON object');
  }

  static Map<String, Object?> _createItem(Map<String, Object?> raw) {
    final out = <String, Object?>{};
    final content = raw['content'] ?? raw['markdown'];
    if (content != null) out['content'] = content;
    for (final key in const [
      'contentFormat',
      'time',
      'mood',
      'tags',
      'categoryId',
    ]) {
      if (raw.containsKey(key)) out[key] = raw[key];
    }
    return out;
  }

  static Map<String, Object?> _updateItem(
    String id,
    Map<String, Object?> raw,
  ) {
    final out = <String, Object?>{'id': id};
    if (raw.containsKey('markdown') && !raw.containsKey('content')) {
      out['content'] = raw['markdown'];
    }
    for (final key in const [
      'content',
      'append',
      'prepend',
      'removeMedia',
      'contentFormat',
      'time',
      'mood',
      'tags',
      'categoryId',
    ]) {
      if (raw.containsKey(key)) out[key] = raw[key];
    }
    return out;
  }

  static String? _idempotencyKey(
    HttpRequest request,
    Map<String, Object?> body,
  ) {
    final header = request.headers.value('idempotency-key');
    final fromBody = body['requestId'];
    final key = (header != null && header.trim().isNotEmpty)
        ? header.trim()
        : (fromBody is String && fromBody.trim().isNotEmpty ? fromBody.trim() : null);
    if (key != null && key.length > 200) {
      throw const ApiError(400, 'invalid_arguments', 'Idempotency-Key is too long');
    }
    return key;
  }

  static bool _batchOk(Map<String, Object?> data) {
    final results = data['results'];
    if (results is List) {
      return results.every((row) => row is Map && row['ok'] == true);
    }
    return true;
  }

  static List<String> _resultIds(Map<String, Object?> data) {
    final results = data['results'];
    if (results is! List) return const [];
    final ids = <String>[];
    for (final row in results) {
      if (row is! Map) continue;
      final diary = row['diary'];
      if (diary is Map && diary['id'] is String) ids.add(diary['id'] as String);
      if (row['id'] is String && row['ok'] == true && diary == null) {
        ids.add(row['id'] as String);
      }
    }
    return ids;
  }

  Future<Map<String, Object?>> _readJson(HttpRequest request) async {
    const maxBytes = 4 * 1024 * 1024;
    if (request.contentLength > maxBytes) {
      throw const ApiError(413, 'payload_too_large', 'Request body is too large');
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
      if (builder.length > maxBytes) {
        throw const ApiError(413, 'payload_too_large', 'Request body is too large');
      }
    }
    final bytes = builder.takeBytes();
    if (bytes.isEmpty) return <String, Object?>{};
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const ApiError(400, 'invalid_json', 'Request body must be valid JSON');
    }
    if (decoded is! Map) {
      throw const ApiError(400, 'invalid_json', 'Request body must be a JSON object');
    }
    return decoded.cast<String, Object?>();
  }

  // ---------------------------------------------------------------------------
  // Static web UI

  Future<void> _serveStatic(HttpRequest request, String path) async {
    if (request.method != 'GET' && request.method != 'HEAD') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return;
    }
    var name = path == '/' ? 'index.html' : path.substring(1);
    if (!RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(name)) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final file = File(p.join(webDir, name));
    if (!file.existsSync()) {
      if (name == 'index.html') {
        return _text(
          request.response,
          503,
          'Moodiary server is running, but the web UI assets are missing. '
              'Set MOODIARY_WEB_DIR or rebuild with assets/web.',
          'text/plain; charset=utf-8',
        );
      }
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    request.response.headers.contentType = _contentType(name);
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    request.response.contentLength = file.lengthSync();
    if (request.method != 'HEAD') {
      await request.response.addStream(file.openRead());
    }
    await request.response.close();
  }

  static ContentType _contentType(String name) {
    if (name.endsWith('.html')) return ContentType.html;
    if (name.endsWith('.js')) return ContentType('text', 'javascript', charset: 'utf-8');
    if (name.endsWith('.css')) return ContentType('text', 'css', charset: 'utf-8');
    if (name.endsWith('.svg')) return ContentType('image', 'svg+xml');
    if (name.endsWith('.png')) return ContentType('image', 'png');
    if (name.endsWith('.ico')) return ContentType('image', 'x-icon');
    return ContentType.text;
  }

  // ---------------------------------------------------------------------------
  // Responses + docs

  static void _json(HttpResponse response, int status, Object value) {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.write(jsonEncode(value));
    unawaited(response.close());
  }

  static void _text(
    HttpResponse response,
    int status,
    String text,
    String contentType,
  ) {
    response.statusCode = status;
    response.headers.set(HttpHeaders.contentTypeHeader, contentType);
    response.write(text);
    unawaited(response.close());
  }

  static int _int(String raw, String name) {
    final parsed = int.tryParse(raw);
    if (parsed == null) {
      throw ApiError(400, 'invalid_arguments', '$name must be an integer');
    }
    return parsed;
  }

  static bool _bool(String raw) => switch (raw.toLowerCase()) {
    '1' || 'true' || 'yes' || 'on' => true,
    '0' || 'false' || 'no' || 'off' => false,
    _ => throw const ApiError(400, 'invalid_arguments', 'Expected true or false'),
  };

  Map<String, Object?> _openApi() => {
    'openapi': '3.1.0',
    'info': {
      'title': 'Moodiary NAS API',
      'version': config.appVersion,
      'description':
          'Read, search and write Moodiary diaries on your NAS. '
          'Authenticate with Authorization: Bearer <MOODIARY_API_TOKEN> or X-API-Key.',
    },
    'components': {
      'securitySchemes': {
        'bearer': {'type': 'http', 'scheme': 'bearer'},
        'apiKey': {'type': 'apiKey', 'in': 'header', 'name': 'X-API-Key'},
      },
    },
    'security': [
      {'bearer': []},
      {'apiKey': []},
    ],
    'paths': {
      '/api/v1/info': {'get': {'summary': 'Service, sync and MCP status'}},
      '/api/v1/guide': {'get': {'summary': 'Markdown guide for AI agents'}},
      '/api/v1/diaries': {
        'get': {'summary': 'Search or browse diaries (query, limit, offset, startDate, endDate, tag, mood, categoryId, sort, excerpt)'},
        'post': {'summary': 'Create 1–20 diaries from Markdown/content; supports Idempotency-Key and requestId'},
      },
      '/api/v1/diaries/random': {'get': {'summary': 'Get a random visible diary (excludeIds, olderThanDays, onThisDay)'}},
      '/api/v1/diaries/{id}': {
        'get': {'summary': 'Read a diary as Markdown (contentFormat=markdown|text|document)'},
        'patch': {'summary': 'Update fields, append/prepend or rewrite a diary'},
        'delete': {'summary': 'Move a diary to the recycle bin'},
      },
      '/api/v1/diaries/{id}/append': {'post': {'summary': 'Append Markdown to a diary'}},
      '/api/v1/tags': {'get': {'summary': 'List tags'}},
      '/api/v1/categories': {'get': {'summary': 'List categories'}},
      '/api/v1/stats': {'get': {'summary': 'Diary statistics and mood distribution'}},
      '/api/v1/sync': {'post': {'summary': 'Run a pull-then-push sync with WebDAV now'}},
      '/api/v1/tools/{name}': {'post': {'summary': 'Call any MCP tool by name with a JSON arguments object'}},
    },
  };

  String _agentGuide() {
    final base = config.publicBaseUrl.isNotEmpty
        ? config.publicBaseUrl
        : 'http://<nas-host>:$port';
    return '''# Moodiary 日记服务（NAS 伴侣服务）

这是你的私人日记应用 Moodiary 在 NAS 上的常驻节点。所有读写都会通过官方同步引擎与飞牛 WebDAV 同步，手机上的 Moodiary 会看到同样的内容。

## 认证
所有 `/api/v1/*` 与 MCP 请求都需要 `Authorization: Bearer <MOODIARY_API_TOKEN>`（也可以给 REST 用 `X-API-Key`）。
不要把 token 写进代码或日志。

Base URL: `$base`

## 常用接口（REST）

1. 搜索 / 浏览日记
   `GET $base/api/v1/diaries?query=关键词&limit=10&offset=0&startDate=2026-01-01&endDate=2026-12-31&tag=AI总结&mood=good&sort=newest`
   不传 query 就是按时间浏览。返回 `hits`，每条有 `id`、`time`、`timeLocal`、`mood`、`tags`、`excerpt`。
2. 读取全文
   `GET $base/api/v1/diaries/<id>?contentFormat=markdown` 返回 `diaries[0].content`（Markdown，含日期、心情、标签）。
3. 写一篇新日记
   `POST $base/api/v1/diaries`
   请求体：`{"markdown":"# 标题\\n\\n正文……","mood":"good","tags":["AI总结"],"time":"2026-12-31 23:30"}`
   可选：`contentFormat`（markdown 默认 / text / document）、`categoryId`、批量 `items`（1–20 篇）。
   建议带 `Idempotency-Key: <唯一值>` 请求头（或 `requestId` 字段），重试不会重复建日记。
4. 给已有日记追加内容（推荐用于总结追加，不改原文）
   `POST $base/api/v1/diaries/<id>/append`，请求体 `{"markdown":"\\n\\n---\\n\\n## 今日总结\\n……"}`。
   全文替换用 `PATCH $base/api/v1/diaries/<id>` 传 `content`/`markdown`。
5. 随机回顾一篇
   `GET $base/api/v1/diaries/random?excludeIds=id1,id2&olderThanDays=365&onThisDay=false`
   返回 `diary`（可能为 null），包含可读的 `markdown` 全文。把 `excludeIds` 传回上次看过的 id 可避免连续重复。
6. 同步 / 状态
   `POST $base/api/v1/sync`（立刻拉取再推送），`GET $base/api/v1/info`（同步状态、可用工具列表）。

通用工具调用：`POST $base/api/v1/tools/<tool>`，body 为该工具的 JSON 参数。所有工具名见 `/api/v1/info` 的 `tools`。

## MCP（推荐给 DSH / Hermes 等 Agent）
Streamable HTTP 端点：`http://<nas-host>:${config.mcpPort}/mcp`
请求头：`Authorization: Bearer <MOODIARY_API_TOKEN>`。
可用工具包括：`create_diary`（Markdown 自动转富文本）、`update_diary`（append/prepend）、`search_diaries`、`get_diary`、`get_random_diary`、`list_tags`、`list_categories`、`get_stats` 等。调用 `create_diary` 后服务会立刻触发 WebDAV 同步。

## 注意
- 日期时间按 NAS 本地时区（Docker 中设置 `TZ=Asia/Shanghai`）解释；`YYYY-MM-DD HH:mm` 不带时区为本地时间。
- 写日记成功后返回里的 `sync.ok=true` 表示已推上 WebDAV；若暂时 false，内容仍已保存在 NAS，服务会定时重试同步。
- 不要编造日记内容；引用已有日记时请保留日期与 id。
''';
  }
}
