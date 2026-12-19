#!/bin/bash
# Build and (re)start the app on the Azure VM. Used at first boot and by every redeploy.
# The app container logs to syslog (collected into Log Analytics by the Azure Monitor Agent);
# Caddy in front gets and renews a Let's Encrypt certificate for the VM's DNS name.
set -euo pipefail
exec > >(tee >(logger -t churn-radar-deploy -p daemon.info)) 2>&1
source /etc/churn-radar.env
cd /opt/churn-radar

echo "=== deploy $(date -u +%FT%TZ) ==="
git fetch --depth 1 origin "$BRANCH"
git reset --hard FETCH_HEAD
SHA=$(git rev-parse --short HEAD)
echo "commit $SHA: $(git log -1 --format=%s)"

# The model trains and the evaluation quality gates run during the build
docker build -t "churn-radar:$SHA" -t churn-radar:latest .

docker network inspect web >/dev/null 2>&1 || docker network create web
docker rm -f churn-radar 2>/dev/null || true
docker run -d --name churn-radar --restart unless-stopped --network web \
  -p 127.0.0.1:8501:8501 \
  -e APP_VERSION="$SHA" \
  --log-driver syslog --log-opt tag=churn-radar --log-opt syslog-facility=daemon \
  churn-radar:latest

if ! docker inspect caddy >/dev/null 2>&1; then
  mkdir -p /etc/caddy
  printf '%s {\n\treverse_proxy churn-radar:8501\n\tencode gzip\n}\n' "$SITE_HOST" > /etc/caddy/Caddyfile
  docker run -d --name caddy --restart unless-stopped --network web \
    -p 80:80 -p 443:443 \
    -v /etc/caddy/Caddyfile:/etc/caddy/Caddyfile:ro -v caddy_data:/data -v caddy_config:/config \
    --log-driver syslog --log-opt tag=caddy --log-opt syslog-facility=daemon \
    caddy:2
fi

for i in $(seq 60); do
  if curl -sf http://127.0.0.1:8501/_stcore/health >/dev/null; then
    echo "healthy after $((i * 2))s, serving $SHA at https://$SITE_HOST"
    docker image prune -f >/dev/null
    exit 0
  fi
  sleep 2
done
echo "container did not become healthy"
docker logs --tail 50 churn-radar || true
exit 1
