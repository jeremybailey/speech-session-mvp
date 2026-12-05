import BackgroundTasks
import Foundation
import WatchConnectivity
import UIKit
import SpeechSessionPersistence
import SpeechSessionTranscription

private struct WatchReceipt: Codable {
    let scope: UUID
    let id: UUID
    let date: Date
    let duration: Double

    init?(_ metadata: [String: Any]?) {
        guard let scope = (metadata?["scope"] as? String).flatMap(UUID.init(uuidString:)),
              let id = (metadata?["id"] as? String).flatMap(UUID.init(uuidString:)),
              let time = metadata?["date"] as? Double, time.isFinite,
              let duration = metadata?["duration"] as? Double, duration.isFinite, duration > 0 else { return nil }
        self.scope = scope
        self.id = id
        self.date = Date(timeIntervalSince1970: time)
        self.duration = duration
    }
}

private struct WatchBackgroundScope: Codable, Equatable {
    let accountKey: UUID
    let scope: UUID
}

@MainActor
final class WatchInbox: NSObject, WCSessionDelegate {
    static let shared = WatchInbox()
    private var scope: UUID?
    private var accountKey: UUID?
    private var configuration = UUID()
    private var model: AppModel?
    private var auth: KindeAuthManager?
    private var backgroundStore: SessionStore?
    private var backgroundAuth: KindeAuthManager?
    private var backgroundWork: Task<Void, Never>?
    private let backgroundScopeKey = "watch.backgroundScope"
    private var importing: [UUID: Task<Bool, Error>] = [:]
    private var running = false
    private var rescan = false
    private var processingDrafts = false
    private var rescanRecordings = false
    private var resumeInterrupted = false

    func resumeInterruptedOnActivation() {
        resumeInterrupted = true
    }
    private nonisolated static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("WatchInbox")
    }

    private var backgroundIdentifier: String { (Bundle.main.bundleIdentifier ?? "com.CollectiveCare.pilot") + ".watch-transcription" }

    func prepareForBackground(store: SessionStore, auth: KindeAuthManager) {
        backgroundStore = store
        backgroundAuth = auth
    }

    private var backgroundScope: WatchBackgroundScope? {
        guard let data = UserDefaults.standard.data(forKey: backgroundScopeKey) else { return nil }
        return try? JSONDecoder().decode(WatchBackgroundScope.self, from: data)
    }

    func revokeBackgroundScope() {
        configuration = UUID()
        accountKey = nil
        scope = nil
        UserDefaults.standard.removeObject(forKey: backgroundScopeKey)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: backgroundIdentifier)
        backgroundWork?.cancel()
    }

    func registerBackgroundProcessing() {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundIdentifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let task = task as? BGProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                let work = Task {
                    self.traceBackground("started")
                    let finished = (try? await self.transcribeQueuedRecordings()) != nil && !Task.isCancelled
                    task.expirationHandler = nil
                    task.setTaskCompleted(success: finished)
                    self.backgroundWork = nil
                    self.traceBackground(finished ? "completed" : "ended")
                }
                self.backgroundWork = work
                task.expirationHandler = {
                    work.cancel()
                    Task { @MainActor in self.scheduleBackgroundProcessing() }
                }
            }
        }
        traceBackground(registered ? "registered" : "registration failed")
    }

    func scheduleUnfinishedRecordings() {
        guard CaptureProcessing.transcriptionBackend == .onDeviceWhisperKit,
              let store = backgroundStore, let grant = backgroundScope else { return }
        Task {
            guard let pending = try? await pendingRecordings(scope: grant.scope, store: store), !pending.isEmpty,
                  backgroundScope == grant, UIApplication.shared.applicationState == .background else { return }
            scheduleBackgroundProcessing()
        }
    }

    func scheduleBackgroundProcessing() {
        guard backgroundScope != nil, CaptureProcessing.transcriptionBackend == .onDeviceWhisperKit else { return }
        let request = BGProcessingTaskRequest(identifier: backgroundIdentifier)
        do {
            try BGTaskScheduler.shared.submit(request)
            traceBackground("scheduled")
        } catch { traceBackground("submission failed (\((error as NSError).code))") }
    }

    private func traceBackground(_ message: String) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--trace-watch-transcription") { print("[WatchQueue] \(message)") }
        #endif
    }

    func configure(owner: String?, model: AppModel, auth: KindeAuthManager) {
        guard WCSession.isSupported() else { return }
        self.model = model
        self.auth = auth
        var keyForAccount: UUID?
        if let owner {
            let key = "watch.scope." + owner
            keyForAccount = UserDefaults.standard.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
            UserDefaults.standard.set(keyForAccount?.uuidString, forKey: key)
        }
        if let keyForAccount, let backgroundScope, backgroundScope.accountKey != keyForAccount {
            revokeBackgroundScope()
        }
        if accountKey != keyForAccount { scope = nil }
        accountKey = keyForAccount
        let generation = UUID()
        configuration = generation
        let connection = WCSession.default
        connection.delegate = self
        if connection.activationState == .notActivated { connection.activate() }
        Task {
            var next: UUID?
            if let keyForAccount { next = try? await model.store.watchCaptureScope(accountKey: keyForAccount) }
            guard configuration == generation else { return }
            scope = next
            if let keyForAccount, let next, let owner, auth.isSignedIn, auth.accountID == owner {
                let grant = WatchBackgroundScope(accountKey: keyForAccount, scope: next)
                if backgroundScope != grant, let data = try? JSONEncoder().encode(grant) {
                    UserDefaults.standard.set(data, forKey: backgroundScopeKey)
                }
            }
            updateConnection()
        }
    }

    private func updateConnection() {
        let connection = WCSession.default
        guard connection.activationState == .activated else { return }
        if connection.isWatchAppInstalled {
            try? connection.updateApplicationContext(["scope": scope?.uuidString ?? ""])
        }
        drain()
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let receipt = WatchReceipt(file.metadata) else { return }
        let files = FileManager.default
        var parent = Self.root.appendingPathComponent(receipt.scope.uuidString)
        let destination = parent.appendingPathComponent(receipt.id.uuidString)
        let staging = parent.appendingPathComponent("." + UUID().uuidString)
        do {
            try files.createDirectory(at: parent, withIntermediateDirectories: true,
                                      attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try parent.setResourceValues(values)
            if !files.fileExists(atPath: destination.path) {
                try files.createDirectory(at: staging, withIntermediateDirectories: false)
                defer { try? files.removeItem(at: staging) }
                let audio = staging.appendingPathComponent("audio.caf")
                try files.copyItem(at: file.fileURL, to: audio)
                try files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: audio.path)
                try JSONEncoder().encode(receipt).write(to: staging.appendingPathComponent("receipt.json"),
                                                       options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                try files.moveItem(at: staging, to: destination)
            }
            Task { @MainActor in
                self.scheduleBackgroundProcessing()
                self.drain()
            }
        } catch {
            // The Watch retains the original until an imported draft has been acknowledged.
        }
    }

    private func drain() {
        if running { rescan = true; return }
        guard let scope, let accountKey, let model, let auth else { return }
        running = true
        Task {
            defer {
                running = false
                if rescan { rescan = false; drain() }
            }
            guard let owner = AppShellView.cachedWatchOwner(auth: auth) else { return }
            let imported = try? await importPending(scope: scope, accountKey: accountKey, store: model.store) {
                self.scope == scope && auth.isSignedIn && auth.accountID == owner
            }
            if imported == true {
                scheduleBackgroundProcessing()
                await model.home.loadSessions()
            }
            resumeRecordings(scope: scope, model: model, auth: auth)
        }
    }

    private func importPending(scope: UUID, accountKey: UUID, store: SessionStore,
                               authorize: @escaping @MainActor () -> Bool) async throws -> Bool {
        if let task = importing[scope] { return try await task.value }
        let task = Task {
            let files = FileManager.default
            let parent = Self.root.appendingPathComponent(scope.uuidString)
            let items = (try? files.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            var changed = false
            for item in items where UUID(uuidString: item.lastPathComponent) != nil {
                try Task.checkCancellation()
                guard authorize() else { break }
                do {
                    let data = try Data(contentsOf: item.appendingPathComponent("receipt.json"))
                    let receipt = try JSONDecoder().decode(WatchReceipt.self, from: data)
                    guard receipt.scope == scope, receipt.id.uuidString == item.lastPathComponent else { continue }
                    let marker = parent.appendingPathComponent(receipt.id.uuidString + ".received")
                    if !files.fileExists(atPath: marker.path) {
                        try await store.importWatchRecording(id: receipt.id, date: receipt.date, duration: receipt.duration,
                                                             audio: item.appendingPathComponent("audio.caf"),
                                                             accountKey: accountKey, expectedScope: scope)
                        try Data().write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        changed = true
                    }
                    if WCSession.default.activationState == .activated {
                        WCSession.default.transferUserInfo(["scope": scope.uuidString, "received": receipt.id.uuidString])
                        try files.removeItem(at: item)
                    }
                } catch { continue }
            }
            return changed
        }
        importing[scope] = task
        defer { importing[scope] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func pendingRecordings(scope: UUID, store: SessionStore) async throws -> [(UUID, SessionSourceAsset)] {
        let parent = Self.root.appendingPathComponent(scope.uuidString)
        return try await store.loadAll().compactMap { record in
            guard let capture = record.capture,
                  let asset = record.sourceAssets?.first(where: { $0.isWatchRecording(recordID: record.id) }),
                  capture.textByAsset[asset.id] == nil,
                  FileManager.default.fileExists(atPath: parent.appendingPathComponent(record.id.uuidString + ".received").path) else { return nil }
            let checkpoint = CaptureProcessing.watchCheckpointURL(for: asset, recordID: record.id, store: store)
            // Recover long captures that failed under the old whole-file path once.
            guard !capture.failedAssets.contains(asset.id) ||
                    (capture.duration >= 120 && !FileManager.default.fileExists(atPath: checkpoint.path)) else { return nil }
            return (record.id, asset)
        }
    }

    private func transcribeQueuedRecordings() async throws {
        // The sign-in keychain is inaccessible during a cold launch while locked. The
        // previously authorized opaque scope lets only this Watch's local audio resume.
        guard let store = backgroundStore, let auth = backgroundAuth, let grant = backgroundScope else { return }
        let (key, scope) = (grant.accountKey, grant.scope)
        guard try await store.watchCaptureScope(accountKey: key) == scope else { return }
        _ = try await importPending(scope: scope, accountKey: key, store: store) { self.backgroundScope == grant }
        guard CaptureProcessing.transcriptionBackend == .onDeviceWhisperKit,
              await WhisperKitTranscriptionService.isModelCached(CaptureProcessing.whisperModel) else { return }
        for (id, asset) in try await pendingRecordings(scope: scope, store: store) {
            try Task.checkCancellation()
            guard backgroundScope == grant, try await store.watchCaptureScope(accountKey: key) == scope,
                  CaptureProcessing.transcriptionBackend == .onDeviceWhisperKit else { return }
            do {
                _ = try await CaptureProcessing.shared.read(asset, recordID: id, store: store, auth: auth, scheduled: true)
            } catch is CancellationError {
                try Task.checkCancellation()
                // A user-started task may expire while this pass is joining its decoder.
                scheduleBackgroundProcessing()
            }
        }
        await model?.home.loadSessions()
    }

    private func resumeRecordings(scope: UUID, model: AppModel, auth: KindeAuthManager) {
        guard self.scope == scope, auth.isSignedIn, UIApplication.shared.applicationState == .active else { return }
        if processingDrafts { rescanRecordings = true; return }
        processingDrafts = true
        let includePaused = resumeInterrupted
        resumeInterrupted = false
        Task {
            defer {
                processingDrafts = false
                if rescanRecordings { rescanRecordings = false; drain() }
            }
            let pending = (try? await pendingRecordings(scope: scope, store: model.store)) ?? []
            if !pending.isEmpty { scheduleBackgroundProcessing() }
            let processing = CaptureProcessing.shared
            for (id, asset) in pending {
                guard self.scope == scope, auth.isSignedIn, UIApplication.shared.applicationState == .active else { return }
                if processing.pausedAudio.contains(asset.id), !includePaused { continue }
                do {
                    _ = try await processing.read(asset, recordID: id, store: model.store, auth: auth)
                } catch is CancellationError {
                    // The prior window can expire just as the user reopens the app.
                    if includePaused, self.scope == scope, auth.isSignedIn, UIApplication.shared.applicationState == .active {
                        _ = try? await processing.read(asset, recordID: id, store: model.store, auth: auth)
                    }
                } catch { continue }
                await model.home.loadSessions()
            }
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.updateConnection() }
    }
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.updateConnection() }
    }
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}

extension SessionSourceAsset {
    func isWatchRecording(recordID: UUID) -> Bool {
        kind == .audio && id == recordID && relativePath == "watch.caf"
    }
}

extension Notification.Name {
    static let watchHistoryChanged = Notification.Name("watchHistoryChanged")
}
