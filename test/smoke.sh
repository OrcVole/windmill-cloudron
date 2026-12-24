#!/bin/bash
# Runtime smoke gate — runs the image the way Cloudron does (root entry, read-only rootfs, tmpfs
# /run + /tmp, /app/data volume, runs-as-cloudron) and asserts real behaviour. Exits non-zero on
# any failure. This is the gate that catches the things a build-time linkage check cannot.
#
# Usage: test/smoke.sh [image]   (default: local/windmill-cloudron:dev)
set -euo pipefail

IMAGE="${1:-local/windmill-cloudron:dev}"
ENGINE="$(command -v podman || command -v docker)"

# --- identity guard (#188): refuse to test an image that is not this checkout's version --------
# The default tag above is built by nothing in this repo, so it WILL eventually go stale, and
# every assertion below then passes against the wrong subject. ABORT, not FAIL.
_g_want=$(grep -o '"upstreamVersion"[^,]*' "$(dirname "$0")/../CloudronManifest.json" | head -1 | cut -d'"' -f4)
_g_got=$("$ENGINE" run --rm --entrypoint /app/code/windmill "$IMAGE" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
if [ -z "$_g_got" ] || [ "$_g_want" != "$_g_got" ]; then
  echo "ABORT: ${IMAGE} bakes windmill '${_g_got:-unreadable}', manifest says '${_g_want}'." >&2
  echo "       Build from this checkout before smoking it (stale-tag trap, field guide #188)." >&2
  exit 2
fi
echo "identity: image bakes windmill ${_g_got}, matching the manifest"
NAME="windmill-smoke-$$"
VOL="windmill-smoke-vol-$$"
PGVOL="windmill-smoke-pg-$$"
PORT=8099
BASE="http://127.0.0.1:${PORT}"
fail() { echo "SMOKE FAIL: $*" >&2; "$ENGINE" logs "$NAME" 2>&1 | tail -40 >&2; cleanup; exit 1; }
cleanup() { "$ENGINE" rm -f "$NAME" >/dev/null 2>&1 || true; "$ENGINE" volume rm "$VOL" "$PGVOL" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "==> smoke: starting ${IMAGE} Cloudron-style"
"$ENGINE" volume create "$VOL" >/dev/null
"$ENGINE" volume create "$PGVOL" >/dev/null
"$ENGINE" run -d --name "$NAME" \
  -e CLOUDRON_APP_ORIGIN=https://windmill.smoke.local \
  -e CLOUDRON_APP_DOMAIN=windmill.smoke.local \
  -v "$VOL":/app/data -v "$PGVOL":/app/pgdata -p ${PORT}:8000 \
  --read-only --tmpfs /run:exec --tmpfs /tmp:exec --shm-size=512m \
  "$IMAGE" >/dev/null

echo "==> smoke: waiting for /health"
ok=
for _ in $(seq 1 60); do
  if [ "$(curl -fsS -o /dev/null -w '%{http_code}' "${BASE}/health" 2>/dev/null)" = "200" ]; then ok=1; break; fi
  sleep 2
done
[ -n "$ok" ] || fail "/health never returned 200"
echo "    /health 200 (no auth) OK  [liveness — served by nginx before the backend is ready]"

echo "==> smoke: waiting for Windmill readiness (/api/version) — migrations run first"
ready=
for _ in $(seq 1 60); do
  # Upstream 1.896.0 and later answer a signed-out /api/version with the edition only ("CE" or "EE"),
  # and the exact version only to a signed-in caller, so readiness is "an edition answers" and the
  # version itself is asserted after login below. The expected version still comes from the MANIFEST,
  # never hardcoded: a pinned '1.741.0' here outlived two upstream bumps and made the suite
  # red-on-healthy, unnoticed because unrun (2026-08-03)
  if curl -fsS "${BASE}/api/version" 2>/dev/null | grep -qxE 'CE|EE'; then ready=1; break; fi
  sleep 2
done
[ -n "$ready" ] || fail "/api/version never answered with an edition (backend not ready)"
echo "    /api/version answers (signed-out: edition only) OK"

[ "$(curl -fsS -o /dev/null -w '%{http_code}' "${BASE}/" 2>/dev/null)" = "200" ] || fail "/ did not return 200"
echo "    / (frontend) 200 OK"

echo "==> smoke: authenticated operation (default-cred login + whoami)"
TOKEN="$(curl -fsS -X POST "${BASE}/api/auth/login" -H 'Content-Type: application/json' \
  -d '{"email":"admin@windmill.dev","password":"changeme"}' 2>/dev/null || true)"
[ "${#TOKEN}" -ge 16 ] || fail "login did not return a token"
curl -fsS "${BASE}/api/users/whoami" -H "Authorization: Bearer ${TOKEN}" 2>/dev/null \
  | grep -q '"super_admin":true' || fail "whoami did not confirm super_admin"
echo "    login + whoami(super_admin) OK"

# The version is now shown only to a signed-in caller (upstream 1.896.0, #12913 for scoped and job tokens).
curl -fsS "${BASE}/api/version" -H "Authorization: Bearer ${TOKEN}" 2>/dev/null | grep -qF "${_g_want}" \
  || fail "signed-in /api/version did not report ${_g_want}"
echo "    signed-in /api/version reports ${_g_want} OK"

# A worker that crash-loops still shows up as a process between restarts, and every check above
# passes without one. Running a job is the only proof the worker path works; the answer is computed
# by the worker ($((6*7))), so an echo of the input cannot fake it. Added 2026-09-23 after langfuse's
# worker crash-looped behind a green smoke test.
echo "==> smoke: a real job runs through a worker"
JOB="$(curl -fsS -m 180 -X POST "${BASE}/api/w/admins/jobs/run_wait_result/preview" \
  -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' \
  -d '{"content":"echo \"smoke-$((6*7))\"","language":"bash","args":{}}' 2>/dev/null || true)"
echo "$JOB" | grep -q 'smoke-42' || fail "a bash job did not complete through a worker (got: ${JOB:0:200})"
echo "    bash job computed by a worker OK"

# Cloudron deletes files older than 10 days from a running app's /tmp (cleanupTmpVolume in its janitor.js). Windmill's
# default working directory is there, so the installed Python lost files and every Python job failed. Added 2026-12-24.
echo "==> smoke: Python jobs survive Cloudron's /tmp clean-up"
pyjob() { curl -fsS -m 240 -X POST "${BASE}/api/w/admins/jobs/run_wait_result/preview" -H "Authorization: Bearer ${TOKEN}" \
  -H 'Content-Type: application/json' -d "{\"content\":\"import json, decimal\\ndef main():\\n    return 'py-' + str(6*$1)\",\"language\":\"python3\",\"args\":{}}" 2>&1 || true; }
OUT="$(pyjob 7)"; grep -q 'py-42' <<<"$OUT" || fail "a Python job did not run before the clean-up (got: ${OUT:0:300})"
"$ENGINE" exec "$NAME" sh -c "find /tmp /run/windmill -type f -exec touch -d '11 days ago' {} + ; find /tmp -type f -mtime +10 -exec rm -rf {} +"
OUT="$(pyjob 8)"; grep -q 'py-48' <<<"$OUT" || fail "Python jobs break after Cloudron's /tmp clean-up (got: ${OUT:0:300})"
echo "    a Python job runs before and after the clean-up OK"

echo "==> smoke: server + worker process split (not standalone)"
WM_PROCS="$("$ENGINE" exec "$NAME" sh -c 'ps -C windmill -o pid= 2>/dev/null | wc -l' | tr -d '[:space:]')"
[ "${WM_PROCS:-0}" -ge 2 ] || fail "expected >=2 windmill processes (1 server + >=1 worker); found ${WM_PROCS}"
echo "    ${WM_PROCS} windmill processes (server + worker split, not standalone) OK"

echo "==> smoke: runs as cloudron + read-only rootfs"
"$ENGINE" exec "$NAME" sh -c 'id -un windmill >/dev/null 2>&1; ps -o user= -C windmill | grep -qx cloudron' \
  || fail "windmill is not running as cloudron"
"$ENGINE" exec "$NAME" sh -c 'touch /app/code/should_fail 2>/dev/null && echo wrote' | grep -q wrote \
  && fail "/app/code is writable (should be read-only)" || true
echo "    runs-as-cloudron + /app/code read-only OK"

echo "==> smoke: no DB password in logs"
PW="$("$ENGINE" exec "$NAME" sh -c 'cut -d= -f2 /app/data/.secrets/db.env')"
[ -n "$PW" ] && ! "$ENGINE" logs "$NAME" 2>&1 | grep -q "$PW" || fail "DB password leaked into logs"
echo "    no secret in logs OK"

echo "==> SMOKE PASS"
