#!/usr/bin/env bash
# End-to-end smoke test for the headless Linux bundle:
#   server A -> official WebDAV engine -> rclone WebDAV -> server B -> server A
# Run on Ubuntu with Xvfb, curl, jq and rclone installed, from the repo root.
set -euo pipefail

BUNDLE="${1:-server/build/linux/x64/release/bundle/moodiary_server}"
TOKEN="smoke-token-0123456789"
WORK="$(mktemp -d /tmp/moodiary-smoke.XXXXXX)"
WEBDAV_DIR="$WORK/webdav"
DISPLAY_NUM=":99"
XVFB_PID=""
RCLONE_PID=""
SERVER_PID=""

cleanup() {
  set +e
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
  [ -n "$RCLONE_PID" ] && kill "$RCLONE_PID" 2>/dev/null
  [ -n "$XVFB_PID" ] && kill "$XVFB_PID" 2>/dev/null
  wait 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

mkdir -p "$WEBDAV_DIR"
Xvfb "$DISPLAY_NUM" -screen 0 1024x768x24 -nolisten tcp >"$WORK/xvfb.log" 2>&1 &
XVFB_PID=$!
export DISPLAY="$DISPLAY_NUM"
rclone serve webdav "$WEBDAV_DIR" --addr 127.0.0.1:18080 --user moodiary --pass testpass \
  >"$WORK/rclone.log" 2>&1 &
RCLONE_PID=$!
sleep 2

start_server() { # data-dir port mcp-port log
  MOODIARY_DATA_DIR="$1" MOODIARY_HOST=127.0.0.1 MOODIARY_PORT="$2" \
  MOODIARY_MCP_ENABLED=false MOODIARY_MCP_PORT="$3" MOODIARY_API_TOKEN="$TOKEN" \
  MOODIARY_WEB_DIR="$PWD/server/assets/web" \
  MOODIARY_WEBDAV_URL=http://127.0.0.1:18080/ MOODIARY_WEBDAV_USERNAME=moodiary \
  MOODIARY_WEBDAV_PASSWORD=testpass MOODIARY_SYNC_INTERVAL_SECONDS=5 \
    "$BUNDLE" >"$4" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 60); do
    if curl -fsS "http://127.0.0.1:$2/health" >/dev/null 2>&1; then return 0; fi
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "server exited during startup; log:"; cat "$4"; return 1
    fi
    sleep 1
  done
  echo "server did not become healthy; log:"; cat "$4"; return 1
}

stop_server() {
  if [ -n "$SERVER_PID" ]; then
    kill -TERM "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
  fi
}

wait_synced() { # port timeout-seconds
  for _ in $(seq 1 "$2"); do
    local info
    info=$(curl -fsS -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:$1/api/v1/info")
    if echo "$info" | jq -e '.sync.ready == true and .sync.lastSuccessAt != null' >/dev/null; then
      return 0
    fi
    sleep 1
  done
  echo "sync did not become ready in time:"
  curl -sS -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:$1/api/v1/info" || true
  return 1
}

auth=(-H "Authorization: Bearer $TOKEN")
json=(-H 'Content-Type: application/json')

echo "== Server A: create diary and push =="
start_server "$WORK/data-a" 18787 18765 "$WORK/server-a.log"
wait_synced 18787 60

created=$(curl -fsS -X POST "http://127.0.0.1:18787/api/v1/diaries" \
  "${auth[@]}" "${json[@]}" -H 'Idempotency-Key: smoke-a-1' \
  -d '{"markdown":"# 从 NAS 写出的第一篇日记\n\n跨设备同步冒烟测试内容：云与山。","mood":"good","tags":["冒烟测试"]}')
echo "$created" | jq -e '.ok == true and (.diaryIds | length == 1) and .sync.ok == true' >/dev/null
ID_A=$(echo "$created" | jq -r '.diaryIds[0]')
echo "A created diary $ID_A (pushed ok)"
stop_server

echo "== Server B: pull diary, then create its own =="
start_server "$WORK/data-b" 18788 18766 "$WORK/server-b.log"
wait_synced 18788 60
for _ in $(seq 1 30); do
  read_result=$(curl -fsS -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:18788/api/v1/diaries?query=%E4%BA%91%E4%B8%8E%E5%B1%B1")
  if echo "$read_result" | jq -e '.total == 1 and (.hits[0].id == "'"$ID_A"'")' >/dev/null; then break; fi
  sleep 1
done
echo "$read_result" | jq -e '.total == 1 and (.hits[0].id == "'"$ID_A"'")' >/dev/null || {
  echo "B did not pull A's diary; log:"; cat "$WORK/server-b.log"; exit 1;
}
echo "B pulled A's diary via plain WebDAV JSON manifest"

created_b=$(curl -fsS -X POST "http://127.0.0.1:18788/api/v1/diaries" \
  "${auth[@]}" "${json[@]}" -H 'Idempotency-Key: smoke-b-1' \
  -d '{"markdown":"# B 设备写的第二篇\n\n独一无二的检索词：青海湖候鸟。","mood":"great"}')
echo "$created_b" | jq -e '.ok == true and .sync.ok == true' >/dev/null
ID_B=$(echo "$created_b" | jq -r '.diaryIds[0]')
echo "B created diary $ID_B (pushed ok)"
stop_server

echo "== Server A again: pull B's diary =="
start_server "$WORK/data-a" 18787 18765 "$WORK/server-a2.log"
wait_synced 18787 60
for _ in $(seq 1 30); do
  list_a=$(curl -fsS -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:18787/api/v1/diaries?query=%E9%9D%92%E6%B5%B7%E6%B9%96")
  if echo "$list_a" | jq -e '.total == 1 and (.hits[0].id == "'"$ID_B"'")' >/dev/null; then break; fi
  sleep 1
done
echo "$list_a" | jq -e '.total == 1 and (.hits[0].id == "'"$ID_B"'")' >/dev/null || {
  echo "A did not pull B's diary; log:"; cat "$WORK/server-a2.log"; exit 1;
}
echo "A pulled B's diary: two-way WebDAV sync works"
stop_server

echo "== Checking remote manifest and lock cleanup =="
test -f "$WEBDAV_DIR/moodiary/manifest.json"
jq -e '.version == 5 and (.entries | length >= 2)' "$WEBDAV_DIR/moodiary/manifest.json" >/dev/null
test ! -f "$WEBDAV_DIR/moodiary/sync.lock" || echo "note: sync.lock still present (lease expiry cleans it)"
echo "SMOKE OK"
