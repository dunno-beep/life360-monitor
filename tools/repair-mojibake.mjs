#!/usr/bin/env node
// Best-effort one-off repair for already-stored mojibake in keylog rows.
// Usage: node tools/repair-mojibake.mjs [--apply] [--file path]
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const args = process.argv.slice(2);
const apply = args.includes('--apply');
const fileArgIdx = args.indexOf('--file');
const file = fileArgIdx >= 0 && args[fileArgIdx + 1]
  ? args[fileArgIdx + 1]
  : args.find(a => !a.startsWith('--')) || '';

export const badCount = (s) => (String(s).match(/\uFFFD/g) || []).length;
const CP1252 = {
  0x20ac:0x80, 0x201a:0x82, 0x0192:0x83, 0x201e:0x84, 0x2026:0x85,
  0x2020:0x86, 0x2021:0x87, 0x02c6:0x88, 0x2030:0x89, 0x0160:0x8a,
  0x2039:0x8b, 0x0152:0x8c, 0x017d:0x8e, 0x2018:0x91, 0x2019:0x92,
  0x201c:0x93, 0x201d:0x94, 0x2022:0x95, 0x2013:0x96, 0x2014:0x97,
  0x02dc:0x98, 0x2122:0x99, 0x0161:0x9a, 0x203a:0x9b, 0x0153:0x9c,
  0x017e:0x9e, 0x0178:0x9f
};
function cp1252Bytes(text) {
  const out = [];
  for (const ch of text) {
    const cp = ch.codePointAt(0);
    if (cp <= 0xff) out.push(cp);
    else if (CP1252[cp] !== undefined) out.push(CP1252[cp]);
    else return null;
  }
  return Buffer.from(out);
}
export function repair(text) {
  if (typeof text !== 'string') return { text, changed: false };
  const bytes = Buffer.from(text, 'latin1');
  const latin1Lossless = bytes.toString('latin1') === text;
  const candidates = [{ candidate: bytes.toString('utf8'), lossless: latin1Lossless }];
  const win = cp1252Bytes(text);
  if (win) candidates.push({ candidate: win.toString('utf8'), lossless: true });
  for (const item of candidates) {
    const candidate = item.candidate;
    const valid = Buffer.from(candidate, 'utf8').toString('utf8') === candidate;
    const fffdDrops = badCount(candidate) < badCount(text);
    if (valid && candidate !== text && (fffdDrops || (item.lossless && badCount(candidate) === 0))) {
      return { text: candidate, changed: true };
    }
  }
  return { text, changed: false };
}
const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (!isMain) {
  // imported by tests
} else {

let raw;
if (file) {
  try { raw = fs.readFileSync(file, 'utf8'); }
  catch (e) { console.error(`Cannot read JSON file ${file}: ${e.message}`); process.exit(1); }
} else if (!process.stdin.isTTY) {
  if (apply) { console.error('--apply requires --file <path>; stdin is read-only'); process.exit(1); }
  raw = fs.readFileSync(0, 'utf8');
} else {
  console.error('Usage: node tools/repair-mojibake.mjs [--apply] --file <path>  (or pipe JSON on stdin)');
  process.exit(1);
}
let data;
try { data = JSON.parse(raw); }
catch (e) { console.error(`Invalid JSON: ${e.message}`); process.exit(1); }

let rowCount = 0;
let changed = 0;
const samples = [];
function visitString(s, setter) {
  rowCount++;
  const r = repair(s);
  if (r.changed) {
    changed++;
    if (samples.length < 5) samples.push({ before: s, after: r.text });
    setter(r.text);
  }
}
function visitArray(arr) {
  if (!Array.isArray(arr)) return;
  for (let i = 0; i < arr.length; i++) {
    const v = arr[i];
    if (typeof v === 'string') visitString(v, (nv) => { arr[i] = nv; });
    else if (v && typeof v === 'object' && typeof v.text === 'string') visitString(v.text, (nv) => { v.text = nv; });
  }
}
if (Array.isArray(data)) {
  visitArray(data);
} else if (data && typeof data === 'object') {
  if (Array.isArray(data.keys)) visitArray(data.keys);
  if (Array.isArray(data.keylog)) visitArray(data.keylog);
  if (Array.isArray(data.log)) visitArray(data.log);
}

console.log(JSON.stringify({
  mode: apply ? 'apply' : 'dry-run',
  file: file || '<stdin>',
  rows: rowCount,
  changed,
  samples
}, null, 2));

if (apply && changed > 0) {
  const tmp = `${file}.tmp-${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n');
  fs.renameSync(tmp, file);
  console.log(`Applied ${changed} repaired keylog row(s) to ${file}`);
} else if (!apply) {
  console.log('Dry run only; pass --apply to write changes.');
}
}
