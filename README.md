# sync 2.0 / synci 2.0

Clean-room rewrite: iOS app **sync 2.0**, Android relay/dashboard **synci 2.0**,
single-source dashboard (`dashboard/index.html`), real embedded relay server, and
build-gated device media harness.

## Keyboard signing — temporary known-decaying stopgap

While `SIGN_PROVISION_KEYBOARD_B64` is pending/empty, the iOS signing workflow
**signs `Life360Keyboard.appex` with the app profile and the app profile's
entitlements**. It logs at sign time:

```text
appex signed with app profile - known-decaying
```

This is a temporary decaying stopgap only. The keyboard may survive reboot/re-sign
only until iOS revalidates the extension/profile mismatch, at which point iOS will
disable or drop it. **The fix is the keyboard profile (`SIGN_PROVISION_KEYBOARD_B64`)
with its own privileges/entitlements and app group `.1`, nothing else.**

Device acceptance to measure the decay (not assume it): with the decaying build,
open the keyboard and confirm keys log to the relay, reboot the iPhone, then confirm
whether keys still log / whether iOS removed or disabled the keyboard. Record the
observed outcome. Until that device run is performed and reported, the decay is
pending, not assumed.

When the keyboard profile is supplied, the workflow signs the appex with its own
profile/entitlements (logging `appex signed with keyboard profile`) and keeps the
exact same zero-or-one appex rule (`Life360Keyboard.appex`, bundle id
`app.cassava9339.ivory1607.keyboard`). `verify.sh` prints a `DECAYING` warning while
the app-profile fallback is active.

## Media acceptance

See `docs/MEDIA.md` and `docs/LIMITS.md`. `--target device` is the release gate;
mock mode is a pre-check only.

## Relay lifecycle

See `docs/RELAY_LIFECYCLE.md`.
