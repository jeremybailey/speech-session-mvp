import SwiftUI
import SpeechSessionPersistence

/// Root container: account sign-in and a server-recorded pilot agreement before the main UI.
struct AppShellView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var kindeAuth: KindeAuthManager

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var agreement = PilotAgreementState()

    private var storyFixture:Bool {
        #if DEBUG
        return Bundle.main.bundleIdentifier == "com.CollectiveCare.pilot" && ProcessInfo.processInfo.arguments.contains("--storylab-fixture")
        #else
        return false
        #endif
    }
    static func cachedWatchOwner(auth: KindeAuthManager) -> String? {
        guard auth.isSignedIn, let owner = auth.accountID, PilotAgreementState.hasCachedAcceptance(for: owner) else { return nil }
        return owner
    }

    private var watchOwner: String? {
        guard kindeAuth.isSignedIn, agreement.acceptedOwner == kindeAuth.accountID else { return nil }
        return agreement.acceptedOwner
    }

    var body: some View {
        Group {
            if storyFixture {
                ContentView(appModel:appModel)
            } else if !kindeAuth.isSignedIn {
                SignInGateView()
            } else if let owner = agreement.acceptedOwner, owner == kindeAuth.accountID {
                PilotUpdateGate(owner: owner) {
                    ContentView(appModel: appModel)
                } notes: { acknowledge in
                    IntroAgreementView(state: agreement, auth: kindeAuth, acknowledge: acknowledge)
                }
                .id(agreement.acceptedOwner)
            } else {
                IntroAgreementView(state: agreement, auth: kindeAuth)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .watchHistoryChanged)) { _ in
            WatchInbox.shared.configure(owner: watchOwner, model: appModel, auth: kindeAuth)
        }
        .onChange(of: watchOwner, initial: true) { _, owner in
            AppointmentReminders.shared.configure(store: appModel.store, owner: owner ?? Self.cachedWatchOwner(auth: kindeAuth))
            WatchInbox.shared.configure(owner: owner, model: appModel, auth: kindeAuth)
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { AppointmentReminders.shared.changed() } }
        .environmentObject(kindeAuth)
        .font(StoryDesignTokens.body)
        .foregroundStyle(StoryDesignTokens.ink)
        .tint(StoryDesignTokens.action)
        .onOpenURL { url in
            guard !KindeAuthManager.isKindeOAuthCallbackURL(url) else { return }
            if url.scheme == "collectivecare", url.host == "record-start" {
                NotificationCenter.default.post(name: .liveActivityStartRecording, object: nil)
                return
            }
            SharedImportURLInbox.shared.enqueue(url)
        }
        .alert("Cloud session needs attention", isPresented: Binding(
            get: { kindeAuth.sessionNotice != nil },
            set: { if !$0 { kindeAuth.sessionNotice = nil } }
        )) {
            Button("Sign in") {
                Task {
                    do { try await kindeAuth.login() }
                    catch { kindeAuth.sessionNotice = "Sign-in did not finish. Try again in Settings." }
                }
            }
            Button("Later", role: .cancel) { kindeAuth.sessionNotice = nil }
        } message: {
            Text(kindeAuth.sessionNotice ?? "")
        }
        .task(id: kindeAuth.isSignedIn ? kindeAuth.accountID : nil) {
            await agreement.load(auth: kindeAuth)
        }
        .task { await kindeAuth.refreshSessionIfNeeded() }
        .task {
            await appModel.syncRecordingLiveActivity()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background { WatchInbox.shared.scheduleUnfinishedRecordings() }
            guard newPhase == .active else { return }
            WatchInbox.shared.resumeInterruptedOnActivation()
            WatchInbox.shared.configure(owner: watchOwner, model: appModel, auth: kindeAuth)
            Task { await kindeAuth.refreshSessionIfNeeded() }
            Task {
                await appModel.handleLiveActivityStopIfNeeded()
                appModel.handleLiveActivityStartIfNeeded()
                await appModel.syncRecordingLiveActivity()
            }
        }
        .onChange(of: appModel.recording.isRecording) { _, isRecording in
            if isRecording {
                RecordingLiveActivityBridge.clearPendingCommands()
            }
            Task { await appModel.syncRecordingLiveActivity() }
        }
        .onChange(of: appModel.recording.isFinishingWhisper) { _, _ in
            Task { await appModel.syncRecordingLiveActivity() }
        }
        .onChange(of: appModel.recording.isTranscribingFile) { _, _ in
            Task { await appModel.syncRecordingLiveActivity() }
        }
        .onChange(of: appModel.recording.isCaptureInterrupted) { _, _ in
            Task { await appModel.syncRecordingLiveActivity() }
        }
    }
}

// MARK: - Intro agreement

private struct PilotUpdateGate<Content: View, Notes: View>: View {
    @AppStorage private var seen: Bool
    let content: () -> Content
    let notes: (@escaping () -> Void) -> Notes

    init(owner: String, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder notes: @escaping (@escaping () -> Void) -> Notes) {
        _seen = AppStorage(wrappedValue: false, pilotUpdateReceiptKey(owner))
        self.content = content
        self.notes = notes
    }

    var body: some View {
        if seen { content() } else { notes { seen = true } }
    }
}

private func pilotUpdateReceiptKey(_ owner: String) -> String { "pilot.update.summaries-and-recovery-v1." + owner }

private struct IntroAgreementView: View {
    @ObservedObject var state: PilotAgreementState
    let auth: KindeAuthManager
    var acknowledge: (() -> Void)? = nil

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    welcome
                    if acknowledge == nil, let document = state.document {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Before you begin")
                                .font(StoryDesignTokens.sectionHeading).accessibilityAddTraits(.isHeader)
                            Text(document.introduction)
                                .foregroundStyle(StoryDesignTokens.secondaryInk)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(document.paragraphs.enumerated()), id: \.offset) { index, paragraph in
                                Text(.init(agreementDisplayText(paragraph)))
                                    .font(StoryDesignTokens.font(.body)).lineSpacing(5)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(20)
                                if index < document.paragraphs.count - 1 {
                                    Divider().padding(.horizontal, 20)
                                }
                            }
                        }
                        .background(BrandPalette.canvas, in: RoundedRectangle(cornerRadius: 24))
                        VStack(spacing: 14) {
                            Label("Your acceptance is recorded with your account, date, and agreement version.", systemImage: "checkmark.shield")
                                .font(StoryDesignTokens.font(.footnote)).foregroundStyle(StoryDesignTokens.secondaryInk)
                                .fixedSize(horizontal: false, vertical: true)
                            let actionLabel = HStack(spacing: 10) {
                                if state.busy { ProgressView().tint(StoryDesignTokens.onAction) }
                                Text(state.busy ? "Confirming…" : document.action)
                                    .font(StoryDesignTokens.font(.headline, weight: .semibold))
                            }
                            .foregroundStyle(StoryDesignTokens.onAction)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            if state.busy {
                                actionLabel
                                    .background(StoryDesignTokens.primaryButtonFill, in: RoundedRectangle(cornerRadius: 16))
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("Confirming…")
                            } else {
                                Button { Task { await state.accept(auth: auth) } } label: { actionLabel }
                                    .storyControlStyle(prominent: true)
                                    .buttonBorderShape(.roundedRectangle(radius: 16))
                            }
                            Text("Agreement \(document.version)")
                                .font(StoryDesignTokens.font(.caption)).foregroundStyle(StoryDesignTokens.secondaryInk)
                        }
                    } else if acknowledge == nil && state.busy {
                        StoryLoadingPlaceholder(label: "Loading agreement", rows: 2, layout: .narrative)
                            .frame(maxWidth: .infinity).padding(24)
                    }
                    if let error = state.error {
                        VStack(alignment: .leading, spacing: 12) {
                            Label(error, systemImage: "exclamationmark.circle")
                                .font(StoryDesignTokens.font(.subheadline)).foregroundStyle(StoryDesignTokens.secondaryInk)
                            Button("Retry") { Task { await state.load(auth: auth) } }.disabled(state.busy)
                        }
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(BrandPalette.surface, in: RoundedRectangle(cornerRadius: 20))
                    }
                    if acknowledge == nil { Button("Sign out") { Task { await auth.logout() } }
                        .font(StoryDesignTokens.font(.subheadline)).frame(maxWidth: .infinity).disabled(state.busy) }
                }
                .frame(maxWidth: 640).padding(.horizontal, 20).padding(.vertical, 24)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom) {
                if let acknowledge {
                    Button(action: acknowledge) {
                        Text("Continue")
                            .font(StoryDesignTokens.label)
                            .foregroundStyle(StoryDesignTokens.onAction)
                            .frame(maxWidth: .infinity, minHeight: StoryDesignTokens.controlHeight)
                    }
                    .storyControlStyle(prominent: true)
                    .frame(maxWidth: 640)
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .background(BrandPalette.canvas)
                }
            }
            .background(BrandPalette.canvas.ignoresSafeArea())
            .storyLoadIn(ready: !state.busy || state.document != nil)
            .navigationTitle("CollectiveCare")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    // Presentation-only whitespace: keep the signed document and receipt hash unchanged.
    private func agreementDisplayText(_ paragraph: String) -> String {
        guard let start = paragraph.range(of: "**"),
              let end = paragraph.range(of: "**", range: start.upperBound..<paragraph.endIndex) else { return paragraph }
        let heading = String(paragraph[start.upperBound..<end.lowerBound])
            .replacingOccurrences(of: #"\s*/\s*"#, with: " / ", options: .regularExpression)
        return String(paragraph[..<start.upperBound]) + heading + String(paragraph[end.lowerBound...])
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("PILOT UPDATE")
                    .font(StoryDesignTokens.font(.caption, weight: .semibold)).tracking(2)
                    .foregroundStyle(BrandPalette.icon)
                Text("Your pilot update")
                    .font(StoryDesignTokens.pageTitle).fixedSize(horizontal: false, vertical: true)
                Text("Prepare for your next appointment and capture it on iPhone or Apple Watch.")
                    .font(StoryDesignTokens.font(.body)).foregroundStyle(StoryDesignTokens.secondaryInk)
            }
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .firstTextBaseline) {
                    Text("In this update").font(StoryDesignTokens.sectionHeading)
                    Spacer()
                    Text(releaseLabel).font(StoryDesignTokens.font(.caption)).foregroundStyle(StoryDesignTokens.secondaryInk)
                }
                releaseFeature("doc.text", "Redesigned practitioner summary", "We’re working directly with practitioners to make the summary more useful during visits. Preview your shareable PDF. Sensitive details are hidden by default, and you can choose to include them.")
                releaseFeature("calendar.badge.clock", "Visit reminders", "Open Visit reminders from the account menu to connect Apple Calendar. Review the next year of appointments and choose which visits to be reminded about. Tap a reminder to open a new record.")
                releaseFeature("applewatch", "Apple Watch recording", "After updating on iPhone, open CollectiveCare in TestFlight and install the watch app under Information. Add Collective Care → Record to your watch face for one-tap recording.")
                releaseFeature("trash", "Swipe left to delete", "Swipe left on a record in your health history and tap Delete. Confirm to remove the record and its original files, or cancel to keep it.")

            }
        }
    }

    private var releaseLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Pilot"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        return "\(version) (\(build))"
    }

    private func releaseFeature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(BrandPalette.icon)
                .frame(width: 38, height: 38)
                .background(BrandPalette.conditionIconBackground, in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(StoryDesignTokens.font(.subheadline, weight: .bold))
                Text(detail).font(StoryDesignTokens.font(.subheadline)).foregroundStyle(StoryDesignTokens.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }


}

@MainActor
private final class PilotAgreementState: ObservableObject {
    typealias Document = PilotAgreementDocument
    typealias Envelope = PilotAgreementEnvelope
    @Published var document: Document?
    @Published var acceptedOwner: String?
    @Published var busy = false
    @Published var error: String?
    private var operation = UUID()

    static func hasCachedAcceptance(for owner: String) -> Bool {
        guard let cached = UserDefaults.standard.data(forKey: "pilotAgreement.receipt.\(owner)"),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: cached) else { return false }
        return envelope.accepted(by: owner)
    }

    func load(auth: KindeAuthManager) async {
        let operationID = UUID(); operation = operationID
        acceptedOwner = nil; document = nil; error = nil; busy = false
        guard auth.isSignedIn, let owner = auth.accountID else { busy = false; return }
        // Only cache a server-issued receipt, scoped to the authenticated account.
        if Self.hasCachedAcceptance(for: owner) {
            acceptedOwner = owner
            return
        }
        busy = true
        defer { if operation == operationID { busy = false } }
        do {
            let envelope = try await request(auth: auth, body: nil)
            guard operation == operationID, auth.accountID == owner, auth.isSignedIn else { return }
            guard envelope.agreement.valid else { throw URLError(.cannotParseResponse) }
            document = envelope.agreement
            if envelope.accepted(by: owner) { try save(envelope, owner: owner) }
        } catch {
            guard operation == operationID else { return }
            self.error = "The agreement could not be loaded. Connect to the internet and retry."
        }
    }

    func accept(auth: KindeAuthManager) async {
        guard !busy, let document, let owner = auth.accountID else { return }
        let operationID = operation
        busy = true; error = nil
        defer { if operation == operationID { busy = false } }
        do {
            let body = ["version": document.version, "sha256": document.sha256, "action": document.action,
                        "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                        "appBuild": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"]
            let envelope = try await request(auth: auth, body: body)
            guard operation == operationID, auth.accountID == owner, auth.isSignedIn else { return }
            guard envelope.accepted(by: owner), envelope.agreement.sha256 == document.sha256 else {
                throw URLError(.cannotParseResponse)
            }
            try save(envelope, owner: owner)
            UserDefaults.standard.set(true, forKey: pilotUpdateReceiptKey(owner))
        } catch {
            guard operation == operationID else { return }
            self.error = "Your acceptance could not be confirmed. Retry to check its status; you will not create a duplicate receipt."
        }
    }

    private func save(_ envelope: Envelope, owner: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(envelope), forKey: "pilotAgreement.receipt.\(owner)")
        acceptedOwner = owner
    }

    private func request(auth: KindeAuthManager, body: [String: String]?) async throws -> Envelope {
        guard let base = CloudOpenAIConfiguration.proxyBaseURL else { throw URLError(.badURL) }
        var request = URLRequest(url: base.appendingPathComponent("v1/agreements/pilot"))
        request.timeoutInterval = 20
        request.setValue("Bearer \(try await auth.freshAccessToken())", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Envelope.self, from: data)
    }
}

// MARK: - Sign-in gate

struct SignInGateView: View {
    @EnvironmentObject private var kindeAuth: KindeAuthManager
    @Environment(\.scenePhase) private var scenePhase


    @State private var isSigningIn = false
    @State private var signInError: String?

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let lockupWidth = min(560, max(1, geometry.size.width - 80))
                let referenceFont = StoryDesignTokens.headingFace(size: 100)
                let referenceWidth = ("CollectiveCare" as NSString).size(withAttributes: [.font: referenceFont]).width
                let wordmarkSize = lockupWidth / (referenceWidth / 100 + 0.95)
            VStack(spacing: 0) {
                Spacer(minLength: 24)

                HStack(alignment: .center, spacing: wordmarkSize * 0.20) {
                    Image(systemName: "heart.fill")
                        .resizable().scaledToFit()
                        .frame(width: wordmarkSize * 0.75, height: wordmarkSize * 0.75)
                        .foregroundStyle(StoryDesignTokens.action)
                        .accessibilityHidden(true)
                    Text("CollectiveCare")
                        .font(.custom(StoryDesignTokens.headingFamily, fixedSize: wordmarkSize).bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .frame(width: wordmarkSize * referenceWidth / 100)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 32)

                VStack(spacing: 14) {
                    Button {
                        Task { await runSignIn() }
                    } label: {
                        Group {
                            if isSigningIn {
                                ProgressView()
                                    .tint(.white)
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text("Sign in or sign up")
                                    .font(StoryDesignTokens.font(.headline, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .foregroundStyle(StoryDesignTokens.onAction)
                        .padding(.vertical, 14)
                    }
                    .storyControlStyle(prominent: true)
                    .disabled(isSigningIn)


                }
                .frame(width: lockupWidth)
                .padding(.vertical, 20)

                Spacer(minLength: 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(BrandPalette.canvas.ignoresSafeArea())
            .storyLoadIn().navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task {
            kindeAuth.syncState()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            kindeAuth.syncState()
        }
        .alert("Couldn’t sign in", isPresented: Binding(
            get: { signInError != nil },
            set: { if !$0 { signInError = nil } }
        )) {
            Button("OK", role: .cancel) { signInError = nil }
        } message: {
            if let signInError {
                Text(signInError)
            }
        }
    }

    private func runSignIn() async {
        signInError = nil
        isSigningIn = true
        defer { isSigningIn = false }
        do {
            try await kindeAuth.login()
            kindeAuth.syncState()
        } catch {
            signInError = error.localizedDescription
        }
    }
}
