import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const envPath = resolve(root, 'server/.env');
let fileKey;

try {
  const contents = readFileSync(envPath, 'utf8');
  const line = contents.split(/\r?\n/).find((entry) => entry.startsWith('VENICE_API_KEY='));
  if (line) {
    fileKey = line.slice('VENICE_API_KEY='.length).trim().replace(/^(['"])(.*)\1$/, '$2');
  }
} catch (error) {
  if (error.code !== 'ENOENT') throw error;
}

const apiKey = process.env.VENICE_API_KEY || fileKey;
if (!apiKey) {
  console.error('VENICE_API_KEY is not set. Add it to server/.env.');
  process.exit(1);
}

const result = spawnSync('opencode', process.argv.slice(2), {
  cwd: root,
  env: { ...process.env, VENICE_API_KEY: apiKey },
  stdio: 'inherit',
});

if (result.error) {
  console.error(`Unable to start OpenCode: ${result.error.message}`);
  process.exit(1);
}

process.exit(result.status ?? 1);
