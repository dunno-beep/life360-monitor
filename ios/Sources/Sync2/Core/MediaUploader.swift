import Foundation

final class MediaUploader {
    var onAlert: ((String, String, Bool) -> Void)?
    private let wire: WireSession
    private let crypto: WireCrypto
    private let blobStore: CryptoStateStore
    private let store: MediaManifestStore
    private let retry = MediaRetryPolicy()
    private let queue = DispatchQueue(label: "sync2.media.uploader")
    private let ackTimeout: TimeInterval

    private struct Job {
        var manifest: MediaManifest
        let sealed: Data
        let chunks: [MediaChunkInfo]
        let source: URL
        var waitingSync = false
        var activeSeq: Int?
        var attempts = 0
        var syncAttempts = 0
        var failed = false
        var timeout: DispatchWorkItem?
        var retryWork: DispatchWorkItem?
    }

    private var jobs: [String: Job] = [:]
    private var order: [String] = []
    private var activeId: String?

    init(wire: WireSession, crypto: WireCrypto, blobStore: CryptoStateStore,
         directory: URL, ackTimeout: TimeInterval = 10) {
        self.wire = wire
        self.crypto = crypto
        self.blobStore = blobStore
        self.store = MediaManifestStore(dir: directory)
        self.ackTimeout = ackTimeout
        wire.onMediaAck = { [weak self] obj in self?.handleAck(obj) }
    }

    @discardableResult
    func enqueue(kind: String, name: String, data: Data, seconds: Double = 0) -> String? {
        guard !data.isEmpty else { return nil }
        let blobId = "m-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let sourceURL = store.sourceURL(blobId)
        do {
            try FileManager.default.createDirectory(at: store.dir, withIntermediateDirectories: true)
            try data.write(to: sourceURL, options: .atomic)
        } catch {
            onAlert?("Media upload failed", "source persist failed", false)
            return nil
        }
        let sealed: Data
        do {
            sealed = try crypto.sealBlob(data, store: blobStore)
            guard sealed.count == data.count + 28 else {
                try? FileManager.default.removeItem(at: sourceURL)
                onAlert?("Media upload failed", "sealed size mismatch", false)
                return nil
            }
        } catch {
            try? FileManager.default.removeItem(at: sourceURL)
            onAlert?("Media upload failed", "seal failed", false)
            return nil
        }
        do {
            let result = try MediaChunkCore.chunks(sealed: sealed, blobId: blobId, kind: kind,
                                                   name: name, seconds: seconds)
            let manifest = MediaManifest(blobId: blobId, kind: kind, name: name, seconds: seconds,
                                         sha256: result.sha256, total: result.total,
                                         bytes: result.bytes, acked: [], sourceFile: sourceURL.path)
            try store.saveSealed(sealed, blobId: blobId)
            try store.save(manifest)
            let job = Job(manifest: manifest, sealed: sealed, chunks: result.chunks, source: sourceURL)
            queue.async {
                self.jobs[blobId] = job
                self.order.append(blobId)
                self.startNextLocked()
            }
            return blobId
        } catch {
            try? FileManager.default.removeItem(at: sourceURL)
            onAlert?("Media upload failed", "manifest failed", false)
            return nil
        }
    }

    func resume() {
        queue.async { self.resumeLocked() }
    }

    private func resumeLocked() {
        loadPendingLocked()
        for id in order {
            guard var job = jobs[id] else { continue }
            job.timeout?.cancel(); job.timeout = nil
            job.retryWork?.cancel(); job.retryWork = nil
            job.waitingSync = false
            job.activeSeq = nil
            job.attempts = 0
            job.syncAttempts = 0
            job.failed = false
            jobs[id] = job
        }
        if let id = activeId, jobs[id] != nil {
            startSyncLocked(id)
        } else {
            activeId = nil
            startNextLocked()
        }
    }

    private func loadPendingLocked() {
        for m in store.load() where jobs[m.blobId] == nil {
            guard let sealed = store.loadSealed(blobId: m.blobId),
                  let result = try? MediaChunkCore.chunks(sealed: sealed, blobId: m.blobId,
                                                          kind: m.kind, name: m.name, seconds: m.seconds) else { continue }
            let source = URL(fileURLWithPath: m.sourceFile ?? store.sourceURL(m.blobId).path)
            jobs[m.blobId] = Job(manifest: m, sealed: sealed, chunks: result.chunks, source: source)
            order.append(m.blobId)
        }
    }

    private func startNextLocked() {
        guard activeId == nil else { return }
        guard let id = order.first(where: { jobs[$0]?.failed == false }) else { return }
        activeId = id
        startSyncLocked(id)
    }

    private func startSyncLocked(_ id: String) {
        guard var job = jobs[id], !job.failed else { return }
        cancelTimersLocked(&job)
        job.waitingSync = true
        job.activeSeq = nil
        job.syncAttempts += 1
        jobs[id] = job
        guard let obj = try? MediaChunkCore.syncObject(blobId: id, kind: job.manifest.kind,
                                                       name: job.manifest.name, seconds: job.manifest.seconds,
                                                       sealed: job.sealed) else {
            failActiveLocked(id, "sync encode failed")
            return
        }
        if wire.sendPlainJSON(obj) {
            scheduleTimeoutLocked(id, isSync: true)
        } else {
            retrySyncLocked(id)
        }
    }

    private func sendChunkLocked(_ id: String, seq: Int) {
        guard var job = jobs[id], !job.failed else { return }
        cancelTimersLocked(&job)
        guard seq >= 0, seq < job.chunks.count else { failActiveLocked(id, "bad chunk index"); return }
        job.waitingSync = false
        job.activeSeq = seq
        job.attempts += 1
        jobs[id] = job
        if wire.sendPlainJSON(job.chunks[seq].jsonObject()) {
            scheduleTimeoutLocked(id, isSync: false)
        } else {
            retryChunkLocked(id, seq: seq)
        }
    }

    private func scheduleTimeoutLocked(_ id: String, isSync: Bool) {
        guard var job = jobs[id] else { return }
        job.timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                if isSync { self.retrySyncLocked(id) }
                else if let seq = self.jobs[id]?.activeSeq { self.retryChunkLocked(id, seq: seq) }
            }
        }
        job.timeout = work
        jobs[id] = job
        queue.asyncAfter(deadline: .now() + ackTimeout, execute: work)
    }

    private func retrySyncLocked(_ id: String) {
        guard var job = jobs[id], !job.failed else { return }
        cancelTimersLocked(&job)
        jobs[id] = job
        guard let delay = retry.delay(afterFailure: job.syncAttempts) else {
            failActiveLocked(id, "sync retries exhausted")
            return
        }
        scheduleRetryLocked(id, seq: nil, delay: delay)
    }

    private func retryChunkLocked(_ id: String, seq: Int) {
        guard var job = jobs[id], !job.failed else { return }
        cancelTimersLocked(&job)
        jobs[id] = job
        guard let delay = retry.delay(afterFailure: job.attempts) else {
            failActiveLocked(id, "chunk retries exhausted")
            return
        }
        scheduleRetryLocked(id, seq: seq, delay: delay)
    }

    private func scheduleRetryLocked(_ id: String, seq: Int?, delay: TimeInterval) {
        guard var job = jobs[id] else { return }
        job.retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard self.jobs[id]?.failed == false else { return }
                if let seq { self.sendChunkLocked(id, seq: seq) }
                else { self.startSyncLocked(id) }
            }
        }
        job.retryWork = work
        jobs[id] = job
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelTimersLocked(_ job: inout Job) {
        job.timeout?.cancel(); job.timeout = nil
        job.retryWork?.cancel(); job.retryWork = nil
    }

    private func handleAck(_ obj: [String: Any]) {
        queue.async {
            guard let id = obj["blobId"] as? String, let job = self.jobs[id], !job.failed else { return }
            if Self.bool(obj["sync"]) == true {
                self.handleSyncAckLocked(id, job: job, obj: obj)
            } else {
                self.handleChunkAckLocked(id, job: job, obj: obj)
            }
        }
    }

    private func handleSyncAckLocked(_ id: String, job input: Job, obj: [String: Any]) {
        _ = input
        guard var job = jobs[id] else { return }
        cancelTimersLocked(&job)
        job.waitingSync = false
        guard Self.bool(obj["ok"]) == true else {
            jobs[id] = job
            retrySyncLocked(id)
            return
        }
        let have = Self.intSet(obj["have"])
        job.manifest.acked = job.manifest.acked.filter { have.contains($0) }
        try? store.save(job.manifest)
        if Self.bool(obj["complete"]) == true {
            jobs[id] = job
            finalizeLocked(id)
            return
        }
        let missing = (0..<job.manifest.total).filter { !job.manifest.acked.contains($0) }
        job.attempts = 0
        job.activeSeq = missing.first
        jobs[id] = job
        if let seq = missing.first {
            sendChunkLocked(id, seq: seq)
        } else {
            sendChunkLocked(id, seq: max(0, job.manifest.total - 1))
        }
    }

    private func handleChunkAckLocked(_ id: String, job input: Job, obj: [String: Any]) {
        _ = input
        guard var job = jobs[id], let seq = Self.int(obj["seq"]), job.activeSeq == seq else { return }
        cancelTimersLocked(&job)
        if Self.bool(obj["ok"]) == true {
            job.attempts = 0
            if !job.manifest.acked.contains(seq) {
                job.manifest.acked.append(seq)
                job.manifest.acked.sort()
            }
            try? store.save(job.manifest)
            jobs[id] = job
            if Self.bool(obj["complete"]) == true {
                finalizeLocked(id)
                return
            }
            if let next = (0..<job.manifest.total).first(where: { !job.manifest.acked.contains($0) }) {
                sendChunkLocked(id, seq: next)
            } else {
                startSyncLocked(id)
            }
        } else {
            jobs[id] = job
            retryChunkLocked(id, seq: seq)
        }
    }

    private func finalizeLocked(_ id: String) {
        guard let job = jobs[id] else { return }
        var j = job
        cancelTimersLocked(&j)
        store.delete(blobId: id, sourceFile: job.manifest.sourceFile)
        Diag.shared.log("media complete blob=\(id) kind=\(job.manifest.kind) bytes=\(job.manifest.bytes)")
        jobs.removeValue(forKey: id)
        order.removeAll { $0 == id }
        if activeId == id { activeId = nil }
        startNextLocked()
    }

    private func failActiveLocked(_ id: String, _ reason: String) {
        guard var job = jobs[id] else { return }
        var j = job
        cancelTimersLocked(&j)
        job = j
        job.failed = true
        job.waitingSync = false
        job.activeSeq = nil
        jobs[id] = job
        if activeId == id { activeId = nil }
        // Permanent failure after retries exhausted: release manifest/sealed/source
        // rather than leaking them. App kill/transport loss keeps them for resume.
        store.delete(blobId: id, sourceFile: job.manifest.sourceFile)
        jobs.removeValue(forKey: id)
        order.removeAll { $0 == id }
        Diag.shared.log("media failed blob=\(id) reason=\(reason); manifest/source released after retries")
        onAlert?("Media upload failed", reason, false)
        startNextLocked()
    }

    private static func int(_ any: Any?) -> Int? {
        if let n = any as? NSNumber { return n.intValue }
        if let i = any as? Int { return i }
        return nil
    }

    private static func bool(_ any: Any?) -> Bool? {
        if let b = any as? Bool { return b }
        if let n = any as? NSNumber { return n.boolValue }
        return nil
    }

    private static func intSet(_ any: Any?) -> Set<Int> {
        guard let arr = any as? [Any] else { return [] }
        return Set(arr.compactMap { int($0) })
    }
}
