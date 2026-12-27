# sync 2.0 media limits

- The old hard **1 MB packet ceiling is gone**.
- **Chunk ceiling is 256 KB** (262,144 bytes) of sealed ciphertext per `media` chunk.
- Whole-blob ingest ceiling: **64 MiB (67,108,864 bytes)** = 256 chunks × 256 KB.
  Blobs above the ceiling fail cleanly and increment/log an `ingest oversize` counter;
  they are never silently dropped.
- Camera emits HEIC; HEIC is decoded and re-encoded as JPEG on one capped path (not passthrough).
- **Capture caps are 1600 px / 200 KB JPEG** and **16 kHz mono / 60 s WAV**:
  - JPEG longest edge <= 1600 px, encoded size <= 200 KB (204,800 bytes).
  - WAV captured 16 kHz mono, <= 60 s per blob (longer captures are segmented).
- Media crypto: the whole blob is sealed once with AES-256-GCM; the media blob
  counter increments once per blob, never per chunk. Chunks carry
  `blobId/seq/total/sha256/chunkSha256`; retries are limited to 5 failed attempts
  with bounded backoff; reassembly verifies the whole-blob SHA-256 before storage.
- Resumable manifest persists partial transfer state; the source file is deleted only
  after the final complete ack. After 5 failed attempts for a permanently failing
  blob, the manifest, sealed blob, and source file are released (no leak).
- A whole-blob SHA-256 mismatch rejects the completing chunk and never stores the
  blob; the sender retries the failed chunk.
- Keyboard signing is currently a **known-decaying temporary stopgap**: when
  `SIGN_PROVISION_KEYBOARD_B64` is empty, the signing step signs the appex with the
  app profile and app-profile entitlements (`appex signed with app profile - known-decaying`)
  instead of stripping it. When supplied, the appex is signed with its own keyboard
  profile/entitlements before the app. The fix is the keyboard profile, nothing else;
  see `README.md`. `verify.sh` renders the app-profile case as `DECAYING` in its summary.
