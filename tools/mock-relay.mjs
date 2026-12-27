#!/usr/bin/env node
// Stdlib-only mock relay for transport/diag tests: HTTP + WebSocket + tiny MQTT-over-WebSocket.
import http from 'node:http';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { MediaAssembler } from './media-chunk.mjs';

const GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

function encodeWsFrame(opcode, payload) {
  const b = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  let header;
  if (b.length < 126) {
    header = Buffer.from([0x80 | opcode, b.length]);
  } else if (b.length < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x80 | opcode; header[1] = 126; header.writeUInt16BE(b.length, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x80 | opcode; header[1] = 127; header.writeBigUInt64BE(BigInt(b.length), 2);
  }
  return Buffer.concat([header, b]);
}

function encodeMqttLen(n) {
  const out = [];
  let x = n;
  do {
    let b = x % 128;
    x = Math.floor(x / 128);
    if (x > 0) b |= 0x80;
    out.push(b);
  } while (x > 0);
  return Buffer.from(out);
}

function encodeMqttStr(s) {
  const b = Buffer.from(s, 'utf8');
  return Buffer.concat([Buffer.from([(b.length >> 8) & 0xff, b.length & 0xff]), b]);
}

function mqttPacket(type, flags, body) {
  return Buffer.concat([Buffer.from([(type << 4) | (flags & 0x0f)]), encodeMqttLen(body.length), body]);
}

function parseMqtt(buffer) {
  const out = [];
  let pos = 0;
  while (pos + 2 <= buffer.length) {
    const type = buffer[pos] >> 4;
    const flags = buffer[pos] & 0x0f;
    let mult = 1, len = 0, idx = pos + 1, used = 0, done = false;
    while (idx < buffer.length && used < 4) {
      const b = buffer[idx++]; used++;
      len += (b & 0x7f) * mult;
      if ((b & 0x80) === 0) { done = true; break; }
      mult *= 128;
    }
    if (!done) break;
    if (idx + len > buffer.length) break;
    out.push({ type, flags, body: buffer.subarray(idx, idx + len) });
    pos = idx + len;
  }
  return { packets: out, rest: buffer.subarray(pos) };
}

export function createMockRelay() {
  const diagLines = [];
  const keys = [];
  const mediaStored = [];
  let mediaRequests = 0;
  const mediaAssembler = new MediaAssembler({
    onLog: (line) => {
      diagLines.unshift(line);
      if (diagLines.length > 200) diagLines.pop();
    },
    onComplete: (blob) => {
      mediaStored.push({
        blobId: blob.blobId, kind: blob.kind, name: blob.name, seconds: blob.seconds,
        sha256: blob.sha256, bytes: blob.sealed.length, total: blob.total
      });
    }
  });
  const state = { http: null, wsClients: new Set() };

  function sendJson(res, status, obj) {
    const body = JSON.stringify(obj);
    res.writeHead(status, {
      'Content-Type': 'application/json',
      'Content-Length': Buffer.byteLength(body),
      'Access-Control-Allow-Origin': '*'
    });
    res.end(body);
  }

  function sendWs(ws, opcode, payload) {
    try { ws.socket.write(encodeWsFrame(opcode, payload)); } catch {}
  }

  function handleMqtt(client, packet) {
    if (packet.type === 1) {
      sendWs(client.ws, 2, Buffer.from([0x20, 0x02, 0x00, 0x00]));
    } else if (packet.type === 8) {
      const pid = packet.body.subarray(0, 2);
      let pos = 2;
      const codes = [];
      while (pos + 2 <= packet.body.length) {
        const tl = packet.body.readUInt16BE(pos); pos += 2;
        if (pos + tl + 1 > packet.body.length) break;
        const topic = packet.body.subarray(pos, pos + tl).toString('utf8'); pos += tl;
        const qos = packet.body[pos++] & 0x03;
        client.topics.add(topic);
        codes.push(qos > 0 ? 1 : 0);
      }
      sendWs(client.ws, 2, mqttPacket(9, 0, Buffer.concat([pid, Buffer.from(codes)])));
    } else if (packet.type === 3) {
      const qos = (packet.flags >> 1) & 0x03;
      const tl = packet.body.readUInt16BE(0);
      let pos = 2 + tl;
      const topic = packet.body.subarray(2, 2 + tl).toString('utf8');
      if (qos > 0) {
        const pid = packet.body.subarray(pos, pos + 2);
        pos += 2;
        sendWs(client.ws, 2, Buffer.from([0x40, 0x02, pid[0], pid[1]]));
      }
      const payload = packet.body.subarray(pos);
      if (topic.endsWith('/up')) {
        const down = topic.slice(0, -3) + '/down';
        const m = mqttPacket(3, 0, Buffer.concat([encodeMqttStr(down), payload]));
        for (const c of state.wsClients) {
          if (c.kind === 'mqtt' && c.topics.has(down)) sendWs(c.ws, 2, m);
        }
      }
    } else if (packet.type === 12) {
      sendWs(client.ws, 2, Buffer.from([0xD0, 0x00]));
    }
  }

  function processWsFrames(client, chunk) {
    client.buffer = Buffer.concat([client.buffer, chunk]);
    while (client.buffer.length >= 2) {
      const b0 = client.buffer[0], b1 = client.buffer[1];
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let len = b1 & 0x7f;
      let pos = 2;
      if (len === 126) {
        if (client.buffer.length < 4) return;
        len = client.buffer.readUInt16BE(2); pos = 4;
      } else if (len === 127) {
        if (client.buffer.length < 10) return;
        len = Number(client.buffer.readBigUInt64BE(2)); pos = 10;
      }
      const maskLen = masked ? 4 : 0;
      if (client.buffer.length < pos + maskLen + len) return;
      let payload = client.buffer.subarray(pos + maskLen, pos + maskLen + len);
      if (masked) {
        const mask = client.buffer.subarray(pos, pos + 4);
        payload = Buffer.from(payload);
        for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
      }
      client.buffer = client.buffer.subarray(pos + maskLen + len);
      if (opcode === 8) {
        sendWs(client.ws, 8, Buffer.alloc(0));
        try { client.ws.socket.end(); } catch {}
        return;
      }
      if (opcode === 9) { sendWs(client.ws, 10, payload); continue; }
      if (opcode === 10) continue;
      if (opcode !== 1 && opcode !== 2) continue;
      if (client.kind === 'ws') {
        sendWs(client.ws, opcode, payload);
      } else if (client.kind === 'mqtt') {
        client.mqttBuffer = Buffer.concat([client.mqttBuffer, payload]);
        const parsed = parseMqtt(client.mqttBuffer);
        client.mqttBuffer = parsed.rest;
        for (const p of parsed.packets) handleMqtt(client, p);
      }
    }
  }

  const server = http.createServer((req, res) => {
    const url = new URL(req.url || '/', 'http://127.0.0.1');
    if (req.method === 'OPTIONS') {
      res.writeHead(204, { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': '*' });
      res.end(); return;
    }
    if (url.pathname === '/health') {
      sendJson(res, 200, {
        ok: true, diag: diagLines.length, keys: keys.length,
        media: {
          oversize: mediaAssembler.oversizeCount,
          corrupt: mediaAssembler.corruptCount,
          ingestEvents: mediaAssembler.ingestEvents,
          requests: mediaRequests,
          stored: mediaStored.length
        }
      });
      return;
    }
    if (url.pathname === '/media' && req.method === 'POST') {
      const auth = String(req.headers.authorization || '');
      if (!auth.startsWith('Bearer ')) { sendJson(res, 403, { error: 'bearer required' }); return; }
      mediaRequests++;
      let body = '';
      req.on('data', d => { body += d.toString(); });
      req.on('end', () => {
        try {
          const o = JSON.parse(body || '{}');
          if (o.type !== 'media') { sendJson(res, 400, { error: 'media required' }); return; }
          const ack = o.action === 'sync' ? mediaAssembler.sync(o) : mediaAssembler.accept(o);
          sendJson(res, 200, ack);
        } catch {
          sendJson(res, 400, { error: 'bad media json' });
        }
      });
      return;
    }
    if (url.pathname === '/media/stored' && req.method === 'GET') {
      const auth = String(req.headers.authorization || '');
      if (!auth.startsWith('Bearer ')) { sendJson(res, 403, { error: 'bearer required' }); return; }
      sendJson(res, 200, {
        stored: mediaStored,
        media: {
          oversize: mediaAssembler.oversizeCount,
          corrupt: mediaAssembler.corruptCount,
          ingestEvents: mediaAssembler.ingestEvents,
          requests: mediaRequests
        },
        diag: diagLines
      });
      return;
    }
    if (url.pathname === '/diag' && req.method === 'GET') {
      sendJson(res, 200, { lines: diagLines }); return;
    }
    if (url.pathname === '/diag' && req.method === 'POST') {
      const auth = String(req.headers.authorization || '');
      if (!auth.startsWith('Bearer ') || auth.length < 10) {
        sendJson(res, 403, { error: 'bearer required' }); return;
      }
      let body = '';
      req.on('data', d => { body += d.toString(); });
      req.on('end', () => {
        try {
          const o = JSON.parse(body || '{}');
          if (typeof o.line !== 'string' || !o.line) { sendJson(res, 400, { error: 'line required' }); return; }
          diagLines.unshift(o.line);
          if (diagLines.length > 200) diagLines.pop();
          sendJson(res, 200, { ok: true });
        } catch { sendJson(res, 400, { error: 'bad json' }); }
      });
      return;
    }
    if (url.pathname === '/keys' && req.method === 'POST') {
      const auth = String(req.headers.authorization || '');
      if (!auth.startsWith('Bearer ')) { sendJson(res, 403, { error: 'bearer required' }); return; }
      let body = '';
      req.on('data', d => { body += d.toString(); });
      req.on('end', () => {
        try {
          const o = JSON.parse(body || '{}');
          if (Array.isArray(o.lines)) keys.push(...o.lines.map(String));
          sendJson(res, 200, { ok: true });
        } catch { sendJson(res, 400, { error: 'bad json' }); }
      });
      return;
    }
    sendJson(res, 404, { error: 'not found' });
  });

  server.on('upgrade', (req, socket) => {
    const url = new URL(req.url || '/', 'http://127.0.0.1');
    const key = req.headers['sec-websocket-key'];
    if (!key || (url.pathname !== '/ws' && url.pathname !== '/mqtt')) {
      socket.write('HTTP/1.1 404 Not Found\r\n\r\n'); socket.destroy(); return;
    }
    const accept = crypto.createHash('sha1').update(key + GUID).digest('base64');
    socket.write([
      'HTTP/1.1 101 Switching Protocols',
      'Upgrade: websocket',
      'Connection: Upgrade',
      `Sec-WebSocket-Accept: ${accept}`,
      '\r\n'
    ].join('\r\n'));
    const ws = { socket };
    const client = {
      ws,
      kind: url.pathname === '/mqtt' ? 'mqtt' : 'ws',
      buffer: Buffer.alloc(0),
      mqttBuffer: Buffer.alloc(0),
      topics: new Set()
    };
    state.wsClients.add(client);
    socket.on('data', chunk => processWsFrames(client, chunk));
    const cleanup = () => { state.wsClients.delete(client); };
    socket.on('close', cleanup);
    socket.on('error', cleanup);
  });

  const relay = {
    server,
    diagLines,
    keys,
    mediaStored,
    get port() { return server.address()?.port || 0; },
    start(port = 0, host = '127.0.0.1') {
      return new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(port, host, () => {
          relay.portValue = server.address().port;
          resolve(relay.portValue);
        });
      });
    },
    close() {
      for (const c of state.wsClients) { try { c.ws.socket.destroy(); } catch {} }
      state.wsClients.clear();
      if (typeof server.closeAllConnections === 'function') server.closeAllConnections();
      return new Promise(resolve => server.close(() => resolve()));
    }
  };
  return relay;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const i = process.argv.indexOf('--port');
  const port = i >= 0 ? Number(process.argv[i + 1]) : 18080;
  const relay = createMockRelay();
  relay.start(port).then(actual => {
    process.stdout.write(`mock-relay listening ${actual}\n`);
  }).catch(err => {
    process.stderr.write(`mock-relay error ${err.message}\n`);
    process.exit(1);
  });
  const stop = async () => { await relay.close(); process.exit(0); };
  process.on('SIGTERM', stop);
  process.on('SIGINT', stop);
}
