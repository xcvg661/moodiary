import 'dart:convert';
import 'dart:io';

import 'package:moodiary_storage/moodiary_storage.dart';

/// Small synchronous JSON-backed implementation of the app's KV interface.
///
/// The headless service never initializes MMKV; installing this before the
/// first read gives MoodiaryKVs a persistent, process-independent store.
class JsonFileKVStorage extends IKVStorage {
  JsonFileKVStorage._(this._file, this._values);

  final File _file;
  final Map<String, Object?> _values;

  static Future<JsonFileKVStorage> open(String path) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    var values = <String, Object?>{};
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) values = decoded.cast<String, Object?>();
      } on FormatException {
        // A truncated file is replaced once the first write happens.
      }
    }
    return JsonFileKVStorage._(file, values);
  }

  @override
  Future<void> init() async {}

  void _flush() {
    final tmp = File('${_file.path}.tmp');
    tmp.writeAsStringSync(jsonEncode(_values), flush: true);
    tmp.renameSync(_file.path);
  }

  @override
  T? get<T extends Object>(String key) {
    final raw = _values[key];
    if (raw == null) return null;
    if (T == double && raw is num) return raw.toDouble() as T;
    if (T == List<String>) {
      return (raw as List).whereType<String>().toList(growable: false) as T;
    }
    if (raw is T) return raw;
    return null;
  }

  @override
  void set<T extends Object>(String key, T value) {
    _values[key] = value;
    _flush();
    super.set(key, value);
  }

  @override
  void remove(String key) {
    _values.remove(key);
    _flush();
    super.remove(key);
  }

  @override
  void clear() {
    _values.clear();
    _flush();
    super.clear();
  }
}

/// File-backed implementation of the app's secure KV interface. The file is
/// chmod 600 on POSIX. It holds the sync data-encryption key and WebDAV
/// credentials, so the whole data directory must be kept private.
class JsonFileSecureKVStorage implements ISecureKVStorage {
  JsonFileSecureKVStorage._(this._file, this._values);

  final File _file;
  final Map<String, String> _values;

  static Future<JsonFileSecureKVStorage> open(String path) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    var values = <String, String>{};
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) {
          values = {
            for (final entry in decoded.entries)
              if (entry.key is String && entry.value is String)
                entry.key as String: entry.value as String,
          };
        }
      } on FormatException {
        // Treat a damaged file as empty instead of crashing startup.
      }
    }
    final storage = JsonFileSecureKVStorage._(file, values);
    storage._restrictPermissions();
    return storage;
  }

  void _restrictPermissions() {
    if (Platform.isWindows) return;
    try {
      Process.runSync('chmod', ['600', _file.path]);
    } catch (_) {
      // Best effort; the container data volume is private anyway.
    }
  }

  @override
  Future<void> init() async {}

  Future<void> _flush() async {
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(jsonEncode(_values), flush: true);
    await tmp.rename(_file.path);
    _restrictPermissions();
  }

  @override
  Future<String?> get(String key) async => _values[key];

  @override
  Future<void> set(String key, String value) async {
    _values[key] = value;
    await _flush();
  }

  @override
  Future<void> remove(String key) async {
    _values.remove(key);
    await _flush();
  }

  @override
  Future<void> clear() async {
    _values.clear();
    await _flush();
  }
}

/// Minimal file-backed store for request idempotency keys.
class IdempotencyStore {
  IdempotencyStore._(this._file, this._entries);

  final File _file;
  final Map<String, Map<String, Object?>> _entries;

  static const Duration _ttl = Duration(days: 30);

  static Future<IdempotencyStore> open(String path) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    final entries = <String, Map<String, Object?>>{};
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) {
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final item in decoded.entries) {
            final value = item.value;
            if (item.key is String && value is Map) {
              final at = value['at'];
              if (at is int && now - at < _ttl.inMilliseconds) {
                entries[item.key as String] = {
                  for (final e in value.entries) '${e.key}': e.value,
                };
              }
            }
          }
        }
      } on FormatException {
        // Ignore corrupt state; old keys simply stop being idempotent.
      }
    }
    return IdempotencyStore._(file, entries);
  }

  Map<String, Object?>? find(String namespace, String key) {
    final entry = _entries['$namespace:$key'];
    return entry?['response'] is Map
        ? Map<String, Object?>.from(entry!['response'] as Map)
        : null;
  }

  void save(String namespace, String key, Map<String, Object?> response) {
    _entries['$namespace:$key'] = {
      'at': DateTime.now().millisecondsSinceEpoch,
      'response': response,
    };
    final tmp = File('${_file.path}.tmp');
    tmp.writeAsStringSync(jsonEncode(_entries), flush: true);
    tmp.renameSync(_file.path);
  }
}
