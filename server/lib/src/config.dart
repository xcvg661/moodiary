import 'dart:io';

/// Runtime configuration for the NAS companion service.
///
/// Everything is read from the environment so Docker Compose can supply it via
/// an `.env` file. Secrets never belong in the source tree.
class ServerConfig {
  const ServerConfig({
    required this.host,
    required this.port,
    required this.apiToken,
    required this.dataDir,
    required this.webDir,
    required this.appVersion,
    required this.publicBaseUrl,
    required this.mcpEnabled,
    required this.mcpPort,
    required this.publicHosts,
    required this.allowedOrigins,
    required this.webdavUrl,
    required this.webdavUsername,
    required this.webdavPassword,
    required this.syncPassphrase,
    required this.syncInterval,
    required this.syncEnabled,
  });

  final String host;
  final int port;
  final String apiToken;
  final String dataDir;
  final String webDir;
  final String appVersion;
  final String publicBaseUrl;
  final bool mcpEnabled;
  final int mcpPort;
  final Set<String> publicHosts;
  final Set<String> allowedOrigins;
  final String? webdavUrl;
  final String webdavUsername;
  final String webdavPassword;
  final String? syncPassphrase;
  final Duration syncInterval;
  final bool syncEnabled;

  bool get authEnabled => apiToken.isNotEmpty;
  bool get syncConfigured => webdavUrl != null && webdavUrl!.isNotEmpty;

  static ServerConfig fromEnvironment(Map<String, String> env) {
    String? value(String key) {
      final raw = env[key]?.trim();
      return raw == null || raw.isEmpty ? null : raw;
    }

    int integer(String key, int fallback, {int min = 1, int max = 65535}) {
      final raw = value(key);
      if (raw == null) return fallback;
      final parsed = int.tryParse(raw);
      if (parsed == null || parsed < min || parsed > max) {
        throw FormatException('$key must be an integer between $min and $max');
      }
      return parsed;
    }

    bool boolean(String key, bool fallback) {
      final raw = value(key)?.toLowerCase();
      if (raw == null) return fallback;
      return switch (raw) {
        '1' || 'true' || 'yes' || 'on' => true,
        '0' || 'false' || 'no' || 'off' => false,
        _ => throw FormatException('$key must be true/false'),
      };
    }

    Set<String> list(String key) => {
      for (final part in (value(key) ?? '').split(','))
        if (part.trim().isNotEmpty) part.trim(),
    };

    final url = value('MOODIARY_WEBDAV_URL');
    final port = integer('MOODIARY_PORT', 8787);
    final dataDir = value('MOODIARY_DATA_DIR') ?? '/data';
    if (!dataDir.startsWith('/') && !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(dataDir)) {
      throw const FormatException('MOODIARY_DATA_DIR must be an absolute path');
    }

    final syncEnabled = boolean('MOODIARY_SYNC_ENABLED', url != null);

    return ServerConfig(
      host: value('MOODIARY_HOST') ?? '0.0.0.0',
      port: port,
      apiToken: value('MOODIARY_API_TOKEN') ?? '',
      dataDir: dataDir,
      webDir: value('MOODIARY_WEB_DIR') ?? '',
      appVersion: value('MOODIARY_APP_VERSION') ?? '1.0.0',
      publicBaseUrl: (value('MOODIARY_PUBLIC_URL') ?? '').replaceFirst(
        RegExp(r'/+$'),
        '',
      ),
      mcpEnabled: boolean('MOODIARY_MCP_ENABLED', true),
      mcpPort: integer('MOODIARY_MCP_PORT', 8765),
      publicHosts: list('MOODIARY_PUBLIC_HOSTS'),
      allowedOrigins: list('MOODIARY_ALLOWED_ORIGINS'),
      webdavUrl: url,
      webdavUsername: value('MOODIARY_WEBDAV_USERNAME') ?? '',
      webdavPassword: value('MOODIARY_WEBDAV_PASSWORD') ?? '',
      syncPassphrase: value('MOODIARY_SYNC_PASSPHRASE'),
      syncInterval: Duration(
        seconds: integer(
          'MOODIARY_SYNC_INTERVAL_SECONDS',
          30,
          min: 5,
          max: 3600,
        ),
      ),
      syncEnabled: syncEnabled,
    );
  }

  /// Resolves the bundled web UI. Relative paths are resolved against the
  /// current directory; Flutter release bundles put assets under
  /// `data/flutter_assets`.
  String resolveWebDir() {
    final candidates = <String>[
      if (webDir.isNotEmpty) webDir,
      Platform.environment['MOODIARY_WEB_DIR'] ?? '',
      File(Platform.resolvedExecutable).parent.uri
          .resolve('data/flutter_assets/assets/web/')
          .toFilePath(),
      'server/assets/web',
      'assets/web',
    ];
    for (final candidate in candidates) {
      if (candidate.isEmpty) continue;
      final index = File('$candidate${Platform.pathSeparator}index.html');
      if (index.existsSync()) return candidate;
    }
    return candidates.first;
  }
}
