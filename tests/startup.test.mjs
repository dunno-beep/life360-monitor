import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const SERVER_DIR = path.join(ROOT, 'server');
const require = createRequire(path.join(SERVER_DIR, 'package.json'));
const WebSocket = require('ws');

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.once('error', reject);
    s.listen(0, '127.0.0.1', () => { const port = s.address().port; s.close(() => resolve(port)); });
  });
}
function token(label) { return crypto.createHash('sha256').update(label + crypto.randomBytes(16).toString('hex')).digest('hex').slice(0, 48); }

function makeFixture(cfg) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'l360-startup-'));
  fs.mkdirSync(path.join(base, 'iphone'));
  fs.mkdirSync(path.join(base, 'server'));
  fs.copyFileSync(path.join(ROOT, 'start-relay.sh'), path.join(base, 'start-relay.sh'));
  fs.copyFileSync(path.join(SERVER_DIR, 'server.js'), path.join(base, 'server', 'server.js'));
  fs.copyFileSync(path.join(SERVER_DIR, 'protocol.js'), path.join(base, 'server', 'protocol.js'));
  fs.copyFileSync(path.join(SERVER_DIR, 'package.json'), path.join(base, 'server', 'package.json'));
  fs.symlinkSync(path.join(SERVER_DIR, 'node_modules'), path.join(base, 'server', 'node_modules'), 'dir');
  const cfgSwift = `import Foundation\nenum Config {\n    static let token   = "${cfg.device}"\n    static let viewer  = "${cfg.viewer}"\n    static let control = "${cfg.control}"\n    static let relayHost = "127.0.0.1"\n    static let relayPort = 8080\n}\n`;
  fs.writeFileSync(path.join(base, 'iphone', 'Config.swift'), cfgSwift);
  fs.writeFileSync(path.join(base, '.token'), cfg.staleDevice);
  fs.writeFileSync(path.join(base, '.viewer'), cfg.staleViewer);
  fs.writeFileSync(path.join(base, '.control'), cfg.staleControl);
  return base;
}

async function waitHealth(port, token) {
  const end = Date.now() + 9000;
  let lastErr;
  while (Date.now() < end) {
    try {
      const r = await fetch(`http://127.0.0.1:${port}/health?t=${token}`);
      if (r.status === 200) return;
      lastErr = new Error('health status ' + r.status);
    } catch (e) { lastErr = e; }
    await new Promise(r => setTimeout(r, 120));
  }
  throw lastErr || new Error('relay did not become healthy');
}

async function startViaScript(base, env) {
  const port = await freePort();
  const pidfile = path.join(base, 'relay-' + port + '.pid');
  const statefile = path.join(base, 'state-' + port + '.json');
  const clipdir = path.join(base, 'clips-' + port);
  const cleanEnv = { ...process.env, RELAY_HOST: '127.0.0.1', PORT: String(port), RELAY_PIDFILE: pidfile, STATE_FILE: statefile, CLIP_DIR: clipdir, MQTT_DISABLED: '1', ...env };
  for (const k of ['DEVICE_TOKEN', 'VIEWER_TOKEN', 'CONTROL_TOKEN']) {
    if (!env || env[k] === undefined) delete cleanEnv[k];
  }
  const proc = spawn('bash', [path.join(base, 'start-relay.sh')], {
    cwd: base, env: cleanEnv, stdio: ['ignore', 'pipe', 'pipe']
  });
  let output = '';
  proc.stdout.on('data', d => { output += d.toString(); });
  proc.stderr.on('data', d => { output += d.toString(); });
  return {
    port, pidfile, statefile, proc, get output() { return output; },
    async stop() {
      if (proc.exitCode === null) {
        proc.kill('SIGTERM');
        await Promise.race([
          new Promise(r => proc.once('exit', r)),
          new Promise(r => setTimeout(r, 2500))
        ]);
      }
      if (fs.existsSync(pidfile)) {
        const pid = Number(fs.readFileSync(pidfile, 'utf8').trim());
        if (pid > 1) { try { process.kill(pid, 'SIGTERM'); } catch {} }
        try { fs.unlinkSync(pidfile); } catch {}
      }
    }
  };
}

function seal(masterToken, n, obj) {
  const master = crypto.createHash('sha256').update(masterToken).digest();
  const salt = Buffer.alloc(9); salt.writeBigUInt64BE(BigInt(n), 1);
  const key = Buffer.from(crypto.hkdfSync('sha256', master, salt, 'l360.v2', 32));
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', key, iv);
  const ct = Buffer.concat([c.update(JSON.stringify(obj)), c.final()]);
  const head = Buffer.alloc(9); head[0] = 0; head.writeBigUInt64BE(BigInt(n), 1);
  return Buffer.concat([head, iv, ct, c.getAuthTag()]).toString('base64');
}

test('start-relay uses Config.swift tokens instead of stale root files; env overrides take precedence', async () => {
  const cfg = {
    device: token('cfg-device'), viewer: token('cfg-viewer'), control: token('cfg-control'),
    staleDevice: token('stale-device'), staleViewer: token('stale-viewer'), staleControl: token('stale-control')
  };
  const base = makeFixture(cfg);
  let relay;
  try {
    relay = await startViaScript(base);
    await waitHealth(relay.port, cfg.viewer);
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health?t=${cfg.device}`)).status, 200);
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health?t=${cfg.control}`)).status, 200);
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health?t=${cfg.staleDevice}`)).status, 403);
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health?t=${cfg.staleViewer}`)).status, 403);
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health?t=${cfg.staleControl}`)).status, 403);

    // Prove the selected device credential really decrypts with the iPhone Config.swift credential.
    const ws = new WebSocket(`ws://127.0.0.1:${relay.port}/?token=${cfg.device}`);
    await new Promise((resolve, reject) => { ws.once('open', resolve); ws.once('error', reject); });
    const n = BigInt(Date.now()) * 1000n;
    ws.send(seal(cfg.device, n, { type: 'alert', id: 'startup-check', proto: 2, dev: 'iphone-test', title: 'startup', feature: 'camera', ok: true, at: 1 }));
    const end = Date.now() + 2500;
    let accepted = false;
    while (Date.now() < end && !accepted) {
      const h = await (await fetch(`http://127.0.0.1:${relay.port}/health?t=${cfg.viewer}`)).json();
      accepted = h.alerts >= 1 && h.up !== '0';
      if (!accepted) await new Promise(r => setTimeout(r, 40));
    }
    assert.ok(accepted, 'Config.swift device token accepted and persisted encrypted alert over WS');
    ws.close();
    assert.ok(!relay.output.includes(cfg.device) && !relay.output.includes(cfg.viewer) && !relay.output.includes(cfg.control), 'script never prints full tokens');
    await relay.stop();

    const envCfg = { device: token('env-device'), viewer: token('env-viewer'), control: token('env-control') };
    relay = await startViaScript(base, {
      DEVICE_TOKEN: envCfg.device, VIEWER_TOKEN: envCfg.viewer, CONTROL_TOKEN: envCfg.control
    });
    await waitHealth(relay.port, envCfg.device);
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health?t=${envCfg.viewer}`)).status, 200);
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health?t=${envCfg.control}`)).status, 200);
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health?t=${cfg.viewer}`)).status, 403, 'explicit env override wins');
    await relay.stop();
    relay = null;
  } finally {
    if (relay) await relay.stop();
    fs.rmSync(base, { recursive: true, force: true });
  }
});
