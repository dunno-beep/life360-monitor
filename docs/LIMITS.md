# Limits and caveats

- **Transport metadata:** `/mqtt` accepts tokenless connections from the tailnet for backward compatibility while deployed agents predate the gate (`mqttUnauthed` in `/health` counts them); a present token must be valid, and viewer and control tokens must differ; the relay refuses to start when `CONTROL_TOKEN` equals `VIEWER_TOKEN` unless `ALLOW_VIEWER_CONTROL=1`. Using the external `broker.emqx.io` fallback still exposes topic names (hashed token namespace), timing, and message sizes to a third-party broker; the app token is committed in this repository, and token rotation is on the v1.1 list.
- **Tokenless `/mqtt` compatibility:** `/mqtt` accepts tokenless clients from the tailnet for backward compatibility while deployed agents predate the gate; `mqttUnauthed` in `/health` counts them; flip to strict once every agent is updated.
- **iOS staging is inert until reinstall:** pending iOS plumbing changes are staged but do not affect the deployed build until the next install; the strict `/mqtt` flip follows that batch install (one bump per deployment, one install per batch; see `docs/RUNBOOK.md`).
- **Call history:** there is no public iOS call-log API. Call numbers are not available from `CXCallObserver`; `tools/call-import/` is an optional host-side backup parser and numbers are lagged, backup-sourced, and labelled accordingly in the UI.
- **Live Caller ID Lookup:** Apple's Live Caller ID Lookup cannot be used to log numbers because it uses PIR; it is not a call-history source.
- **Contact guesses:** contact correlation is rendered as “maybe — Name”, never as a confirmed number.
- **Private APIs:** private APIs are permitted for this personal project, but none are currently used. Call history via a private framework is a candidate, not a commitment.
- **Screen Time:** Apple Family Controls entitlement approval is required and still gates Screen Time. If the signing account cannot enable Family Controls, Screen Time is unavailable in v1.
- **Signing:** hosted runners currently top out at Xcode 26.6 (iOS 26 SDK); simulator smoke uses the newest iOS 27 runtime where obtainable. Revisit on the first `macos-27` image.

## Stored mojibake repair

`tools/repair-mojibake.mjs` is a best-effort one-off repair for already-stored keylog rows that were corrupted by the earlier charset/UTF-8 issue. It requires an explicit `--file <path>` (or JSON on stdin) and dry-runs by default (row count, before/after samples, changed count), writing only with `--apply` on a file. Pull the live Android store with `curl "http://127.0.0.1:8080/export?t=<token>" -o keylog.json`. A row is changed only when `Buffer.from(text, 'latin1').toString('utf8')` is valid UTF-8 and strictly reduces its U+FFFD count; all other rows are left untouched.
- **Plaintext at rest:** Transport crypto protects frames in transit and public-broker `/bin` payloads, but local storage is not encrypted at rest in v1. Android relay clips live as plain WAV files in the app-private `filesDir/clips` directory, and exported/saved copies go to public Downloads/MediaStore. The iOS outbox is a plaintext JSONL file in the app container. Protect device storage/backups accordingly.
