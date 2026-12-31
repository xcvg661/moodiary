#!/bin/sh
set -eu

# The Flutter Linux engine needs a display even though the runner never shows
# a window. Xvfb provides a tiny virtual one; the Dart service is PID 1's
# replacement via exec so SIGTERM still reaches its graceful shutdown handler.
export DISPLAY="${DISPLAY:-:99}"
Xvfb "$DISPLAY" -screen 0 1280x720x24 -nolisten tcp >/tmp/xvfb.log 2>&1 &
# Give Xvfb a moment to create its socket.
sleep 1

exec /opt/moodiary/moodiary_server "$@"
