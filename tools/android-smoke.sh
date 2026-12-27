#!/usr/bin/env bash
# Scripted Android emulator smoke. Fails on the first failed assertion and
# captures logcat, screenshots, and dumpsys activity services for every step.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
PKG="com.you.life360monitor"
ACTIVITY="$PKG/.MainActivity"
SERVICE="$PKG/.RelayService"
EVIDENCE_DIR="${EVIDENCE_DIR:-$ROOT/android-smoke-evidence}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
LOCAL_PORT="${LOCAL_PORT:-18080}"
export LOCAL_PORT
mkdir -p "$EVIDENCE_DIR/logcat" "$EVIDENCE_DIR/screenshots" "$EVIDENCE_DIR/dumpsys"
: > "$EVIDENCE_DIR/steps.txt"

STEP_NUM="00"
STEP_NAME="setup"
STEP_SLUG="setup"
LOGCAT_PID=""
FAILED=0

capture_step() {
  local idx="$1" slug="$2"
  adb logcat -d -v threadtime > "$EVIDENCE_DIR/logcat/${idx}-${slug}.log" 2>&1 || true
  adb exec-out screencap -p > "$EVIDENCE_DIR/screenshots/${idx}-${slug}.png" 2>&1 || true
  adb shell dumpsys activity services > "$EVIDENCE_DIR/dumpsys/${idx}-${slug}.txt" 2>&1 || true
}

on_exit() {
  local rc=$?
  trap - ERR EXIT
  if [ -n "$LOGCAT_PID" ]; then
    kill "$LOGCAT_PID" >/dev/null 2>&1 || true
    wait "$LOGCAT_PID" >/dev/null 2>&1 || true
  fi
  capture_step "99-final" "exit" || true
  if [ "$rc" -ne 0 ]; then
    echo "SMOKE FAILED at step $STEP_NUM ($STEP_NAME)"
    {
      echo
      echo "### SMOKE FAILED — step $STEP_NUM: $STEP_NAME"
      echo "Evidence: android-smoke-evidence/"
    } >> "$SUMMARY" 2>/dev/null || true
  else
    echo "SMOKE PASS"
    {
      echo
      echo "### SMOKE PASS"
      echo "All emulator assertions passed."
    } >> "$SUMMARY" 2>/dev/null || true
  fi
  exit "$rc"
}

on_err() {
  local rc=$?
  local line="${1:-?}"
  if [ "$FAILED" -eq 0 ]; then
    FAILED=1
    echo "ASSERTION FAILED: step $STEP_NUM ($STEP_NAME) — script error at line $line (rc=$rc)" >&2
    echo "::error title=Assertion failed: step $STEP_NUM $STEP_NAME::script error at line $line (rc=$rc)"
    {
      echo
      echo "### FAIL — step $STEP_NUM: $STEP_NAME"
      echo "script error at line $line (rc=$rc)"
    } >> "$SUMMARY" 2>/dev/null || true
  fi
  exit "$rc"
}

trap 'on_err $LINENO' ERR
trap on_exit EXIT

fail_assert() {
  FAILED=1
  local msg="$1"
  echo "ASSERTION FAILED: step $STEP_NUM ($STEP_NAME) — $msg" >&2
  echo "::error title=Assertion failed: step $STEP_NUM $STEP_NAME::$msg"
  {
    echo
    echo "### FAIL — step $STEP_NUM: $STEP_NAME"
    echo "$msg"
  } >> "$SUMMARY" 2>/dev/null || true
  capture_step "${STEP_NUM}-FAIL" "failed" || true
  exit 1
}

begin_step() {
  STEP_NUM="$1"
  STEP_NAME="$2"
  STEP_SLUG="$3"
  echo "::group::Step $STEP_NUM — $STEP_NAME"
  echo "ASSERTION STEP $STEP_NUM: $STEP_NAME"
  {
    echo
    echo "## Step $STEP_NUM — $STEP_NAME"
    echo "Result: running"
  } >> "$SUMMARY" 2>/dev/null || true
}

end_step() {
  capture_step "$STEP_NUM" "$STEP_SLUG"
  echo "PASS: step $STEP_NUM — $STEP_NAME" | tee -a "$EVIDENCE_DIR/steps.txt"
  echo "PASS: step $STEP_NUM — $STEP_NAME" >> "$SUMMARY" 2>/dev/null || true
  echo "::endgroup::"
}

service_present() {
  adb shell dumpsys activity services 2>/dev/null | grep -Eq 'com\.you\.life360monitor/(\.RelayService|com\.you\.life360monitor\.RelayService)'
}

start_relay_service() {
  local out
  out="$(adb shell am start-foreground-service -n "$SERVICE" 2>&1 || true)"
  if echo "$out" | grep -qiE 'Error|Exception|Permission Denial|not exported|does not exist'; then
    out="$(adb shell run-as "$PKG" am start-foreground-service -n "$SERVICE" 2>&1 || true)"
  fi
  if echo "$out" | grep -qiE 'Error|Exception|Permission Denial|not exported|does not exist'; then
    fail_assert "could not start RelayService without opening WebView: $out"
  fi
}

wait_relay_ready() {
  local timeout="$1"
  local deadline=$((SECONDS + timeout))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if service_present && node "$ROOT/tools/android-smoke.mjs" health >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.25
  done
  return 1
}

# Boot/emulator setup.
adb wait-for-device
adb root >/dev/null 2>&1 || true
adb wait-for-device
adb shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
adb shell wm dismiss-keyguard >/dev/null 2>&1 || true
adb shell svc power stayon true >/dev/null 2>&1 || true
adb install -r "$ROOT/android/app/build/outputs/apk/debug/app-debug.apk" >/dev/null
adb forward "tcp:${LOCAL_PORT}" tcp:8080 >/dev/null
adb logcat -c || true
adb logcat -v threadtime > "$EVIDENCE_DIR/logcat/full.log" 2>&1 &
LOGCAT_PID=$!
capture_step 00 setup

# 1. Cold start with WebView never opened — relay ready within 5 s.
begin_step 1 "Cold start with WebView never opened: relay service running and ready within 5 s" "cold-start-relay-ready-5s"
grep -q 'android:foregroundServiceType="connectedDevice|dataSync"' "$ROOT/android/app/src/main/AndroidManifest.xml" || fail_assert "foreground services connectedDevice|dataSync not declared"
grep -q 'FOREGROUND_SERVICE_CONNECTED_DEVICE' "$ROOT/android/app/src/main/AndroidManifest.xml" || fail_assert "FOREGROUND_SERVICE_CONNECTED_DEVICE permission missing"
grep -q 'FOREGROUND_SERVICE_DATA_SYNC' "$ROOT/android/app/src/main/AndroidManifest.xml" || fail_assert "FOREGROUND_SERVICE_DATA_SYNC permission missing"
adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
adb shell pm clear "$PKG" >/dev/null 2>&1 || true
sleep 0.5
start_relay_service
if ! wait_relay_ready 5; then
  fail_assert "relay service was not running and ready within 5 s without a WebView: $(adb shell dumpsys activity services 2>/dev/null | grep -E 'life360monitor|RelayService' | head -5)"
fi
if adb shell dumpsys activity activities 2>/dev/null | grep -q 'com.you.life360monitor/.MainActivity'; then
  fail_assert "MainActivity/WebView was opened during the cold-start readiness assertion"
fi
mask_logged=0
for _ in $(seq 1 30); do
  if adb logcat -d -v threadtime 2>/dev/null | grep -Eq 'foregroundServiceType mask=0x[1-9a-fA-F]'; then
    mask_logged=1
    break
  fi
  sleep 0.2
done
if [ "$mask_logged" -ne 1 ]; then
  fail_assert "non-zero foreground service type mask was not logged"
fi
end_step

# 1b. WebView-independent relay with fake MQTT device agent + viewer; drain and Activity destroy.
# NOTE: Android `am force-stop <package>` kills the package's foreground service too. The P3
# intent is to prove the relay survives Activity/WebView absence/destruction, so the harness
# verifies no Activity/WebView before the first frame and destroys the Activity with BACK after
# it has attached (never force-stopping the package/service).
begin_step "1b" "Fake MQTT device agent + viewer: frames arrive with no WebView and after Activity destruction; buffered drain ordered" "agent-viewer-webview-independent"
grep -q 'pendingPush.addLast(json)' "$ROOT/android/app/src/main/java/com/you/life360monitor/RelayServer.kt" || fail_assert "pushText does not buffer when WebView is null"
grep -q 'drained = pendingPush.toList()' "$ROOT/android/app/src/main/java/com/you/life360monitor/RelayServer.kt" || fail_assert "pendingPush is not drained by pushSnapshot/onWebViewReady"
if grep -q 'private fun pushText\|private fun pushBin' "$ROOT/android/app/src/main/java/com/you/life360monitor/RelayService.kt"; then
  fail_assert "RelayService still has a duplicate local push path"
fi
grep -q 'PendingBinCore.evict(pendingBin, 200)' "$ROOT/android/app/src/main/java/com/you/life360monitor/RelayServer.kt" || fail_assert "pendingBin cap 200 / video-first eviction missing"
grep -q 'drainHandler.postDelayed(drainRunnable, 2000)' "$ROOT/android/app/src/main/java/com/you/life360monitor/RelayServer.kt" || fail_assert "pendingBin 2s drain timer missing"
out="$(EMULATOR_RELAY=1 LOCAL_PORT="$LOCAL_PORT" node --test "$ROOT/tests/emulator.test.mjs" 2>&1)" || fail_assert "emulator harness failed: $out"
echo "$out"
end_step

# 2. Background the app — relay still running at 30 s.
begin_step 2 "Background the app: relay still running at 30 s" "background-relay-30s"
adb shell input keyevent KEYCODE_HOME >/dev/null 2>&1 || true
sleep 30
if ! service_present; then
  fail_assert "relay service missing after 30 s in background"
fi
if ! node "$ROOT/tools/android-smoke.mjs" health >/dev/null 2>&1; then
  fail_assert "relay health endpoint unavailable after 30 s in background"
fi
end_step

# 3. Force-stop and restart — service comes back.
begin_step 3 "Force-stop and restart: service comes back" "force-stop-restart"
adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
sleep 1
if service_present; then
  fail_assert "relay service still present immediately after force-stop"
fi
capture_step "03-force-stopped" "force-stopped"
adb shell pm clear "$PKG" >/dev/null 2>&1 || true
# Avoid updater and battery-optimization dialogs covering the dashboard in smoke.
cat > "$EVIDENCE_DIR/l360-prefs.xml" <<'XML'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <boolean name="autoUpdate" value="false" />
    <boolean name="askedBatt" value="true" />
</map>
XML
adb shell "run-as $PKG mkdir -p shared_prefs" >/dev/null 2>&1 || true
adb shell "run-as $PKG tee shared_prefs/l360.xml >/dev/null" < "$EVIDENCE_DIR/l360-prefs.xml" >/dev/null 2>&1 || true
adb shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
start_relay_service
if ! wait_relay_ready 10; then
  fail_assert "relay service did not come back after force-stop/restart"
fi
end_step

# 4. Open dashboard — renders and seeded keylog newest-first.
begin_step 4 "Open dashboard: renders and keylog rows appear newest-first when seeded" "dashboard-keylog-order"
adb shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
adb shell am start -W -n "$ACTIVITY" >/dev/null
sleep 1
out="$(node "$ROOT/tools/android-smoke.mjs" dashboard-ready 2>&1)" || fail_assert "dashboard did not render: $out"
echo "$out"
out="$(node "$ROOT/tools/android-smoke.mjs" seed-keylog 2>&1)" || fail_assert "keylog assertion failed: $out"
echo "$out"
end_step

# 5. Seed three clips, play one — playback starts and no crash.
begin_step 5 "Seed three clips, play one: playback starts and no crash" "clips-playback"
out="$(node "$ROOT/tools/android-smoke.mjs" seed-clips-play 2>&1)" || fail_assert "clip seed/play failed: $out"
echo "$out"
playback_ok=0
for _ in $(seq 1 40); do
  if adb logcat -d -v threadtime 2>/dev/null | grep -q 'playback-start'; then
    playback_ok=1
    break
  fi
  sleep 0.25
done
if [ "$playback_ok" -ne 1 ]; then
  fail_assert "ClipPlayer did not log playback-start: $(adb logcat -d -v threadtime 2>/dev/null | grep AudioState | tail -5)"
fi
if [ -z "$(adb shell pidof "$PKG" 2>/dev/null || true)" ]; then
  fail_assert "app process died during clip playback"
fi
end_step

# 6. Two refreshes in a row — no duplicate rows.
begin_step 6 "Two refreshes in a row: no duplicate rows" "two-refresh-dedupe"
out="$(node "$ROOT/tools/android-smoke.mjs" refresh-twice 2>&1)" || fail_assert "duplicate rows after refreshes: $out"
echo "$out"
end_step

# 7. No FATAL EXCEPTION in logcat across the run.
begin_step 7 "Assert no FATAL EXCEPTION in logcat across the whole run" "no-fatal-exception"
adb logcat -d -v threadtime > "$EVIDENCE_DIR/logcat/07-no-fatal-exception.log" 2>&1 || true
if grep -q 'FATAL EXCEPTION' "$EVIDENCE_DIR/logcat/07-no-fatal-exception.log"; then
  fail_assert "FATAL EXCEPTION found: $(grep -n -m3 'FATAL EXCEPTION' "$EVIDENCE_DIR/logcat/07-no-fatal-exception.log" | tr '\n' ' ')"
fi
end_step
