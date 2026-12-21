import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const WORKFLOW = fs.readFileSync(path.join(ROOT, '.github/workflows/ios-signed.yml'), 'utf8');
const FLOOR_FILE = path.join(ROOT, 'ios-version-floor.txt');

function stepBlock(name) {
  const lines = WORKFLOW.split('\n');
  const escaped = name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const re = new RegExp('^\\s*(?:-\\s*)?name: ' + escaped + '\\s*$');
  const i = lines.findIndex(line => re.test(line));
  if (i < 0) return null;
  const indent = lines[i].match(/^\s*/)[0].length;
  const out = [lines[i]];
  for (let j = i + 1; j < lines.length; j++) {
    const line = lines[j];
    if (line.trim() !== '' && /^\s*- /.test(line) && line.match(/^\s*/)[0].length <= indent) break;
    out.push(line);
  }
  return out.join('\n');
}

const resolveStep = stepBlock('resolve version');

test('workflow has a step named exactly resolve version', () => {
  assert.ok(resolveStep, 'missing step named exactly "resolve version"');
});

test('run_number is never a bare stamped version source', () => {
  const offenders = [];
  for (const line of WORKFLOW.split('\n')) {
    if (!/github\.run_number\s*\}\}/.test(line)) continue;
    if (/\?cb=\$\{\{\s*github\.run_number\s*\}\}/.test(line)) continue;
    if (/\$\(\(.*github\.run_number.*\)\)/.test(line)) continue;
    if (/\bmax\b.*github\.run_number/.test(line)) continue;
    const writesVersion = /CFBundleVersion/.test(line) || /version-ios\.txt/.test(line) || /bundle-version/.test(line);
    const bareEcho = /\becho\s+["']?\$\{\{\s*github\.run_number\s*\}\}/.test(line);
    if (writesVersion || bareEcho) offenders.push(line.trim());
  }
  assert.deepEqual(offenders, [], 'run_number used as bare version source');
});

test('publish writes resolved VERSION to version-ios.txt', () => {
  assert.ok(WORKFLOW.includes('echo "$VERSION" > "$TMP/version-ios.txt"'));
});

test('stamp uses CFBundleVersion: $VERSION', () => {
  assert.ok(WORKFLOW.includes('CFBundleVersion: \\"$VERSION\\"'));
});

test('publish seds manifest bundle-version to VERSION', () => {
  assert.ok(WORKFLOW.includes('bundle-version</key><string>$VERSION<'));
});

test('committed ios-version-floor.txt is numeric and at least 200', () => {
  assert.ok(fs.existsSync(FLOOR_FILE), 'ios-version-floor.txt must exist');
  const raw = fs.readFileSync(FLOOR_FILE, 'utf8');
  assert.match(raw, /^[0-9]+$/);
  assert.ok(Number(raw) >= 200, 'floor must be >= 200');
});

test('resolve version reads version-ios.txt, version.txt and ios-version-floor.txt', () => {
  assert.ok(resolveStep, 'resolve version step missing');
  assert.ok(resolveStep.includes('version-ios.txt'), 'missing version-ios.txt input');
  assert.ok(resolveStep.includes('version.txt'), 'missing version.txt input');
  assert.ok(resolveStep.includes('ios-version-floor.txt'), 'missing ios-version-floor.txt input');
});

test('resolve version aborts unless resolved version is strictly greater than current channel', () => {
  assert.ok(resolveStep, 'resolve version step missing');
  assert.match(resolveStep, /(?:-le|-lt|-ge|-gt|<=|>=|==|!=|\s>\s|\s<\s)/);
  assert.match(resolveStep, /exit\s+[1-9]/);
});
