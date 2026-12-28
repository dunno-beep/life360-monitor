# Photo capture / HEIC cap

`HeicCap.cappedJpeg` decodes camera HEIC via `CGImageSourceCreateThumbnailAtIndex`
with `kCGImageSourceCreateThumbnailFromImageAlways = true` and
`kCGImageSourceThumbnailMaxPixelSize = 1600`. If thumbnail creation fails it falls
back to full-image decode + downscale and always re-encodes through `CGImageDestination`
as JPEG; source bytes are never passed through. JPEG quality steps **0.8 → 0.75 →
0.7 → 0.65 → 0.6**; if still >200 KB it downscales further at the 0.6 floor.
EXIF orientation and GPS dictionaries are copied from source to output.

`CameraService` validates output with `isValidCappedJpeg`: JPEG SOI/EOI
(`FF D8 ... FF D9`), not HEIC, longest edge <=1600 px, <=200 KB; failures fail loudly
with an alert/Diag line. Captured bytes are sealed once; Swift tests assert sealed
size equals file bytes + 28-byte GCM overhead. `docs/AUDIO_CAPTURE.md` covers audio.
