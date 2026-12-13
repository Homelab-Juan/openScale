#!/usr/bin/env bash
# M10.8 Slice 12 cross-repository E2E harness.
#
# Builds the real Recuerdos server, bootstraps a synthetic owner in
# a temporary database, starts the server on localhost, mints a
# pairing token through the real session API, then runs the Swift
# end-to-end test (real pairing, finalizer, history store, durable
# outbox, response-loss injection, restart, exact replay) against
# it, and finally asserts via the owner-scoped read API that the
# server holds the event exactly once.
#
# Requirements: go, python3 (stdlib only), swift 6.4 on PATH
# (e.g. PATH=$HOME/opt/swift-6.4.3/usr/bin:$PATH).
# Env overrides: RECORDEOS_DIR, HEALTH_E2E_PORT (default 18099),
# KEEP_WORK=1 to retain the temp workdir for debugging.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENSCALE_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
RECORDEOS_DIR="${RECORDEOS_DIR:-$OPENSCALE_ROOT/../recuerdos}"
PORT="${HEALTH_E2E_PORT:-18099}"
BASE="http://127.0.0.1:$PORT"
LOGIN="e2eowner"
PASSWORD="e2e-password-for-harness-1"
SLOT="11111111-2222-4333-8444-555555555555"

WORK="$(mktemp -d /tmp/opencode/health-e2e.XXXXXX)"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  if [ "${KEEP_WORK:-0}" = "1" ]; then
    echo "health-sync-e2e: workdir kept at $WORK"
  else
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT

echo "==> building recuerdos server"
(cd "$RECORDEOS_DIR/server" && CGO_ENABLED=0 go build -o "$WORK/recuerdos" ./cmd/recuerdos)

echo "==> bootstrapping synthetic owner (temp database)"
printf '%s\n%s\n%s\n%s\n' "$LOGIN" "E2E Home" "$PASSWORD" "$PASSWORD" \
  | "$WORK/recuerdos" admin bootstrap --data-dir "$WORK/data" >/dev/null

echo "==> starting server on $BASE"
APP_ENV=development COOKIE_SECURE=false DATA_DIR="$WORK/data" PORT="$PORT" \
  "$WORK/recuerdos" >"$WORK/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 60); do
  if curl -s -o /dev/null "$BASE/api/v1/health/device"; then break; fi
  sleep 0.5
done
curl -s -o /dev/null "$BASE/api/v1/health/device" || { cat "$WORK/server.log"; exit 1; }

echo "==> login + mint pairing token (session API)"
python3 - "$BASE" "$LOGIN" "$PASSWORD" "$WORK/session.env" <<'PY'
import json, sys, urllib.request

base, login, pw, out_path = sys.argv[1:5]

def call(method, path, body=None, headers=None):
    req = urllib.request.Request(
        base + path,
        data=json.dumps(body).encode() if body is not None else None,
        method=method,
        headers={"Content-Type": "application/json", **(headers or {})},
    )
    with urllib.request.urlopen(req) as res:
        return res.status, res.headers, res.read().decode()

status, headers, body = call("POST", "/api/v1/auth/login", {"loginName": login, "password": pw})
assert status == 200, (status, body)
cookie = headers["Set-Cookie"].split(";")[0]
csrf = json.loads(body)["csrfToken"]

status, _, body = call(
    "POST", "/api/v1/health/pairing-tokens", {},
    {"Cookie": cookie, "X-CSRF-Token": csrf},
)
assert status == 201, (status, body)
token = json.loads(body)["pairingToken"]
with open(out_path, "w") as fh:
    fh.write(f"COOKIE={cookie}\nTOKEN={token}\n")
print("session + pairing token ready")
PY
# shellcheck disable=SC1090
. "$WORK/session.env"

echo "==> running Swift E2E test against the real server"
(
  cd "$OPENSCALE_ROOT/ios/OkOkScale"
  HEALTH_E2E_BASE_URL="$BASE" \
  HEALTH_E2E_PAIRING_TOKEN="$TOKEN" \
  HEALTH_E2E_SLOT="$SLOT" \
  HEALTH_E2E_EVENT_ID_FILE="$WORK/event-id.txt" \
  swift test --filter HealthSyncE2ETests 2>&1 | grep -v libxml2 | tail -20
)

EVENT_ID="$(cat "$WORK/event-id.txt")"
echo "==> asserting server holds event $EVENT_ID exactly once"
python3 - "$BASE" "$COOKIE" "$EVENT_ID" <<'PY'
import json, sys, urllib.request

base, cookie, event_id = sys.argv[1:4]

def get(path):
    req = urllib.request.Request(base + path, headers={"Cookie": cookie})
    with urllib.request.urlopen(req) as res:
        return res.status, res.read().decode()

status, body = get("/api/v1/health/measurement-events")
assert status == 200, (status, body)
count = body.count(event_id)
assert count == 1, f"event appears {count} times in owner list (want exactly 1): {body}"
events = json.loads(body)["measurementEvents"]
assert len(events) == 1, events
status, body = get(f"/api/v1/health/measurement-events/{event_id}")
assert status == 200 and event_id in body, (status, body)
print(f"OK: server holds {event_id} exactly once (list+detail)")
PY

echo "health-sync-e2e: PASS"
