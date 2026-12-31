// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:moodiary_data/moodiary_data.dart';
import 'package:moodiary_files/moodiary_files.dart';
import 'package:moodiary_i18n/moodiary_i18n.dart';
import 'package:moodiary_platform/moodiary_platform.dart';
import 'package:moodiary_storage/moodiary_storage.dart';
import 'package:moodiary_sync/moodiary_sync.dart';
import 'package:moodiary_tools/moodiary_tools.dart';
import 'package:path/path.dart' as p;
import 'package:synchronized/synchronized.dart';

import 'config.dart';
import 'file_storage.dart';
import 'sync_coordinator.dart';

/// Everything the headless service owns at runtime.
class MoodiaryRuntime {
  static bool _platformPrepared = false;

  MoodiaryRuntime._({
    required this.config,
    required this.db,
    required this.diaries,
    required this.categories,
    required this.tags,
    required this.places,
    required this.insights,
    required this.tombstones,
    required this.openDiaries,
    required this.container,
    required this.idempotency,
    required this.sync,
    required Map<String, ToolDef> tools,
  }) : _tools = tools;

  final ServerConfig config;
  final MoodiaryDatabase db;
  final DiaryRepository diaries;
  final CategoryRepository categories;
  final TagRepository tags;
  final PlaceRepository places;
  final MoodInsightsRepository insights;
  final TombstoneRepository tombstones;
  final OpenDiaryRegistry openDiaries;
  final ProviderContainer container;
  final IdempotencyStore idempotency;
  final SyncCoordinator sync;
  final Map<String, ToolDef> _tools;

  /// Serializes API writes so create + sync happen in a predictable order.
  final Lock writeLock = Lock();

  Iterable<ToolDef> get tools => _tools.values;
  ToolDef? tool(String name) => _tools[name];

  ToolContext toolContext() => ToolContext(
    diaries: diaries,
    tags: tags,
    categories: categories,
    insights: insights,
    surface: ToolSurface.mcp,
  );

  static Future<MoodiaryRuntime> create(ServerConfig config) async {
    // In the Flutter Linux runner this is already initialized by the engine;
    // flutter_test does it too. Calling it keeps unit tests self-contained.
    WidgetsFlutterBinding.ensureInitialized();

    final supportDir = Directory(p.join(config.dataDir, 'app'));
    final cacheDir = Directory(p.join(config.dataDir, 'cache'));
    await supportDir.create(recursive: true);
    await cacheDir.create(recursive: true);

    if (!_platformPrepared) {
      final platform = PlatformService.get();
      platform
        ..applicationSupportDirectory = supportDir
        ..applicationSupportPath = supportDir.path
        ..applicationCacheDirectory = cacheDir
        ..applicationCachePath = cacheDir.path;
      _platformPrepared = true;
    }

    await setupPluralResolvers();
    await LocaleSettings.setLocale(AppLocale.zh);

    if (!KVStore.isInstalled) {
      KVStore.install(
        await JsonFileKVStorage.open(p.join(config.dataDir, 'kv.json')),
      );
    }
    if (!SecureKVStore.isInstalled) {
      SecureKVStore.install(
        await JsonFileSecureKVStorage.open(
          p.join(config.dataDir, 'secure.json'),
        ),
      );
    }
    await AppFiles.initCreateDir();

    final db = await MoodiaryDatabase.open(
      path: AppFiles.getRealPath('database', 'moodiary.db'),
      jiebaDictDir: AppFiles.getRealPath('database', 'jieba'),
    );
    final diaries = DiaryRepository(db);
    final categories = CategoryRepository(db);
    final tags = TagRepository(db);
    final places = PlaceRepository(db, diaries);
    final insights = MoodInsightsRepository(db);
    final tombstones = TombstoneRepository(db);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [moodiaryDatabaseProvider.overrideWithValue(db)],
    );
    final sync = SyncCoordinator(
      config: config,
      diaries: diaries,
      categories: categories,
      tags: tags,
      places: places,
      tombstones: tombstones,
      openDiaries: container.read(openDiaryRegistryProvider),
      dirty: container.read(syncDirtyDiaryIdsProvider.notifier),
      pending: container.read(syncPendingStateProvider.notifier),
      guard: container.read(syncOperationGuardProvider),
    );
    await sync.init();
    final tools = <String, ToolDef>{
      for (final tool in toolsFor(ToolSurface.mcp)) tool.name: tool,
    };
    return MoodiaryRuntime._(
      config: config,
      db: db,
      diaries: diaries,
      categories: categories,
      tags: tags,
      places: places,
      insights: insights,
      tombstones: tombstones,
      openDiaries: container.read(openDiaryRegistryProvider),
      container: container,
      idempotency: await IdempotencyStore.open(
        p.join(config.dataDir, 'idempotency.json'),
      ),
      sync: sync,
      tools: tools,
    );
  }

  Future<bool> diaryExists(String id) async {
    final diary = await diaries.getDiaryByBusinessId(id);
    return diary != null && diary.show;
  }

  Future<void> dispose() async {
    await sync.dispose();
    container.dispose();
    for (final disposable in <Future<void> Function()>[
      tags.dispose,
      places.dispose,
      categories.dispose,
      diaries.dispose,
    ]) {
      try {
        await disposable();
      } catch (_) {}
    }
    await db.close();
  }
}
