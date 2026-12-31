library;

// Public headless entry points for the NAS companion service. The app-facing
// barrel stays UI-oriented; the server needs the raw HTTP endpoint and tool
// registration without Riverpod widget dependencies.
export 'src/tools/mcp_results.dart';
export 'src/tools/register_moodiary_tools.dart';
export 'src/transport/mcp_http_endpoint.dart';
