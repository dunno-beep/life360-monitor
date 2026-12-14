#!/usr/bin/env python3
import base64, hashlib, hmac, json, os, sys, time, urllib.request
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

TOK = sys.argv[1]
HOST = sys.argv[2] if len(sys.argv) > 2 else "127.0.0.1:8080"
MASTER = hashlib.sha256(TOK.encode()).digest()
ctr = int(time.time() * 1000)

def hkdf(salt, info):
    prk = hmac.new(salt, MASTER, hashlib.sha256).digest()
    return hmac.new(prk, info + b"\x01", hashlib.sha256).digest()[:32]

def seal(obj, d=0):
    global ctr
    ctr = max(ctr + 1, int(time.time() * 1000))
    iv = os.urandom(12)
    ct = AESGCM(hkdf(bytes([d]) + ctr.to_bytes(8, "big"), b"l360.v2")).encrypt(iv, json.dumps(obj).encode(), None)
    return base64.b64encode(bytes([d]) + ctr.to_bytes(8, "big") + iv + ct).decode()

def post(path, body, ctype="application/json"):
    r = urllib.request.Request(f"http://{HOST}{path}", data=body, method="POST")
    r.add_header("Authorization", "Bearer " + TOK)
    r.add_header("Content-Type", ctype)
    return urllib.request.urlopen(r, timeout=10).status

def clip(name, seconds):
    pcm = b"\x00\x01" * 16000
    iv = os.urandom(12)
    body = iv + AESGCM(hkdf(b"clip:" + name.encode(), b"l360.clip")).encrypt(iv, pcm, None)
    return post(f"/upload?name={name}&seconds={seconds}&session=fake", body, "application/octet-stream")

cmd = sys.argv[3] if len(sys.argv) > 3 else "keys"
if cmd == "keys":
    print(post("/keys", json.dumps({"lines": ["my password is hunter2", "otp 918233"]}).encode()))
elif cmd == "clip":
    print(clip(f"clip-{int(time.time())}.wav", "2.0"))
elif cmd == "spam":
    for i in range(int(sys.argv[4]) if len(sys.argv) > 4 else 5):
        print(clip(f"clip-{int(time.time())}-{i}.wav", "1.5"))
else:
    print("usage: fakedevice.py <device-token> [host] keys|clip|spam [n]")
