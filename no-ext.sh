#!/usr/bin/env bash
set -euo pipefail
cd ~/build/life360-monitor
A=~/assets-raw/assets
UDID="${UDID:-00008110-0004058C1410E01E}"
GRP=group.f0f60c3925d8a7e3.1
mkdir -p ~/profiles && cp -f "$A/app.mobileprovision" ~/profiles/app.mobileprovision

test -s ~/profiles/app.mobileprovision || { echo "app profile empty"; exit 1; }
grep -aq 'app.cassava9339.ivory1607<' ~/profiles/app.mobileprovision || { echo "not a profile for the app bundle id"; exit 1; }
grep -aq "$UDID" ~/profiles/app.mobileprovision || { echo "profile lacks device $UDID"; exit 1; }
grep -aq "$GRP" ~/profiles/app.mobileprovision || { echo "profile lacks app group $GRP"; exit 1; }
echo "profile ok"

cat > project.yml <<'YAML'
name: Life360
options:
  bundleIdPrefix: com.you
  deploymentTarget: { iOS: "17.0" }
targets:
  Life360:
    type: application
    platform: iOS
    sources:
      - path: iphone
        excludes: ["Keyboard.swift", "Info-keys.xml", "Screen.swift", "Relay.swift.bak"]
    info:
      path: Generated/App-Info.plist
      properties:
        CFBundleDisplayName: Life360 Sync
        CFBundleName: Life360Sync
        CFBundleShortVersionString: "24.30.0"
        CFBundleVersion: "2430000"
        UILaunchScreen: {}
        LSApplicationQueriesSchemes: [snapchat, whatsapp, instagram, fb, twitter, tiktok, telegram, signal, discord, messen, reddit, pinterest, linkedin, youtube, spotify, netflix, hinge, tinder, bumble, okcupid, pof, grindr, cashapp, venmo, paypal, chime, robinhood, coinbase, amazon, ebay, etsy, walmart, target, starbucks, doordash, ubereats, lyft, uber, comgooglemaps, waze, strava, fitbit, myfitnesspal]
        UIBackgroundModes: [audio, location, fetch]
        BGTaskSchedulerPermittedIdentifiers: [com.cassava.l360.refresh]
        NSAppTransportSecurity:
          NSAllowsArbitraryLoads: true
        NSLocalNetworkUsageDescription: "Life360 Sync talks to your relay over the tailnet."
        NSCameraUsageDescription: "Life360 uses the camera for Place photos and your profile picture."
        NSMicrophoneUsageDescription: "Life360 uses the microphone for audio Place alerts and voice check-ins."
        NSLocationWhenInUseUsageDescription: "Life360 uses your location to keep your Circle up to date."
        NSLocationAlwaysAndWhenInUseUsageDescription: "Life360 uses your location in the background so your Circle can see where you are."
        NSContactsUsageDescription: "Life360 uses your contacts to help you add family and friends to your Circle."
        NSCalendarsUsageDescription: "Life360 shows your events next to your Circle's plans."
        NSRemindersUsageDescription: "Life360 syncs your reminders with your Circle."
        NSPhotoLibraryUsageDescription: "Life360 uses your photos for Place images and your profile."
        NSMotionUsageDescription: "Life360 uses motion data to detect driving and walking."
        NSHealthShareUsageDescription: "Life360 reads step and heart rate data for your activity stats."
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: app.cassava9339.ivory1607
        CODE_SIGNING_ALLOWED: "NO"
        ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon
        SWIFT_VERSION: "5.0"
schemes:
  Life360:
    build:
      targets: { Life360: all }
YAML

cat > .github/workflows/ios.yml <<'YAML'
name: Build iOS IPA

on:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: write

jobs:
  build:
    runs-on: macos-15
    steps:
      - uses: actions/checkout@v4
      - run: brew install xcodegen
      - name: stamp build number
        run: |
          sed -i '' "s/CFBundleVersion: \"[0-9]*\"/CFBundleVersion: \"${{ github.run_number }}\"/" project.yml
      - run: xcodegen generate
      - name: verify invariants
        run: bash verify.sh
      - run: |
          xcodebuild -project Life360.xcodeproj -scheme Life360 \
            -sdk iphoneos -configuration Release \
            -derivedDataPath build \
            CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
            build
      - name: import identity
        env:
          SIGN_P12_B64: ${{ secrets.SIGN_P12_B64 }}
          SIGN_P12_PASS: ${{ secrets.SIGN_P12_PASS }}
          SIGN_PROVISION_B64: ${{ secrets.SIGN_PROVISION_B64 }}
          DEVICE_UDID: ${{ secrets.DEVICE_UDID }}
        run: |
          set -euxo pipefail
          exec > >(tee sign.log) 2>&1
          security delete-keychain sign.keychain 2>/dev/null || true
          security create-keychain -p actions sign.keychain
          security default-keychain -s sign.keychain
          security unlock-keychain -p actions sign.keychain
          security list-keychains -d user -s sign.keychain
          echo "$SIGN_P12_B64" | base64 -d > /tmp/sign.p12
          echo "$SIGN_PROVISION_B64" | base64 -d > /tmp/sign.mobileprovision
          test -s /tmp/sign.mobileprovision
          security cms -D -i /tmp/sign.mobileprovision | grep -q 'app.cassava9339.ivory1607<'
          security cms -D -i /tmp/sign.mobileprovision | grep -q "$DEVICE_UDID"
          security cms -D -i /tmp/sign.mobileprovision | grep -q 'group.f0f60c3925d8a7e3.1'
          echo "profile ok"
          security import AppleWWDRCAG3.cer -k sign.keychain -T /usr/bin/codesign
          security import /tmp/sign.p12 -k sign.keychain -P "$SIGN_P12_PASS" -A
          security set-key-partition-list -S apple-tool:,apple: -s -k actions sign.keychain
          ID=$(security find-identity -v -p codesigning sign.keychain | sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\).*/\1/p' | head -1)
          test -n "$ID" || { echo "NO IDENTITY"; exit 1; }
          echo "$ID" > identity.txt
      - name: sign
        run: |
          set -euo pipefail
          shopt -s nullglob
          APP=$(find . -name '*.app' -path '*Release-iphoneos*' -not -path '*/Index/*' | head -1)
          test -n "$APP" || { echo "NO APP FOUND"; exit 1; }
          ID=$(cat identity.txt)
          security cms -D -i /tmp/sign.mobileprovision > /tmp/p.plist
          /usr/libexec/PlistBuddy -x -c "Print :Entitlements" /tmp/p.plist > /tmp/app.ent
          cp /tmp/sign.mobileprovision "$APP/embedded.mobileprovision"
          for AX in $(find "$APP" -name '*.appex'); do
            echo "unexpected appex $AX"; exit 1
          done
          codesign --force --sign "$ID" --timestamp=none --entitlements /tmp/app.ent "$APP"
          codesign -d --entitlements - "$APP"
          codesign --verify --deep --strict "$APP"
      - name: package and manifest
        run: |
          set -euo pipefail
          shopt -s nullglob
          APP=$(find . -name '*.app' -path '*Release-iphoneos*' -not -path '*/Index/*' | head -1)
          mkdir -p Payload
          cp -r "$APP" Payload/
          zip -qr Life360-signed.ipa Payload
          test -s Payload/*.app/embedded.mobileprovision
          codesign --verify --deep --strict Payload/*.app
          BID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" Payload/*.app/Info.plist)
          BVER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Payload/*.app/Info.plist)
          cat > manifest.plist <<PLIST
          <?xml version="1.0" encoding="UTF-8"?>
          <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
          <plist version="1.0">
          <dict><key>items</key><array><dict>
          <key>assets</key><array><dict>
          <key>kind</key><string>software-package</string>
          <key>url</key><string>https://$GITHUB_REPOSITORY_OWNER.github.io/${GITHUB_REPOSITORY#*/}/Life360-signed.ipa</string>
          </dict></array>
          <key>metadata</key><dict>
          <key>bundle-identifier</key><string>$BID</string>
          <key>bundle-version</key><string>$BVER</string>
          <key>kind</key><string>software</string>
          <key>title</key><string>Life360 Sync</string>
          </dict></dict></array></dict>
          </plist>
          PLIST
          ls -la Life360-signed.ipa manifest.plist
      - name: publish
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          gh release view latest >/dev/null 2>&1 || gh release create latest --title latest --notes "rolling build"
          gh release delete-asset latest Life360.ipa -y 2>/dev/null || true
          gh release upload latest Life360-signed.ipa manifest.plist --clobber
      - name: upload log
        if: always()
        env:
          GH_TOKEN: ${{ github.token }}
        run: gh release upload latest sign.log --clobber || true
      - name: publish pages
        run: |
          set -euo pipefail
          mkdir -p docs
          cp Life360-signed.ipa manifest.plist docs/
          git config user.email "actions@users.noreply.github.com"
          git config user.name "actions"
          git add docs
          git commit -m "pages: ${{ github.sha }} [skip ci]" || true
          for i in 1 2 3 4 5; do
            git pull --rebase -X theirs origin main || { git rebase --abort 2>/dev/null; sleep 5; continue; }
            git push && break
            sleep 5
          done
YAML

base64 -w0 ~/profiles/app.mobileprovision | gh secret set SIGN_PROVISION_B64
base64 -w0 "$A/sign.p12"                  | gh secret set SIGN_P12_B64
gh secret set DEVICE_UDID --body "$UDID"
rm -f .github/workflows/dump.yml

bash verify.sh
git add -A
git commit -qm "ios: drop extensions, single signed bundle" || true
git push -q
SHA=$(git rev-parse HEAD)
ID=""
for i in $(seq 1 40); do
  ID=$(gh run list --workflow=ios.yml --limit 10 --json databaseId,headSha --jq "[.[]|select(.headSha==\"$SHA\")][0].databaseId")
  [ -n "$ID" ] && [ "$ID" != "null" ] && break
  sleep 10
done
gh run watch "$ID" --exit-status || { gh run view "$ID" --log-failed | tail -60; exit 1; }
cd ~/dl && gh release download latest --pattern 'Life360-signed.ipa' --clobber
rm -rf /tmp/v && unzip -o Life360-signed.ipa -d /tmp/v >/dev/null
ls -l /tmp/v/Payload/*.app/embedded.mobileprovision
echo
echo "itms-services://?action=download-manifest&url=https://dunno-beep.github.io/life360-monitor/manifest.plist"
