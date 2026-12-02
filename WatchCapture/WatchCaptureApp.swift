import AVFoundation
import SwiftUI
import WatchConnectivity
import WatchKit

@main
struct WatchCaptureApp: App {
    @StateObject private var capture = WatchRecorder()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ScrollView {
                VStack(spacing: 8) {
                    if let start = capture.started {
                        Label("Recording", systemImage: "record.circle.fill").foregroundStyle(.red)
                        Text(start, style: .timer).monospacedDigit()
                        Button("Stop", role: .destructive) { capture.stop() }
                            .buttonStyle(.borderedProminent)
                    } else if capture.scope == nil {
                        Text("Set up on iPhone").font(.headline)
                        Text("Open Collective Care on your paired iPhone and sign in.").font(.footnote)
                    } else if !capture.permission {
                        Text("Microphone access").font(.headline)
                        Button("Enable microphone") { capture.requestPermission() }
                    } else {
                        Button { capture.start() } label: { Label("Record", systemImage: "mic.fill") }
                            .buttonStyle(.borderedProminent)
                    }
                    if let notice = capture.notice { Text(notice).font(.footnote) }
                    if capture.pending > 0 {
                        Text("Saved on Watch · Waiting to sync").font(.footnote)
                        Button("Retry sync") { capture.sync() }
                    }
                }.padding(.horizontal, 4)
            }
            .onOpenURL { url in
                if url.absoluteString == "collectivecare-watch://record" { capture.openRecorder() }
            }
            .onChange(of: phase) { _, value in
                if value == .active { capture.refresh() }
            }
        }
    }
}

@MainActor
final class WatchRecorder: NSObject, ObservableObject, WCSessionDelegate, AVAudioRecorderDelegate {
    @Published private(set) var scope: UUID?
    @Published private(set) var started: Date?
    @Published private(set) var pending = 0
    @Published private(set) var permission = false
    @Published private(set) var notice: String?
    private let connection = WCSession.default
    private var recorder: AVAudioRecorder?
    private var awaitingActivation = false
    private let files = FileManager.default
    private var root: URL { files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Recordings") }

    override init() {
        super.init()
        permission = AVAudioApplication.shared.recordPermission == .granted
        connection.delegate = self
        connection.activate()
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
    }

    @objc private func interrupted(_ note: Notification) {
        guard (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue else { return }
        stop()
    }

    func refresh() {
        permission = AVAudioApplication.shared.recordPermission == .granted
        guard connection.activationState == .activated else { return }
        scope = (connection.receivedApplicationContext["scope"] as? String).flatMap(UUID.init(uuidString:))
        sync()
    }

    func requestPermission() {
        AVAudioApplication.requestRecordPermission { granted in
            Task { @MainActor in
                self.permission = granted
                self.notice = granted ? nil : "Allow microphone access in Settings to record."
            }
        }
    }

    func openRecorder() {
        if connection.activationState != .activated { awaitingActivation = true; return }
        refresh()
        start()
    }

    func start() {
        guard let scope, permission, recorder == nil else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            var folder = root.appendingPathComponent(scope.uuidString)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try folder.setResourceValues(attributes)
            let url = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            let audio = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16
            ])
            audio.delegate = self
            guard audio.record() else { throw CocoaError(.fileWriteUnknown) }
            recorder = audio
            started = Date()
            notice = nil
            WKInterfaceDevice.current().play(.start)
        } catch {
            try? session.setActive(false)
            notice = "Recording couldn’t start. Check storage and microphone access."
        }
    }

    func stop() {
        guard let audio = recorder else { return }
        audio.stop()
        finish(audio)
    }

    private func finish(_ audio: AVAudioRecorder) {
        guard audio === recorder else { return }
        recorder = nil
        started = nil
        try? AVAudioSession.sharedInstance().setActive(false)
        WKInterfaceDevice.current().play(.stop)
        sync()
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in self.finish(recorder) }
    }

    func sync() {
        guard connection.activationState == .activated, let scope else { pending = 0; return }
        let folder = root.appendingPathComponent(scope.uuidString)
        let queued = ((try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? [])
            .filter { $0.pathExtension == "caf" && $0 != recorder?.url }
        pending = queued.count
        let outstanding = Set(connection.outstandingFileTransfers.compactMap { $0.file.metadata?["id"] as? String })
        for url in queued {
            let id = url.deletingPathExtension().lastPathComponent
            guard !outstanding.contains(id) else { continue }
            guard let audio = try? AVAudioFile(forReading: url), audio.length > 0 else {
                notice = "A recording could not be read. Its file is still on this Watch."
                continue
            }
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            connection.transferFile(url, metadata: ["scope": scope.uuidString, "id": id,
                "date": date.timeIntervalSince1970, "duration": Double(audio.length) / audio.fileFormat.sampleRate])
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            self.refresh()
            if self.awaitingActivation { self.awaitingActivation = false; self.start() }
        }
    }
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in self.refresh() }
    }
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.refresh() }
    }
    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        if error != nil { Task { @MainActor in self.notice = "Sync interrupted. Retry when your iPhone is available." } }
    }
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let id = (userInfo["received"] as? String).flatMap(UUID.init(uuidString:)),
              let scope = (userInfo["scope"] as? String).flatMap(UUID.init(uuidString:)) else { return }
        Task { @MainActor in
            let url = self.root.appendingPathComponent(scope.uuidString).appendingPathComponent(id.uuidString).appendingPathExtension("caf")
            do {
                if self.files.fileExists(atPath: url.path) { try self.files.removeItem(at: url) }
                if self.scope == scope { self.notice = "Saved on iPhone" }
                self.sync()
            } catch { self.notice = "Sync receipt pending. Retry sync." }
        }
    }
}
