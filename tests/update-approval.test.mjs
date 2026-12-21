import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const IOS_APP = fs.readFileSync(path.join(ROOT, 'iphone/App.swift'), 'utf8');
const IOS_UPDATER = fs.readFileSync(path.join(ROOT, 'iphone/Updater.swift'), 'utf8');
const ANDROID_MAIN = fs.readFileSync(path.join(ROOT, 'android/app/src/main/java/com/you/life360monitor/MainActivity.kt'), 'utf8');
const ANDROID_UPDATER = fs.readFileSync(path.join(ROOT, 'android/app/src/main/java/com/you/life360monitor/Updater.kt'), 'utf8');
const DASHBOARD = fs.readFileSync(path.join(ROOT, 'server/public/index.html'), 'utf8');

test('iOS launch, resume, timer and background paths check automatically and offer once, never silently install', () => {
  assert.match(IOS_APP, /checkForUpdate\(\.launch\)/);
  assert.match(IOS_APP, /checkForUpdate\(\.resume\)/);
  assert.match(IOS_APP, /Updater\.check\(trigger: \.timer\)/);
  assert.match(IOS_APP, /Updater\.check\(trigger: \.background\)/);
  assert.match(IOS_APP, /\.alert\("Download and install update/);
  assert.match(IOS_APP, /Updater\.confirmInstall\(approved: true\)/);
  assert.match(IOS_UPDATER, /case \.launch, \.resume, \.timer, \.background, \.manualCheckTap:/);
  assert.match(IOS_UPDATER, /return \.checkMetadata/);
  assert.match(IOS_UPDATER, /guard remote != lastOfferedRemote else \{ return \}/);
  assert.match(IOS_UPDATER, /guard remote > current else/);
  assert.doesNotMatch(IOS_UPDATER, /openPending|UIApplication\.shared\.open\(i\)\s*\n\s*\}\s*\n\s*fetch/);
});

test('iOS manual and automatic checks report availability; install requires explicit approval', () => {
  assert.match(IOS_APP, /Updater\.check\(trigger: \.manualCheckTap\)/);
  assert.match(IOS_APP, /Updater\.confirmInstall\(approved: true\)/);
  assert.match(IOS_UPDATER, /guard UpdatePolicy\.effect\(trigger\) == \.checkMetadata/);
  assert.match(IOS_UPDATER, /guard UpdatePolicy\.canInstall\(\.confirmation, approved: approved/);
  assert.match(IOS_UPDATER, /applicationState == \.active/);
});

test('Android launch and resume paths auto-check safely with explicit confirmation', () => {
  assert.match(ANDROID_MAIN, /Updater\.check\(this, UpdateTrigger\.LAUNCH\)/);
  assert.match(ANDROID_MAIN, /Updater\.check\(this, UpdateTrigger\.RESUME\)/);
  assert.match(ANDROID_UPDATER, /UpdateTrigger\.LAUNCH, UpdateTrigger\.RESUME, UpdateTrigger\.TIMER, UpdateTrigger\.BACKGROUND,/);
  assert.match(ANDROID_UPDATER, /if \(remote == lastOfferedRemote\) return/);
  assert.match(ANDROID_UPDATER, /AlertDialog\.Builder\(ctx\)/);
  assert.doesNotMatch(ANDROID_MAIN, /doUpdateLegacy/);
});

test('Android manual check reports availability and confirmation gates download/install', () => {
  assert.match(ANDROID_MAIN, /fun checkUpdate\(\) \{ Updater\.check\(this@MainActivity, UpdateTrigger\.MANUAL_CHECK_TAP\) \}/);
  assert.match(ANDROID_MAIN, /"update" -> Updater\.check\(this, UpdateTrigger\.MANUAL_CHECK_TAP\)/);
  assert.match(ANDROID_UPDATER, /if \(UpdatePolicy\.effect\(trigger\) != UpdateEffect\.CHECK_METADATA\) return/);
  assert.match(ANDROID_UPDATER, /AlertDialog\.Builder\(ctx\)/);
  assert.match(ANDROID_UPDATER, /if \(!UpdatePolicy\.canInstall\(UpdateTrigger\.CONFIRMATION, approved/);
  assert.match(ANDROID_UPDATER, /private fun downloadAndInstall\(ctx: Activity\)[\s\S]*UpdatePolicy\.canInstall\(UpdateTrigger\.CONFIRMATION, true/);
});

test('dashboard browser update fallback needs a second explicit confirmation before navigation', () => {
  assert.match(DASHBOARD, /var updateArm = false;/);
  assert.match(DASHBOARD, /tap update again to confirm opening release page/);
  assert.doesNotMatch(DASHBOARD, /checkUpdate: function \(\) \{ window\.__out\.push\(\{ __native: 'update' \}\)/);
});
