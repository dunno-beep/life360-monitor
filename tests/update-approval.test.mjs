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

test('iOS launch, resume, timer and background paths do not auto-check or open updates', () => {
  assert.doesNotMatch(IOS_APP, /Updater\.check\s*\(\s*force:/);
  assert.doesNotMatch(IOS_APP, /Updater\.openPending\s*\(/);
  assert.doesNotMatch(IOS_UPDATER, /openPending|minCheckInterval|lastCheck/);
  assert.match(IOS_UPDATER, /case \.launch, \.resume, \.timer, \.background:\s*\n\s*return \.none/);
});

test('iOS manual check only reports availability; install requires explicit approval', () => {
  assert.match(IOS_APP, /Updater\.check\(trigger: \.manualCheckTap\)/);
  assert.match(IOS_APP, /Updater\.confirmInstall\(approved: true\)/);
  assert.match(IOS_APP, /\.alert\("Download and install update/);
  assert.match(IOS_UPDATER, /guard UpdatePolicy\.effect\(trigger\) == \.checkMetadata/);
  assert.match(IOS_UPDATER, /guard UpdatePolicy\.canInstall\(\.confirmation, approved: approved/);
  assert.match(IOS_UPDATER, /applicationState == \.active/);
});

test('Android launch and background auto-update paths are removed', () => {
  assert.doesNotMatch(ANDROID_MAIN, /Updater\.check\([^)]*false/);
  assert.doesNotMatch(ANDROID_MAIN, /Updater\.check\(this,\s*true\)/);
  assert.doesNotMatch(ANDROID_MAIN, /postDelayed\s*\{[^}]*Updater\.check/);
  assert.doesNotMatch(ANDROID_MAIN, /doUpdateLegacy/);
  assert.doesNotMatch(ANDROID_UPDATER, /private fun run\(ctx: Activity, manual: Boolean\)/);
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
