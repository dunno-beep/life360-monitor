# Limits and caveats

- **Transport metadata:** using the external `broker.emqx.io` fallback exposes topic names (hashed token namespace), timing, and message sizes to a third-party broker. The app token is committed in this repository; anyone with repo access can derive the topic namespace and observe metadata. Token rotation is on the v1.1 list.
- **Call history:** there is no public iOS call-log API. Call numbers are not available from `CXCallObserver`; `tools/call-import/` is an optional host-side backup parser and numbers are lagged, backup-sourced, and labelled accordingly in the UI.
- **Live Caller ID Lookup:** Apple's Live Caller ID Lookup cannot be used to log numbers because it uses PIR; it is not a call-history source.
- **Contact guesses:** contact correlation is rendered as “maybe — Name”, never as a confirmed number.
- **Private APIs:** private APIs are permitted for this personal project, but none are currently used. Call history via a private framework is a candidate, not a commitment.
- **Screen Time:** Apple Family Controls entitlement approval is required and still gates Screen Time. If the signing account cannot enable Family Controls, Screen Time is unavailable in v1.
- **Signing:** hosted runners currently top out at Xcode 26.6 (iOS 26 SDK); simulator smoke uses the newest iOS 27 runtime where obtainable. Revisit on the first `macos-27` image.
