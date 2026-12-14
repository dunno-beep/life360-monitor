import hashlib,hmac,json,os,sys,time,urllib.request
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
import websocket
T,H,a=sys.argv[1],sys.argv[2],sys.argv[3]
M=hashlib.sha256(T.encode()).digest(); n=int(time.time()*1000)
def k(s,i):
    p=hmac.new(s,M,hashlib.sha256).digest()
    return hmac.new(p,i+b"\x01",hashlib.sha256).digest()[:32]
def seal(o,d=0):
    global n; n=max(n+1,int(time.time()*1000))
    v=os.urandom(12)
    c=AESGCM(k(bytes([d])+n.to_bytes(8,"big"),b"l360.v2")).encrypt(v,json.dumps(o).encode(),None)
    return __import__("base64").b64encode(bytes([d])+n.to_bytes(8,"big")+v+c).decode()
def post(p,b,t="application/json"):
    r=urllib.request.Request("http://"+H+p,data=b,method="POST")
    r.add_header("Authorization","Bearer "+T); r.add_header("Content-Type",t)
    return urllib.request.urlopen(r,timeout=10).status
if a=="keys": print(post("/keys",b'{"lines":["password hunter2","otp 918233"]}'))
elif a=="clip":
    nm="clip-%d.wav"%int(time.time()); v=os.urandom(12)
    print(nm)
    print(post("/upload?name="+nm+"&seconds=2.0&session=fake",
        v+AESGCM(k(b"clip:"+nm.encode(),b"l360.clip")).encrypt(v,b"\x00\x01"*16000,None),
        "application/octet-stream"))
else:
    ws=websocket.create_connection("ws://"+H+"/?token="+T)
    for m in [{"type":"loc","lat":39.7392,"lon":-104.9903,"t":time.time()},
              {"type":"alert","title":"harness","reason":"probe","feature":"camera","ok":True,"at":time.time()},
              {"type":"settings","values":{"camera":True}}]:
        ws.send(seal(m)); time.sleep(0.3)
    ws.send_binary(b"\x00"+b"\x00\x01"*800)
    ws.send_binary(b"\x01"+__import__("base64").b64decode("/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AKp//2Q=="))
    time.sleep(1); ws.close(); print("sent")
