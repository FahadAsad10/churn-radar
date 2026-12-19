#!/bin/bash
# Runs every minute from cron: restarts the app if its health check fails 3 times in a row.
STATE=/var/tmp/churn-radar-failures
if curl -sf --max-time 5 http://127.0.0.1:8501/_stcore/health >/dev/null; then
  echo 0 > "$STATE"
  exit 0
fi
FAILS=$(( $(cat "$STATE" 2>/dev/null || echo 0) + 1 ))
echo "$FAILS" > "$STATE"
if [ "$FAILS" -ge 3 ]; then
  logger -t churn-radar-deploy -p daemon.warning "watchdog: health failed $FAILS times, restarting the app"
  docker restart churn-radar >/dev/null
  echo 0 > "$STATE"
fi
