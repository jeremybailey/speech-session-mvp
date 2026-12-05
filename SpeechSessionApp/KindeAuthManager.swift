import Foundation
import KindeSDK
import SpeechSessionPersistence
import SpeechSessionTranscription
import SwiftUI

/// Wraps Kinde SDK auth for CollectiveCare (token for OpenAI proxy, sign-in UI).
@MainActor
final class KindeAuthManager: ObservableObject {
    @Published private(set) var isSignedIn = false
    @Published var sessionNotice: String?
    private var tokenRequest: Task<String, Error>?
    let profileStore: UserProfileStore?
    @Published private(set) var userProfile = UserProfile()
    private var profileScope: String?
    private var profileRefreshID = UUID()

    private static var didConfigure = false

    init() {
        profileStore = try? UserProfileStore.appDefault()
        Self.configureOnce()
        syncState()
        completeSummaryEngineBootstrapIfSessionRestoredWithoutLogin()
    }

    private static func configureOnce() {
        guard !didConfigure else { return }
        KindeSDKAPI.configure(DefaultLogger(), fileName: "kinde-auth")
        didConfigure = true
    }

    func syncState() {
        // Authorization includes a refreshable session even when its access token expires.
        let wasSignedIn = isSignedIn
        isSignedIn = KindeSDKAPI.auth.isAuthorized()
        let scope = isSignedIn ? accountID.map { "account:" + $0 } ?? "awaiting-account" : "device:local"
        if profileScope != scope {
            profileScope = scope
            userProfile = UserProfile()
            let refreshID = UUID(); profileRefreshID = refreshID
            let signedIn = isSignedIn, owner = signedIn ? accountID : nil
            Task { await loadProfile(signedIn: signedIn, owner: owner, refreshID: refreshID) }
        }
        if wasSignedIn && !isSignedIn {
            WatchInbox.shared.revokeBackgroundScope()
            sessionNotice = "You’re signed out. Sign in again to use cloud transcription and summaries. Your records are saved."
        }
    }

    /// URLs opened by Kinde / AppAuth after login or logout must not be queued as share-import handoffs.
    static func isKindeOAuthCallbackURL(_ url: URL) -> Bool {
        url.scheme?.caseInsensitiveCompare("comcollectivecarepilotkinde") == .orderedSame
    }

    var accountID: String? {
        KindeSDKAPI.auth.getUserDetails()?.id
    }

    var userPreview: String? {
        KindeSDKAPI.auth.getUserDetails()?.email
    }

    /// Only provider-supplied name fields; an email address is not a person's name.
    var profileName: String? {
        guard isSignedIn, let user = KindeSDKAPI.auth.getUserDetails() else { return nil }
        let full = user.fullName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !full.isEmpty { return full }
        let parts = [user.firstName, user.lastName].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Clear on account changes and ignore an older account's delayed read.
    func refreshProfile() async {
        let refreshID = UUID(); profileRefreshID = refreshID
        await loadProfile(signedIn: isSignedIn, owner: isSignedIn ? accountID : nil, refreshID: refreshID)
    }

    private func loadProfile(signedIn: Bool, owner: String?, refreshID: UUID) async {
        guard refreshID == profileRefreshID, signedIn == isSignedIn,
              owner == (isSignedIn ? accountID : nil) else { return }
        guard let profileStore, !signedIn || owner != nil else { userProfile = UserProfile(); return }
        do {
            if let owner, let profileName { try await profileStore.seedName(profileName, accountID: owner) }
            let profile = try await profileStore.load(accountID: owner)
            guard refreshID == profileRefreshID, signedIn == isSignedIn,
                  owner == (isSignedIn ? accountID : nil) else { return }
            userProfile = profile
        } catch {
            guard refreshID == profileRefreshID, signedIn == isSignedIn,
                  owner == (isSignedIn ? accountID : nil) else { return }
            userProfile = UserProfile()
        }
    }

    func login() async throws {
        try await KindeSDKAPI.auth.login()
        sessionNotice = nil
        syncState()
        applyFirstAccountOpenAISummaryDefaultIfNeeded()
    }

    func logout() async {
        WatchInbox.shared.revokeBackgroundScope()
        _ = await KindeSDKAPI.auth.logout()
        syncState()
        sessionNotice = nil
    }

    /// Access token for `Authorization: Bearer` on the OpenAI proxy (refreshes if needed).
    func freshAccessToken() async throws -> String {
        if let tokenRequest { return try await tokenRequest.value }
        let request = Task<String, Error> { try await KindeSDKAPI.auth.getToken() }
        tokenRequest = request
        defer { tokenRequest = nil }
        do {
            let token = try await request.value
            guard !token.isEmpty else { throw KindeAuthError.noAccessToken }
            syncState()
            sessionNotice = nil
            return token
        } catch {
            syncState()
            sessionNotice = isSignedIn
                ? "Your cloud session could not be refreshed. Check your connection and retry, or sign in again. Your records are saved."
                : "You’re signed out. Sign in again to use cloud transcription and summaries. Your records are saved."
            throw KindeAuthError.noAccessToken
        }
    }

    func refreshSessionIfNeeded() async {
        syncState()
        guard isSignedIn else { return }
        _ = try? await freshAccessToken()
    }

    func openAIChatTransport(byokFallback rawKey: String) async -> OpenAIChatTransport? {
        syncState()
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSignedIn, let url = CloudOpenAIConfiguration.chatCompletionsURL() {
            let transport = OpenAIChatTransport.kindeProxy(chatURL: url) { [weak self] in
                guard let self else { throw KindeAuthError.noAccessToken }
                let t = try await self.freshAccessToken()
                return "Bearer \(t)"
            }
            do { return FastDetailsConfiguration.enabled ? try transport.fastDetailsTransport() : transport }
            catch { sessionNotice = error.localizedDescription; return nil }
        }
        if FastDetailsConfiguration.enabled {
            sessionNotice = "Sign in to process your health details."
            return nil
        }
        guard !trimmed.isEmpty else {
            sessionNotice = "Sign in to use cloud transcription and summaries. Your records are saved."
            return nil
        }
        return OpenAIChatTransport.direct(apiKey: trimmed)
    }

    func openAIWhisperCredentials(byokKey rawKey: String) async -> OpenAIWhisperHTTPCredentials? {
        syncState()
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSignedIn, let url = CloudOpenAIConfiguration.audioTranscriptionsURL() {
            return OpenAIWhisperHTTPCredentials(endpointURL: url) { [weak self] in
                guard let self else { throw KindeAuthError.noAccessToken }
                let t = try await self.freshAccessToken()
                return "Bearer \(t)"
            }
        }
        guard !trimmed.isEmpty else {
            sessionNotice = "Sign in to use cloud transcription and summaries. Your records are saved."
            return nil
        }
        return .openAI(apiKey: trimmed)
    }

    enum KindeAuthError: LocalizedError {
        case noAccessToken

        var errorDescription: String? {
            switch self {
            case .noAccessToken:
                return "Could not obtain an access token. Sign in again."
            }
        }
    }

    /// Once true, we never auto-change summary engine on login (user / restored-session state wins).
    private static let summaryEngineAccountBootstrapCompletedKey = "speechSession.summaryEngineAccountBootstrapCompleted"

    /// Cold start with a persisted Kinde session: respect whatever summary engine is already in AppStorage.
    private func completeSummaryEngineBootstrapIfSessionRestoredWithoutLogin() {
        guard UserDefaults.standard.object(forKey: Self.summaryEngineAccountBootstrapCompletedKey) == nil else { return }
        guard isSignedIn else { return }
        UserDefaults.standard.set(true, forKey: Self.summaryEngineAccountBootstrapCompletedKey)
    }

    /// First successful **interactive** login / sign-up on this install: prefer OpenAI when cloud (or debug BYOK) is ready.
    /// Returning users who open the app already signed in are handled in `completeSummaryEngineBootstrapIfSessionRestoredWithoutLogin`.
    private func applyFirstAccountOpenAISummaryDefaultIfNeeded() {
        guard UserDefaults.standard.object(forKey: Self.summaryEngineAccountBootstrapCompletedKey) == nil else { return }
        guard isSignedIn else { return }
        if isCloudSummaryAvailableWhileSignedIn {
            UserDefaults.standard.set("openai", forKey: "speechSession.summaryBackend")
        }
        UserDefaults.standard.set(true, forKey: Self.summaryEngineAccountBootstrapCompletedKey)
    }

    /// Same rule as `SettingsView.cloudInferenceReady` (without SwiftUI).
    private var isCloudSummaryAvailableWhileSignedIn: Bool {
        let signedInWithProxy = isSignedIn && CloudOpenAIConfiguration.hasProxy
        #if DEBUG
        let byokKey = (UserDefaults.standard.string(forKey: "speechSession.openaiAPIKey") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return signedInWithProxy || !byokKey.isEmpty
        #else
        return signedInWithProxy
        #endif
    }
}
