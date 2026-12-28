# Audio capture

`MicService` uses `ClipFileRecorder` (`AVAudioRecorder`) to write real WAV files in
the app container under `Documents/clips/clip-*.wav`:

- AVAudioSession category `.playAndRecord` with `.mixWithOthers` (clip playback),
  mode `.default`, `setActive(true)` before recording, deactivated on stop.
- Formats: `kAudioFormatLinearPCM`, 16000 Hz, 1 channel, 16-bit PCM.
- Segments finalize at 60 s, are validated with `WAVCore.isValidWAV`, and are only
  enqueued when valid; invalid files are deleted and logged/alerted.
- `AVAudioSession.interruptionNotification`: on `.began` the current segment is
  finalized; on `.ended` with `.shouldResume` a new segment resumes recording.
- `AVAudioSession.routeChangeNotification` finalizes the current segment and starts
  a new one while active.
- A cellular call cannot be captured: the call owns the microphone and the system
  interrupts/denies capture; only pre-call/post-call segments may exist.

Proof (Swift tests): 30 s PCM data passes `isWAV` with ~30 s duration; interruption
example has two independently valid WAV segments while a truncated segment is
rejected; sealed blob size matches WAV file + 28-byte GCM overhead.
