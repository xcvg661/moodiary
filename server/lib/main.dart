import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'src/api_server.dart';
import 'src/config.dart';
import 'src/runtime.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final ServerConfig config;
  try {
    config = ServerConfig.fromEnvironment(Platform.environment);
  } on FormatException catch (error) {
    stderr.writeln('[config] ${error.message}');
    exitCode = 2;
    return;
  }
  if (config.apiToken.isEmpty) {
    stderr.writeln(
      '[config] MOODIARY_API_TOKEN is required. Generate one with '
      '`openssl rand -hex 24` and put it in your .env file.',
    );
    exitCode = 2;
    return;
  }

  // The Linux runner deliberately keeps its GTK window hidden; this empty
  // widget gives the engine a normal first frame without adding any UI.
  runApp(const SizedBox.shrink());

  final MoodiaryRuntime runtime;
  try {
    runtime = await MoodiaryRuntime.create(config);
  } catch (error, stack) {
    stderr.writeln('[boot] failed to initialize Moodiary server: $error\n$stack');
    exitCode = 1;
    return;
  }
  final server = ApiServer(runtime: runtime, config: config);
  try {
    await server.start();
  } catch (error, stack) {
    stderr.writeln('[boot] failed to start HTTP server: $error\n$stack');
    await runtime.dispose();
    exitCode = 1;
    return;
  }

  stdout.writeln(
    'Moodiary NAS is ready • REST/Web http://${config.host}:${server.port} '
    '• MCP ${config.mcpEnabled ? 'port ${config.mcpPort}' : 'disabled'} '
    '• data ${config.dataDir}',
  );

  var shuttingDown = false;
  Future<void> shutdown(ProcessSignal signal) async {
    if (shuttingDown) return;
    shuttingDown = true;
    stdout.writeln('Received $signal, shutting down…');
    await server.stop();
    await runtime.dispose();
    exit(0);
  }

  for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    try {
      signal.watch().listen((signal) => unawaited(shutdown(signal)));
    } catch (_) {
      // Signal streams are not available on every platform.
    }
  }
}
