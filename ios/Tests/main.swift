import Foundation
import CryptoKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

var checks = 0
func expect(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if !cond() {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
    checks += 1
}
func expectThrows<E: Error>(_ expected: E, _ msg: String, _ body: () throws -> Void) where E: Equatable {
    do {
        try body()
        fputs("FAIL: expected throw: \(msg)\n", stderr)
        exit(1)
    } catch let e as E {
        expect(e == expected, msg + " (wrong error \(e))")
    } catch {
        fputs("FAIL: wrong error type: \(msg) \(error)\n", stderr)
        exit(1)
    }
}
func wireErrorName(_ error: WireCryptoError) -> String {
    switch error {
    case .malformed: return "malformed"
    case .badDirection: return "badDirection"
    case .badMagic: return "badMagic"
    case .counterRegression: return "counterRegression"
    case .decryptFailed: return "decryptFailed"
    case .duplicateId: return "duplicateId"
    }
}
func waitUntil(_ timeout: TimeInterval, _ cond: @escaping () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return cond()
}
func httpGet(_ url: URL, bearer: String? = nil) -> (Int, Data)? {
    var req = URLRequest(url: url)
    req.timeoutInterval = 3
    if let bearer { req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
    let sem = DispatchSemaphore(value: 0)
    var status = -1
    var out = Data()
    URLSession.shared.dataTask(with: req) { data, resp, _ in
        status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        out = data ?? Data()
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + 4)
    return status > 0 ? (status, out) : nil
}

// MARK: crypto
let store = MemoryCryptoStore()
let crypto = WireCrypto(token: "test-token")
let msg: [String: Any] = ["id": "m1", "type": "diag", "line": "hello"]
let frame = try crypto.sealMessage(msg, direction: 0, store: store)
let opened = try crypto.openMessage(frame, direction: 0, store: store)
expect((opened["id"] as? String) == "m1", "crypto roundtrip id")
expect((opened["line"] as? String) == "hello", "crypto roundtrip payload")
expect(crypto.key.bitCount == 256, "hkdf derives 256-bit key")
expect(WireCrypto.nonce(direction: 0, counter: 1).count == 12, "nonce is 12 bytes")
expect(Array(WireCrypto.nonce(direction: 0, counter: 1).suffix(4)) == [0, 0, 0, 0], "nonce trailing 32 bits zero")
expect(WireCrypto.nonce(direction: 0, counter: 1)[0] == 0, "up direction tag")
expect(WireCrypto.nonce(direction: 1, counter: 1)[0] == 0x80, "down direction tag")

var tampered = frame
tampered[tampered.count - 1] ^= 0x01
let tamperStore = MemoryCryptoStore()
expectThrows(WireCryptoError.decryptFailed, "tamper rejects") {
    _ = try crypto.openMessage(tampered, direction: 0, store: tamperStore)
}
expect(tamperStore.highWater(direction: 0) == 0, "tamper does not advance high-water")
expect((try? crypto.openMessage(frame, direction: 0, store: tamperStore)) != nil, "valid frame still accepted after tamper")

let regStore = MemoryCryptoStore()
let f1 = try crypto.sealMessage(["id": "r1"], direction: 0, store: regStore)
let f2 = try crypto.sealMessage(["id": "r2"], direction: 0, store: regStore)
_ = try crypto.openMessage(f2, direction: 0, store: regStore)
let resynced = try crypto.openMessage(f1, direction: 0, store: regStore)
expect((resynced["id"] as? String) == "r1", "unseen lower counter accepted by epoch resync")
expect(regStore.highWater(direction: 0) == 1, "epoch resync sets high-water to lower counter")
expectThrows(WireCryptoError.badDirection, "wrong direction rejected") {
    _ = try crypto.openMessage(frame, direction: 1, store: MemoryCryptoStore())
}

let replayStore = MemoryCryptoStore()
let dup1 = try crypto.sealMessage(["id": "same-id", "n": 1], direction: 0, store: replayStore)
_ = try crypto.openMessage(dup1, direction: 0, store: replayStore)
let dup2 = try crypto.sealMessage(["id": "same-id", "n": 2], direction: 0, store: replayStore)
expectThrows(WireCryptoError.duplicateId, "replay id rejected") {
    _ = try crypto.openMessage(dup2, direction: 0, store: replayStore)
}
expectThrows(WireCryptoError.duplicateId, "old replay rejected as duplicate") {
    _ = try crypto.openMessage(dup1, direction: 0, store: replayStore)
}
let resetStore = MemoryCryptoStore()
let resetSender = MemoryCryptoStore()
let resetFrame = try crypto.sealMessage(["n": 1], direction: 1, store: resetSender)
_ = try crypto.openMessage(resetFrame, direction: 1, store: resetStore)
expect(resetStore.highWater(direction: 1) == 1, "reset test advances high-water")
resetStore.resetHighWater(direction: 1)
expect(resetStore.highWater(direction: 1) == 0, "session reset clears incoming high-water")
expect((try? crypto.openMessage(resetFrame, direction: 1, store: resetStore)) != nil, "new session accepts restarted relay counter")

let seenStore = MemoryCryptoStore()
for i in 0..<520 {
    let f = try crypto.sealMessage(["id": "id-\(i)"], direction: 0, store: seenStore)
    _ = try crypto.openMessage(f, direction: 0, store: seenStore)
}
expect(seenStore.seenIds().count == 512, "seen-id set capped at 512")
expect(seenStore.seenIds().last == "id-519", "seen-id set keeps newest")

let windowStore = MemoryCryptoStore()
let windowSender = MemoryCryptoStore()
let windowFirst = try crypto.sealMessage(["id": "window-first"], direction: 0, store: windowSender)
_ = try crypto.openMessage(windowFirst, direction: 0, store: windowStore)
for i in 0..<300 {
    let f = try crypto.sealMessage(["id": "window-\(i)"], direction: 0, store: windowSender)
    _ = try crypto.openMessage(f, direction: 0, store: windowStore)
}
expectThrows(WireCryptoError.duplicateId, "first frame replay after 300 frames rejected as duplicate") {
    _ = try crypto.openMessage(windowFirst, direction: 0, store: windowStore)
}

let clipWav = WAVCore.encodePCM16Mono([1, 2, 3, 4], sampleRate: 16000)
let sealedClip = try crypto.sealClip(clipWav)
expect(Array(sealedClip.prefix(4)) == Array("S2CL".utf8), "clip magic S2CL")
let openedClip = try crypto.openClip(sealedClip)
expect(openedClip == clipWav, "clip roundtrip")
var badMagic = sealedClip
badMagic[0] = 0x00
expectThrows(WireCryptoError.badMagic, "clip magic rejected") { _ = try crypto.openClip(badMagic) }
var badTag = sealedClip
badTag[badTag.count - 1] ^= 0x01
expectThrows(WireCryptoError.decryptFailed, "clip tag rejected") { _ = try crypto.openClip(badTag) }

// MARK: shared Swift/Java wire conformance fixture
let conformanceURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appendingPathComponent("tests/fixtures/wire-conformance.json")
guard let conformanceData = try? Data(contentsOf: conformanceURL),
      let conformanceObject = try? JSONSerialization.jsonObject(with: conformanceData),
      let conformanceRoot = conformanceObject as? [String: Any],
      let conformanceScenarios = conformanceRoot["scenarios"] as? [[String: Any]],
      !conformanceScenarios.isEmpty else {
    fputs("FAIL: cannot load tests/fixtures/wire-conformance.json\n", stderr)
    exit(1)
}
for (scenarioIndex, scenario) in conformanceScenarios.enumerated() {
    let scenarioName = (scenario["name"] as? String) ?? "scenario-\(scenarioIndex)"
    let steps = (scenario["steps"] as? [[String: Any]]) ?? []
    let store = MemoryCryptoStore()
    let wire = WireCrypto(token: AppConfig.deviceToken)
    for (stepIndex, step) in steps.enumerated() {
        let label = "wire conformance \(scenarioName) step \(stepIndex + 1)"
        guard let frameB64 = step["frame_b64"] as? String,
              let frame = Data(base64Encoded: frameB64) else {
            expect(false, "\(label): invalid frame_b64")
            continue
        }
        guard let directionNumber = step["direction"] as? NSNumber else {
            expect(false, "\(label): missing direction")
            continue
        }
        let directionInt = directionNumber.intValue
        guard directionInt == 0 || directionInt == 1 else {
            expect(false, "\(label): invalid direction \(directionInt)")
            continue
        }
        let direction = UInt8(directionInt)
        guard let expectObj = step["expect"] as? [String: Any],
              let expectOk = expectObj["ok"] as? Bool else {
            expect(false, "\(label): missing expect")
            continue
        }
        if expectOk {
            guard let expectDuplicate = expectObj["duplicate"] as? Bool,
                  let expectIdSeen = expectObj["idSeen"] as? Bool,
                  let expectCounter = (expectObj["counter"] as? NSNumber)?.uint64Value else {
                expect(false, "\(label): incomplete ok expectation")
                continue
            }
            do {
                let opened = try wire.openMessageDetailed(frame, direction: direction, store: store)
                expect(opened.duplicate == expectDuplicate,
                       "\(label): duplicate expected \(expectDuplicate) got \(opened.duplicate)")
                let id = opened.object["id"] as? String ?? ""
                let idSeen = store.seenIds().contains(id)
                expect(idSeen == expectIdSeen,
                       "\(label): idSeen expected \(expectIdSeen) got \(idSeen)")
                let counter = store.highWater(direction: direction)
                expect(counter == expectCounter,
                       "\(label): counter expected \(expectCounter) got \(counter)")
                if !opened.duplicate {
                    wire.commitId(id, store: store)
                }
            } catch let error as WireCryptoError {
                expect(false, "\(label): unexpected \(wireErrorName(error))")
            } catch {
                expect(false, "\(label): unexpected error \(error)")
            }
        } else {
            guard let expectedError = expectObj["error"] as? String else {
                expect(false, "\(label): missing expected error")
                continue
            }
            do {
                _ = try wire.openMessageDetailed(frame, direction: direction, store: store)
                expect(false, "\(label): expected \(expectedError) but ok")
            } catch let error as WireCryptoError {
                expect(wireErrorName(error) == expectedError,
                       "\(label): expected \(expectedError) got \(wireErrorName(error))")
            } catch {
                expect(false, "\(label): expected \(expectedError) got \(error)")
            }
        }
    }
}

// MARK: real HEIC fixture -> capped JPEG re-encode (not passthrough)
let heicURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("tests/fixtures/real.heic")
let heicData = try Data(contentsOf: heicURL)
expect(HeicCap.isHEIC(heicData), "fixture is real HEIC")
expect(!HeicCap.isJPEG(heicData), "HEIC fixture is not JPEG")
if let dim = HeicCap.dimensions(heicData) {
    expect(max(dim.width, dim.height) > 1600, "HEIC fixture exceeds 1600 px before cap")
}
let cappedJpeg = HeicCap.cappedJpeg(from: heicData)
expect(cappedJpeg != nil, "real HEIC decodes and re-encodes")
if let capped = cappedJpeg {
    expect(HeicCap.isJPEG(capped), "re-encode output is JPEG")
    expect(!HeicCap.isHEIC(capped), "re-encode output is not HEIC passthrough")
    expect(capped.count <= HeicCap.maxJpegBytes, "re-encoded JPEG <= 200KB")
    if let dim = HeicCap.dimensions(capped) {
        expect(max(dim.width, dim.height) <= 1600, "re-encoded JPEG <= 1600 px")
    } else { expect(false, "re-encoded JPEG dimensions readable") }
    expect(HeicCap.cappedJpeg(from: capped) == nil, "JPEG passthrough is rejected")
    expect(HeicCap.isValidCappedJpeg(capped), "capped JPEG validator accepts output")
}

// Prove a real 4000x3000 HEIC -> <=1600 px, <=200 KB, JPEG, GPS + orientation intact.
func makeRealHeic4000x3000() -> Data? {
    let w = 4000, h = 3000
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    for i in stride(from: 0, to: w, by: 80) {
        ctx.setFillColor(red: Double(i % 255) / 255.0, green: 0.4, blue: 0.6, alpha: 1.0)
        ctx.fill(CGRect(x: i, y: 0, width: 40, height: h))
    }
    guard let image = ctx.makeImage() else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.heic.identifier as CFString, 1, nil) else { return nil }
    let gps: [CFString: Any] = [
        kCGImagePropertyGPSLatitude: 37.7749,
        kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: -122.4194,
        kCGImagePropertyGPSLongitudeRef: "W"
    ]
    let props: [CFString: Any] = [
        kCGImagePropertyGPSDictionary: gps,
        kCGImagePropertyOrientation: 6
    ]
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return out as Data
}
if let sourceHeic = makeRealHeic4000x3000() {
    expect(HeicCap.isHEIC(sourceHeic), "generated 4000x3000 source is real HEIC")
    if let dim = HeicCap.dimensions(sourceHeic) {
        expect(dim.width == 4000 && dim.height == 3000, "HEIC source is 4000x3000")
    } else { expect(false, "HEIC source dimensions readable") }
    let outJpeg = HeicCap.cappedJpeg(from: sourceHeic)
    expect(outJpeg != nil, "4000x3000 HEIC re-encodes")
    if let outJpeg {
        expect(HeicCap.isJPEG(outJpeg), "4000x3000 output is JPEG")
        expect(outJpeg.count <= HeicCap.maxJpegBytes, "4000x3000 output <= 200 KB")
        expect(HeicCap.isValidCappedJpeg(outJpeg), "4000x3000 output passes capped JPEG validator")
        if let dim = HeicCap.dimensions(outJpeg) {
            expect(max(dim.width, dim.height) <= 1600, "4000x3000 output longest edge <= 1600")
        } else { expect(false, "output dimensions readable") }
        if let src = CGImageSourceCreateWithData(outJpeg as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           let lat = gps[kCGImagePropertyGPSLatitude] as? NSNumber,
           let lon = gps[kCGImagePropertyGPSLongitude] as? NSNumber,
           let orient = props[kCGImagePropertyOrientation] as? NSNumber {
            expect(abs(lat.doubleValue - 37.7749) < 0.001 && (abs(lon.doubleValue - 122.4194) < 0.001 || abs(lon.doubleValue + 122.4194) < 0.001), "GPS preserved through JPEG re-encode")
            expect(orient.intValue == 6, "EXIF orientation preserved through JPEG re-encode")
        } else { expect(false, "GPS/orientation readable on re-encoded JPEG") }
        let sealedPhoto = try crypto.sealBlob(outJpeg, store: MemoryCryptoStore())
        expect(sealedPhoto.count == outJpeg.count + 28, "sealed photo size matches JPEG file + GCM overhead")
    }
} else {
    expect(false, "could generate real 4000x3000 HEIC test source")
}


// MARK: audio capture WAV validation / segmentation proof
let clip30 = WAVCore.encodePCM16Mono([Int16](repeating: 0, count: 16000 * 30), sampleRate: 16000)
expect(WAVCore.isValidWAV(clip30), "30 s clip passes isWAV")
let clipTmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("clip-test-\(UUID().uuidString).wav")
try clip30.write(to: clipTmpURL)
expect(WAVCore.isValidWAVFile(clipTmpURL), "30 s WAV file passes isValidWAVFile")
try? FileManager.default.removeItem(at: clipTmpURL)
expect((WAVCore.durationSeconds(clip30) ?? 0) > 29.9 && (WAVCore.durationSeconds(clip30) ?? 0) < 30.1, "30 s WAV duration")
let segA = WAVCore.encodePCM16Mono([Int16](repeating: 1, count: 16000 * 25), sampleRate: 16000)
let segB = WAVCore.encodePCM16Mono([Int16](repeating: -1, count: 16000 * 12), sampleRate: 16000)
expect(WAVCore.isValidWAV(segA) && WAVCore.isValidWAV(segB), "interruption yields two valid WAV segments")
expect(!WAVCore.isValidWAV(Data(clip30.prefix(clip30.count / 2))), "truncated interrupt segment rejected by isWAV")
let clipStore = MemoryCryptoStore()
let sealedClipFile = try crypto.sealBlob(clip30, store: clipStore)
expect(sealedClipFile.count == clip30.count + 28, "sealed clip size matches WAV file + GCM overhead")

// MARK: preserved features: app group store, clipboard, pairing/QR core, media blob crypto/config
let groupSuite = "sync2.test.\(UUID().uuidString)"
let groupStore = AppGroupStore(suiteName: groupSuite)
expect(AppConfig.appGroup == "group.f0f60c3925d8a7e3.1", "app group is .1")
expect(AppConfig.refreshTaskId == "com.cassava.l360.refresh", "refresh id matches com.cassava.l360.refresh")
groupStore.write("sync2.lastLoc", "1.5,2.5")
expect(groupStore.readString("sync2.lastLoc") == "1.5,2.5", "app group writes/reads")
groupStore.write("sync2.count", 7)
expect(groupStore.readDouble("sync2.count") == 7, "app group numeric writes")
UserDefaults(suiteName: groupSuite)?.removePersistentDomain(forName: groupSuite)

var clipboard = ClipboardTracker(maxChars: 16)
expect(clipboard.consider(nil) == nil, "clipboard ignores nil")
expect(clipboard.consider("hello") == "hello", "clipboard first value")
expect(clipboard.consider("hello") == nil, "clipboard dedupes unchanged")
expect(clipboard.consider("hello world 123456789") == "hello world 1234", "clipboard caps length")
expect(clipboard.consider("other") == "other", "clipboard emits changed")
clipboard.reset()
expect(clipboard.consider("other") == "other", "clipboard reset allows re-emit")

let pairing = PairingCode.current(relay: "100.94.117.23")
let pairingURI = PairingCode.encode(pairing)!
expect(pairingURI.hasPrefix("sync2://pair?v=1"), "pairing uri")
expect(pairingURI.contains("group=group.f0f60c3925d8a7e3.1"), "pairing uri group .1")
expect(PairingCode.decode(pairingURI) == pairing, "pairing uri roundtrip")
expect(PairingCode.decode("sync2://pair/?v=2&relay=x&port=1&device=a&viewer=b&group=g") == nil, "pairing rejects version")
expect(PairingCode.decode("https://pair/?v=1") == nil, "pairing rejects scheme")
expect(PairingCode.encode(PairingPayload(relay: "", port: 8080, device: "d", viewer: "v", group: "g")) == nil, "pairing rejects empty relay")
expect(ImageCapPolicy.maxLongEdge == 1600 && ImageCapPolicy.maxJpegBytes == 200 * 1024, "jpeg caps 1600px/200KB")
expect(WAVCore.captureSampleRate == 16000 && WAVCore.maxClipSeconds == 60 && WAVCore.maxClipSamples == 960000, "wav caps 16k mono 60s")
expect(MediaChunkCore.maxChunkBytes == 256 * 1024 && MediaChunkCore.maxBlobBytes == 64 * 1024 * 1024, "media chunk/ingest caps")
expect(MediaChunkCore.maxAttempts == 5, "media max attempts 5")

let blobCryptoStore = MemoryCryptoStore()
let rawBlob = Data(repeating: 0x5a, count: 600 * 1024)
let sealedBlob = try crypto.sealBlob(rawBlob, store: blobCryptoStore)
expect(blobCryptoStore.highWater(direction: 0) == 0, "blob seal advances sender counter once, receiver high-water untouched")
let openedBlob = try crypto.openBlob(sealedBlob, store: blobCryptoStore)
expect(openedBlob == rawBlob, "blob whole-roundtrip")
expect(blobCryptoStore.highWater(direction: 0) == 1, "blob counter increments once per blob")
var badBlob = sealedBlob
badBlob[badBlob.count - 1] ^= 1
expectThrows(WireCryptoError.counterRegression, "counter regression rejected for blob replay") { _ = try crypto.openBlob(sealedBlob, store: blobCryptoStore) }
expectThrows(WireCryptoError.decryptFailed, "blob tamper rejected") { _ = try crypto.openBlob(badBlob, store: MemoryCryptoStore()) }

let media = try MediaChunkCore.chunks(sealed: sealedBlob, blobId: "blob-1", kind: "clip", name: "a.wav", seconds: 30)
expect(media.total == 3 && media.bytes == sealedBlob.count, "blob split into chunks")
expect(media.sha256 == MediaChunkCore.sha256Hex(sealedBlob), "chunk set carries whole-blob sha256")
expect(media.chunks.allSatisfy { $0.data.count <= MediaChunkCore.maxChunkBytes }, "chunks <= 256KB")
expect(media.chunks.map { $0.seq } == [0, 1, 2], "chunk seq order")
expect(media.chunks.allSatisfy { $0.total == 3 && $0.sha256 == media.sha256 && $0.blobId == "blob-1" }, "chunk fields blobId/total/sha256")
expect(media.chunks.allSatisfy { $0.chunkSha256 == MediaChunkCore.sha256Hex($0.data) }, "chunk per-chunk hash")
expect(media.chunks.reduce(Data()) { $0 + $1.data } == sealedBlob, "chunk reassembly equals sealed blob")
expect(blobCryptoStore.highWater(direction: 0) == 1, "chunking does not increment blob counter")
let retryPolicy = MediaRetryPolicy()
expect(retryPolicy.delay(afterFailure: 1) == 0.5 && retryPolicy.delay(afterFailure: 2) == 1
    && retryPolicy.delay(afterFailure: 3) == 2 && retryPolicy.delay(afterFailure: 4) == 4, "media retry backoff")
expect(retryPolicy.delay(afterFailure: 5) == nil, "media retry max 5")
let mediaDir = FileManager.default.temporaryDirectory.appendingPathComponent("sync2-media-test-\(UUID().uuidString)")
let manifestStore = MediaManifestStore(dir: mediaDir)
let manifest = MediaManifest(blobId: "blob-1", kind: "clip", name: "a.wav", seconds: 30,
                             sha256: media.sha256, total: media.total, bytes: media.bytes,
                             acked: [0, 1], sourceFile: mediaDir.appendingPathComponent("src.bin").path)
try manifestStore.save(manifest)
try manifestStore.saveSealed(sealedBlob, blobId: "blob-1")
let loaded = MediaManifestStore(dir: mediaDir)
expect(loaded.load() == [manifest], "media manifest persists for resume")
expect(loaded.loadSealed(blobId: "blob-1") == sealedBlob, "sealed blob persists for resume")
expect(loaded.load()[0].acked == [0, 1], "partial ack manifest resumes")
loaded.delete(blobId: "blob-1", sourceFile: nil)
expect(loaded.load().isEmpty, "manifest removed after final ack")
try? FileManager.default.removeItem(at: mediaDir)

// MARK: transport policy and endpoint selection
let policy = ReconnectPolicy()
expect(policy.delay(forAttempt: 1) == 3, "backoff starts 3s")
expect(policy.delay(forAttempt: 2) == 6, "backoff doubles")
expect(policy.delay(forAttempt: 5) == 48, "backoff 48s")
expect(policy.delay(forAttempt: 6) == 60, "backoff capped at 60s")
expect(policy.delay(forAttempt: 8) == 60, "last bounded attempt")
expect(policy.delay(forAttempt: 9) == nil, "retries bounded")
expect(policy.jitteredDelay(forAttempt: 9) == nil, "jittered retries bounded")
expect((policy.jitteredDelay(forAttempt: 6, random: { _ in 0.2 }) ?? 0) == 60, "jitter cap 60s")
let jitLow = policy.jitteredDelay(forAttempt: 2, random: { _ in -0.2 }) ?? 0
let jitHigh = policy.jitteredDelay(forAttempt: 2, random: { _ in 0.2 }) ?? 0
expect(jitLow >= 0.1 && jitHigh <= 60 && jitHigh > jitLow, "jitter varies within cap")
expect(EndpointPolicy.resolve(EndpointInput(tailnetUp: true, configuredTailnetHost: "100.64.1.1", configuredLanHost: "192.168.1.2", recentLanHost: nil)) == "100.64.1.1", "tailnet preferred")
expect(EndpointPolicy.resolve(EndpointInput(tailnetUp: false, configuredTailnetHost: "100.64.1.1", configuredLanHost: "192.168.1.2", recentLanHost: nil)) == "192.168.1.2", "LAN fallback")
expect(TailnetInfo.isTailnet("100.94.117.23"), "tailnet range 100.64/10")
expect(!TailnetInfo.isTailnet("192.168.1.3"), "LAN is not tailnet")

// MARK: MQTT codec
var mqttBuf = Data()
mqttBuf.append(MqttCodec.connect(clientId: "c1"))
mqttBuf.append(MqttCodec.subscribe(packetId: 1, topic: "sync2/x/down"))
let packets = MqttCodec.parse(&mqttBuf)
expect(packets.count == 2, "mqtt parses multiple packets")
expect(packets[0].type == 1, "mqtt connect packet")
expect(packets[1].type == 8 && packets[1].flags == 2, "mqtt subscribe packet")
let pub = MqttCodec.publish(topic: "sync2/x/up", payload: Data("abc".utf8))
var pubBuf = pub
let parsedPub = MqttCodec.parse(&pubBuf)
expect(parsedPub.count == 1, "mqtt publish parse")
expect(MqttCodec.topicAndPayload(parsedPub[0])?.topic == "sync2/x/up", "mqtt topic parse")
expect(MqttCodec.topicAndPayload(parsedPub[0])?.payload == Data("abc".utf8), "mqtt payload parse")

// MARK: outbox core
let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("sync2-outbox-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: outDir) }
let obFile = outDir.appendingPathComponent("outbox.jsonl")
let ob = OutboxCore(fileURL: obFile, maxBytes: 260)
expect(ob.enqueue(["type": "loc", "lat": 1], id: "a") == "a", "outbox enqueue id")
let obAttempt = ob.beginAttempt(transport: "webSocket")
expect(obAttempt?.id == "a", "outbox begin attempt")
expect(ob.markSent(token: obAttempt!.token), "outbox marks sent")
expect(ob.isWaitingAck, "outbox waits ack")
expect(ob.ack(id: "a") && ob.pendingIds.isEmpty, "outbox ack clears")
let ob2 = OutboxCore(fileURL: obFile)
expect(ob2.enqueue(["type": "loc", "id": "x1"], id: "x1") == "x1", "outbox enqueue x1")
let a1 = ob2.beginAttempt(transport: "webSocket")!
_ = ob2.markSent(token: a1.token)
expect(ob2.timeout(token: a1.token), "outbox timeout accepted")
let a2 = ob2.beginAttempt(transport: "mqtt")
expect(a2?.id == "x1", "outbox timeout retries same id")
_ = ob2.markSent(token: a2!.token)
expect(!ob2.cancelForTransportChange("mqtt"), "same transport does not cancel")
expect(ob2.cancelForTransportChange("webSocket"), "transport switch cancels in-flight")
let a3 = ob2.beginAttempt(transport: "webSocket")
expect(a3?.id == "x1" && a3?.transport == "webSocket", "cancelled message resends on new transport")
let obCap = OutboxCore(fileURL: nil, maxBytes: 120)
for i in 0..<12 {
    _ = obCap.enqueue(["type": "loc", "i": i, "pad": "012345678901234567890123456789"], id: "cap-\(i)")
}
expect(obCap.totalBytes <= 120, "outbox cap enforced")
expect(obCap.droppedCount > 0, "outbox cap evicts oldest")
expect(obCap.pendingIds.last == "cap-11", "outbox keeps newest after cap")
let obLoaded = OutboxCore(fileURL: obFile)
expect(obLoaded.pendingIds == ["x1"], "outbox persists JSONL across reload")
_ = obLoaded.ack(id: "x1")
let obLoss = OutboxCore(fileURL: nil, maxBytes: 4096)
_ = obLoss.enqueue(["type": "loc", "id": "loss-1"], id: "loss-1")
let la = obLoss.beginAttempt(transport: "webSocket")!
_ = obLoss.markSent(token: la.token)
expect(obLoss.cancelForTransportChange(""), "transport loss cancels in-flight")
let lb = obLoss.beginAttempt(transport: "mqtt")
expect(lb?.id == "loss-1", "transport loss resends on next transport")

// MARK: settings, permission, mic state, latch, keepalive, schedule
let memStore = MemoryFeatureStore()
let settings = SettingsController(store: memStore)
var applied: [String] = []
for k in FeatureKey.allCases {
    settings.apply(k)
}
settings.handlers.mic = { _ in applied.append("mic") }
settings.handlers.location = { _ in applied.append("location") }
settings.apply(.mic)
settings.apply(.location)
expect(applied == ["mic", "location"], "settings handlers fire")
expect(settings.isOn(.location), "location default on")
expect(!settings.isOn(.schedule), "schedule default off")
settings.set(.schedule, true)
expect(memStore.bool(forKey: "f.schedule") == true, "settings store persists")
expect(PermissionPolicy.shouldRequest(.notDetermined), "notDetermined requests")
expect(!PermissionPolicy.shouldRequest(.denied), "denied does not auto-request")
expect(!PermissionPolicy.shouldRequest(.authorized), "authorized no request")

var mic = MicStateMachine()
expect(mic.snapshot.mode == .onDemand, "mic defaults onDemand")
expect(mic.snapshot.state == .idle && !mic.snapshot.on && !mic.snapshot.engine, "mic initial idle")
var tr = mic.handle(.listen)
expect(tr.snapshot.state == .arming && tr.snapshot.on && !tr.snapshot.engine, "mic listen arms")
expect(tr.alert == nil, "no alert on arming")
tr = mic.handle(.activated)
expect(tr.snapshot.state == .live && tr.snapshot.on && tr.snapshot.engine, "mic live")
tr = mic.handle(.stop)
expect(tr.snapshot.state == .stopping && !tr.snapshot.on && !tr.snapshot.engine, "mic stop yields on false immediately")
tr = mic.handle(.stopped)
expect(tr.snapshot.state == .idle && !tr.snapshot.on, "mic stopped idle off")
tr = mic.handle(.listen)
tr = mic.handle(.activationFailed(reason: "session denied"))
expect(tr.snapshot.state == .idle && !tr.snapshot.on, "activation failure off")
expect(tr.alert == "session denied", "activation failure surfaces alert")
tr = mic.handle(.listen)
_ = mic.handle(.activated)
tr = mic.handle(.engineFailed(reason: "engine dead"))
expect(tr.snapshot.state == .idle && !tr.snapshot.on && !tr.snapshot.engine, "engine failure resets off")
expect(tr.alert == "engine dead", "engine failure alerts")
var micRep = MicStateMachine()
let micArmTr = micRep.handle(.listen)
expect(micArmTr.snapshot.startedAt > 0, "mic on sets startedAt")
let micLiveTr = micRep.handle(.activated)
expect(micLiveTr.snapshot.startedAt == micArmTr.snapshot.startedAt, "mic live keeps startedAt")
let micOnMsg = micLiveTr.snapshot.stateMessage
expect((micOnMsg["type"] as? String) == "mic", "mic state message type")
expect((micOnMsg["on"] as? Bool) == true, "mic state message on")
expect((micOnMsg["engine"] as? Bool) == true, "mic state message engine")
expect((micOnMsg["state"] as? String) == "live", "mic state message state")
expect((micOnMsg["started"] as? TimeInterval) == micLiveTr.snapshot.startedAt, "mic state message started when on")
let micStopTr = micRep.handle(.stop)
expect(micStopTr.snapshot.startedAt == 0, "mic off clears startedAt")
let micOffMsg = micStopTr.snapshot.stateMessage
expect((micOffMsg["on"] as? Bool) == false && (micOffMsg["started"] as? TimeInterval) == 0, "mic off message sends started 0")
var micFailRep = MicStateMachine()
_ = micFailRep.handle(.listen)
let micFailTr = micFailRep.handle(.activationFailed(reason: "denied"))
expect(micFailTr.snapshot.startedAt == 0 && (micFailTr.snapshot.stateMessage["started"] as? TimeInterval) == 0, "activation failure sends started 0")
expect(!MicInputFormatValidator.isValid(sampleRate: 0, channels: 0), "mic input format 0/0 rejected")
expect(MicInputFormatValidator.isValid(sampleRate: 44100, channels: 1), "mic input format 44100/1 accepted")
var micRetry = MicStateMachine()
_ = micRetry.handle(.listen)
let micFormatFail = micRetry.handle(.activationFailed(reason: "invalid input format"))
expect(micFormatFail.snapshot.state == .idle && !micFormatFail.snapshot.on, "invalid format failure leaves mic idle")
let micRetryArm = micRetry.handle(.listen)
expect(micRetryArm.snapshot.state == .arming && micRetryArm.snapshot.on, "listen retries after failed activation")
expect(MicSnapshot(state: .live, on: true, engine: true, mode: .onDemand).diagLine == "mic on=1 engine=1 state=live mode=onDemand", "mic diag line")
let idleStop = mic.handle(.stop)
expect(!idleStop.snapshot.on, "stop on idle remains off")

expect(KeepAlivePolicy.shouldPlay(keepAliveEnabled: true, micState: .idle, micEngineRunning: false), "keepalive plays when engine idle")
expect(KeepAlivePolicy.shouldPlay(keepAliveEnabled: true, snapshot: MicSnapshot(state: .idle, on: false, engine: false, mode: .onDemand)), "keepalive plays only when mic idle")
expect(!KeepAlivePolicy.shouldPlay(keepAliveEnabled: true, micState: .idle, micEngineRunning: true), "keepalive silent while mic engine runs")
expect(!KeepAlivePolicy.shouldPlay(keepAliveEnabled: true, micState: .arming, micEngineRunning: false), "keepalive silent while mic arming")
expect(!KeepAlivePolicy.shouldPlay(keepAliveEnabled: true, micState: .live, micEngineRunning: true), "keepalive silent while mic live")
expect(!KeepAlivePolicy.shouldPlay(keepAliveEnabled: true, micState: .live, micEngineRunning: false), "keepalive silent while mic live even if engine flag stale")
expect(!KeepAlivePolicy.shouldPlay(keepAliveEnabled: true, micState: .stopping, micEngineRunning: false), "keepalive silent while mic stopping")
expect(KeepAlivePolicy.micNeedsSession(engine: false, state: .arming), "arming mic needs session")
expect(KeepAlivePolicy.micNeedsSession(engine: false, state: .stopping), "stopping mic needs session")
expect(!KeepAlivePolicy.micNeedsSession(engine: false, state: .idle), "idle mic does not need session")
expect(!KeepAlivePolicy.shouldPlay(keepAliveEnabled: false, micState: .idle, micEngineRunning: false), "keepalive respects setting")
expect(!KeepAlivePolicy.shouldPlay(keepAliveEnabled: true, micEngineRunning: true), "keepalive silent while mic engine runs (legacy gate)")
expect(ScheduleWindow.contains(hour: 9, start: 8, end: 22, enabled: true), "schedule inside window")
expect(!ScheduleWindow.contains(hour: 23, start: 8, end: 22, enabled: true), "schedule outside window")
expect(ScheduleWindow.contains(hour: 23, start: 22, end: 6, enabled: true), "schedule overnight inside")
expect(ScheduleWindow.contains(hour: 23, start: 8, end: 22, enabled: false), "schedule disabled always")

let latch = CompletionLatch()
expect(latch.finish(success: true), "latch first finish")
expect(!latch.finish(success: false), "latch second finish ignored")
expect(latch.completions == 1 && latch.result == true, "latch completes exactly once")

let wav = WAVCore.encodePCM16Mono([0, 1, -1], sampleRate: 16000)
expect(wav.count == 44 + 6, "wav header + pcm")
expect(String(data: wav.subdata(in: 0..<4), encoding: .ascii) == "RIFF", "wav RIFF")
let silence = WAVCore.silence(seconds: 0.1, sampleRate: 8000)
expect(silence.count > 44, "silence wav generated")

// MARK: facade selection and no dual connection
final class FakeTransport: ManagedTransport {
    var isUp = false
    var onReceive: ((Data) -> Void)?
    var onStateChange: ((Bool) -> Void)?
    var connectCount = 0
    var disconnectCount = 0
    var sent: [Data] = []
    func connect() { connectCount += 1 }
    func disconnect() { disconnectCount += 1; isUp = false }
    func send(_ data: Data) { sent.append(data) }
    func emit(_ up: Bool) { isUp = up; onStateChange?(up) }
}
let fakeWs = FakeTransport()
let fakeMqtt = FakeTransport()
let facade = TransportFacade(webSocket: fakeWs, mqtt: fakeMqtt)
var facadeStates: [Bool] = []
facade.onStateChange = { facadeStates.append($0) }
facade.connect()
expect(waitUntil(1) { fakeWs.connectCount == 1 }, "facade connects WebSocket first")
expect(fakeMqtt.connectCount == 0, "MQTT not connected while WebSocket preferred")
fakeWs.emit(true)
expect(waitUntil(1) { facade.active == .webSocket && facade.isUp }, "facade presents WebSocket up")
facade.send(Data("ws".utf8))
expect(fakeWs.sent == [Data("ws".utf8)] && fakeMqtt.sent.isEmpty, "facade sends on active WebSocket")
fakeWs.emit(false)
expect(waitUntil(1) { fakeWs.disconnectCount == 1 && fakeMqtt.connectCount == 1 }, "facade falls back to MQTT after WebSocket failure")
expect(!fakeWs.isUp && !fakeMqtt.isUp, "facade never reports both transports up")
fakeMqtt.emit(true)
expect(waitUntil(1) { facade.active == .mqtt && facade.isUp }, "facade presents MQTT up")
facade.send(Data("mq".utf8))
expect(fakeMqtt.sent == [Data("mq".utf8)], "facade sends on active MQTT")
facade.disconnect()
expect(waitUntil(1) { fakeMqtt.disconnectCount == 1 }, "facade disconnects active transport")
expect(facadeStates.contains(true), "facade emitted up state")

// MARK: live mock relay integration: WebSocket, MQTT, Diag HTTP
let port = Int.random(in: 22000...39000)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["node", "tools/mock-relay.mjs", "--port", String(port)]
proc.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let outPipe = Pipe()
proc.standardOutput = outPipe
proc.standardError = outPipe
do { try proc.run() } catch {
    fputs("FAIL: cannot start mock relay: \(error)\n", stderr)
    exit(1)
}
defer {
    if proc.isRunning { proc.terminate() }
    _ = waitUntil(2) { !proc.isRunning }
}
let base = URL(string: "http://127.0.0.1:\(port)")!
expect(waitUntil(5) {
    if let r = httpGet(base.appendingPathComponent("health")) { return r.0 == 200 }
    return false
}, "mock relay starts")

// Diag HTTP posts over bearer and lands in relay ring buffer only.
let diagClient = DiagHTTPClient(baseURL: base, token: AppConfig.deviceToken)
let diagSem = DispatchSemaphore(value: 0)
var diagOK = false
diagClient.post(line: "diag-test-line") { ok in diagOK = ok; diagSem.signal() }
expect(diagSem.wait(timeout: .now() + 5) == .success && diagOK, "diag client posts HTTP 200")
let diagRead = httpGet(base.appendingPathComponent("diag"))
expect(diagRead != nil && diagRead!.0 == 200, "diag GET available")
if let d = diagRead?.1,
   let any = try? JSONSerialization.jsonObject(with: d),
   let obj = any as? [String: Any],
   let lines = obj["lines"] as? [String] {
    expect(lines.contains(where: { $0.contains("diag-test-line") }), "diag line reaches relay ring buffer")
} else {
    fputs("FAIL: diag GET response shape\n", stderr); exit(1)
}

// WebSocket transport actually connects and exchanges a frame.
let ws = WebSocketTransport(url: URL(string: "ws://127.0.0.1:\(port)/ws")!,
                            bearer: AppConfig.deviceToken,
                            policy: ReconnectPolicy(base: 0.1, cap: 0.3, maxAttempts: 2))
let wsUpSem = DispatchSemaphore(value: 0)
let wsRecvSem = DispatchSemaphore(value: 0)
let wsLock = NSLock()
var wsReceived: Data?
var wsDidSignalUp = false
ws.onStateChange = { up in
    if up {
        wsLock.lock(); let first = !wsDidSignalUp; wsDidSignalUp = true; wsLock.unlock()
        if first { wsUpSem.signal() }
    }
}
ws.onReceive = { data in wsLock.lock(); wsReceived = data; wsLock.unlock(); wsRecvSem.signal() }
ws.connect()
expect(wsUpSem.wait(timeout: .now() + 6) == .success, "WebSocket transport connects")
let wsPayload = Data("ws-roundtrip".utf8)
ws.send(wsPayload)
expect(wsRecvSem.wait(timeout: .now() + 6) == .success, "WebSocket transport receives echo")
wsLock.lock(); let wsEcho = wsReceived; wsLock.unlock()
expect(wsEcho == wsPayload, "WebSocket payload roundtrip")
ws.disconnect()
_ = waitUntil(1) { !ws.isUp }

// MQTT transport connects over WebSocket, subscribes, and exchanges a publish.
let mq = MQTTTransport(url: URL(string: "ws://127.0.0.1:\(port)/mqtt")!,
                       token: AppConfig.deviceToken,
                       policy: ReconnectPolicy(base: 0.1, cap: 0.3, maxAttempts: 2))
let mqUpSem = DispatchSemaphore(value: 0)
let mqRecvSem = DispatchSemaphore(value: 0)
let mqLock = NSLock()
var mqReceived: Data?
var mqDidSignalUp = false
mq.onStateChange = { up in
    if up {
        mqLock.lock(); let first = !mqDidSignalUp; mqDidSignalUp = true; mqLock.unlock()
        if first { mqUpSem.signal() }
    }
}
mq.onReceive = { data in mqLock.lock(); mqReceived = data; mqLock.unlock(); mqRecvSem.signal() }
mq.connect()
expect(mqUpSem.wait(timeout: .now() + 6) == .success, "MQTT transport connects and subscribes")
let mqPayload = Data("mqtt-roundtrip".utf8)
mq.send(mqPayload)
expect(mqRecvSem.wait(timeout: .now() + 6) == .success, "MQTT transport receives downlink")
mqLock.lock(); let mqEcho = mqReceived; mqLock.unlock()
expect(mqEcho == mqPayload, "MQTT payload roundtrip")
mq.disconnect()
_ = waitUntil(1) { !mq.isUp }

// MARK: updater
let updaterDefaultsName = "sync2.updater.tests.\(UUID().uuidString)"
let updaterDefaults = UserDefaults(suiteName: updaterDefaultsName)!
var updaterPrompts: [URL] = []
var updaterFetches = 0
var updaterRemote = "42"
var updaterLogs: [String] = []
let updater = Updater(fetcher: { completion in
    updaterFetches += 1
    completion(.success(updaterRemote))
}, opener: { updaterPrompts.append($0) }, defaults: updaterDefaults,
   lastPromptedKey: "test.lastPromptedBuild", currentBuild: { 41 },
   isActive: { true }, logger: { updaterLogs.append($0) })
updater.checkForUpdate()
expect(updaterPrompts.count == 1, "updater prompts for newer build via fake fetcher")
let expectedInstallURL = "itms-services://?action=download-manifest&url=https%3A%2F%2Fgithub.com%2Fdunno-beep%2Flife360-monitor%2Freleases%2Fdownload%2Flatest%2Fmanifest.plist"
expect(updaterPrompts.first?.absoluteString == expectedInstallURL, "updater install URL is percent-encoded")
updater.checkForUpdate()
expect(updaterPrompts.count == 1 && updaterFetches == 1, "updater runs once per foreground")
updater.resetForeground()
updater.checkForUpdate()
expect(updaterPrompts.count == 1 && updaterFetches == 2, "updater does not prompt twice for same build")
let updaterReloaded = Updater(fetcher: { completion in completion(.success("42")) },
                              opener: { updaterPrompts.append($0) }, defaults: updaterDefaults,
                              lastPromptedKey: "test.lastPromptedBuild", currentBuild: { 41 },
                              isActive: { true }, logger: { updaterLogs.append($0) })
updaterReloaded.checkForUpdate()
expect(updaterPrompts.count == 1, "prompted build persisted in defaults")
updaterRemote = "43"
updater.resetForeground()
updater.checkForUpdate()
expect(updaterPrompts.count == 2, "updater prompts once for next newer build")
var equalPrompts: [URL] = []
let equalUpdater = Updater(fetcher: { completion in completion(.success("41")) },
                           opener: { equalPrompts.append($0) }, defaults: updaterDefaults,
                           lastPromptedKey: "test.equal", currentBuild: { 41 },
                           isActive: { true }, logger: { _ in })
equalUpdater.checkForUpdate()
expect(equalPrompts.isEmpty, "no prompt when remote equals current")
let olderUpdater = Updater(fetcher: { completion in completion(.success("40")) },
                           opener: { equalPrompts.append($0) }, defaults: updaterDefaults,
                           lastPromptedKey: "test.older", currentBuild: { 41 },
                           isActive: { true }, logger: { _ in })
olderUpdater.checkForUpdate()
expect(equalPrompts.isEmpty, "no prompt when remote older than current")
var inactiveFetches = 0
var inactiveActive = false
let inactiveUpdater = Updater(fetcher: { completion in
    inactiveFetches += 1
    completion(.success("99"))
}, opener: { equalPrompts.append($0) }, defaults: updaterDefaults,
   lastPromptedKey: "test.inactive", currentBuild: { 41 },
   isActive: { inactiveActive }, logger: { _ in })
inactiveUpdater.checkForUpdate()
expect(inactiveFetches == 0 && equalPrompts.isEmpty, "inactive app skips update check")
inactiveActive = true
inactiveUpdater.checkForUpdate()
expect(inactiveFetches == 1 && equalPrompts.count == 1, "skipped update check retries next foreground")
var failureLogs: [String] = []
let failureUpdater = Updater(fetcher: { completion in
    completion(.failure(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "offline"])))
}, opener: { equalPrompts.append($0) }, defaults: updaterDefaults,
   lastPromptedKey: "test.fail", currentBuild: { 41 },
   isActive: { true }, logger: { failureLogs.append($0) })
failureUpdater.checkForUpdate()
expect(failureLogs.count == 1 && equalPrompts.count == 1, "updater logs failure and does not prompt")
let parseFailUpdater = Updater(fetcher: { completion in completion(.success("not-a-number")) },
                               opener: { equalPrompts.append($0) }, defaults: updaterDefaults,
                               lastPromptedKey: "test.parse", currentBuild: { 41 },
                               isActive: { true }, logger: { failureLogs.append($0) })
parseFailUpdater.checkForUpdate()
expect(failureLogs.count == 2 && equalPrompts.count == 1, "updater logs parse failure and does not prompt")
updaterDefaults.removePersistentDomain(forName: updaterDefaultsName)

fputs("Swift tests passed: \(checks) checks\n", stderr)
