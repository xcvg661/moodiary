// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';

import 'package:fast_core/sync.dart' show FastCore;
import 'package:fast_crypto/fast_crypto.dart' show FastCrypto;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:moodiary_data/moodiary_data.dart';
import 'package:moodiary_storage/moodiary_storage.dart';
import 'package:moodiary_sync/moodiary_sync.dart';
import 'package:moodiary_sync/server.dart';
import 'package:synchronized/synchronized.dart';

import 'config.dart';

/// Result of one sync attempt, shaped for API responses and logging.
class SyncRunResult {
  const SyncRunResult({
    required this.ok,
    required this.message,
    this.blocked = false,
    this.pushed = 0,
    this.pulled = 0,
    this.failed = 0,
    this.media = 0,
    this.cancelled = false,
  });

  final bool ok;
  final bool blocked;
  final String message;
  final int pushed;
  final int pulled;
  final int failed;
  final int media;
  final bool cancelled;

  Map<String, Object?> toJson() => {
    'ok': ok,
    if (blocked) 'blocked': true,
    'message': message,
    'pushedDiaries': pushed,
    'pulledDiaries': pulled,
    'failed': failed,
    'media': media,
    if (cancelled) 'cancelled': true,
  };
}

class SyncCoordinator {
  SyncCoordinator({
    required ServerConfig config,
    required DiaryRepository diaries,
    required CategoryRepository categories,
    required TagRepository tags,
    required PlaceRepository places,
    required TombstoneRepository tombstones,
    required OpenDiaryRegistry openDiaries,
    required SyncDirtyTracker dirty,
    required SyncPendingTracker pending,
    required SyncOperationGuard guard,
  }) : _config = config,
       _diaries = diaries,
       _categories = categories,
       _tags = tags,
       _places = places,
       _tombstones = tombstones,
       _openDiaries = openDiaries,
       _dirty = dirty,
       _pending = pending,
       _guard = guard;

  final ServerConfig _config;
  final DiaryRepository _diaries;
  final CategoryRepository _categories;
  final TagRepository _tags;
  final PlaceRepository _places;
  final TombstoneRepository _tombstones;
  final OpenDiaryRegistry _openDiaries;
  final SyncDirtyTracker _dirty;
  final SyncPendingTracker _pending;
  final SyncOperationGuard _guard;
  final _lock = Lock();

  SyncLogger? _logger;
  WebDavSyncBackend? _backend;
  SecureOptions? _options;
  String? _backendId;
  bool _ready = false;
  bool _encrypted = false;
  bool _disposed = false;
  bool _started = false;
  Timer? _timer;

  String _phase = 'starting';
  String? _message;
  DateTime? _lastAttemptAt;
  DateTime? _lastSuccessAt;
  SyncRunResult? _lastResult;

  bool get ready => _ready;
  String get phase => _phase;
  String? get message => _message;

  Future<void> init() async {
    if (!_config.syncEnabled || !_config.syncConfigured) {
      _phase = _config.syncEnabled ? 'unconfigured' : 'disabled';
      _message = _config.syncEnabled
          ? 'MOODIARY_WEBDAV_URL is not set'
          : 'WebDAV sync is disabled';
      return;
    }
    try {
      _logger = await SyncLogger.create();
      await FastCore.ensureInitialized();
      // Config is the source of truth for the server: env changes take effect.
      final options = jsonEncode([
        _config.webdavUrl,
        _config.webdavUsername,
        _config.webdavPassword,
      ]);
      await MoodiarySecureKVs.webDavOption.set(options);
      MoodiaryKVs.syncProvider.set(SyncProviderType.webdav.value);
      MoodiaryKVs.syncConcurrency.set(4);
      _options = SecureOptions(MoodiarySecureKVs.webDavOption, SecureKVStore.instance);
      final status = await _options!.read();
      if (status.status != OptionStatus.valid || _options!.id == null) {
        _phase = 'blocked';
        _message = 'WebDAV options are invalid (check URL, username and password)';
        return;
      }
      _backendId = _options!.id;
      _backend = WebDavSyncBackend(_options!);
    } catch (error, stack) {
      _phase = 'error';
      _message = 'Sync initialization failed: $error';
      debugPrint('[sync] init failed: $error\n$stack');
    }
  }

  void start() {
    if (_started || _disposed) return;
    _started = true;
    _timer = Timer.periodic(_config.syncInterval, (_) {
      unawaited(syncNow(reason: 'timer'));
    });
    unawaited(syncNow(reason: 'startup'));
  }

  Future<void> _prepare() async {
    if (_ready) return;
    final backend = _backend;
    final backendId = _backendId;
    if (backend == null || backendId == null) return;
    try {
      var cipher = await SyncCipher.current();
      var state = await CloudStateClassifier.read(backend, cipher: cipher);
      if (state.kind == CloudKind.locked && state.envelope != null) {
        final passphrase = _config.syncPassphrase;
        if (passphrase == null || passphrase.isEmpty) {
          _phase = 'blocked';
          _message =
              'WebDAV sync is encrypted. Set MOODIARY_SYNC_PASSPHRASE to unlock it.';
          return;
        }
        await FastCrypto.ensureInitialized();
        final keyfile = state.envelope!;
        final dek = await SyncKeyManager.unwrapDek(
          keyfile: keyfile,
          passphrase: passphrase,
        );
        await SyncKeyManager.installKey(
          dek: dek,
          keyfile: keyfile,
          backendId: backend.persistentBackendId,
          configured: {backendId},
        );
        cipher = SyncCipher.withKey(dek);
        state = await CloudStateClassifier.read(
          backend,
          cipher: cipher,
          verified: keyfile,
        );
      }
      switch (state.kind) {
        case CloudKind.encrypted:
          _encrypted = true;
          _ready = true;
          _phase = 'ready';
          _message = null;
        case CloudKind.plain:
        case CloudKind.empty:
          _encrypted = false;
          _ready = true;
          _phase = 'ready';
          _message = null;
          if (_config.syncPassphrase != null &&
              _config.syncPassphrase!.isNotEmpty) {
            debugPrint(
              '[sync] MOODIARY_SYNC_PASSPHRASE is set but the remote is not encrypted; leaving it plaintext.',
            );
          }
        case CloudKind.legacy:
          _phase = 'blocked';
          _message =
              'Remote uses the legacy (v1 encryption / v4 manifest) sync format. '
              'Open the diary once in the custom Moodiary app and complete the upgrade prompt, '
              'then this server resumes automatically.';
        case CloudKind.upgrade:
        case CloudKind.enable:
        case CloudKind.disable:
        case CloudKind.wipe:
          _phase = 'blocked';
          _message =
              'Remote has an unfinished encryption/key operation. Finish it in the app.';
        case CloudKind.locked:
          _phase = 'blocked';
          _message =
              'Remote is encrypted and the passphrase could not unlock it.';
        default:
          _phase = 'blocked';
          _message = state.message;
      }
    } on SyncException catch (error) {
      _phase = 'error';
      _message = 'Cannot read remote sync state: ${error.message}';
    } catch (error) {
      _phase = 'error';
      _message = 'Cannot read remote sync state: $error';
    }
  }

  Future<SyncRunResult> syncNow({String reason = 'manual'}) {
    return _lock.synchronized(() async {
      if (_disposed) {
        return const SyncRunResult(ok: false, message: 'Server is shutting down');
      }
      if (!_config.syncEnabled || !_config.syncConfigured) {
        _phase = _config.syncEnabled ? 'unconfigured' : 'disabled';
        return SyncRunResult(ok: false, blocked: true, message: _message ?? 'Sync disabled');
      }
      _lastAttemptAt = DateTime.now();
      if (_backend == null) {
        // init() failed; retry it so a transient startup error is recoverable.
        await init();
      }
      if (!_ready) await _prepare();
      final backend = _backend;
      final backendId = _backendId;
      final log = _logger;
      if (!_ready || backend == null || backendId == null || log == null) {
        final message = _message ?? 'Sync is not ready';
        _lastResult = SyncRunResult(ok: false, blocked: true, message: message);
        return _lastResult!;
      }
      _phase = 'syncing';
      final watch = Stopwatch()..start();
      try {
        final engine = IncrementalSyncEngine(
          backend,
          trigger: SyncTrigger.manual,
          cancellation: SyncCancellationToken(),
          diaryStore: RepoSyncDiaryStore(_diaries),
          categoryStore: RepoSyncCategoryStore(_categories),
          tagStore: RepoSyncTagStore(_tags),
          placeStore: RepoSyncPlaceStore(_places),
          tombstoneStore: RepoSyncTombstoneStore(_tombstones),
          logger: log,
          openDiaries: _openDiaries,
          pending: _pending,
          dirty: _dirty,
          configuredBackends: () async => {backendId},
        );
        final report = await _guard.runExclusive(engine.sync);
        final ok = report.failed == 0 && !report.cancelled;
        final result = SyncRunResult(
          ok: ok,
          message: report.userSummary(),
          pushed: report.pushed.diaries,
          pulled: report.pulled.diaries,
          failed: report.failed,
          media: report.pushed.mediaFiles + report.pulled.mediaFiles,
          cancelled: report.cancelled,
        );
        _lastResult = result;
        _phase = 'ready';
        _message = null;
        if (ok) {
          _lastSuccessAt = DateTime.now();
          MoodiaryKVs.lastSyncTime.set(_lastSuccessAt!.millisecondsSinceEpoch);
        }
        debugPrint(
          '[sync] $reason ${ok ? 'ok' : 'partial'} in ${watch.elapsedMilliseconds}ms: '
          'pushed=${result.pushed} pulled=${result.pulled} failed=${result.failed} '
          '${result.message}',
        );
        return result;
      } on SyncPausedException catch (error) {
        _phase = 'blocked';
        _message = error.message;
        _lastResult = SyncRunResult(ok: false, blocked: true, message: error.message);
        return _lastResult!;
      } on SyncException catch (error) {
        _phase = 'error';
        _message = error.message;
        _lastResult = SyncRunResult(ok: false, message: error.message);
        return _lastResult!;
      } catch (error, stack) {
        _phase = 'error';
        _message = '$error';
        _lastResult = SyncRunResult(ok: false, message: '$error');
        debugPrint('[sync] $reason failed: $error\n$stack');
        return _lastResult!;
      } finally {
        if (_phase == 'syncing') _phase = 'ready';
      }
    });
  }

  Map<String, Object?> statusJson() => {
    'enabled': _config.syncEnabled,
    'configured': _config.syncConfigured,
    'ready': _ready,
    'phase': _phase,
    'encrypted': _encrypted,
    'message': _message,
    'intervalSeconds': _config.syncInterval.inSeconds,
    'lastAttemptAt': _lastAttemptAt?.toUtc().toIso8601String(),
    'lastSuccessAt': _lastSuccessAt?.toUtc().toIso8601String(),
    if (_lastResult != null) 'lastResult': _lastResult!.toJson(),
  };

  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    await _logger?.dispose();
  }
}
