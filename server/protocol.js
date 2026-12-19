import crypto from 'crypto';

export function deriveKey(master, dir, n) {
  const salt = Buffer.alloc(9);
  salt[0] = dir;
  salt.writeBigUInt64BE(BigInt(n), 1);
  return Buffer.from(crypto.hkdfSync('sha256', master, salt, 'l360.v2', 32));
}

export function clipKey(master, name) {
  return Buffer.from(crypto.hkdfSync('sha256', master, Buffer.from('clip:' + name), 'l360.clip', 32));
}
