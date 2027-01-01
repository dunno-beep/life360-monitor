import SwiftUI
import UIKit

@main
struct Sync2App: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // Must be first: background refresh registration precedes every other init task.
        BGRefreshController.shared.register()
    }

    var body: some Scene {
        WindowGroup {
            CovertRootView()
                .preferredColorScheme(.dark)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BGRefreshController.shared.register()
        return true
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        application.applicationIconBadgeNumber = 0
        Sync2Runtime.shared.start()
        AgentRelayServer.shared.start()
        BGRefreshController.shared.schedule()
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        application.applicationIconBadgeNumber = 0
        Sync2Runtime.shared.foreground()
        AgentRelayServer.shared.restart()
        Updater.shared.checkForUpdate()
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        application.applicationIconBadgeNumber = 0
        Sync2Runtime.shared.foreground()
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        application.applicationIconBadgeNumber = 0
        Updater.shared.resetForeground()
        BGRefreshController.shared.schedule()
    }
}

struct CovertRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var tapTimes: [Date] = []
    @State private var showSettings = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            Color.clear
                .frame(width: 100, height: 100)
                .contentShape(Rectangle())
                .onTapGesture { registerTap() }
            if scenePhase != .active {
                Color.black.ignoresSafeArea()
            }
        }
        .statusBarHidden(true)
        .sheet(isPresented: $showSettings) {
            CovertSettingsView(onClose: { showSettings = false })
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || phase == .inactive {
                UIApplication.shared.applicationIconBadgeNumber = 0
            }
            if phase == .active {
                UIApplication.shared.applicationIconBadgeNumber = 0
                Sync2Runtime.shared.foreground()
            }
        }
    }

    private func registerTap() {
        let now = Date()
        tapTimes = tapTimes.filter { now.timeIntervalSince($0) <= 3.0 }
        tapTimes.append(now)
        if tapTimes.count >= 5 {
            tapTimes.removeAll()
            showSettings = true
        }
    }
}

struct CovertSettingsView: View {
    let onClose: () -> Void
    @State private var refresh = 0
    @State private var pairingQR: UIImage?

    var body: some View {
        let settings = Sync2Runtime.shared.settings
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("sync 2.0").font(.system(size: 14, design: .monospaced))
                Spacer()
                Button("Close") { onClose() }
            }
            .padding(12)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(FeatureKey.allCases, id: \.rawValue) { key in
                        Toggle(key.rawValue, isOn: Binding(
                            get: { _ = refresh; return settings.isOn(key) },
                            set: { settings.set(key, $0); refresh += 1 }
                        ))
                        .font(.system(size: 13, design: .monospaced))
                    }
                    Button("Re-request permissions") {
                        Sync2Runtime.shared.foreground()
                    }
                    .padding(.top, 10)
                    Button("Show pairing QR") {
                        pairingQR = PairingQR.current(relay: AppConfig.tailnetHost)?.image
                    }
                    if let pairingQR {
                        Image(uiImage: pairingQR)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 180, height: 180)
                            .background(Color.white)
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundColor(Color(white: 0.75))
    }
}
