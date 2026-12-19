# Release gate

Three independent tiers. **Tier A or Tier B green is not device verification.**
Report exactly: `Tier A green, Tier C blocked` until Tier C is run on hardware.

## Tier A — mock iPhone agent (runs now)

Fixture: `tools/mock-agent/index.mjs` (Node, relay deps only, excluded from app builds).

```bash
DEVICE_TOKEN=<token> node tools/mock-agent/index.mjs --host 127.0.0.1 --port 8080 --rate 200 --duration 3
```

Flags: `--degrade`, `--429`, `--drop`, `--large`, `--offline`, `--rate <ms>`,
`--duration <sec>`, `--state <file>`, `--pair-url <url>`, `--mqtt-url <ws-url>`.

The mock completes pairing when `--pair-url` is supplied, persists its replay
counter to disk, publishes real sealed frames on the device topic, honours
commands, emits MQTT LWT presence when `--mqtt-url` is supplied, and exits
non-zero on any protocol violation. Its JSON summary reports sent, received,
acks, commands, outbox growth, and violations.

Drives: degrade/promote, dwell, `localOnly` with growing outbox, chunked large
round-trip, presence/LWT, retention sweep, command round-trip.

## Tier B — simulator smoke (CI, no background/relaunch)

CI job: **`simulator-smoke (no background/relaunch)`** in
`.github/workflows/ios.yml`.

- Launches the app on the iPhone 13 iOS simulator.
- Asserts process launch and enrollment screen visibility scope only.
- When transport state injection lands, drives the banner through
  `tailnet` → `publicFallback` → `localOnly` and checks settings controls.
- Does **not** test background execution, relaunch after force-quit, real
  network interfaces, camera, mic, recording, push, or Keychain persistence.

## Tier C — real device (BLOCKED until hardware is available)

Status: **BLOCKED — no iPhone/iPad available in this environment.**

Tap-by-tap steps and expected results:

1. Open `sync` → Pair → scan `synci` Pair QR. Expect relay host + 6-digit SAS.
2. Confirm SAS matches `synci`. Expect paired status and sync age updating.
3. Bring Tailscale tunnel up. Expect mode `tailnet`, no amber banner, latency
   current, messages arriving at relay.
4. Force tunnel down while app remains foreground. Wait for 2 probe failures
   inside 90 s. Expect one transition event to `publicFallback` (if toggle on)
   or `localOnly` (toggle off), persistent amber banner with latency, media
   deferred, outbox growing, no dropped records.
5. Restore tunnel. Wait for 3 consecutive probe successes and dwell. Expect one
   transition event back to `tailnet`, banner cleared, deferred media delivered,
   outbox drained, ordering/acks intact.
6. Press manual **switch now** and **pin to tailnet** controls; verify mode/event
   and banner reacts as labelled.
7. Reboot phone; verify synci starts, boot receiver, persistent state/Keychain
   counters, retention worker, and reconnection.
8. Force-quit both apps and relaunch; verify outbox recovery and no replay
   acceptance.

Blocked hardware-only set: background location, relaunch after force-quit,
BGTask re-arm, Keychain across reboot, camera, mic, clipboard banner, push.

Re-run all Tier C items before any release tag.

## Results template

```text
Date:
Build (PR/commit):
Device / iOS / Android:

Tier A: command + summary JSON + exit code
Tier B: simulator job URL + conclusion
Tier C: BLOCKED / PASS / FAIL
Transitions:
  tailnet -> publicFallback: at= probe_failures= dwell= banner= outbox_before=
  publicFallback -> tailnet: at= successes= dwell= banner= outbox_after= media_deferred=
  localOnly check:
Hardware notes:
```
