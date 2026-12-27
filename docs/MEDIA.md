# Media acceptance — measured run

Primary run (real embedded relay + real server, not mocks):

```bash
REAL_RELAY_CLASSPATH="<compiled com.synci.app classes>:<org.json jar>" ./tests/media-acceptance.sh --target real-relay --json-out /tmp/media-real.json
```

Environment: real Java `RelayServer` + `MediaAssembler` (`RelayMain`) over real
localhost HTTP, MockAgent sender path with real chunked-media core and AES-256-GCM,
Node v26.15.0, 2026-12-27. **`--target device` is the release gate**; mock mode
(`./tests/media-acceptance.sh`) is a pre-check only (13/13 passed).

### Device harness endpoint (release gate)
The existing Android relay exposes a harness gated by the debug build flag
`BuildConfig.HARNESS` (false in release):
- `GET /health` → server-side `{ version, chunkMax, jpegCap, wavCap, blobsInFlight,
  retriesTotal, corruptionsTotal, storedBytes }` in addition to normal health.
- `POST /run { case, seed }` → executes that case against the real capture/chunker/
  seal/uploader/relay stack and returns `{ case, passed, ok, chunks, retried,
  retriedIndices, detail }`.
`tests/media-acceptance.sh --target device --agent-url http://DEVICE:8080 --token ...`
checks `/health` before/after every case and fails if server-side counters do not
move (silent drops cannot read green). Cases include `heic_cap` (real HEIC decoded
and re-encoded as capped JPEG, not passthrough) and `real_camera` (actual camera
capture). The local RelayMain harness run passed 14/14 non-camera cases, including
`heic_cap` producing 176,894 B 1600×1200 JPEG from real HEIC; `real_camera` needs
real hardware and is the device-only gate.

Result: **13/13 passed, 0 failed**; total run **24413.0 ms**.
Blob seal invariant: **14 seals**, counters **1..14**, one seal/counter increment per
blob (never per chunk), monotonic across relay restarts.

| # | Case | Status | Chunks | Retries | Duration (ms) | Measured detail |
|---|------|--------|-------:|--------:|--------------:|-----------------|
| 1 | 200 KB JPEG end-to-end | PASS | 1 | 0 | 1360.8 | 204,800 B (1600×1200); sealed 204,828 B; 1 chunk 204,828 B; sha256 verified on arrival |
| 2 | multi-chunk killed mid-send, relaunch resumes | PASS | 7 | 0 | 1925.5 | sealed 1,572,892 B, chunks 6×262,144 + 28 B; killed after acked 0,1; manifest resumed and sent only seq 2..6; source deleted only after final ack |
| 3 | middle chunk corrupted in flight | PASS | 7 | 1 | 1729.4 | sealed 1,572,892 B; corrupt middle seq=3 (not 0/6); only seq 3 retried, attempts=2; relay corrupt counter=1 |
| 4 | middle chunk dropped in flight | PASS | 7 | 1 | 1621.3 | sealed 1,572,892 B; drop middle seq=3; only seq 3 retried, attempts=2; source deleted after final |
| 5 | middle chunk duplicated | PASS | 7 | 0 | 1691.0 | sealed 1,572,892 B; duplicate middle seq=3; idempotent acks=1; stored once; no retry |
| 6 | 5 MB blob via external broker | PASS | 21 | 0 | 2737.1 | external broker `100.94.117.23:39553` (`tun1`, non-loopback=true); published_packets=22; fallback_packets=22; 20×262,144 + 28 B chunks; sha on arrival ok |
| 7 | relay restarted mid-transfer | PASS | 7 | 1 | 3484.4 | sealed 1,572,892 B; restart after middle seq=3; reconnect drop seq=4; recovery resends seq 0..4; source deleted only after final; arrival totals=7 |
| 8 | 30 s WAV end-to-end | PASS | 4 | 0 | 1621.8 | 16 kHz mono 16-bit; 960,044 B WAV; chunks 262,144 / 262,144 / 262,144 / 173,640 B; sha256 verified on arrival |
| 9 | capture-side caps | PASS | 11 | 0 | 2142.1 | JPEG 4000×3000/1,500,000 B → 1600×1200/204,800 B before sealing; WAV 75 s → 60 s + 15 s segments, each <= 60 s 16 kHz mono, uploaded/verified |
| 10 | blob over ceiling | PASS | 0 | 0 | 1138.6 | 64 MiB+1 capture rejected cleanly counter=1 log ok; relay `total=9999` rejected `oversize`, relay counter=1, log present, nothing stored |
| 11 | out-of-order delivery seq 3 before seq 2 | PASS | 7 | 0 | 1106.1 | sealed 1,572,892 B; delivery order 0,1,3,4,5,6,2; after seq 3 stored=false and sync.complete=false with have [0,1,3] (no 2); seq 2 last -> complete; waited rather than failing |
| 12 | final chunk corrupted with valid chunkSha | PASS | 7 | 1 | 1302.0 | sealed 1,572,892 B; final seq=6 data corrupted with matching chunkSha; relay returned `hashMismatch`, stored=0; final retried attempts=2; stored sha=6bba1547e145… matches original; stored once |
| 13 | permanently failing chunk exhausts 5 attempts | PASS | 7 | 5 | 2545.2 | sealed 1,572,892 B; middle seq=3 dropped permanently; attempts=5/5; manifest_remaining=0; source_exists=false; sealed_exists=false; stored=0; clean release |

## Notes
- Every recovery case (#2–#7, #11–#13 where applicable) uses a **1.5 MiB plaintext**
  blob that seals to **1,572,892 B** and splits into **7 chunks** (6×262,144 B + 28 B);
  each case asserts sealed >= 1.2 MB and `chunks >= 5`.
- Corruption, drop, and duplication are all injected on the **middle** chunk seq 3
  (not first/last), and the suite asserts the exact retried seq and attempt count.
- The out-of-order case delivers seq 3 before seq 2 and asserts reassembly stays
  incomplete (stored=false, sync.complete=false) until seq 2 arrives.
- The final-chunk corruption case uses a valid per-chunk SHA-256 so it reaches
  whole-blob verification; the relay rejects `hashMismatch` with stored=0, drops the
  bad final chunk, and accepts the sender's retried good final chunk.
- Case 6 asserts the fallback endpoint host is non-loopback, all 22 requests (sync +
  21 chunks) were actually published to that external broker, and arrival was verified
  there; it does not merely assert "enabled".
- Case 13 asserts after exactly 5 attempts that the manifest and sealed blob are gone
  and the source file is released.

## Commands
```bash
# Mock agent + mock relay (13/13)
./tests/media-acceptance.sh

# Real embedded relay (13/13)
./tests/media-acceptance.sh --target real-relay --json-out /tmp/media-real.json

# Paired device/agent exposing GET /health and POST /run
./tests/media-acceptance.sh --target device --agent-url http://HOST:PORT
```
