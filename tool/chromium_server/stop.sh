#!/bin/bash
# Stops the headless Chromium bridge server and its Chromium child.
PIDFILE="${NOTRACK_PID:-/tmp/opencode/notrack_server.pid}"
if [ -f "$PIDFILE" ]; then
  kill "$(cat "$PIDFILE")" 2>/dev/null || true
  rm -f "$PIDFILE"
fi
pkill -f 'tool/chromium_server/main.dart' 2>/dev/null || true
pkill -f 'notrack-chromium-profile' 2>/dev/null || true
echo "stopped"
