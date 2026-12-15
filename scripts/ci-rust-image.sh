#!/bin/sh
# Build the production image, run the scratch health smoke checks, then open
# the Cesium globe under CSP via Playwright. Uses the host docker.sock
# (Woodpecker trusted repo). No secrets. Native-arch build on whichever
# agent picked up the workflow (omarchibald amd64 or Mac mini arm64).
set -eu

slug=$(printf '%.12s' "${CI_COMMIT_SHA:-local}")
CI_ID="p${CI_PIPELINE_NUMBER:-0}-${slug}"
CI_IMAGE="weather-rust:ci-${CI_ID}"
NET="weather-ci-${CI_ID}"
APP="weather-rs-${CI_ID}"
WS_VOL="weather-ci-ws-${CI_ID}"
# Playwright image must match package-lock.json's playwright version (1.65.1).
PW_IMAGE="${PW_IMAGE:-mcr.microsoft.com/playwright:v1.65.1-noble}"
WORKSPACE="${CI_WORKSPACE:-$(pwd)}"

cleanup() {
  docker rm -f "$APP" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  docker volume rm "$WS_VOL" >/dev/null 2>&1 || true
  docker rmi "$CI_IMAGE" >/dev/null 2>&1 || true
  rm -f "$WORKSPACE"/.ci-health.body "$WORKSPACE"/.ci-index.html "$WORKSPACE"/.ci-spa.html
}
trap cleanup EXIT

echo "ci-rust-image: building ${CI_IMAGE} (DOCKER_BUILDKIT=1)"
DOCKER_BUILDKIT=1 docker build -f Dockerfile -t "$CI_IMAGE" "$WORKSPACE"

docker network create "$NET" >/dev/null

echo "ci-rust-image: starting ${APP}"
docker run -d --name "$APP" --network "$NET" --network-alias weather-rs "$CI_IMAGE" >/dev/null

# healthcheck dials 127.0.0.1:$PORT inside the process namespace, so it must
# run in the app container (or share its network), not a sibling on $NET.
ok=0
i=0
while [ "$i" -lt 25 ]; do
  if docker exec "$APP" /weather healthcheck; then
    ok=1
    break
  fi
  i=$((i + 1))
  sleep 1
done
if [ "$ok" != 1 ]; then
  echo "ci-rust-image: healthcheck timed out" >&2
  docker logs "$APP" >&2 || true
  exit 1
fi

# Capture curl stdout into the Woodpecker step FS. Do not bind-mount the
# workspace into curlimages/curl (non-root): writes there fail with curl 23.
curl_net() {
  docker run --rm --network "$NET" curlimages/curl:8.12.1 "$@"
}

curl_net -fsS "http://weather-rs:4310/api/health" >"$WORKSPACE/.ci-health.body"
cmp "$WORKSPACE/server-rs/tests/fixtures/parity/api-health.body" "$WORKSPACE/.ci-health.body"

curl_net -fsS "http://weather-rs:4310/" >"$WORKSPACE/.ci-index.html"
grep -q 'id="root"' "$WORKSPACE/.ci-index.html"

code=$(curl_net -fsS -o /dev/null -w '%{http_code}' "http://weather-rs:4310/metar-taf")
test "$code" = 200
curl_net -fsS "http://weather-rs:4310/metar-taf" >"$WORKSPACE/.ci-spa.html"
cmp "$WORKSPACE/.ci-index.html" "$WORKSPACE/.ci-spa.html"

curl_net -fsS -D - -o /dev/null "http://weather-rs:4310/cesium/Widgets/widgets.css" \
  | grep -qi 'content-type: text/css'

curl_net -fsS -D - -o /dev/null "http://weather-rs:4310/" \
  | grep -q "script-src 'self' 'wasm-unsafe-eval'"

echo "ci-rust-image: globe under CSP (${PW_IMAGE})"
# Docker Desktop (Mac mini) cannot bind-mount the Woodpecker workspace path.
# Stream the CSP inputs into a named volume via tar (works with docker.sock
# on both omarchibald and the Mac mini).
docker volume create "$WS_VOL" >/dev/null
tar -C "$WORKSPACE" -cf - package.json package-lock.json scripts \
  | docker run -i --rm -v "$WS_VOL:/work" -w /work alpine:3.20 tar -xf -
docker run --rm --network "$NET" \
  -v "$WS_VOL:/work" -w /work \
  -e CSP_BASE_URL=http://weather-rs:4310 \
  -e npm_config_cache=/tmp/npm \
  -e CI=true \
  "$PW_IMAGE" \
  bash -lc 'npm ci && node scripts/check-csp-globe.mjs'

echo "ci-rust-image: ok"
