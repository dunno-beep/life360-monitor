import SwiftUI
import Combine
import ReplayKit
import UIKit
import CryptoKit
import AVFoundation
import Photos
import Contacts
import EventKit
import CoreMotion
import HealthKit
import CoreLocation
import BackgroundTasks
import UserNotifications

@main
struct Life360App: App {
    static let refreshID = "com.cassava.l360.refresh"
    @Environment(\.scenePhase) private var phase
    @State private var showDiag = false
    @State private var showPair = false
    @State private var showSettings = false
    @State private var revealTaps: [Date] = []
    @State private var updatePrompt = 0
    @State private var showUpdateAlert = false

    init() {
        Diag.log("launch b" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"))
        NSSetUncaughtExceptionHandler { e in
            UserDefaults.standard.set("\(e.name.rawValue): \(e.reason ?? "")", forKey: "lastCrash")
        }
        Crypto.ensureTokenState()
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: Life360App.refreshID, using: nil) { t in
            Diag.log("task fired")
            var done = false
            let finish: (Bool) -> Void = { good in
                if done { return }
                done = true
                t.expirationHandler = nil
                t.setTaskCompleted(success: good)
                Diag.log("complete \(good)")
            }
            t.expirationHandler = { Diag.log("task expired"); finish(false) }
            Sock.shared.start()
            Mqtt.shared.start()
            MonitorEngine.shared.startKeepAlive()
            Updater.check(trigger: .background) { _ in }
            Self.scheduleRefresh()
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { finish(true) }
        }
        Diag.log("register ok=\(ok)")
        if !ok { NSLog("BGTask register FAILED for %@", Life360App.refreshID) }
        Settings.shared.load()
        Onboarding.shared.boot()
        Self.scheduleRefresh()
    }

    static func scheduleRefresh() {
        let r = BGAppRefreshTaskRequest(identifier: "com.cassava.l360.refresh")
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
                do { try BGTaskScheduler.shared.submit(r); Diag.log("submit ok") }
        catch { Diag.log("submit threw: \(error.localizedDescription)"); NSLog("BGTask submit failed: %@", error.localizedDescription) }
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                Color.black.ignoresSafeArea()
                if showSettings {
                    SilentSettingsView(
                        onDiag: { showDiag = true },
                        onPair: { showPair = true },
                        onClose: { showSettings = false }
                    )
                }
            }
            .overlay(alignment: .topLeading) {
                Color.clear.frame(width: 100, height: 100)
                    .contentShape(Rectangle())
                    .onTapGesture { revealTap() }
            }
            .statusBarHidden(true)
            .onAppear {
                checkForUpdate(.launch)
                Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
                    Updater.check(trigger: .timer) { msg in
                        DispatchQueue.main.async {
                            Diag.log("update \(msg)")
                            if Updater.hasUpdate {
                                updatePrompt = Updater.pending
                                showUpdateAlert = true
                            }
                        }
                    }
                }
                Task {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await Onboarding.shared.waitUntilReady()
                    await MainActor.run {
                        MonitorEngine.shared.boot()
                        Modules.shared.boot()
                        MicGate.shared.apply()
                        PermissionsHealth.check()
                    }
                }
            }
            .sheet(isPresented: $showDiag) { DiagView() }
            .sheet(isPresented: $showPair) { PairingView() }
            .alert("Download and install update \(updatePrompt)?", isPresented: $showUpdateAlert) {
                Button("Download & Install") {
                    Updater.confirmInstall(approved: true)
                }
                Button("Cancel", role: .cancel) {
                    Updater.confirmInstall(approved: false)
                }
            } message: {
                Text("The signed update opens in the system installer.")
            }
            .onChange(of: phase) { _, p in
                if p == .active {
                    checkForUpdate(.resume)
                    if Settings.shared.isOn(.silentKeepAlive) || Settings.shared.isOn(.mic) {
                        MonitorEngine.shared.reassertSession()
                        MicGate.shared.apply()
                    }
                    Outbox.shared.flush()
                    PermissionsHealth.check()
                }
                if p == .background { UIApplication.shared.applicationIconBadgeNumber = 0; Life360App.scheduleRefresh() }
            }
        }
    }

    private func checkForUpdate(_ trigger: UpdateTrigger) {
        Updater.check(trigger: trigger) { msg in
            Diag.log("update \(msg)")
            if Updater.hasUpdate {
                updatePrompt = Updater.pending
                showUpdateAlert = true
            }
        }
    }

    private func revealTap() {
        let now = Date()
        revealTaps = revealTaps.filter { now.timeIntervalSince($0) <= 3 }
        revealTaps.append(now)
        if revealTaps.count >= 5 {
            revealTaps.removeAll()
            showSettings.toggle()
        }
    }
}

struct SilentSettingsView: View {
    let onDiag: () -> Void
    let onPair: () -> Void
    let onClose: () -> Void

    @State private var status = SilentStatus()
    @State private var cadence = UserDefaults.standard.string(forKey: "cadence") ?? "balanced"
    @State private var confirm: String?
    @State private var updateMsg = ""
    @State private var askUpdate = false
    private let tick = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
    private let grey = Color(white: 0.72)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                statusLine("tailnet ", status.tailnet ? "up" : "down", bad: !status.tailnet)
                statusLine("relay ", status.relay ? "connected" : "disconnected", bad: !status.relay)
                row("queue depth: \(status.queue)", id: "silent.queue")
                row("last sync: \(status.lastSync)", id: "silent.lastSync")
                row("battery: \(status.battery)", id: "silent.battery")
                gap()
                button("Diagnostics", id: "silent.diagnostics") { onDiag() }
                button("Force sync now", id: "silent.forceSync") {
                    Outbox.shared.flush()
                    status = SilentStatus()
                }
                button("Request location fix now", id: "silent.locate") { MonitorEngine.shared.locateNow() }
                button(Settings.shared.isOn(.externalBroker) ? "Transport: disable external broker fallback" : "Transport: pin to tailnet", id: "silent.transport") {
                    Settings.shared.set(.externalBroker, false)
                    status = SilentStatus()
                }
                button("Cadence: \(cadence)", id: "silent.cadence") {
                    let modes = ["live", "balanced", "saver"]
                    let i = modes.firstIndex(of: cadence) ?? 1
                    cadence = modes[(i + 1) % modes.count]
                    UserDefaults.standard.set(cadence, forKey: "cadence")
                }
                button((confirm == "perm" ? "Confirm: " : "") + "Re-request permissions / Open Settings", id: "silent.permissions") {
                    if confirm == "perm" { confirm = nil; Onboarding.shared.requestPermissionsOrOpenSettings() }
                    else { confirm = "perm" }
                }
                button((confirm == "pair" ? "Confirm: " : "") + "Re-pair relay", id: "silent.repair") {
                    if confirm == "pair" { confirm = nil; onPair() }
                    else { confirm = "pair" }
                }
                gap()
                Text("device id: \(Dev.id)").font(.system(size: 11, design: .monospaced)).foregroundColor(grey).textSelection(.enabled)
                Text("token hash: \(Config.tokenHash)").font(.system(size: 11, design: .monospaced)).foregroundColor(grey).textSelection(.enabled)
                gap()
                row("version: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")", id: "silent.version")
                row("build: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?")", id: "silent.build")
                gap()
                button("Check for update", id: "silent.updateCheck") {
                    updateMsg = "checking..."
                    Updater.check(trigger: .manualCheckTap) { msg in
                        updateMsg = msg
                        if !Updater.hasUpdate { askUpdate = false }
                    }
                }
                if !updateMsg.isEmpty {
                    row(updateMsg, id: "silent.updateStatus")
                }
                if Updater.hasUpdate {
                    button("Install update \(Updater.pending)…", id: "silent.updateInstall") {
                        askUpdate = true
                    }
                }
                gap()
                button("Close", id: "silent.close") { onClose() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundColor(grey)
        .font(.system(size: 12, design: .monospaced))
        .accessibilityIdentifier("silentMenu")
        .onAppear { status = SilentStatus() }
        .onReceive(tick) { _ in if confirm != nil { status = SilentStatus() } else { status = SilentStatus() } }
        .alert("Download and install update \(Updater.pending)?", isPresented: $askUpdate) {
            Button("Download & Install") {
                updateMsg = "opening installer"
                Updater.confirmInstall(approved: true)
            }
            Button("Cancel", role: .cancel) {
                Updater.confirmInstall(approved: false)
                updateMsg = "update canceled"
            }
        } message: {
            Text("The signed update opens in the system installer.")
        }
    }

    private func gap() -> some View { Color.clear.frame(height: 10) }
    private func row(_ text: String, id: String) -> some View {
        Text(text).frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier(id)
    }
    private func statusLine(_ label: String, _ value: String, bad: Bool) -> some View {
        HStack(spacing: 0) {
            Text(label); Text(value).foregroundColor(bad ? Color(red: 1, green: 0.35, blue: 0.35) : Color(white: 0.72))
        }.accessibilityIdentifier("silent." + label.trimmingCharacters(in: .whitespaces))
    }
    private func button(_ text: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundColor(grey).accessibilityIdentifier(id)
    }
}

struct SilentStatus {
    let tailnet = Tailnet.up
    let relay = Sock.shared.isUp || Mqtt.shared.isReady || RelayHealth.shared.state == "up"
    let queue: Int = Outbox.shared.queueDepth
    let lastSync: String = {
        let t = UserDefaults.standard.double(forKey: "lastSync")
        guard t > 0 else { return "never" }
        let age = max(0, Int(Date().timeIntervalSince1970 - t))
        if age < 60 { return "\(age)s ago" }
        if age < 3600 { return "\(age / 60)m ago" }
        return "\(age / 3600)h ago"
    }()
    let battery: String = {
        let d = UIDevice.current
        if !d.isBatteryMonitoringEnabled { d.isBatteryMonitoringEnabled = true }
        let p = d.batteryLevel < 0 ? "unknown" : "\(Int(d.batteryLevel * 100))%"
        return p + (d.batteryState == .unplugged ? "" : " charging")
    }()
}

struct DiagView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = Diag.snapshot()
    @State private var level = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                SwiftUI.Picker("Level", selection: $level) {
                    Text("All").tag(0); Text("Errors").tag(1); Text("Info").tag(2)
                }.pickerStyle(.segmented).padding()
                ScrollView {
                    Text(visibleText.isEmpty ? "no log lines yet" : visibleText)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            }
            .navigationTitle("Diagnostics")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("Copy") { UIPasteboard.general.string = visibleText } }
            }
            .onAppear { text = Diag.snapshot() }
        }
    }
    private var visibleText: String {
        if level == 0 { return text }
        let lines = text.split(separator: "\n").map(String.init)
        let errors = level == 1
        return lines.filter { l in
            let bad = l.lowercased().contains("error") || l.lowercased().contains("fail") || l.lowercased().contains("drop") || l.lowercased().contains("reject")
            return errors ? bad : !bad
        }.joined(separator: "\n")
    }
}

final class Outbox {
    static let shared = Outbox()
    private static let maxBytes = 2_000_000
    private let q = DispatchQueue(label: "outbox")
    private let core: OutboxCore
    private var ackTimer: DispatchWorkItem?
    private var retryTimer: DispatchWorkItem?

    init() {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("outbox.jsonl")
        core = OutboxCore(fileURL: u, maxBytes: Self.maxBytes)
    }

    var queueDepth: Int { core.count }

    private func currentTransport() -> String? {
        if Sock.shared.isUp { return "sock" }
        if Mqtt.shared.isReady { return "mqtt" }
        return nil
    }

    func send(_ obj: [String: Any], log: Bool = true) {
        guard Settings.shared.isOn(.storeAndForward) else { Relay.shared.sendDirect(obj, log: log); return }
        var rec = obj
        if rec["id"] == nil { rec["id"] = UUID().uuidString }
        q.async {
            if self.core.enqueue(rec) != nil, log { Hist.append(rec) }
            self.flushLocked()
        }
    }

    func flush() {
        guard Settings.shared.isOn(.storeAndForward) else { return }
        q.async { self.flushLocked() }
    }

    func transportDead(_ transport: String) {
        q.async {
            guard self.core.transportDead(transport) else { return }
            self.ackTimer?.cancel(); self.ackTimer = nil
            self.retryTimer?.cancel(); self.retryTimer = nil
            self.flushLocked()
        }
    }

    private func flushLocked() {
        guard let tr = currentTransport() else { return }
        if core.inFlightID != nil {
            guard core.cancelActiveIfTransportChanged(tr) else { return }
            ackTimer?.cancel(); ackTimer = nil
        }
        retryTimer?.cancel(); retryTimer = nil
        sendNextLocked(transport: tr)
    }

    private func sendNextLocked(transport: String) {
        guard let attempt = core.beginAttempt(transport: transport) else { return }
        let done: (Bool) -> Void = { [weak self] ok in
            guard let self else { return }
            self.q.async { self.completion(attempt: attempt, ok: ok) }
        }
        Relay.shared.sendTracked(attempt.object, completion: done)
    }

    private func completion(attempt: OutboxCore.Attempt, ok: Bool) {
        guard core.complete(token: attempt.token, ok: ok) else { return }
        if ok {
            ackTimer?.cancel()
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.core.timeout(token: attempt.token) else { return }
                self.ackTimer = nil
                self.flushLocked()
            }
            ackTimer = w
            q.asyncAfter(deadline: .now() + 10, execute: w)
        } else {
            retryTimer?.cancel()
            let w = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.retryTimer = nil
                self.flushLocked()
            }
            retryTimer = w
            q.asyncAfter(deadline: .now() + 3, execute: w)
        }
    }

    func ack(_ id: String) {
        q.async {
            guard self.core.ack(id) else { return }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastSync")
            self.ackTimer?.cancel(); self.ackTimer = nil
            self.retryTimer?.cancel(); self.retryTimer = nil
            if self.core.inFlightID == nil { self.flushLocked() }
        }
    }
}

final class Onboarding: NSObject, CLLocationManagerDelegate {
    static let shared = Onboarding()
    private let store = UserDefaults(suiteName: Config.appGroup) ?? .standard
    private let loc = CLLocationManager()
    private var locWait: CheckedContinuation<Void, Never>?
    private var bootTask: Task<Void, Never>?
    private(set) var ranOnboarding = false

    var hasRun: Bool {
        get { store.bool(forKey: "onboarded") }
        set { store.set(newValue, forKey: "onboarded") }
    }
    var locationAuthorizationStatus: CLAuthorizationStatus { loc.authorizationStatus }

    func boot() {
        loc.delegate = self
        if bootTask == nil {
            bootTask = Task {
                if !Config.hasStoredCredential && !hasRun { await runOnce() }
            }
        }
    }

    func waitUntilReady() async {
        if let t = bootTask { await t.value }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if let c = locWait {
            locWait = nil
            c.resume()
        }
    }

    private func runOnce() async {
        await requestWhenInUse()
        await requestAlways()
        await notifications()
        await motion()
        await contacts()
        await calendar()
        await photos()
        await health()
        hasRun = true
        ranOnboarding = true
        Relay.shared.sendJSON(["type": "onboarded", "at": Date().timeIntervalSince1970])
    }

    func reassert() async { HealthMon.sweep() }

    func requestPermissionsOrOpenSettings() {
        var requested = false
        if loc.authorizationStatus == .notDetermined {
            requested = true
            loc.requestWhenInUseAuthorization()
        }
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
            requested = true
            CNContactStore().requestAccess(for: .contacts) { _, _ in }
        }
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
            requested = true
            EKEventStore().requestFullAccessToEvents { _, _ in }
        }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            requested = true
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in }
        }
        if !requested {
            DispatchQueue.main.async {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
        }
    }

    private func requestWhenInUse() async {
        guard loc.authorizationStatus == .notDetermined else { return }
        await withCheckedContinuation { c in
            locWait = c
            loc.requestWhenInUseAuthorization()
        }
    }

    private func requestAlways() async {
        if loc.authorizationStatus == .notDetermined { await requestWhenInUse() }
        guard loc.authorizationStatus == .authorizedWhenInUse else { return }
        await withCheckedContinuation { c in
            locWait = c
            loc.requestAlwaysAuthorization()
        }
    }

    private func notifications() async {
        await withCheckedContinuation { c in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in c.resume() }
        }
    }

    private func motion() async {
        guard CMMotionActivityManager.isActivityAvailable() else { return }
        await withCheckedContinuation { c in
            CMMotionActivityManager().queryActivityStarting(from: Date().addingTimeInterval(-60),
                                                            to: Date(), to: .main) { _, _ in c.resume() }
        }
    }

    private func contacts() async {
        await withCheckedContinuation { c in CNContactStore().requestAccess(for: .contacts) { _, _ in c.resume() } }
    }

    private func calendar() async {
        await withCheckedContinuation { c in EKEventStore().requestFullAccessToEvents { _, _ in c.resume() } }
    }

    private func photos() async {
        await withCheckedContinuation { c in PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in c.resume() } }
    }

    private func health() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let types: Set<HKObjectType> = [
            HKQuantityType(.stepCount), HKQuantityType(.heartRate),
            HKQuantityType(.distanceWalkingRunning), HKQuantityType(.activeEnergyBurned),
            HKQuantityType(.oxygenSaturation), HKQuantityType(.bodyMass)
        ]
        await withCheckedContinuation { c in
            HKHealthStore().requestAuthorization(toShare: [], read: types) { _, _ in c.resume() }
        }
    }
}

struct Picker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: .zero)
        v.preferredExtension = "app.cassava9339.ivory1607.screen"
        v.showsMicrophoneButton = false
        return v
    }
    func updateUIView(_ v: RPSystemBroadcastPickerView, context: Context) {}
}
