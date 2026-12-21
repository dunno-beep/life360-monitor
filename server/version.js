export function parseChannel(text) {
  if (typeof text !== 'string') return null;
  let s = text.replace(/\uFEFF/g, '').trim();
  if (!/^[0-9]+(?:\.0+)?$/.test(s)) return null;
  if (s.includes('.')) s = s.replace(/\.0+$/, '');
  if (s.length > 9) return null;
  const n = Number(s);
  return Number.isInteger(n) && n >= 1 && n <= 999999999 ? n : null;
}
