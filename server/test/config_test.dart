import 'package:flutter_test/flutter_test.dart';
import 'package:moodiary_server/src/config.dart';

void main() {
  test('config parses environment and applies defaults', () {
    final config = ServerConfig.fromEnvironment({
      'MOODIARY_API_TOKEN': 'secret',
      'MOODIARY_PORT': '9000',
      'MOODIARY_DATA_DIR': '/srv/moodiary',
      'MOODIARY_WEBDAV_URL': 'https://dav.example.com/remote.php/dav/files/me/',
      'MOODIARY_WEBDAV_USERNAME': 'me',
      'MOODIARY_WEBDAV_PASSWORD': 'app-password',
      'MOODIARY_PUBLIC_HOSTS': 'diary.example.com, nas.example.com',
      'MOODIARY_ALLOWED_ORIGINS': 'https://diary.example.com',
      'MOODIARY_SYNC_INTERVAL_SECONDS': '60',
      'MOODIARY_PUBLIC_URL': 'https://diary.example.com/',
    });
    expect(config.apiToken, 'secret');
    expect(config.port, 9000);
    expect(config.dataDir, '/srv/moodiary');
    expect(config.syncEnabled, isTrue);
    expect(config.mcpEnabled, isTrue);
    expect(config.mcpPort, 8765);
    expect(config.webdavUsername, 'me');
    expect(config.syncInterval, const Duration(seconds: 60));
    expect(config.publicHosts, {'diary.example.com', 'nas.example.com'});
    expect(config.publicBaseUrl, 'https://diary.example.com');
  });

  test('config validates numbers and booleans', () {
    expect(
      () => ServerConfig.fromEnvironment({'MOODIARY_PORT': 'abc'}),
      throwsFormatException,
    );
    expect(
      () => ServerConfig.fromEnvironment({'MOODIARY_SYNC_ENABLED': 'maybe'}),
      throwsFormatException,
    );
    final config = ServerConfig.fromEnvironment({
      'MOODIARY_MCP_ENABLED': 'false',
      'MOODIARY_SYNC_ENABLED': 'false',
    });
    expect(config.mcpEnabled, isFalse);
    expect(config.syncEnabled, isFalse);
    expect(config.apiToken, isEmpty);
  });

  test('config disables sync when no WebDAV URL is provided', () {
    final config = ServerConfig.fromEnvironment({'MOODIARY_DATA_DIR': '/data'});
    expect(config.syncEnabled, isFalse);
    expect(config.syncConfigured, isFalse);
  });
}
