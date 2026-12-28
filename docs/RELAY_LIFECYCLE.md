# Relay lifecycle proof

- Socket/HTTP ownership is in `RelayService` (foreground service, `connectedDevice`
  type, `START_STICKY`, ongoing notification), not the Activity/WebView.
- `MainActivity` loads the dashboard with `?readonly=1`; the WebView is a read-only
  local-state client. Closing/recreating it only drops a viewer WebSocket; the relay
  service and device connection continue.
- `BootReceiver` handles `BOOT_COMPLETED`, `LOCKED_BOOT_COMPLETED`, and
  `MY_PACKAGE_REPLACED`, restarting the service and watchdog.
- `MainActivity` requests battery-optimization exemption via
  `ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`.
- `RelayServer` logs `relay uptime=<sec>s` periodically and exposes `uptime`,
  `uptimeSec`, and `relayUptime` in `GET /health`.
- Recovery/backoff: iOS transport uses bounded reconnect backoff 3s→60s; relay
  uptime and health survive activity teardown; `RelayWatchdog` restarts an absent
  service. Explicit Android **force-stop** places the package in stopped state,
  which blocks START_STICKY/alarms/boot until the user opens the app — this is an
  Android platform limitation, not a guarantee we can override.
- Device-only proofs (airplane mode 60s, activity kill/reboot, force-stop) require
  hardware/radio control; CI unit/static gates cover ownership, reconnect backoff,
  BootReceiver, readonly dashboard, battery exemption, and uptime health.

## Evidence (current)
- `RelayServer` health exposes `relayUptimeSeconds`, `reconnects`, `packetsIn`,
  `packetsOut`, `queueDepth`, `uptime`, `uptimeSec`, `relayUptime`; `RelayMain`
  harness `/health` is exercised in CI real-relay acceptance.
- `RelayService` notification updates only when text changes
  (`relay: up · N queued`), channel `IMPORTANCE_LOW` with sound/vibration disabled.
- `MainActivity` only talks to `RelayService` through the `Android.getState()` bridge
  and receives `evaluateJavascript` pushes; dashboard opens no socket when the
  native bridge is present. Recreating the WebView reads service history/state with
  no reconnect.
- `verify.sh` checks socket ownership, bridge, readonly dashboard, boot receiver,
  battery first-run prompt, uptime/counters, jitter cap 60s, and attempt reset.
- JVM `RelayServerTest` runs connect/packet/counter/reconnect checks; Android
  airplane-mode 60s, explicit force-stop, reboot and 10-minute dashboard-closed
  runs remain hardware/device-only proofs (the WebView/activity tests cannot be
  fully executed without an Android device).

## Direct-boot decision (A)
Chosen option: both `RelayService` and `BootReceiver` are `directBootAware="true"`,
and all file/asset/socket/server work is gated behind `UserManager.isUserUnlocked()`;
the service listens for `ACTION_USER_UNLOCKED` and starts the relay then, re-arming
the watchdog on unlock. Notification creation/startForeground does not touch
credential-encrypted storage. `BOOT_COMPLETED` / `LOCKED_BOOT_COMPLETED` start the
service. Actual reboot proof requires a device (not available in this environment);
static/service tests cover the guard.
