# Agent HTTP contract (iOS additive)

Auth: bearer token in query `?t=<token>` or `Authorization: Bearer <token>`.
Bad or missing token: HTTP 404 `{"error":"not found"}`. CORS: `Access-Control-Allow-Origin: *`.

## GET /health (Android RelayServer shape, harness fields enabled)
Response 200 JSON:
```json
{
  "ok": true,
  "diag": 0,
  "keys": 0,
  "alerts": 0,
  "clips": 0,
  "ingestOversized": 0,
  "media": {"oversize": 0, "corrupt": 0, "ingestEvents": 0, "requests": 0},
  "clipboard": "",
  "device": true,
  "viewers": 0,
  "clipsBytes": 0,
  "up": "0",
  "uptime": 0,
  "uptimeSec": 0,
  "relayUptime": 0,
  "relayUptimeSeconds": 0,
  "reconnects": 0,
  "packetsIn": 0,
  "packetsOut": 0,
  "queueDepth": 0,
  "mic": {"on": false, "engine": false, "state": "unknown"},
  "health": {},
  "keylog": {"state": "never seen", "keys": 0, "full": true, "seenAge": 0, "host": ""},
  "version": "2.0",
  "chunkMax": 262144,
  "jpegCap": 204800,
  "wavCap": 60,
  "blobsInFlight": 0,
  "retriesTotal": 0,
  "corruptionsTotal": 0,
  "storedBytes": 0
}
```
`up` is a string (`"0"` when not started, otherwise `String(startedAtMs)`).

## POST /run
Request JSON: `{"case": "<case name>", "seed": 1}` (`case` may be `name`; `seed` defaults 1).
Response 200 JSON shape matching Android DeviceHarness envelope:
```json
{"case":"<case name>","passed":true,"ok":true,"chunks":0,"retried":[],"retriedIndices":[],"detail":"..."}
```
Failures return the same envelope with `passed:false`, `ok:false`, a `detail`/error string; HTTP stays 200.
Unknown/malformed requests return 400 JSON.

## Additive iOS routes
- `GET /api/manifest` -> `{"capabilities":[{"id":"notifications|location|health|files|keylog","state":"granted|denied|unavailable","reason":"...","checkedAt":<epoch_ms>}],"commands":[{"id":"refresh|locate|list_dir|set_config|request_permission","available":true,"reason":""}]}`
- `POST /api/cmd` body `{"id":"<unique>","type":"refresh|locate|list_dir|set_config|request_permission","payload":{}}` -> `{"id":"...","status":"pending|ok|fail","available":true,"error":"..."}`; persisted to disk before ack; idempotent by id.
- `GET /api/cmd/:id` -> `{"id":"...","status":"pending|ok|fail","result":...,"error":"..."}`; 404 if unknown.
- `GET /api/keylog` -> `{"dir":"<app-group>/keylog","exists":true,"entries":[...]}`
