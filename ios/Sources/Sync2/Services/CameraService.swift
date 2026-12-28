import Foundation
import AVFoundation
import UIKit
import CoreImage

final class CameraService: NSObject, AVCapturePhotoCaptureDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    var onPhoto: ((Data, Bool) -> Void)?
    var onAlert: ((String, String, Bool) -> Void)?

    private let q = DispatchQueue(label: "sync2.camera")
    private let videoQ = DispatchQueue(label: "sync2.camera.video")
    private let session = AVCaptureSession()
    private let photoOut = AVCapturePhotoOutput()
    private let videoOut = AVCaptureVideoDataOutput()
    private let ciContext = CIContext()
    private var configured = false
    private var liveEnabled = false
    private var snapping = false
    private var operationId = 0
    private var timeoutWork: DispatchWorkItem?
    private var lastLiveFrame = Date(timeIntervalSince1970: 0)
    private var position: AVCaptureDevice.Position = .back

    private var authStatus: PermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        case .authorized: return .authorized
        @unknown default: return .denied
        }
    }

    func requestIfNeeded() {
        guard PermissionPolicy.shouldRequest(authStatus) else { return }
        AVCaptureDevice.requestAccess(for: .video) { ok in
            if !ok { self.fail("camera permission denied") }
        }
    }

    func apply(enabled: Bool) {
        if enabled { requestIfNeeded() } else { setLive(false) }
    }

    func snap() {
        switch authStatus {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                if ok { self?.snap() } else { self?.fail("camera permission denied") }
            }
        case .denied, .restricted:
            fail("camera permission denied")
        case .authorized, .limited:
            q.async { self.beginSnapLocked() }
        }
    }

    func flip() {
        q.async {
            self.position = self.position == .back ? .front : .back
            guard self.configured else { return }
            self.session.beginConfiguration()
            let ok = self.attachCameraLocked(self.position)
            self.session.commitConfiguration()
            if !ok { self.failLocked("camera unavailable") }
        }
    }

    func setLive(_ on: Bool) {
        if on && authStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                if ok { self?.setLive(true) } else { self?.fail("camera permission denied") }
            }
            return
        }
        q.async {
            self.liveEnabled = on
            if on {
                self.requestIfNeededLocked()
                guard self.configureLocked() else { self.failLocked("camera unavailable"); return }
                self.session.beginConfiguration()
                if !self.session.outputs.contains(where: { $0 === self.videoOut }), self.session.canAddOutput(self.videoOut) {
                    self.session.addOutput(self.videoOut)
                    self.videoOut.alwaysDiscardsLateVideoFrames = true
                    self.videoOut.setSampleBufferDelegate(self, queue: self.videoQ)
                }
                self.session.commitConfiguration()
                if !self.session.isRunning { self.session.startRunning() }
            } else if !self.snapping, self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    private func requestIfNeededLocked() {
        if PermissionPolicy.shouldRequest(authStatus) {
            AVCaptureDevice.requestAccess(for: .video) { _ in }
        }
    }

    private func configureLocked() -> Bool {
        guard authStatus == .authorized else { return false }
        if configured, session.inputs.contains(where: { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.video) == true }) {
            return true
        }
        session.beginConfiguration()
        session.sessionPreset = .medium
        let attached = attachCameraLocked(position)
        if !session.outputs.contains(where: { $0 === photoOut }), session.canAddOutput(photoOut) {
            session.addOutput(photoOut)
        }
        session.commitConfiguration()
        configured = attached
        return attached
    }

    private func attachCameraLocked(_ pos: AVCaptureDevice.Position) -> Bool {
        session.inputs.forEach { session.removeInput($0) }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return false }
        session.addInput(input)
        return true
    }

    private func beginSnapLocked() {
        if snapping { return }
        guard configureLocked() else {
            failLocked("camera unavailable")
            return
        }
        snapping = true
        operationId += 1
        let op = operationId
        timeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.q.async {
                guard self.snapping, self.operationId == op else { return }
                self.snapping = false
                if !self.liveEnabled, self.session.isRunning { self.session.stopRunning() }
                self.failLocked("camera timeout")
            }
        }
        timeoutWork = work
        q.asyncAfter(deadline: .now() + 6, execute: work)
        if !session.isRunning { session.startRunning() }
        // Camera emits HEIC; Image pipeline decodes HEIC and re-encodes JPEG at caps.
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        photoOut.capturePhoto(with: settings, delegate: self)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        q.async {
            guard self.snapping else { return }
            self.snapping = false
            self.timeoutWork?.cancel(); self.timeoutWork = nil
            if let error {
                if !self.liveEnabled, self.session.isRunning { self.session.stopRunning() }
                self.failLocked("camera capture failed: \(error.localizedDescription)")
                return
            }
            guard let data = photo.fileDataRepresentation(), HeicCap.isHEIC(data),
                  let capped = HeicCap.cappedJpeg(from: data), HeicCap.isValidCappedJpeg(capped) else {
                if !self.liveEnabled, self.session.isRunning { self.session.stopRunning() }
                self.failLocked("HEIC decode/re-encode validation failed")
                return
            }
            if !self.liveEnabled, self.session.isRunning { self.session.stopRunning() }
            self.onPhoto?(capped, false)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        q.async {
            guard self.liveEnabled else { return }
            let now = Date()
            guard now.timeIntervalSince(self.lastLiveFrame) >= 1.0 else { return }
            self.lastLiveFrame = now
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                self.failLocked("camera frame unavailable")
                return
            }
            let ci = CIImage(cvPixelBuffer: pb)
            guard let cg = self.ciContext.createCGImage(ci, from: ci.extent),
                  let jpeg = ImageCapping.jpeg(UIImage(cgImage: cg)) else {
                self.failLocked("camera encode failed")
                return
            }
            self.onPhoto?(jpeg, true)
        }
    }

    private func fail(_ reason: String) {
        q.async { self.failLocked(reason) }
    }

    private func failLocked(_ reason: String) {
        Diag.shared.log("camera failed: \(reason)")
        onAlert?("Camera unavailable", reason, false)
    }
}
