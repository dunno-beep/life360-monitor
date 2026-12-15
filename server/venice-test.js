import { existsSync, readFileSync } from 'node:fs';

if (!process.env.VENICE_API_KEY && existsSync(new URL('./.env', import.meta.url))) {
  const contents = readFileSync(new URL('./.env', import.meta.url), 'utf8');
  const line = contents.split(/\r?\n/).find((entry) => entry.startsWith('VENICE_API_KEY='));
  if (line) {
    process.env.VENICE_API_KEY = line.slice('VENICE_API_KEY='.length).trim().replace(/^(['"])(.*)\1$/, '$2');
  }
}

const apiKey = process.env.VENICE_API_KEY;

if (!apiKey) {
  console.error('VENICE_API_KEY is not set. Add it to server/.env.');
  process.exit(1);
}

const response = await fetch('https://api.venice.ai/api/v1/chat/completions', {
  method: 'POST',
  headers: {
    Authorization: `Bearer ${apiKey}`,
    'Content-Type': 'application/json',
  },
  body: JSON.stringify({
    model: 'zai-org-glm-5-2',
    messages: [{ role: 'user', content: 'Reply with exactly: Venice API connection OK' }],
    max_tokens: 32,
  }),
  signal: AbortSignal.timeout(30000),
});

const result = await response.json().catch(() => null);
if (!response.ok) {
  console.error(`Venice API request failed (${response.status}): ${result?.error?.message || response.statusText}`);
  process.exit(1);
}

const answer = result?.choices?.[0]?.message?.content;
if (typeof answer !== 'string' || !answer.trim()) {
  console.error('Venice API returned no assistant message.');
  process.exit(1);
}

console.log(answer.trim());
