#!/usr/bin/env python3
import base64, hashlib, hmac, json, os, sys, time, urllib.parse, urllib.request
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

TOK = sys.argv[1] if len(sys.argv) > 1 else ""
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
    name_q = urllib.parse.quote(name)
    return post(f"/upload?name={name_q}&seconds={seconds}&session=fake&dev=fakedevice", body, "application/octet-stream")


def diag(lines):
    out = []
    for line in lines:
        body = json.dumps({"line": line}).encode()
        out.append(post(f"/diag?t={urllib.parse.quote(TOK)}", body, "application/json"))
    return out


def ws_send(obj):
    try:
        import websocket
    except Exception as e:
        raise SystemExit("loc/photo need websocket-client: " + str(e))
    ws = websocket.create_connection(f"ws://{HOST}/?token={urllib.parse.quote(TOK)}", timeout=5)
    try:
        ws.send(seal(obj))
        time.sleep(0.2)
    finally:
        ws.close()


def photo():
    jpeg = bytes([0xFF, 0xD8, 0xFF, 0xE0, 0, 16, 0x4A, 0x46, 0x49, 0x46, 0, 1, 1, 2, 3, 4, 0xFF, 0xD9])
    ws_send({"type": "photo", "id": f"fake-photo-{time.time_ns()}", "proto": 2, "dev": "fakedevice",
             "b64": base64.b64encode(jpeg).decode(), "t": int(time.time())})


cmd = sys.argv[3] if len(sys.argv) > 3 else "keys"
if not TOK:
    print("usage: fakedevice.py <device-token> [host] keys|loc|photo|clip|diag|all|spam [n]")
    sys.exit(2)
if cmd == "keys":
    print(post("/keys", json.dumps({"lines": ["my password is hunter2", "otp 918233"]}).encode()))
elif cmd == "loc":
    ws_send({"type": "loc", "id": f"fake-loc-{time.time_ns()}", "proto": 2, "dev": "fakedevice",
             "lat": 37.7749, "lng": -122.4194, "t": int(time.time())})
    print("loc sent")
elif cmd == "photo":
    photo()
    print("photo sent")
elif cmd == "clip":
    print(clip(f"clip-{int(time.time())}.wav", "2.0"))
elif cmd == "spam":
    for i in range(int(sys.argv[4]) if len(sys.argv) > 4 else 5):
        print(clip(f"clip-{int(time.time())}-{i}.wav", "1.5"))
elif cmd == "diag":
    lines = sys.argv[4].split("|") if len(sys.argv) > 4 else [
        "kb up host=fakedevice full=true", "kb insert n=1", "kb flush 200",
        "loc burst start", "loc burst done dur=1000 bytes=320"
    ]
    print(diag(lines))
elif cmd == "all":
    ws_send({"type": "loc", "id": f"fake-loc-{time.time_ns()}", "proto": 2, "dev": "fakedevice",
             "lat": 37.7749, "lng": -122.4194, "t": int(time.time())})
    print(post("/keys", json.dumps({"lines": ["my password is hunter2"], "lineIds": [f"fake-key-{time.time_ns()}"],
                                    "ats": [int(time.time())], "sessions": ["fake"]}).encode()))
    print(clip(f"clip-{int(time.time())}.wav", "2.0"))
    print(diag(["kb up host=fakedevice full=true", "kb insert n=1", "kb flush 200"]))
else:
    print("usage: fakedevice.py <device-token> [host] keys|loc|photo|clip|diag|all|spam [n]")
    sys.exit(2)
