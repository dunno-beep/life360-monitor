# Media acceptance — measured run

Command run from the repository root:

```bash
./tests/media-acceptance.sh --json-out /tmp/media-acceptance.json
```

Environment: mock paired-device agent (`tools/mock-agent.mjs`) + real chunked-media
core (`tools/media-chunk.mjs`) + three real localhost relay processes
(`tools/mock-relay.mjs`), Node v26.15.0, 2026-12-27. Paired-device mode uses the same
runner against a paired agent implementing `GET /health` and `POST /run`.

Result: **10/10 passed, 0 failed**; total run **1865.7 ms**.
Blob seal invariant: **11 seals**, counters **1..11**, one seal/counter increment per
blob (never per chunk), monotonic across relay restarts.

| # | Case | Status | Chunks | Retries | Duration (ms) | Measured detail |
|---|------|--------|-------:|--------:|--------------:|-----------------|
| 1 | 200 KB JPEG end-to-end | PASS | 1 | 0 | 230.7 | capture 204,800 B (1600×1200); sealed 204,828 B; chunk size 204,828 B; sha256 on arrival verified |
| 2 | 200 KB JPEG killed mid-send, relaunched | PASS | 1 | 0 | 94.6 | manifest persisted; relaunch resumed from manifest and sent seq 0; source deleted only after final ack; arrival sha/bytes/chunks verified |
| 3 | one corrupted chunk in flight | PASS | 1 | 1 | 167.5 | seq 0 corrupted in flight; relay rejected `corrupt`; retry attempt 2 succeeded; relay corrupt counter=1 |
| 4 | one chunk dropped in flight | PASS | 1 | 1 | 147.6 | seq 0 dropped (no ack); retry attempt 2 succeeded; source deleted after final ack |
| 5 | one chunk duplicated | PASS | 1 | 0 | 44.6 | seq 0 delivered twice; duplicate ack idempotent; stored once |
| 6 | 5 MB blob over public broker, external fallback on | PASS | 21 | 0 | 569.8 | 5,242,880 B input; 5,242,908 B sealed; 20×262,144 B + 28 B chunks; public broker carried all 21; external fallback reachable/standby |
| 7 | relay restarted mid-transfer | PASS | 5 | 1 | 276.4 | 1,048,604 B sealed (4×262,144 B + 28 B); restart after seq 2; 1 reconnect drop/retry; resync resent missing chunks; source deleted only after final ack |
| 8 | 30 s WAV end-to-end | PASS | 4 | 0 | 80.0 | 16 kHz mono 16-bit; 960,044 B WAV; chunks 262,144 / 262,144 / 262,144 / 173,640 B; sha256 verified on arrival |
| 9 | capture-side caps | PASS | 11 | 0 | 196.3 | JPEG 4000×3000/1,500,000 B → 1600×1200/204,800 B before sealing; WAV 75 s → 60 s + 15 s segments (each <= 60 s, 16 kHz mono), both uploaded/verified |
| 10 | blob over ceiling | PASS | 0 | 0 | 52.1 | 64 MiB+1 capture rejected cleanly, counter=1, `ingest oversize` logged; relay `total=9999` rejected `oversize`, relay counter=1, log present, nothing stored |

## Notes
- Measured chunk ceilings: all chunks <= **262,144 B** (case 6 max 262,144 B;
  case 8 chunk list above; case 9 WAV 75 s segment chunking totals 10 chunks).
- Source deletion assertion: source `.src` exists through partial/failed states and is
  deleted only when the final complete ack is accepted.
- Case 2 note: a 200 KB JPEG seals to 204,828 B, which is one 256 KB chunk by design;
  resume is proven by persisting manifest/source, force-killing before the chunk is
  accepted, then completing from the reloaded manifest and deleting the source after
  the final ack.
- Case 6 external fallback is enabled and verified reachable as standby while the
  5 MB blob transfers over the public-broker endpoint.
