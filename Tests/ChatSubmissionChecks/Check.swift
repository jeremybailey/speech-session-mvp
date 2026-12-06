import Foundation
import SpeechSessionPersistence

struct KindeAuthManager {}

@MainActor final class ChatCheck {
    let store: SessionStore
    var workspace = StoryWorkspace()
    var busy = false
    var activeQuestionID: UUID?
    var sendingQuestion: StoryMessage?
    var pendingAnswers: [StoryMessage] = []
    var answerDraft = ""
    var answerStatus = ""
    var error: String?
    var dispatched: [UUID] = []

    // Suspend at the last await in reconcile, before it releases the busy flag.
    var reloadGate: CheckedContinuation<Void, Never>?
    init(store: SessionStore) { self.store = store }

    func reload() async {
        await withCheckedContinuation { reloadGate = $0 }
    }

    func answer(_ question: StoryMessage, auth: KindeAuthManager) async throws {
        dispatched.append(question.id)
        try await store.completeStoryQuestion(question.id, text: "Synthetic answer", citations: [], evidence: [])
    }

    func sendCancellation(_ id: UUID, auth: KindeAuthManager) async throws { fatalError("Unexpected cancellation") }
    func request(id: UUID, kind: String, revision: Int, before: String, after: String,
                 targets: [String], auth: KindeAuthManager) async throws -> [String: Any] { fatalError("Unexpected edit") }
    func recordChatFailure(_ error: Error, questionID: UUID) { fatalError("Synthetic delivery failed") }

    // INSERT PRODUCTION CHAT METHODS
}

@main struct ChatSubmissionChecks {
    @MainActor static func sendDisabled(model: ChatCheck, message: String, savingDraft: Bool) -> Bool {
        // INSERT SEND BUTTON PREDICATE
    }

    @MainActor static func main() async throws {
        var failures: [String] = []
        for hasRecord in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = try SessionStore(storageDirectory: directory)
            if hasRecord {
                try await store.save([Session(transcript: "Synthetic visit", title: "Sample")])
                try await store.synchronizeStory()
            }
            let model = ChatCheck(store: store)
            let auth = KindeAuthManager()
            let recovery = Task { await model.reconcile(auth: auth) }
            while model.reloadGate == nil { await Task.yield() }
            let text = "Synthetic question"
            let enabled = !sendDisabled(model: model, message: text, savingDraft: false)
            let blankDisabled = sendDisabled(model: model, message: "  ", savingDraft: false)
            var presentedID: UUID?
            let id = await model.ask(text, recordID: nil, auth: auth) { pendingID in
                if model.sendingQuestion?.id == pendingID,
                   !model.workspace.messages.contains(where: { $0.id == pendingID }) {
                    presentedID = pendingID
                }
            }
            if presentedID == nil || presentedID != id {
                failures.append("Question was not presented before saving " + (hasRecord ? "after importing a record" : "with empty history"))
            }
            let reopened = try SessionStore(storageDirectory: directory)
            let before = try await reopened.storyWorkspace().messages
            let held = model.dispatched.isEmpty
            model.reloadGate?.resume()
            await recovery.value
            while model.busy { await Task.yield() }
            let after = try await store.storyWorkspace().messages
            let scenario = hasRecord ? "with a new record" : "with empty history"
            if !enabled { failures.append("Send disabled during reload " + scenario) }
            if !blankDisabled { failures.append("Empty draft enabled " + scenario) }
            if id == nil || before.count != 1 || before.first?.id != id || before.first?.state != "queued" {
                failures.append("Question was not durably queued during reload " + scenario)
            }
            if !held || model.dispatched != id.map({ [$0] }) || after.map(\.role) != ["user", "assistant"] {
                failures.append("Expected exactly one dispatch and one answer after reload " + scenario)
            }
        }
        if !failures.isEmpty {
            for failure in failures { print("FAIL:", failure) }
            exit(1)
        }
        print("PASS: Send during chat reload with empty history and after a record import")
    }
}
