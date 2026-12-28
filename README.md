# sync 2.0 / synci 2.0

Clean-room rewrite: iOS app **sync 2.0**, Android relay/dashboard **synci 2.0**,
single-source dashboard (`dashboard/index.html`), real embedded relay server, and
build-gated device media harness.

## Keyboard signing — temporary known-decaying stopgap

While `SIGN_PROVISION_KEYBOARD_B64` is pending/empty, the iOS signing workflow
**signs `Life360Keyboard.appex` with the app profile and the app profile's
entitlements, before signing the app**. It logs exactly one sign-time line:

```text
appex signed with app profile - known-decaying, needs keyboard profile
```

The keyboard works only until iOS revalidates the extension — on reboot, re-sign,
or iOS's own extension/profile check. iOS may then disable or drop the keyboard.
**The fix is the keyboard profile (`SIGN_PROVISION_KEYBOARD_B64`) with its own
profile/entitlements and app group `.1`, and nothing else.** A reboot requires a
reinstall for the keyboard to work again.

Device acceptance (measure, do not assume): install, enable the keyboard and Full
Access, type in three apps, confirm keystrokes land attributed to the right app,
confirm keystrokes from password fields are not captured, reboot and record whether
the keyboard remains in Settings → Keyboards, then reinstall after reboot and confirm
it works again. Until this device run is performed, the lifetime is unmeasured and
must not be claimed stable.

When the keyboard profile is supplied, the workflow signs the appex with its own
profile/entitlements (logging `appex signed with keyboard profile`) and keeps the
exact same zero-or-one appex rule (`Life360Keyboard.appex`, bundle id
`app.cassava9339.ivory1607.keyboard`). `verify.sh` prints a `DECAYING` warning while
the app-profile fallback is active.

## Identity and migration

The new Android app id is `com.synci.app`; the old app id was
`com.you.life360monitor`. Before installing the new APK:
1. **Uninstall the old APK** (`com.you.life360monitor`).
2. **Re-pair** the new app.
3. **Redo the battery optimization exemption.**

`MainActivity` performs a first-run check and shows a warning dialog if the old
package is still installed.

## Current release assets

The `latest` release contains exactly two app assets:

- `sync2.apk` — Android `synci 2.0` APK
- `sync2-signed.ipa` — iOS `sync 2.0` signed IPA (current keyboard appex is the
  known-decaying app-profile-signed build)

`manifest.plist` is the OTA manifest for `sync2-signed.ipa`.

## Media acceptance

See `docs/MEDIA.md` and `docs/LIMITS.md`. `--target device` is the release gate;
mock mode is a pre-check only.

## Relay lifecycle

See `docs/RELAY_LIFECYCLE.md`.
