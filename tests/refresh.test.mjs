import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const DASH = fs.readFileSync(path.join(ROOT, 'server/public/index.html'), 'utf8');
const SERVER = fs.readFileSync(path.join(ROOT, 'server/server.js'), 'utf8');
const ANDROID_RELAY = fs.readFileSync(path.join(ROOT, 'android/app/src/main/java/com/you/life360monitor/RelayServer.kt'), 'utf8');
const ANDROID_CORE = fs.readFileSync(path.join(ROOT, 'android/app/src/main/java/com/you/life360monitor/RelayState.kt'), 'utf8');
const IOS_RELAY = fs.readFileSync(path.join(ROOT, 'iphone/Relay.swift'), 'utf8');
const IOS_ENGINE = fs.readFileSync(path.join(ROOT, 'iphone/Engine.swift'), 'utf8');

function between(text, start, end) {
  const a = text.indexOf(start);
  const b = text.indexOf(end, a + start.length);
  assert.ok(a >= 0, 'missing start marker: ' + start);
  assert.ok(b > a, 'missing end marker: ' + end);
  return text.slice(a, b);
}

test('dashboard Refresh button and handler flush queue and request snapshot plus device sync only', () => {
  assert.match(DASH, /<button id="refresh"[^>]*>Refresh<\/button>/);
  const handler = between(DASH, 'function startRefresh() {', "document.getElementById('refresh').onclick");
  assert.match(handler, /flushSendQueue\(\)/);
  assert.match(handler, /refreshOutgoing\(id\)/);
  assert.match(handler, /if \(refreshState\.active\)/);
  assert.doesNotMatch(handler, /location\.reload|liveOn|liveOff|'snap'|cmd: 'listen'|checkUpdate|itms-services|webDash/);
  assert.match(DASH, /function refreshOutgoing\(id\) \{\s*return \[\{ type: 'snapshotRequest', id: id \}, \{ type: 'cmd', cmd: 'syncNow', id: id \}\];/);
});

test('relay servers answer snapshotRequest with a fresh refreshId-marked snapshot', () => {
  assert.match(SERVER, /if \(m\.type === 'snapshotRequest'\) \{[\s\S]*refreshId: rid/);
  assert.match(ANDROID_RELAY, /private fun snapshot\(refreshId: String = ""\): String/);
  assert.match(ANDROID_RELAY, /if \(refreshId\.isNotEmpty\(\)\) s\.put\("refreshId", refreshId\)/);
  assert.match(ANDROID_RELAY, /m\.optString\("type"\) == "snapshotRequest"[\s\S]*snapshot\(RefreshCore\.requestId/);
  assert.match(ANDROID_CORE, /object RefreshCore[\s\S]*fun snapshotRequestId/);
});

test('iPhone syncNow flushes outbox and requests one location fix without starting capture', () => {
  const block = between(IOS_RELAY, 'case "syncNow":', 'default: break');
  assert.match(block, /Outbox\.shared\.flush\(\)/);
  assert.match(block, /MonitorEngine\.shared\.refreshLocationFix\(\)/);
  assert.match(block, /RefreshCore\.response\(/);
  assert.doesNotMatch(block, /startLive|snap\(|listen\(|liveOn|stopLive|setMic\(true\)/);
  const loc = between(IOS_ENGINE, 'func refreshLocationFix() {', 'func locateNow() {');
  assert.match(loc, /RefreshCore\.shouldRequestFix/);
  assert.match(loc, /location\.requestLocation\(\)/);
  assert.doesNotMatch(loc, /desiredAccuracy\s*=|startUpdatingLocation\(\)\s*\n\s*Relay/);
});
