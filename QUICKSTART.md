# Quick start

## Prerequisites
- Both phones on the same Tailscale tailnet, both connected.
- iPhone: Tailscale, plus a signer (ESign or Feather).
- Android: Tailscale. Termux only if you want the Node relay instead of the built-in one.

## 1. Configure
    bash configure.sh 100.x.y.z

Uses the relay phone's tailnet address. Regenerates the three tokens and rewrites
`iphone/Config.swift` and `android/app/build.gradle.kts`.

## 2. Build
    bash go.sh

Runs both workflows and drops the artefacts in `~/dl`.

## 3. Install the agent (iPhone)
    bash publish-ipa.sh

Prints an `itms-services` URL. Open it in Safari on the iPhone. The profile is
locked to one UDID — a different phone needs its own profile and a rebuild.

## 4. Install the relay (Android)
    termux-open ~/dl/Monitor-apk/app-debug.apk
Then Settings > Apps > Monitor > Battery > Unrestricted.

## 5. Permission pass on the iPhone
Camera, Microphone, Motion & Fitness, Photos (Full Access), Contacts, Calendar,
Reminders, Health, Location (Always). Reinstalling wipes all of these — the pass
has to be redone every time.

## 6. Open the dashboard
In the Android app, not a browser. `http://100.x.y.z:8080/?t=<viewer token>`
works too, but only from the tailnet.

## Aftercare
- Never force-quit the iPhone app. Only movement revives it.
- Never force-quit the Android app. It is the relay.
- Keep Tailscale connected on both. Tunnel down breaks clips and the dashboard.
- Re-sign before the profile expires. The updater only nudges; you still tap Install.
