#!/bin/bash
# Build and (re)start the app on the EC2 instance. Used at first boot and by every redeploy.
# Pulls the latest commit, builds the image (the model trains during the build and the
# evaluation gates run), swaps the container and waits for the health check.
set -euo pipefail
exec > >(tee -a /var/log/churn-radar-deploy.log) 2>&1
source /etc/churn-radar.env
cd /opt/churn-radar

echo "=== deploy $(date -u +%FT%TZ) ==="
git fetch --depth 1 origin "$BRANCH"
git reset --hard FETCH_HEAD
SHA=$(git rev-parse --short HEAD)
echo "commit $SHA: $(git log -1 --format=%s)"

docker build -t "churn-radar:$SHA" -t churn-radar:latest .

docker rm -f churn-radar 2>/dev/null || true
docker run -d --name churn-radar --restart unless-stopped \
  -p 80:8501 \
  -e APP_VERSION="$SHA" \
  --log-driver awslogs \
  --log-opt awslogs-region="$AWS_REGION" \
  --log-opt awslogs-group="$LOG_GROUP" \
  --log-opt awslogs-stream="app-$SHA" \
  churn-radar:latest

for i in $(seq 60); do
  if curl -sf http://localhost/_stcore/health >/dev/null; then
    echo "healthy after $((i * 2))s, serving $SHA"
    docker image prune -f >/dev/null
    exit 0
  fi
  sleep 2
done
echo "container did not become healthy"; docker logs --tail 50 churn-radar || true
exit 1
