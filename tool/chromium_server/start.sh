#!/bin/bash
# Starts the headless Chromium bridge server (OpenAI-compatible local API on
# port 8787) in the background, with a small supervisor that restarts it if it
# exits. No Android app is involved.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$(cd "$DIR/../.." && pwd)"
LOG="${NOTRACK_LOG:-/tmp/opencode/notrack_server.log}"
PIDFILE="${NOTRACK_PID:-/tmp/opencode/notrack_server.pid}"
DART="${DART:-/root/flutter-sdk/bin/dart}"

if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "already running: supervisor pid $(cat "$PIDFILE")"
  exit 0
fi

mkdir -p "$(dirname "$LOG")"
SUPERVISOR=/tmp/opencode/notrack_supervisor.sh
cat > "$SUPERVISOR" <<EOF
#!/bin/bash
cd "$APP"
while true; do
  "$DART" tool/chromium_server/main.dart
  code=\$?
  echo "[supervisor] bridge server exited (\$code), restarting in 3s"
  sleep 3
done
EOF
chmod +x "$SUPERVISOR"

nohup "$SUPERVISOR" >> "$LOG" 2>&1 &
echo $! > "$PIDFILE"
echo "started supervisor pid $(cat "$PIDFILE")"
echo "log: $LOG"
