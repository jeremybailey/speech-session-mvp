import Foundation
import WatchConnectivity
import SpeechSessionPersistence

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

@MainActor
final class WatchInbox: NSObject, WCSessionDelegate, ObservableObject {
    static let shared = WatchInbox()
    @Published var review: Session?
    private var scope: UUID?
    private var accountKey: UUID?
    private var configuration = UUID()
    private var model: AppModel?
    private var auth: KindeAuthManager?
    private var running = false
    private var rescan = false
    private nonisolated static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("WatchInbox")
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
        if accountKey != keyForAccount {
            scope = nil
            review = nil
        }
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
            if scope != next { review = nil }
            scope = next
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
                try files.copyItem(at: file.fileURL, to: staging.appendingPathComponent("audio.caf"))
                try JSONEncoder().encode(receipt).write(to: staging.appendingPathComponent("receipt.json"), options: .atomic)
                try files.moveItem(at: staging, to: destination)
            }
            Task { @MainActor in self.drain() }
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
            let files = FileManager.default
            let parent = Self.root.appendingPathComponent(scope.uuidString)
            let items = (try? files.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            for item in items where UUID(uuidString: item.lastPathComponent) != nil {
                guard self.scope == scope, auth.isSignedIn else { return }
                do {
                    let data = try Data(contentsOf: item.appendingPathComponent("receipt.json"))
                    let receipt = try JSONDecoder().decode(WatchReceipt.self, from: data)
                    guard receipt.scope == scope, receipt.id.uuidString == item.lastPathComponent else { continue }
                    let marker = parent.appendingPathComponent(receipt.id.uuidString + ".received")
                    let imported = files.fileExists(atPath: marker.path)
                    if !imported {
                        try await model.store.importWatchRecording(id: receipt.id, date: receipt.date, duration: receipt.duration,
                                                                   audio: item.appendingPathComponent("audio.caf"),
                                                                   accountKey: accountKey, expectedScope: scope)
                        try Data().write(to: marker, options: .atomic)
                    }
                    WCSession.default.transferUserInfo(["scope": scope.uuidString, "received": receipt.id.uuidString])
                    guard self.scope == scope else { return }
                    if let draft = try await model.store.loadAll().first(where: { $0.id == receipt.id && $0.capture?.isDraft == true }),
                       let asset = draft.sourceAssets?.first {
                        if draft.capture?.failedAssets.contains(asset.id) == false {
                            _ = try await CaptureProcessing.shared.read(asset, recordID: draft.id, store: model.store, auth: auth)
                        }
                        guard self.scope == scope else { return }
                        let saved = try await model.store.loadAll().first { $0.id == receipt.id && $0.capture?.isDraft == true }
                        if self.scope == scope { review = saved }
                    }
                    try files.removeItem(at: item)
                } catch { continue }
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

extension Notification.Name {
    static let watchHistoryChanged = Notification.Name("watchHistoryChanged")
}
