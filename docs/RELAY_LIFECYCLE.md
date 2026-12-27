# Relay lifecycle proof

- Socket/HTTP ownership is in `SynciService` (foreground service, `connectedDevice`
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
