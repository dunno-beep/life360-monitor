import Foundation
import BackgroundTasks

final class BGRefreshController {
    static let shared = BGRefreshController()
    private var registered = false
    private var scheduled = false

    func register() {
        guard !registered else { return }
        registered = true
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: AppConfig.refreshTaskId, using: nil) { [weak self] task in
            self?.run(task as? BGAppRefreshTask)
        }
        Diag.shared.log("bg register ok=\(ok)")
    }

    func schedule() {
        let req = BGAppRefreshTaskRequest(identifier: AppConfig.refreshTaskId)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(req)
            scheduled = true
            Diag.shared.log("bg submit ok")
        } catch {
            Diag.shared.log("bg submit failed: \(error.localizedDescription)")
        }
    }

    private func run(_ task: BGAppRefreshTask?) {
        guard let task else { return }
        schedule()
        let latch = CompletionLatch()
        task.expirationHandler = {
            if latch.finish(success: false) {
                task.setTaskCompleted(success: false)
                Diag.shared.log("bg expired")
            }
        }
        Sync2Runtime.shared.refreshWork()
        let finish: () -> Void = {
            if latch.finish(success: true) {
                task.setTaskCompleted(success: true)
                Diag.shared.log("bg complete")
            }
        }
        if BGRefreshPolicy.workWindow <= 0 {
            finish()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + BGRefreshPolicy.workWindow, execute: finish)
        }
    }
}
