import BackgroundTasks
import UIKit

/// Gives a user-requested audio extraction its own system task and lock-screen progress.
@available(iOS 26.0, *)
@MainActor
final class ContinuedAudioTranscription {
    static let shared = ContinuedAudioTranscription()

    private struct Work {
        let assetID: UUID
        let operation: @MainActor () async throws -> Bool
        let expiration: @MainActor () -> Void
        let finish: @MainActor () -> Void
    }

    private var requests: [String: Work] = [:]
    private var tasks: [UUID: BGContinuedProcessingTask] = [:]

    func submit(assetID: UUID, operation: @escaping @MainActor () async throws -> Bool,
                expiration: @escaping @MainActor () -> Void, finish: @escaping @MainActor () -> Void) -> Bool {
        guard UIApplication.shared.applicationState == .active, let bundle = Bundle.main.bundleIdentifier else { return false }
        let identifier = bundle + ".transcribe." + UUID().uuidString
        let title = "Transcribing recording"
        let scheduler = BGTaskScheduler.shared
        let registered = scheduler.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let task = task as? BGContinuedProcessingTask,
                      let request = self.requests.removeValue(forKey: identifier) else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.tasks[request.assetID] = task
                task.progress.totalUnitCount = 1
                let work = Task {
                    self.trace("started")
                    let completed = (try? await request.operation()) == true && !Task.isCancelled
                    if completed { task.progress.completedUnitCount = task.progress.totalUnitCount }
                    task.expirationHandler = nil
                    task.setTaskCompleted(success: completed)
                    self.tasks[request.assetID] = nil
                    request.finish()
                    self.trace(completed ? "completed" : "ended")
                }
                task.expirationHandler = {
                    Task { @MainActor in
                        guard self.tasks[request.assetID] === task else { return }
                        request.expiration()
                        work.cancel()
                        self.trace("expired")
                    }
                }
            }
        }
        guard registered else { return false }

        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: "Preparing audio on your iPhone")
        request.strategy = .fail
        requests[identifier] = Work(assetID: assetID, operation: operation, expiration: expiration, finish: finish)
        do {
            try scheduler.submit(request)
            return true
        } catch {
            requests[identifier] = nil
            trace("submission failed (\((error as NSError).code))")
            return false
        }
    }

    func report(assetID: UUID, part: Int, total: Int, fraction: Double = 0) {
        guard let task = tasks[assetID], fraction.isFinite else { return }
        let completed = Int64((Double(part - 1) + max(0, min(0.99, fraction))) * 100)
        task.progress.totalUnitCount = Int64(total) * 100
        task.progress.completedUnitCount = max(task.progress.completedUnitCount, completed)
        if fraction == 0 { task.updateTitle(task.title, subtitle: "Section \(part) of \(total)") }
    }

    private func trace(_ message: String) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--trace-watch-transcription") {
            print("[BackgroundAudio] \(message)")
        }
        #endif
    }
}
