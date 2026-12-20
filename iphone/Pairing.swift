import SwiftUI
import AVFoundation
import Combine
import Network

final class RelayDiscovery: ObservableObject {
    @Published var status = "not browsing"
    private var browser: NWBrowser?

    func start() {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_sync._tcp", domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            DispatchQueue.main.async {
                self?.status = results.isEmpty ? "searching for synci..." : "discovered \(results.count) relay(s)"
            }
        }
        b.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                if case .failed = state { self?.status = "relay discovery failed" }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
        status = "stopped"
    }
}

final class QRScanner: NSObject, AVCaptureMetadataOutputObjectsDelegate, ObservableObject {
    let session = AVCaptureSession()
    private let q = DispatchQueue(label: "qr.session")
    @Published var status = "starting camera..."
    @Published var pairedSAS = ""
    @Published var pairedHost = ""
    private var configured = false
    private var lastCode = ""

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if ok { self.configureAndRun() } else { self.status = "camera permission denied" }
                }
            }
        default:
            status = "camera permission denied"
        }
    }

    private func configureAndRun() {
        if !configured {
            guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: dev),
                  session.canAddInput(input) else {
                status = "camera unavailable"
                return
            }
            session.beginConfiguration()
            session.addInput(input)
            let out = AVCaptureMetadataOutput()
            if session.canAddOutput(out) {
                session.addOutput(out)
                out.setMetadataObjectsDelegate(self, queue: .main)
                if out.availableMetadataObjectTypes.contains(.qr) {
                    out.metadataObjectTypes = [.qr]
                }
            }
            session.commitConfiguration()
            configured = true
        }
        q.async { if !self.session.isRunning { self.session.startRunning() } }
        status = "point at synci Pair QR"
    }

    func stop() {
        q.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue,
              code != lastCode,
              let data = code.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let host = j["host"] as? String, !host.isEmpty else { return }
        lastCode = code
        let sas = (j["sas"] as? String) ?? "------"
        let lan = (j["lan_host"] as? String) ?? ""
        let fallback = Settings.shared.isOn(.externalBroker)
        pairedHost = host
        pairedSAS = sas
        status = "probing \(host)..."
        Task {
            let ok = await NWTransportProber(host: host, port: 8080).probe()
            await MainActor.run {
                if !ok && !fallback && lan.isEmpty {
                    status = "blocked: relay unreachable; install Tailscale or enable external broker fallback"
                    return
                }
                Config.host = host
                Config.lanHost = lan
                if let tok = j["enrollment_token"] as? String, !tok.isEmpty {
                    UserDefaults(suiteName: Config.appGroup)?.set(tok, forKey: "enrollmentToken")
                }
                Sock.shared.restart()
                Mqtt.shared.restart()
                status = "paired \(host) - compare SAS \(sas) on synci"
            }
        }
    }
}

struct QRPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView.layer.sublayers?.first as? AVCaptureVideoPreviewLayer)?.frame = uiView.bounds
    }
}

struct PairingView: View {
    @StateObject private var scanner = QRScanner()
    @StateObject private var discovery = RelayDiscovery()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                QRPreview(session: scanner.session)
                    .frame(height: 300)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                Text(scanner.status)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                if !scanner.pairedSAS.isEmpty {
                    Text("SAS \(scanner.pairedSAS)")
                        .font(.title2.monospacedDigit())
                }
                Text(discovery.status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("relay host \(Config.host)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding()
            .navigationTitle("Pair relay")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { scanner.stop(); dismiss() }
                }
            }
            .onAppear { scanner.start(); discovery.start() }
            .onDisappear { scanner.stop(); discovery.stop() }
        }
    }
}
