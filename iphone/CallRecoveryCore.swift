import Foundation
import CryptoKit

// Pure call-audio reconciliation state. Any active CallKit call suppresses
// automatic audio-session work; at most one recording attempt/session is allowed
// per call, and the pre-call mode is restored only after all calls end and the
// route has settled.
struct CallAudioCore {
    static let callStartReconcileDelay: TimeInterval = 0.5
    static let routeSettleDelay: TimeInterval = 0.75
    static let maxRecordingAttempts = 1

    private(set) var activeCalls: Set<String> = []
    private(set) var recordingCallID: String?
    private(set) var recordingDirection: String = "-"
    private(set) var recordAttempted = false
    private(set) var recordUnavailable = false
    private(set) var previousMode: MicMode?
    private(set) var previousListening = false
    private(set) var previousManualStop = false
    private(set) var restorePending = false

    var hasActiveCall: Bool { !activeCalls.isEmpty }
    var shouldSuppressAudioSession: Bool { hasActiveCall || restorePending }
    var shouldSuppressMicStart: Bool { hasActiveCall || restorePending }
    var isRecordingCall: Bool { recordingCallID != nil }

    mutating func beginCall(id: String, mode: MicMode, listening: Bool, manualStop: Bool) -> Bool {
        guard !activeCalls.contains(id) else { return false }
        if activeCalls.isEmpty {
            previousMode = mode
            previousListening = listening
            previousManualStop = manualStop
            restorePending = false
        }
        activeCalls.insert(id)
        return true
    }

    mutating func endCall(id: String) -> Bool {
        guard activeCalls.remove(id) != nil else { return false }
        return activeCalls.isEmpty
    }

    mutating func planCallRecording(callID: String, direction: String, recordCalls: Bool) -> Bool {
        guard hasActiveCall, activeCalls.contains(callID), recordCalls,
              !recordAttempted, recordingCallID == nil else { return false }
        recordingCallID = callID
        recordingDirection = direction
        recordAttempted = true
        return true
    }

    @discardableResult
    mutating func markRecordingUnavailable() -> Bool {
        guard recordingCallID != nil, !recordUnavailable else { return false }
        recordUnavailable = true
        return true
    }

    mutating func markRecordingAvailable() {
        guard recordingCallID != nil else { return }
        recordUnavailable = false
    }

    mutating func planRestore() -> Bool {
        guard !hasActiveCall, previousMode != nil || recordingCallID != nil else { return false }
        restorePending = true
        return true
    }

    mutating func consumeRestore() -> (mode: MicMode?, listening: Bool, manualStop: Bool)? {
        guard restorePending, !hasActiveCall else { return nil }
        restorePending = false
        let out = (previousMode, previousListening, previousManualStop)
        previousMode = nil
        previousListening = false
        previousManualStop = false
        recordingCallID = nil
        recordingDirection = "-"
        recordAttempted = false
        recordUnavailable = false
        return out
    }
}

// Pure clip recovery validation/identity helpers. Recovery dedupes by SHA-256 of
// the decrypted WAV bytes, not by filename, and reports concrete refusal reasons.
enum ClipRecoveryReason: String {
    case empty
    case tooShort = "too short"
    case corrupt = "corrupt"
    case alreadyTrimmed = "already trimmed"
}

enum ClipRecoveryValidation: Equatable {
    case valid(seconds: Double, hash: String)
    case unrecoverable(reason: String)
}

enum ClipRecoveryCore {
    static let defaultMinSeconds: Double = 1.5

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func validate(_ data: Data, minSeconds: Double = defaultMinSeconds) -> ClipRecoveryValidation {
        if data.isEmpty { return .unrecoverable(reason: ClipRecoveryReason.empty.rawValue) }
        if data.count <= 44 { return .unrecoverable(reason: ClipRecoveryReason.tooShort.rawValue) }
        guard MediaValidation.isWAV(data) else {
            return .unrecoverable(reason: ClipRecoveryReason.corrupt.rawValue)
        }
        let seconds = Double(data.count - 44) / 32_000.0
        if seconds < minSeconds {
            return .unrecoverable(reason: ClipRecoveryReason.tooShort.rawValue)
        }
        return .valid(seconds: seconds, hash: hash(data))
    }

    static func capturedAt(name: String, modified: Date?) -> Double {
        let parts = name.split(separator: "-")
        for part in parts {
            if let value = Double(part), value >= 1_000_000_000, value < 10_000_000_000 {
                return value
            }
        }
        return (modified ?? Date()).timeIntervalSince1970
    }

    static func direction(name: String) -> String {
        if name.contains("-call-incoming-") { return "incoming" }
        if name.contains("-call-outgoing-") { return "outgoing" }
        return ""
    }

    static func callID(name: String) -> String {
        guard let r = name.range(of: "-call-") else { return "" }
        let rest = name[r.upperBound...]
        let parts = rest.split(separator: "-")
        guard let first = parts.first else { return "" }
        let value = String(first)
        return value.count >= 6 && value != "incoming" && value != "outgoing" ? value : ""
    }
}
