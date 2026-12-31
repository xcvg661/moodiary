library;

// Headless sync primitives used by the NAS companion service. Kept out of the
// app-facing barrel, which exposes the SyncController workflow instead.
export 'src/application/cloud_key_service.dart'
    show CloudKeyService, CloudAction, UnlockResult;
export 'src/application/sync_operation_guard.dart';
export 'src/data/cloud_state.dart'
    hide ambiguousObjectPath, deletableAppObject;
export 'src/data/codec.dart' show SyncCipher;
export 'src/data/impl/webdav_sync.dart';
export 'src/data/incremental_engine.dart';
export 'src/data/model/sync_provider.dart';
export 'src/data/sync_exclusive.dart';
export 'src/data/sync_key_manager.dart';
export 'src/data/sync_logger.dart';
export 'src/data/sync_stores.dart';
