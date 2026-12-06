import SwiftUI
import UIKit
import PDFKit
import CryptoKit
import SpeechSessionPersistence
import SpeechSessionFeatures

@MainActor final class StoryLabModel: ObservableObject {
    @Published var workspace = StoryWorkspace()
    @Published var records: [Session] = []
    @Published var error: String?
    @Published var failedQuestionID: UUID?
    @Published var busy = false
    @Published var refreshingNarrative = false
    @Published var didLoadStory = false
    @Published var initialStoryLoadFailed = false
    @Published var narrative = ""
    @Published var answerDraft = ""
    @Published var answerStatus = ""
    @Published private(set) var sendingQuestion: StoryMessage?
    private var pendingAnswers: [StoryMessage] = []
    @Published var activeQuestionID: UUID?
    private var narrativeSave: Task<Void,Never>?
    @Published var evidence: [StoryEvidence] = []
    let store: SessionStore
    private var edits: [UUID:Task<Void,Never>] = [:]
    init(store:SessionStore) {self.store = store}
    func reload() async {
        initialStoryLoadFailed = false
        do {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--storylab-fixture"),try await store.loadAll().isEmpty {
                let id=UUID()
                var care=SummaryEntry(category:.carePlan,title:"Walk for ten minutes if comfortable",sourceSessionID:id,sourceExcerpt:"Walk for ten minutes if comfortable",origin:.userAdded)
                var evidence=ClinicalEvidence();evidence.careInstruction=CareInstruction(instruction:care.title,schedule:"Daily",isRecurring:true);care.evidence=evidence
                try await store.save([Session(id:id,transcript:"I have neck discomfort after sitting. My clinician recommended walking for ten minutes if comfortable.",title:"Synthetic visit",summaryEntries:[SummaryEntry(category:.symptoms,title:"I have neck discomfort after sitting.",sourceSessionID:id,sourceExcerpt:"I have neck discomfort after sitting.",origin:.userAdded),care])])
            }
            #endif
            FounderLoadAudit.mark("home-read-start")
            records = try await store.loadAll()
            if narrativeSave == nil { narrative = try await store.storyNarrativeText() }
            workspace = try await store.storyWorkspace()
            didLoadStory = true
            FounderLoadAudit.mark("saved-story-ready")
            try await store.synchronizeStory()
            workspace = try await store.storyWorkspace()
        }
        catch {initialStoryLoadFailed = !didLoadStory; self.error = error.localizedDescription}
    }
    func saveNarrative(_ text:String) {
        narrative=text
        let previous=narrativeSave
        narrativeSave=Task {
            await previous?.value
            do {try await store.saveStoryNarrativeText(text)} catch {self.error="Your writing could not be saved. Please try again."}
        }
    }
    func refreshNarrative(auth:KindeAuthManager) async {
        guard !refreshingNarrative else {return};refreshingNarrative=true;defer{refreshingNarrative=false}
        do {
            await narrativeSave?.value;narrativeSave=nil
            let snapshot=try await store.storyWorkspace()
            let sources = try await store.storyOverviewEvidence()
            guard !sources.isEmpty else {
                error = "There isn’t enough saved text to write an overview yet."
                return
            }
            let revision = snapshot.narrativeRevision ?? 0
            guard let transport = await auth.openAIChatTransport(byokFallback:""), transport.durableJobsURL != nil else {
                error = "Sign in to refresh your saved overview."
                return
            }
            if transport.usesSummaryWorkflows {
                let pending=snapshot.messages.last(where:{$0.text=="Service summary: overview" && $0.state=="queued"})
                let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
                let hash=SHA256.hash(data:try encoder.encode(sources)).map{String(format:"%02x",$0)}.joined()
                let input=try await store.prepareServiceSummary(ServiceSummaryRequest(id:pending?.id ?? UUID(),kind:"overview",target:"overview",sourceRevision:hash,publicationRevision:String(revision),template:"overview",evidence:sources))
                let value=try JSONSerialization.jsonObject(with:encoder.encode(input)) as! [String:Any]
                let output=try await transport.summaryWorkflow(value)
                guard let text=output["text"] as? String,!text.isEmpty,let ids=output["citationIDs"] as? [String],!ids.isEmpty,
                      Set(ids).isSubset(of:Set(input.evidence.map(\.id))),let expected=Int(input.publicationRevision),let operation=UUID(uuidString:input.id) else {throw StoryEditError.invalidMutation}
                try await store.publishStoryNarrative(text,revision:expected,evidence:input.evidence.filter{ids.contains($0.id)},expectedSources:input.evidence,serviceOperationID:operation)
                await reload();return
            }
            let draft = try await transport.durableRequest(payload: StoryOverviewRefresh.draftPayload(sources))
            let sentences = try StoryOverviewRefresh.sentences(draft, sources:sources)
            let review = try await transport.durableRequest(payload: StoryOverviewRefresh.reviewPayload(sentences, sources:sources))
            let result = try StoryOverviewRefresh.publication(review, sentences:sentences, sources:sources)
            try await store.publishStoryNarrative(result.text, revision:revision, evidence:result.evidence, expectedSources:sources)
            await reload()
        } catch StoryEditError.staleRevision {
            for message in (try? await store.storyWorkspace().messages) ?? [] where message.text=="Service summary: overview" && message.state=="queued" {
                try? await store.failStorySharedSummary(message.id)
            }
            await reload()
            self.error = "Your overview changed during the refresh. The newer version is available."
        } catch let failure as SummaryStageFailure {
            self.error = "Your overview is saved. The refresh couldn’t finish (" + failure.state.replacingOccurrences(of:"_",with:" ") + ")."
        } catch {
            if (error as NSError).domain=="SummaryWorkflow",(error as NSError).userInfo["workflowReason"] as? String != "budget_exhausted" {
                for message in (try? await store.storyWorkspace().messages) ?? [] where message.text=="Service summary: overview" && message.state=="queued" {
                    try? await store.failStorySharedSummary(message.id)
                }
            }
            self.error = "Your overview is saved. " + error.localizedDescription
        }
    }
    func edit(_ block:StoryBlock,text:String,auth:KindeAuthManager) {
        if let i=workspace.blocks.firstIndex(where:{$0.id == block.id}) {workspace.blocks[i].text=text}
        edits[block.id]?.cancel()
        edits[block.id]=Task {
            do {
                guard !Task.isCancelled else {return}
                _ = try await store.editStoryBlock(block.id,text:text)
                try await Task.sleep(nanoseconds:2_000_000_000)
                try Task.checkCancellation()
                while busy {try await Task.sleep(nanoseconds:200_000_000);try Task.checkCancellation()}
                await reconcile(auth:auth)
            } catch is CancellationError {} catch {self.error=error.localizedDescription}
        }
    }
    func request(id:UUID,kind:String,revision:Int,before:String,after:String,targets:[String],auth:KindeAuthManager,summaryEvidence:[StoryEvidence]? = nil,recordID:UUID? = nil) async throws -> [String:Any] {
        var selected:[StoryEvidence]=[];var metadata:[String:String]=[:];var conversation:[[String:String]]=[]
        if let summaryEvidence {
            guard summaryEvidence.count<=200,summaryEvidence.reduce(0,{$0+$1.text.count})<=80000 else {throw StoryEditError.invalidMutation}
            selected=summaryEvidence
            metadata=["scope":"retrieval","availableCount":String(selected.count),"returnedCount":String(selected.count),"complete":"false"]
        } else {
        let history=try await store.storyWorkspace().messages.filter{["user","assistant"].contains($0.role) && $0.scopeRecordID == recordID && $0.id != id && ["saved","completed"].contains($0.state)}.suffix(20)
        let retrievalQuery=kind == "chat" ? history.filter{$0.role=="user"}.suffix(2).map(\.text).joined(separator:" ")+" "+after:after
        conversation=history.map{["role":$0.role,"text":String($0.text.prefix(2000))]}
        if let recordID {
            selected = try await store.storyRecordEvidence(recordID: recordID, query: retrievalQuery)
            metadata = ["scope":"retrieval","availableCount":String(selected.count),"returnedCount":String(selected.count),"complete":"false"]
        } else {
        let scope=try await store.storyRetrievalMetadata(query:summaryEvidence == nil ? after:"",limit:100)
        let sources = try await store.storyEvidence(query:scope["scope"] == "retrieval" ? retrievalQuery:after,limit:100)
        let allFacts = try await store.storyTargetEvidence(targets)
        let retrieved = Dictionary((sources+allFacts.filter{targets.contains($0.id)}).map{($0.id,$0)},uniquingKeysWith: {a,_ in a}).values.sorted{$0.id<$1.id}
        var characters=0
        for var source in retrieved {
            guard characters+source.text.count<80000 else {continue}
            if kind != "edit" {source.id="E"+String(selected.count+1)}
            characters+=source.text.count;selected.append(source)
        }
        metadata=scope
        if selected.count != sources.count {metadata["complete"]="false"}
        metadata["returnedCount"]=String(selected.count)
        }
        }
        let endpoint = URL(string:(Bundle.main.object(forInfoDictionaryKey:"CloudOpenAIBaseURL") as? String ?? "")+"/v1/health-processing/story-operations")!
        var payload:[String:Any] = ["id":id.uuidString.lowercased(),"version":"story-v1","kind":kind,"baseRevision":revision,"before":before,"after":after,"targetIDs":targets,"evidence":try JSONSerialization.jsonObject(with:JSONEncoder().encode(Array(selected)))]
        if kind == "chat",summaryEvidence == nil {payload["conversation"]=conversation}
        payload["retrieval"]=metadata
        let encoded=String(decoding:try JSONSerialization.data(withJSONObject:payload,options:.sortedKeys),as:UTF8.self)
        if let saved=try await store.storyRequestBody(id,proposed:encoded),let value=try JSONSerialization.jsonObject(with:Data(saved.utf8)) as? [String:Any] {payload=value}
        let savedEvidence=try JSONDecoder().decode([StoryEvidence].self,from:JSONSerialization.data(withJSONObject:payload["evidence"] ?? []))
        if kind == "chat" { self.evidence = savedEvidence }
        var first=true
        var transientFailures = 0
        for _ in 0..<300 {
            try Task.checkCancellation()
            let current = try await store.storyWorkspace()
            if current.edits.contains(where: {$0.id == id && ["cancelled","undone","superseded"].contains($0.state)}) || current.messages.contains(where: {$0.id == id && $0.state == "cancelled"}) {throw CancellationError()}
            var req=URLRequest(url:first ? endpoint:URL(string:endpoint.absoluteString+"?id="+id.uuidString.lowercased())!)
            req.httpMethod=first ? "POST":"GET";req.timeoutInterval=30
            req.setValue("Bearer "+(try await auth.freshAccessToken()),forHTTPHeaderField:"Authorization")
            if first {req.setValue("application/json",forHTTPHeaderField:"Content-Type");req.httpBody=try JSONSerialization.data(withJSONObject:payload,options:.sortedKeys)}
            let data: Data
            do {
                let (body, response) = try await URLSession.shared.data(for:req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (kind == "chat" || kind == "refresh" || summaryEvidence != nil), [429, 502, 503, 504].contains(status), transientFailures < 3 {
                    transientFailures += 1
                    try await Task.sleep(nanoseconds: UInt64(transientFailures) * 1_000_000_000)
                    continue
                }
                guard (200..<300).contains(status) else {
                    if kind == "refresh" {throw SummaryStageFailure(state:"service returned HTTP " + String(status))}
                    let reason=(try? JSONSerialization.jsonObject(with:body)) as? [String:Any]
                    throw StoryRequestHTTPFailure(status:status,reason:reason?["error"] as? String)
                }
                transientFailures = 0
                data = body
            } catch let error as URLError where (kind == "chat" || kind == "refresh" || summaryEvidence != nil) && transientFailures < 3 &&
                [.timedOut,.networkConnectionLost,.cannotConnectToHost].contains(error.code) {
                transientFailures += 1
                try await Task.sleep(nanoseconds: UInt64(transientFailures) * 1_000_000_000)
                continue
            }
            let result=try JSONSerialization.jsonObject(with:data) as? [String:Any] ?? [:]
            if kind == "chat" {
                if let draft=result["draftText"] as? String {answerDraft=draft}
                answerStatus=result["phase"] as? String == "checking" ? "Checking sources…":"Reading your records…"
            }
            if result["state"] as? String == "completed", let output=result["result"] as? [String:Any] {self.evidence=savedEvidence;return output}
            if ["blocked","cancelled","failed","incomplete","uncertain","expired","not_found","invalid_result","budget_exhausted"].contains(result["state"] as? String ?? "") {if summaryEvidence != nil {throw SummaryStageFailure(state:result["state"] as? String ?? "failed")};throw URLError(.cannotParseResponse)}
            first=false;try await Task.sleep(nanoseconds:1_000_000_000)
        }
        throw URLError(.timedOut)
    }
    func reconcile(auth:KindeAuthManager) async {
        guard !busy else {return}
        busy=true
        defer { finishAnswerWork(auth: auth) }
        do {
            let workspace=try await store.storyWorkspace()
            for id in workspace.edits.filter{$0.cancellationPending==true}.map(\.id)+workspace.messages.filter{$0.cancellationPending==true}.map(\.id) {try await sendCancellation(id,auth:auth)}
            let pending:[StoryEdit]=[] // Structured editing is paused for the narrative/chat experiment.
            for edit in pending {
                let value=try await request(id:edit.id,kind:"edit",revision:edit.revision,before:edit.before,after:edit.after,targets:edit.factIDs,auth:auth)
                try await store.applyStoryEdit(edit.id,kind:value["kind"] as? String ?? "clarification",targets:value["targetIDs"] as? [String] ?? [],question:value["question"] as? String,actionUpdates:Dictionary((value["actionUpdates"] as? [[String:String]] ?? []).compactMap{a in guard let id=a["factID"],let status=a["status"] else{return nil};return (id,status)},uniquingKeysWith: {a,_ in a}))
            }
            let questions=try await store.storyWorkspace().messages.filter{$0.role=="user" && $0.state=="queued"}
            for question in questions {
                // Newly submitted questions have their own place in the serial queue.
                guard question.id != sendingQuestion?.id,
                      !pendingAnswers.contains(where: { $0.id == question.id }) else { continue }
                activeQuestionID=question.id
                do {try await answer(question,auth:auth)}
                catch is CancellationError {return}
                catch {recordChatFailure(error,questionID:question.id)}
            }
            activeQuestionID=nil;answerDraft="";answerStatus=""
            await reload()
        } catch {self.error="Your question is saved. The answer couldn’t be loaded yet."}
    }
    func ask(_ text: String, recordID: UUID?, auth: KindeAuthManager,
             onSending: (UUID) -> Void = { _ in }) async -> UUID? {
        guard sendingQuestion == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let question = StoryMessage.queuedQuestion(text, recordID: recordID)
        sendingQuestion = question
        defer { sendingQuestion = nil }
        onSending(question.id)
        do {
            try await store.addStoryMessage(question)
        } catch {
            self.error = "Your question couldn’t be saved. Please try again."
            return nil
        }
        if !workspace.messages.contains(where: { $0.id == question.id }) {
            workspace.messages.append(question)
        }
        pendingAnswers.append(question)
        startNextAnswer(auth: auth)
        return question.id
    }

    private func startNextAnswer(auth: KindeAuthManager) {
        guard !busy, !pendingAnswers.isEmpty else { return }
        let question = pendingAnswers.removeFirst()
        busy = true
        activeQuestionID = question.id
        Task {
            defer { finishAnswerWork(auth: auth) }
            do {
                try await answer(question, auth: auth)
            } catch {
                recordChatFailure(error, questionID: question.id)
            }
            do {
                workspace = try await store.storyWorkspace()
            } catch {
                self.error = "Your chat couldn’t be loaded. Please reopen it."
            }
        }
    }

    private func finishAnswerWork(auth: KindeAuthManager) {
        busy = false
        activeQuestionID = nil
        answerDraft = ""
        answerStatus = ""
        startNextAnswer(auth: auth)
    }
    private func recordChatFailure(_ failure:Error,questionID:UUID) {
        failedQuestionID=questionID
        error=(failure as? StoryRequestHTTPFailure)?.reason == "budget_exhausted"
            ? "The processing allowance is currently full. Your question is saved. Retry when capacity is available."
            : "Your question is saved, but the answer couldn’t be loaded. You can retry without sending it again."
        let code=(failure as? StoryRequestHTTPFailure).map {"http:\($0.status)"} ?? String((failure as NSError).code)
        UserDefaults.standard.set(["code":code,"domain":(failure as NSError).domain,"operationID":questionID.uuidString],forKey:"storyLab.lastChatFailure")
    }
    private func answer(_ question:StoryMessage,auth:KindeAuthManager) async throws {
        let id = question.id
        let value=try await request(id:id,kind:"chat",revision:0,before:"",after:question.text,targets:[],auth:auth,recordID:question.scopeRecordID)
        let response=value["kind"] as? String == "clarification" ? value["question"] as? String:value["text"] as? String
        try await store.completeStoryQuestion(id,text:response ?? "I couldn’t find an answer in these records.",citations:value["citationIDs"] as? [String] ?? [],evidence:evidence)
        if failedQuestionID == id {failedQuestionID=nil;error=nil}
    }
    private func sendCancellation(_ id:UUID,auth:KindeAuthManager) async throws {
        if let message=try await store.storyWorkspace().messages.first(where:{$0.id==id}),message.text.hasPrefix("Service summary:") {
            guard let transport=await auth.openAIChatTransport(byokFallback:"") else {throw URLError(.userAuthenticationRequired)}
            try await transport.cancelSummaryWorkflow(id)
            try await store.acknowledgeStoryCancellation(id)
            return
        }
        let endpoint=URL(string:(Bundle.main.object(forInfoDictionaryKey:"CloudOpenAIBaseURL") as? String ?? "")+"/v1/health-processing/story-operations?id="+id.uuidString.lowercased())!
        var request=URLRequest(url:endpoint);request.httpMethod="DELETE";request.timeoutInterval=30
        request.setValue("Bearer "+(try await auth.freshAccessToken()),forHTTPHeaderField:"Authorization")
        let (_,response)=try await URLSession.shared.data(for:request)
        guard let http=response as? HTTPURLResponse,(200..<300).contains(http.statusCode)||http.statusCode==404 else {throw URLError(.badServerResponse)}
        try await store.acknowledgeStoryCancellation(id)
    }
    func flushCancellationRequests(auth:KindeAuthManager) async {
        for message in (try? await store.storyWorkspace().messages) ?? [] where message.cancellationPending == true {
            // Keep offline deletion tombstones until the service acknowledges them.
            try? await sendCancellation(message.id,auth:auth)
        }
    }
    func stop(_ id:UUID,auth:KindeAuthManager) async {
        do {try await store.cancelStoryOperation(id);await reload();try await sendCancellation(id,auth:auth)}
        catch {self.error="Stopped on this device. The server will receive Stop when the connection returns."}
    }
    func action(_ work:() async throws -> Void) async {do {try await work();await reload()} catch {self.error=error.localizedDescription}}
}

struct StoryLabView: View {
    @ObservedObject var appModel:AppModel
    @StateObject private var model:StoryLabModel
    @EnvironmentObject private var auth:KindeAuthManager
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo:.body) private var citationTextSize:CGFloat=StoryDesignTokens.bodyBaseSize
    @FocusState private var chatFocused:Bool
    @State private var citedPassage: StoryEvidence?
    @State private var chatRecord: Session?
    @State private var visibleChatIDs:Set<UUID>=[]
    @StateObject private var sharing:StorySummaryGeneration
    @State private var chatContentBottom:CGFloat=0
    @State private var chatViewportHeight:CGFloat=0
    @State private var chatScrollRequest=UUID()
    @Environment(\.accessibilityReduceMotion) private var reduceChatMotion
    @State private var showChatHistory=false
    @StateObject private var chatRouter = StoryFolderRouter()
    @State private var missingChatRecord = false
    @State private var message=""
    @State private var savingDraft=false
    @State private var composerAddsRecord=false
    @State private var showConversation=false
    @State private var showCheckIn=false
    @State private var showCareOverviewSummary=false
    @State private var showPractitionerFromList=false
    @State private var carePlanPDF:StorySummaryPreviewItem?
    @State private var showRecordedRecommendations=false
    @State private var selectedSource:StoryEvidence?
    @State private var sourceChoices:[StoryEvidence]=[]
    @State private var showSourceChoices=false
    @State private var logAction:HealthCarePlan.Action?
    @State private var progressText=""
    @State private var progressEventID=UUID()
    @StateObject private var folderRouter = StoryFolderRouter()
    init(appModel:AppModel){self.appModel=appModel;_sharing=StateObject(wrappedValue:StorySummaryGeneration(store:appModel.store));_model=StateObject(wrappedValue:StoryLabModel(store:appModel.store))}
    @State private var homeHasAppeared = false
    private var day:String {Calendar.current.startOfDay(for:Date()).formatted(.iso8601)}
    var body:some View {
        NavigationStack(path: $folderRouter.path) {
            HomeView(home:appModel.home,recording:appModel.recording,store:appModel.store,storyRecords:true,storyNarrative:model.didLoadStory ? model.narrative : nil,retryStoryLoad:model.initialStoryLoadFailed ? {Task {await model.reload()}} : nil,storyBusy:model.busy || model.refreshingNarrative,summaryStatus:sharing.homeStatus,summaryDrawer:{AnyView(StoryTemplateShareView(home:appModel.home,records:model.records,store:appModel.store,job:sharing))},askStory:{openChat()},refreshStory:{Task{await model.refreshNarrative(auth:auth)}},reloadStory:{await model.reload()},pendingSharedImportURL:$appModel.pendingSharedImportURL,advanceSharedImportQueue:appModel.enqueuePendingSharedImportIfAvailable)
                .navigationDestination(for: StoryRoute.self) { route in
                    StoryFolderDestination(route: route, store: appModel.store, home: appModel.home, summaries: { AnyView(summariesList) }, carePlan: { AnyView(currentPlan) })
                        .environment(\.storyRouter, folderRouter)
                }
                .onAppear {
                    if homeHasAppeared {
                        Task { await model.reload(); await appModel.health.loadForNavigation() }
                    }
                    homeHasAppeared = true
                }
        }
        .environment(\.storyRouter, folderRouter)
        .environment(\.askAboutRecord, { record in openChat(record: record) })
        .sheet(item: $folderRouter.capture, onDismiss: {
            folderRouter.documentImportID = nil
            folderRouter.onCaptureDismiss?()
            folderRouter.onCaptureDismiss = nil
            Task { await model.reload(); await appModel.health.loadForNavigation() }
        }) { record in
            StoryCaptureView(record: record, store: appModel.store, home: appModel.home, auth: auth, importDocument: folderRouter.documentImportID == record.id) { completed in
                if let completed {
                    // Prepare the destination while capture still covers the navigation stack.
                    // Dismissing then reveals the summary without flashing Home or pushing again.
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        folderRouter.open(.record(completed))
                    }
                }
                folderRouter.capture = nil
            }
            .environmentObject(appModel.health)
            .environment(\.storyRouter, folderRouter)
        }
        .task(id: auth.isSignedIn) {
            guard auth.isSignedIn else { return }
            async let restore: Void = sharing.restore(auth: auth)
            await model.flushCancellationRequests(auth: auth)
            await restore
        }
        .sheet(isPresented:$showConversation){chatDrawer.task {await model.reconcile(auth:auth)}.storyLoadIn().presentationDetents([.large]).presentationDragIndicator(.visible)}
        .tint(StoryDesignTokens.action)
        .environmentObject(appModel.health)
        .task {
            async let healthLoad: Void = appModel.health.loadForNavigation()
            await model.reload()
            if model.workspace.messages.contains(where:{$0.text=="Service summary: overview" && $0.state=="queued"}),auth.isSignedIn {
                Task {await model.refreshNarrative(auth:auth)}
            }
            await healthLoad
            for record in (try? await appModel.store.loadAll()) ?? [] where record.capture?.pending == true || record.recordSummaryWork != nil {
                CaptureProcessing.shared.start(record, store: appModel.store, home: appModel.home, health: appModel.health, auth: auth)
            }
        }
        .onChange(of:model.workspace.careEvents){_,_ in Task{await appModel.health.loadForNavigation()}}
        .onChange(of:model.workspace.edits){_,_ in Task{await appModel.health.loadForNavigation()}}
        .onChange(of:model.workspace.sources.map(\.id)){old,new in
            guard !new.isEmpty,!old.isEmpty,old != new,auth.isSignedIn else {return}
            Task{let transport=await auth.openAIChatTransport(byokFallback:"");await appModel.health.updateHealthStory(transport:transport,onDevice:false,explicitlyRequested:true);await model.reload()}
        }
        .onChange(of:scenePhase){_,phase in
            appModel.recording.setAppInBackground(phase != .active)
            if phase == .active {
                appModel.enqueuePendingSharedImportIfAvailable()
                Task {
                    guard auth.isSignedIn else { return }
                    Task {await model.reconcile(auth:auth)}
                    await sharing.resumeWhenActive(auth:auth)
                    await model.reload()
                    await model.flushCancellationRequests(auth:auth)
                    if model.workspace.messages.contains(where:{$0.text=="Service summary: overview" && $0.state=="queued"}) {
                        Task {await model.refreshNarrative(auth:auth)}
                    }
                    for record in (try? await appModel.store.loadAll()) ?? [] where record.capture?.pending == true || record.recordSummaryWork != nil {
                        CaptureProcessing.shared.start(record, store: appModel.store, home: appModel.home, health: appModel.health, auth: auth)
                    }
                }
            }
        }
        .sheet(isPresented:$showSourceChoices){NavigationStack{List(sourceChoices){source in VStack(alignment:.leading,spacing:8){Text(source.title).font(StoryDesignTokens.section);Text(source.text).textSelection(.enabled);if let record=model.records.first(where:{$0.id==source.recordID}){NavigationLink("Open source record"){SessionDetailView(session:record,store:appModel.store,home:appModel.home,initialTab:.source)}}}}.storyListCanvas().navigationTitle("Supporting sources")}}
        .sheet(item:$selectedSource){source in NavigationStack{ScrollView{VStack(alignment:.leading,spacing:16){Text(source.title).font(StoryDesignTokens.section);Text(source.text).textSelection(.enabled);if let record=model.records.first(where:{$0.id == source.recordID}){NavigationLink("Open record and original"){SessionDetailView(session:record,store:appModel.store,home:appModel.home,initialTab:.source)}}}.padding()}.storyLoadIn().navigationTitle("Source")}}
        .onChange(of:logAction?.id){_,id in if id != nil {progressEventID=UUID();progressText=""}}
        .sheet(item:$logAction){action in NavigationStack{Form{Text(action.text);TextEditor(text:$progressText).frame(minHeight:160);Button("Save progress"){let text=progressText;Task{await model.action{try await model.store.recordStoryCareEvent(actionID:action.id,kind:"progress",text:text,factIDs:action.factIDs,eventID:progressEventID)};progressText="";logAction=nil;await appModel.health.refresh()}}.disabled(progressText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)}.storyListCanvas().navigationTitle("How is it going?")}}
        .alert(model.failedQuestionID == nil ? "Saved writing" : "Answer unavailable",isPresented:Binding(get:{model.error != nil},set:{if !$0 {model.error=nil}})) {
            if let id=model.failedQuestionID {
                Button("Retry answer") {
                    model.error=nil
                    let scope=model.workspace.messages.first(where:{$0.id==id})?.scopeRecordID
                    openChat(record:model.records.first(where:{$0.id==scope}))
                    includeQuestion(id)
                    Task {await model.reconcile(auth:auth)}
                }
            }
            Button("OK",role:.cancel){model.error=nil}
        } message:{Text(model.error ?? "")}
    }
    private func openChat(record: Session? = nil) {
        if chatRecord?.id != record?.id { message = "" }
        chatRecord = record
        chatRouter.path = []
        missingChatRecord = false
        visibleChatIDs=[]
        for question in model.workspace.messages where question.role == "user" && question.state == "queued" && question.scopeRecordID == record?.id {includeQuestion(question.id)}
        showConversation=true
    }
    private func includeQuestion(_ id:UUID) {
        visibleChatIDs.insert(id)
        visibleChatIDs.insert(IncrementalRecordUpdate.stableID("story-answer:"+id.uuidString))
    }
    private var visibleChat:[StoryMessage] {
        var messages = model.workspace.messages.filter{["user","assistant"].contains($0.role) && visibleChatIDs.contains($0.id)}
        if let question = model.sendingQuestion, visibleChatIDs.contains(question.id),
           !messages.contains(where: { $0.id == question.id }) {
            messages.append(question)
        }
        return messages
    }
    private var showingActiveAnswer:Bool {
        (model.activeQuestionID ?? model.sendingQuestion?.id).map{visibleChatIDs.contains($0)} ?? false
    }
    private func selectHistory(_ question:StoryMessage) {
        visibleChatIDs=[]
        includeQuestion(question.id)
        showChatHistory=false
    }
    private struct CitedDetail: Identifiable {
        let factID: String
        let entry: SummaryEntry
        var id: UUID { entry.id }
    }

    private func citedDetails(_ sources: [StoryEvidence]) -> [CitedDetail] {
        guard let recordID = chatRecord?.id else { return [] }
        var seen = Set<UUID>()
        return appModel.health.facts.filter { !$0.preference.hidden }.flatMap { fact in
            fact.occurrences.compactMap { entry in
                guard entry.sourceSessionID == recordID, sources.contains(where: { $0.cites(entry) }), seen.insert(entry.id).inserted else { return nil }
                return CitedDetail(factID: fact.id, entry: entry)
            }
        }
    }

    private func detailChip(_ detail: CitedDetail) -> some View {
        Button {
            chatFocused = false
            chatRouter.open(.fact(detail.factID, detail.id, nil))
        } label: {
            StorySourceTag(title: detail.entry.recordDetailHeading,
                           systemImage: SummaryCategoryIcon(title: detail.entry.category.displayTitle).icon)
        }.accessibilityLabel("Open detail: " + detail.entry.title)
    }

    private func sourceTags(_ sources:[StoryEvidence])->some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack {
                if chatRecord != nil {
                    let details = citedDetails(sources)
                    ForEach(details) { detail in detailChip(detail) }
                    ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                        if !details.contains(where: { source.cites($0.entry) }) {
                            Button { openChatRecord(source) } label: {
                                StorySourceTag(title: "Passage " + String(index + 1), systemImage: "text.quote")
                            }
                        }
                    }
                } else {
                    ForEach(sources) {source in
                        Button { openChatRecord(source) } label: {
                            recordTag(source.title).fixedSize(horizontal:true,vertical:false)
                        }.accessibilityLabel("Open record: "+source.title)
                    }
                }
            }
        }
    }
    private func recordTag(_ title:String)->some View {
        StorySourceTag(title: title)
    }
    private var chatHasMoreBelow:Bool {
        chatViewportHeight > 0 && chatContentBottom > chatViewportHeight+24 && (!visibleChat.isEmpty || showingActiveAnswer)
    }
    private func openChatRecord(_ source: StoryEvidence) {
        chatFocused = false
        guard let id = source.recordID else { missingChatRecord = true; return }
        if id == chatRecord?.id {
            if source.detailEntryID != nil, let detail = citedDetails([source]).first {
                chatRouter.open(.fact(detail.factID, detail.id, nil))
            } else {
                citedPassage = source
            }
            return
        }
        chatRouter.open(.record(id))
    }
    private var chatDrawer:some View {
        NavigationStack(path: $chatRouter.path) {
            ScrollViewReader {proxy in
                ScrollView {
                    VStack(alignment:.leading,spacing:24) {
                        if visibleChat.isEmpty {
                            Text(chatRecord.map { "Ask anything about " + $0.displayTitle } ?? "Ask about my health story")
                                .font(StoryDesignTokens.heading(.largeTitle, weight: .regular))
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 32)
                        }
                        ForEach(visibleChat){item in
                            VStack(alignment:.leading,spacing:12) {
                                if item.role == "user" {
                                    HStack(alignment:.top,spacing:0) {
                                        Spacer(minLength:32)
                                        Text(item.text)
                                            .font(StoryDesignTokens.body)
                                            .lineSpacing(citationTextSize*0.22)
                                            .foregroundStyle(StoryDesignTokens.onSoftSurface)
                                            .padding(.horizontal,16).padding(.vertical,12)
                                            .background(StoryDesignTokens.softSurface,in:RoundedRectangle(cornerRadius:22))
                                            .fixedSize(horizontal:false,vertical:true)
                                            .textSelection(.enabled)
                                            .accessibilityLabel("You: "+item.text)
                                    }
                                } else {
                                    StoryAnswerText(text:item.text,evidence:item.evidence ?? [],fontSize:citationTextSize,isAnswer:true) {source,_,_ in
                                        openChatRecord(source)
                                    }
                                }
                                if item.role == "assistant",let evidence=item.evidence,!evidence.isEmpty {sourceTags(evidence)}
                                if item.state == "queued", model.busy,
                                   item.id != model.sendingQuestion?.id, item.id != model.activeQuestionID {
                                    Text("Waiting for an answer…").font(.footnote)
                                }
                                if item.state == "queued",!model.busy,item.id != model.sendingQuestion?.id {Button("Retry answer"){Task{await model.reconcile(auth:auth)}}}
                            }.frame(maxWidth:.infinity,alignment:.leading).id(item.id)
                        }
                        if model.busy && showingActiveAnswer {
                            if !model.answerDraft.isEmpty {StoryAnswerText(text:model.answerDraft,evidence:model.evidence,fontSize:citationTextSize,isAnswer:true){source,_,_ in openChatRecord(source)};StoryThinkingStatus("Checking sources…")}
                            else {StoryThinkingStatus().frame(maxWidth:.infinity,alignment:.leading)}
                        }
                        Color.clear.frame(height:1).id("end")
                            .onGeometryChange(for:CGFloat.self) {geometry in
                                geometry.frame(in:.named("storyChatScroll")).maxY
                            } action: {chatContentBottom=$0}
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,20).padding(.vertical,24)
                }
                .coordinateSpace(name:"storyChatScroll")
                .onGeometryChange(for:CGFloat.self) {geometry in geometry.size.height} action: {chatViewportHeight=$0}
                .scrollDismissesKeyboard(.interactively)
                .onChange(of:model.workspace.messages.count) {_,_ in
                    if !chatHasMoreBelow {proxy.scrollTo("end",anchor:.bottom)}
                }
                .onChange(of:chatScrollRequest) {_,_ in
                    withAnimation(reduceChatMotion ? nil:.easeOut(duration:0.25)) {
                        proxy.scrollTo("end",anchor:.bottom)
                    }
                }
            }
            .background(StoryDesignTokens.canvas)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.topBarLeading){Button {chatFocused=false;showConversation=false} label:{Image(systemName:"xmark")}.accessibilityLabel("Close chat")}
                ToolbarItem(placement:.topBarTrailing){Button {chatFocused=false;showChatHistory=true} label:{Image(systemName:"clock.arrow.circlepath")}.accessibilityLabel("Chat history")}
            }
            .safeAreaInset(edge:.bottom) {
                HStack(alignment:.center) {
                    TextField(chatRecord == nil ? "What would you like to know?" : "ask anything about this record",text:$message,axis:.vertical).lineLimit(1...6).font(StoryDesignTokens.body).focused($chatFocused)
                    if let id=model.activeQuestionID,model.busy,showingActiveAnswer,message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {Button{Task{await model.stop(id,auth:auth)}}label:{Image(systemName:"stop.circle.fill").font(.title)}.accessibilityLabel("Stop answer")}
                    else {Button {
                        guard !savingDraft else { return }
                        savingDraft = true
                        let draft = message
                        let scope = chatRecord?.id
                        Task {
                            defer { savingDraft = false }
                            var provisionalID: UUID?
                            let savedID = await model.ask(draft, recordID: scope, auth: auth) { id in
                                guard showConversation, scope == chatRecord?.id else { return }
                                provisionalID = id
                                includeQuestion(id)
                                if message == draft {
                                    message = ""
                                    chatFocused = false
                                }
                                chatScrollRequest = UUID()
                            }
                            if savedID == nil, let provisionalID, visibleChatIDs.contains(provisionalID) {
                                visibleChatIDs.remove(provisionalID)
                                visibleChatIDs.remove(IncrementalRecordUpdate.stableID("story-answer:" + provisionalID.uuidString))
                                if message.isEmpty { message = draft }
                            }
                        }
                    } label:{Image(systemName:"arrow.up.circle.fill").font(.largeTitle).frame(minWidth:44,minHeight:44).contentShape(Rectangle())}.disabled(savingDraft || message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty).accessibilityLabel("Send")}
                }.tint(StoryDesignTokens.action).padding(.horizontal,16).padding(.vertical,12).background(.regularMaterial,in:RoundedRectangle(cornerRadius:28)).padding(.horizontal,20).padding(.vertical,12)
                .background {
                    VStack(spacing:0) {
                        LinearGradient(
                            stops:[
                                .init(color:StoryDesignTokens.canvas.opacity(0),location:0),
                                .init(color:StoryDesignTokens.canvas.opacity(0.55),location:0.5),
                                .init(color:StoryDesignTokens.canvas,location:1)
                            ],startPoint:.top,endPoint:.bottom
                        ).frame(height:64)
                        StoryDesignTokens.canvas
                    }
                    .padding(.top,-64)
                    .ignoresSafeArea(.container,edges:.bottom)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .overlay(alignment:.top) {
                    if chatHasMoreBelow {
                        Button {chatScrollRequest=UUID()} label: {
                            Image(systemName:"arrow.down").font(.title3.weight(.medium))
                                .foregroundStyle(StoryDesignTokens.ink).frame(minWidth:32,minHeight:32)
                        }
                        .buttonBorderShape(.circle).storyControlStyle()
                        .accessibilityLabel("Scroll to latest message")
                        .offset(y:-52)
                    }
                }
            }
            .navigationDestination(for: StoryRoute.self) { route in
                StoryFolderDestination(route: route, store: appModel.store, home: appModel.home, summaries: { AnyView(summariesList) }, carePlan: { AnyView(currentPlan) })
                    .environment(\.storyRouter, chatRouter)
            }
            .navigationDestination(item: $citedPassage) { source in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(verbatim: source.text).textSelection(.enabled)
                        ForEach(citedDetails([source])) { detail in
                            NavigationLink {
                                HealthFactDetailView(factID: detail.factID, preferredEntryID: detail.id,
                                    model: appModel.health, home: appModel.home, store: appModel.store)
                            } label: {
                                StorySourceTag(title: detail.entry.recordDetailHeading,
                                               systemImage: SummaryCategoryIcon(title: detail.entry.category.displayTitle).icon)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding()
                }.storyLoadIn().navigationTitle("Cited passage")
            }
            .alert("No linked record", isPresented: $missingChatRecord) { Button("OK") {} }
            .sheet(isPresented:$showChatHistory) {
                NavigationStack {
                    List {
                        if !model.didLoadStory {
                            if model.initialStoryLoadFailed { Button("Retry loading history"){Task{await model.reload()}} }
                            else { StoryLoadingPlaceholder(label:"Loading chat history",rows:3) }
                        } else if !model.workspace.messages.contains(where:{$0.role=="user" && $0.scopeRecordID == chatRecord?.id}) {
                            Text("Your conversations will appear here.").foregroundStyle(StoryDesignTokens.secondaryInk)
                        }
                        ForEach(model.workspace.messages.filter{$0.role=="user" && $0.scopeRecordID == chatRecord?.id}.reversed()) {question in
                            Button {selectHistory(question)} label: {
                                VStack(alignment:.leading,spacing:6) {
                                    Text(question.text).font(StoryDesignTokens.body)
                                        .foregroundStyle(StoryDesignTokens.ink).lineLimit(2)
                                    Text(question.createdAt.formatted(date:.abbreviated,time:.shortened))
                                        .font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                                }
                                .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                                .padding(.vertical,8).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Color.clear)
                        }
                    }
                    .listStyle(.plain).scrollContentBackground(.hidden)
                    .background(StoryDesignTokens.canvas)
                    .storyLoadIn(ready: model.didLoadStory || model.initialStoryLoadFailed).navigationTitle("Chat history").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement:.topBarLeading) {
                            Button {showChatHistory=false} label:{Image(systemName:"xmark")}
                                .accessibilityLabel("Close chat history")
                        }
                    }
                }
                .presentationBackground(StoryDesignTokens.canvas)
                .presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
            }
        }
    }
    private func narrativeParagraphs(_ section:String)->some View {
        VStack(alignment:.leading,spacing:12) {
                ForEach(model.workspace.blocks.filter{($0.section ?? "story") == section}){block in
                    if !block.suppressed {
                        VStack(alignment:.leading) {
                            TextEditor(text:Binding(get:{model.workspace.blocks.first(where:{$0.id == block.id})?.text ?? block.text},set:{model.edit(block,text:$0,auth:auth)})).frame(minHeight:90).scrollContentBackground(.hidden).accessibilityLabel("Edit story paragraph")
                            HStack {
                                Button {Task{sourceChoices=(try? await model.store.storySources(factIDs:block.factIDs,correctionRecordID:block.correctionRecordID)) ?? [];showSourceChoices=true}} label: { StorySourceTag(title: "Sources") }.buttonStyle(.plain).disabled(block.factIDs.isEmpty && block.correctionRecordID == nil)
                                if block.patientWritten {Text("Your words").font(StoryDesignTokens.font(.caption)).foregroundStyle(StoryDesignTokens.secondaryInk)}
                                if block.evidenceChanged {Text("Sources changed").font(StoryDesignTokens.font(.caption))}
                            }
                        }
                    }
                }
                Button("Add a paragraph",systemImage:"plus"){Task{await model.action{_ = try await model.store.addStoryBlock(section:section)}}}
        }
    }
    private func prepareCheckIn() async {
        guard model.workspace.checkInsEnabled,model.workspace.lastCheckInDay != day,!adoptedActions.isEmpty else {return}
        showCheckIn=true
        await model.action{try await model.store.setStoryCheckIn(enabled:true,day:day)}
    }
    private var actions:[HealthCarePlan.Action]{appModel.health.carePlans.flatMap(\.actions)}
    private func adopted(_ action:HealthCarePlan.Action)->Bool {
        if let event=model.workspace.careEvents.last(where:{($0.actionID == action.id || !Set($0.factIDs ?? []).isDisjoint(with:Set(action.factIDs))) && $0.kind != "progress"}) {return event.kind == "adopted"}
        return appModel.health.facts.contains{action.factIDs.contains($0.id) && $0.preference.actionStatus == .current}
    }
    private var adoptedActions:[HealthCarePlan.Action]{actions.filter{adopted($0)}}
    private var summariesList: some View {
        List {
            Button { showPractitionerFromList=true } label: {
                summaryListRow("Practitioner summary", symbol: "doc.text")
                    .overlay(alignment: .trailing) {
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                            .foregroundStyle(StoryDesignTokens.secondaryInk).accessibilityHidden(true)
                    }
            }
            .listRowBackground(StoryDesignTokens.canvas)
            NavigationLink(value:StoryRoute.carePlan) {
                summaryListRow("Care plan summary", symbol: "list.bullet.clipboard")
            }
            .listRowBackground(StoryDesignTokens.canvas)
        }
        .listStyle(.plain)
        .storyListCanvas()
        .navigationTitle("Summaries")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented:$showPractitionerFromList) {
            StoryTemplateShareView(home:appModel.home,records:model.records,store:appModel.store,job:sharing,embedded:true)
        }
    }

    private func summaryListRow(_ title: String, symbol: String) -> some View {
        HStack(spacing: 16) {
            StoryRecordIcon(symbol: symbol)
            Text(title).font(StoryDesignTokens.font(.title3, weight: .semibold))
                .foregroundStyle(StoryDesignTokens.ink)
            Spacer(minLength: 16)
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var currentPlan:some View {
        if model.didLoadStory {
            loadedPlan
        }
        else if model.initialStoryLoadFailed {Button("Retry loading care plan"){Task{await model.reload()}}}
        else {StoryLoadingPlaceholder(label:"Loading care plan",rows:3).padding()}
    }
    private var loadedPlan: some View {
        let saved=sharing.summary ?? model.workspace.sharedSummary
        let overview=saved.map(PractitionerCarePlan.init(summary:))
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                Text("Care plan summary")
                    .font(StoryDesignTokens.pageTitle)
                    .accessibilityAddTraits(.isHeader)

                if sharing.generating { StoryThinkingStatus(sharing.generationStatus) }
                if let error=sharing.error {
                    Text(error).foregroundStyle(StoryDesignTokens.secondaryInk)
                }
                VStack(alignment: .leading, spacing: 12) {
                    careSectionHeading("Following now")
                    if currentCarePlans.isEmpty {
                        Text("Actions you choose to follow will appear here.")
                            .font(StoryDesignTokens.body).foregroundStyle(StoryDesignTokens.secondaryInk)
                    } else {
                        carePlanGroups(currentCarePlans, following: true)
                    }
                }

                if let saved,let overview,!overview.groups.isEmpty {
                    Divider()
                    careOverview(overview,summary:saved)
                }

                if !recordedCarePlans.isEmpty || (currentCarePlans.isEmpty && overview?.groups.isEmpty != false) {
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        careSectionHeading("Recorded recommendations")
                        if recordedCarePlans.isEmpty {
                            Text("Add a visit, note or care plan to see recommendations here.")
                                .font(StoryDesignTokens.body).foregroundStyle(StoryDesignTokens.secondaryInk)
                        } else {
                            Text("Not marked as part of your current plan.")
                                .font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                            if overview?.groups.isEmpty == false {
                                DisclosureGroup("Original details",isExpanded:$showRecordedRecommendations) {
                                    carePlanGroups(recordedCarePlans,following:false).padding(.top,12)
                                }.tint(StoryDesignTokens.ink)
                            } else {
                                carePlanGroups(recordedCarePlans, following: false)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            if !model.records.contains(where: { $0.capture?.isDraft != true }) {
                Button { folderRouter.newCapture() } label: {
                    Label("Add your first record", systemImage: "plus")
                        .font(StoryDesignTokens.label)
                        .foregroundStyle(StoryDesignTokens.onAction)
                        .frame(maxWidth: .infinity, minHeight: StoryDesignTokens.controlHeight)
                }
                .storyControlStyle(prominent: true)
                .padding(.horizontal).padding(.vertical, 8)
            }
        }
        .foregroundStyle(StoryDesignTokens.ink)
        .background(StoryDesignTokens.canvas)
        .storyLoadIn()
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                Button(sharing.operationID == nil ? "Regenerate summary":"Retry unfinished summary",systemImage:"arrow.clockwise") {
                    sharing.start(auth:auth,retryUnfinished:true)
                }.labelStyle(.iconOnly)
                    .disabled(sharing.generating || !sharing.restored || !auth.isSignedIn || (model.records.isEmpty && sharing.operationID == nil))
            }
            ToolbarItem(placement:.topBarTrailing) {
                Button("Share care plan",systemImage:"square.and.arrow.up") { shareCarePlan() }
                    .labelStyle(.iconOnly)
                    .disabled(currentCarePlans.isEmpty && recordedCarePlans.isEmpty && overview?.groups.isEmpty != false)
            }
        }
        .sheet(item:$carePlanPDF) { item in StorySummaryPDFPreview(item:item) }
    }

    private func shareCarePlan() {
        let saved=sharing.summary ?? model.workspace.sharedSummary
        var lines:[String]=[]
        func appendPlans(_ plans:[HealthCarePlan],following:Bool) {
            for plan in plans {
                lines.append("### "+HealthStoryText.displayName(plan.title))
                for action in plan.actions where adopted(action) == following {
                    lines.append("- "+action.text)
                    for (label,value) in [("When",action.timing),("Context",action.context),("Who",action.owner)] {
                        if let value,!value.isEmpty {lines.append(label+": "+value)}
                    }
                    if !following,action.status != "Current" {lines.append(action.status)}
                }
            }
        }
        if !currentCarePlans.isEmpty {
            lines.append("## Following now")
            appendPlans(currentCarePlans,following:true)
        }
        if let saved {
            let overview=PractitionerCarePlan(summary:saved)
            if !overview.groups.isEmpty {lines.append("## Treatments & next steps")}
            for group in overview.groups {
                lines.append("### "+group.title)
                for item in group.items {
                    lines.append("- "+item.note+(item.date.map{" ("+$0+")"} ?? ""))
                }
            }
        }
        if !recordedCarePlans.isEmpty {
            lines.append("## Recorded recommendations")
            lines.append("Not marked as part of your current plan.")
            appendPlans(recordedCarePlans,following:false)
        }
        do {
            let data=try StorySummaryPDF.render(text:lines.joined(separator:"\n"),title:"Care plan summary",generatedAt:saved?.generatedAt ?? Date(),patientName:sharing.patientName,typography:StoryDesignTokens.summaryPDFTypography)
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let url=folder.appendingPathComponent("Care Plan Summary.pdf")
            try data.write(to:url,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
            guard let document=PDFDocument(data:data),document.pageCount>0 else {throw StoryEditError.invalidMutation}
            carePlanPDF=StorySummaryPreviewItem(url:url,document:document,share:false)
        } catch {sharing.error="The PDF couldn’t be prepared. Your care plan is still saved."}
    }

    private func careOverview(_ overview:PractitionerCarePlan,summary:StorySharedSummary)->some View {
        VStack(alignment:.leading,spacing:20) {
            VStack(alignment:.leading,spacing:6) {
                careSectionHeading("Treatments & next steps")
                Text("From your practitioner summary · "+summary.generatedAt.formatted(date:.abbreviated,time:.omitted))
                    .font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
            }
            ForEach(overview.groups) { group in
                VStack(alignment:.leading,spacing:10) {
                    Text(group.title).font(StoryDesignTokens.label).accessibilityAddTraits(.isHeader)
                    ForEach(group.items) { item in
                        HStack(alignment:.top,spacing:10) {
                            Text("•").font(StoryDesignTokens.body).accessibilityHidden(true)
                            VStack(alignment:.leading,spacing:6) {
                                Text(item.note).font(StoryDesignTokens.body).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                                if let date=item.date {
                                    Text(date).font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                                }
                                if !item.citationIDs.isEmpty {
                                    Button {
                                        sourceChoices=summary.evidence.filter{item.citationIDs.contains($0.id)}
                                        showSourceChoices=true
                                    } label: {
                                        StorySourceTag(title: "Sources")
                                    }.buttonStyle(.plain)
                                        .accessibilityLabel("Sources for "+group.title)
                                }
                            }.frame(maxWidth:.infinity,alignment:.leading)
                        }
                    }
                }
                if group.id != overview.groups.last?.id {Divider()}
            }
            Button("View practitioner summary",systemImage:"doc.text") {showCareOverviewSummary=true}
                .font(StoryDesignTokens.caption)
        }
        .sheet(isPresented:$showCareOverviewSummary) {
            StoryTemplateShareView(home:appModel.home,records:model.records,store:appModel.store,job:sharing)
                .environmentObject(auth)
        }
    }

    private func careSectionHeading(_ title: String) -> some View {
        Text(title).font(StoryDesignTokens.sectionHeading).accessibilityAddTraits(.isHeader)
    }

    private func carePlanGroups(_ plans: [HealthCarePlan], following: Bool) -> some View {
        ForEach(plans) { plan in
            if plan.id != plans.first?.id { Divider() }
            carePlanGroup(plan, following: following)
        }
    }

    // Adoption comes only from saved patient status/events, never inferred from a recommendation.
    private var currentCarePlans:[HealthCarePlan] {
        appModel.health.carePlans.filter{!$0.fictional && $0.actions.contains(where:adopted)}
    }
    private var recordedCarePlans:[HealthCarePlan] {
        appModel.health.carePlans.filter{!$0.fictional && $0.actions.contains{!adopted($0)}}
    }
    private func carePlanGroup(_ plan:HealthCarePlan,following:Bool)->some View {
        VStack(alignment:.leading,spacing:20) {
            VStack(alignment:.leading,spacing:6) {
                Text(HealthStoryText.displayName(plan.title)).font(StoryDesignTokens.label).accessibilityAddTraits(.isHeader)
                if let practitioner=plan.practitioner,!practitioner.isEmpty {
                    Text(practitioner).font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                }
                if !plan.conditionNames.isEmpty {
                    Text(plan.conditionNames.map{HealthStoryText.displayName($0)}.joined(separator:" · "))
                        .font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                }
            }
            ForEach(CarePlanBucket.allCases,id:\.self) {bucket in
                let grouped=plan.actions.filter{$0.bucket == bucket && adopted($0) == following}
                if !grouped.isEmpty {
                    VStack(alignment:.leading,spacing:8) {
                        Text(bucket == .carePlan ? "Actions":bucket == .followUp ? "Follow-up":"Considerations")
                            .font(StoryDesignTokens.label).accessibilityAddTraits(.isHeader)
                        ForEach(Array(grouped.enumerated()),id:\.element.id) {index,action in
                            if index > 0 {Divider()}
                            careRow(action,plan:plan,following:following)
                        }
                    }
                }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }
    private func careRow(_ action:HealthCarePlan.Action,plan:HealthCarePlan,following:Bool)->some View {
        VStack(alignment:.leading,spacing:8) {
            Text(action.text).font(StoryDesignTokens.font(.body, weight: .medium)).fixedSize(horizontal:false,vertical:true)
            if let timing=action.timing,!timing.isEmpty {
                careContext("When",value:timing)
            }
            if let context=action.context,!context.isEmpty {
                careContext("Context",value:context)
            }
            if let owner=action.owner,!owner.isEmpty {
                careContext("Who",value:owner)
            }
            ForEach(action.metadata.filter{$0.hasPrefix("Reminder:")},id:\.self) {
                Text($0).font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
            }
            if !following,action.status != "Current" {Text(action.status).font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)}
            if let id = plan.sourceSessionID, appModel.health.snapshot.sessions.contains(where: { $0.id == id }) {
                NavigationLink(value: StoryRoute.record(id)) {
                    StorySourceTag(title: "Recommendation")
                }
                .accessibilityLabel("Open original record for "+action.text)
                .buttonStyle(.borderless)
            }
        }.padding(.vertical,6)
    }
    private func careContext(_ label:String,value:String)->some View {
        (Text(label+": ").fontWeight(.medium)+Text(value))
            .font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
            .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
    }

}
private struct OverviewButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.85 : 1)
    }
}

private struct StoryOverviewAccordion: View {
    let text: String
    @ScaledMetric(relativeTo: .body) private var fontSize = StoryDesignTokens.bodyBaseSize
    @State private var overflows = false
    @State private var expanded = false

    private func toggleOverview() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        if #available(iOS 18.0, *) {
            transaction.scrollContentOffsetAdjustmentBehavior = .disabled
        }
        withTransaction(transaction) { expanded.toggle() }
    }

    private var paragraph: some View {
        Text(verbatim: text)
            .font(StoryDesignTokens.body)
            .foregroundStyle(StoryDesignTokens.ink)
            .lineSpacing(StoryDesignTokens.readingLineSpacing(for: fontSize))
            .multilineTextAlignment(.leading)
    }

    var body: some View {
        Group {
            if overflows {
                Button {
                    toggleOverview()
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        paragraph
                            .lineLimit(expanded ? nil : 4)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                            .mask {
                                if expanded { Color.black }
                                else {
                                    LinearGradient(stops: [.init(color: .black, location: 0.72),
                                                           .init(color: .black.opacity(0.45), location: 1)],
                                                   startPoint: .top, endPoint: .bottom)
                                }
                            }
                        Text(expanded ? "Show less" : "More")
                            .font(StoryDesignTokens.font(.subheadline, weight: .medium))
                            .foregroundStyle(StoryDesignTokens.action)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OverviewButtonStyle())
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            } else {
                paragraph.lineLimit(4).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            paragraph.lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .onPreferenceChange(Text.LayoutKey.self) { layouts in
                    overflows = (layouts.first?.layout.count ?? 0) > 4
                }
                .hidden().accessibilityHidden(true).allowsHitTesting(false)
        }
        .onChange(of: text) { _, _ in expanded = false }
    }
}

struct StoryRecordsList:View {
    @ObservedObject var home:HomeViewModel
    var narrative:String?
    var showFirstRecordGuide = false
    var retryStoryLoad:(() -> Void)?
    var summaryStatus:String? = nil
    var shareStory: () -> Void = {}
    var reloadStory: () async -> Void = {}
    @EnvironmentObject private var health: HealthSummaryModel
    @State private var pendingDeletion: Session?
    @State private var deletingRecordIDs: Set<UUID> = []
    @State private var deletionTask: Task<Void, Never>?
    @State private var refreshTask: Task<Void, Never>?
    @State private var refreshPending = false
    @State private var deletionError: String?

    private var carePlanLabel: some View {
        HStack(spacing: 12) {
            StoryRecordIcon(symbol: "list.bullet.clipboard")
                .saturation(showFirstRecordGuide ? 0 : 1)
                .opacity(showFirstRecordGuide ? 0.65 : 1)
            Text("Summaries").font(StoryDesignTokens.label)
                .foregroundStyle(showFirstRecordGuide ? StoryDesignTokens.secondaryInk : StoryDesignTokens.ink)
        }
        .frame(maxWidth: .infinity, minHeight: StoryDesignTokens.controlHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    var body:some View {
        List {
            Section {
                if showFirstRecordGuide { StoryEmptyOverview() }
                else if let narrative {
                    StoryOverviewAccordion(text: narrative.isEmpty ? "Your overview will appear here as your records are organized." : narrative)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .listRowSeparator(.hidden).listRowBackground(StoryDesignTokens.canvas)
                } else if let retryStoryLoad { Button("Retry loading overview",action:retryStoryLoad) }
                else {StoryLoadingPlaceholder(label:"Loading overview", rows: 2, layout: .narrative).listRowSeparator(.hidden)}
                NavigationLink(value: StoryRoute.summaries) { carePlanLabel }
                    .accessibilityHint("View your practitioner and care plan summaries")
                .listRowSeparator(.hidden).listRowBackground(StoryDesignTokens.canvas)
            }
            if let summaryStatus {
                Button(action:shareStory){
                    HStack {
                        if summaryStatus.hasPrefix("Preparing ") { StoryThinkingStatus(summaryStatus) }
                        else { Label(summaryStatus,systemImage:"doc.text").font(StoryDesignTokens.label) }
                        Spacer()
                        Image(systemName:"chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(StoryDesignTokens.secondaryInk)
                    }.frame(minHeight:44).contentShape(Rectangle())
                }.accessibilityHint("Open share summary")
                    .listRowBackground(StoryDesignTokens.canvas)
            }
            if home.revision == 0 {
                if home.initialLoadFailed {Button("Retry loading records"){Task{await home.loadSessions()}}}
                else {StoryLoadingPlaceholder(label:"Loading records", rows:4).listRowSeparator(.hidden)}
            }
            if showFirstRecordGuide { Section("Records") { StoryEmptyRecord() } }
            StoryTimelineSections(records: home.sessions.filter { !deletingRecordIDs.contains($0.id) }) { record in
                pendingDeletion = record
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(StoryDesignTokens.canvas)
        .storyLoadIn(ready: (narrative != nil || retryStoryLoad != nil) && (home.revision > 0 || home.initialLoadFailed))
        .onChange(of: narrative != nil && home.revision > 0, initial: true) { _, ready in
            if ready { FounderLoadAudit.mark("home-content-ready") }
        }
        .alert("Delete this record and its original files?", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { record in
            Button("Delete record", role: .destructive) { delete(record) }
            Button("Cancel", role: .cancel) {}
        } message: { record in
            Text("“\(record.displayTitle)” will be removed along with its original files and summary details.")
        }
        .alert("Couldn’t delete record", isPresented: Binding(
            get: { deletionError != nil }, set: { if !$0 { deletionError = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(deletionError ?? "")
        }
    }

    private func delete(_ record: Session) {
        pendingDeletion = nil
        guard deletingRecordIDs.insert(record.id).inserted else { return }
        let previous = deletionTask
        deletionTask = Task {
            // Keep store writes and Home list reloads in confirmation order.
            await previous?.value
            home.errorMessage = nil
            await home.delete(session: record)
            if let error = home.errorMessage {
                deletionError = error
                await home.loadSessions()
            }
            deletingRecordIDs.remove(record.id)
            if deletingRecordIDs.isEmpty {
                deletionTask = nil
                refreshAfterDeletion()
            }
        }
    }

    private func refreshAfterDeletion() {
        refreshPending = true
        guard refreshTask == nil else { return }
        refreshTask = Task(priority: .utility) {
            defer { refreshTask = nil }
            // A deletion can finish during a refresh. Reconcile the latest records once more.
            while refreshPending && deletingRecordIDs.isEmpty {
                refreshPending = false
                await health.refresh()
                await reloadStory()
            }
        }
    }
}
struct StoryRecordEditor:View {
    let record:Session;let store:SessionStore
    @ObservedObject var home:HomeViewModel
    @EnvironmentObject private var health:HealthSummaryModel
    @EnvironmentObject private var auth:KindeAuthManager
    @State private var loaded=false
    @State private var pendingSave:Task<Void,Never>?
    @State private var text="";@State private var revisions:[StorySourceRevision]=[];@State private var error:String?;@State private var saved=false
    var body:some View {ScrollView{VStack(alignment:.leading,spacing:16){if !loaded { StoryLoadingPlaceholder(label: "Loading record text", rows: 2, layout: .narrative) } else { TextEditor(text:$text).frame(minHeight:350).accessibilityLabel("Record text")
            .onChange(of:text){_,value in
                guard loaded else {return};saved=false;pendingSave?.cancel()
                pendingSave=Task{do{try await store.saveStorySourceDraft(record.id,text:value);try await Task.sleep(nanoseconds:2_000_000_000);try Task.checkCancellation();await commit(value)}catch is CancellationError {}catch{self.error=error.localizedDescription}}
            }
        Text("Writing saves on this device immediately. Health details update after you pause typing.").font(StoryDesignTokens.font(.caption)).foregroundStyle(StoryDesignTokens.secondaryInk)
        Button("Done editing"){pendingSave?.cancel();let value=text;Task{await commit(value)}}
        if saved {Text("Correction saved. Your original is preserved.")}
        NavigationLink("Open original and attachments"){SessionDetailView(session:record,store:store,home:home,initialTab:.source)}
        DisclosureGroup("Text history"){ForEach(revisions.reversed()){revision in VStack(alignment:.leading){Text(revision.createdAt.formatted()).font(StoryDesignTokens.font(.caption));Text(revision.patientEdited ? "Patient-corrected text":"Original text").font(StoryDesignTokens.font(.caption, weight: .bold));Text(revision.text).textSelection(.enabled);Button("Restore this text"){text=revision.text}}}}
        if let error {Text(error).foregroundStyle(StoryDesignTokens.action)}
    }}.padding()}.storyLoadIn(ready: loaded).navigationTitle(record.displayTitle).task{let workspace=try? await store.storyWorkspace();text=workspace?.sourceDrafts?[record.id.uuidString] ?? record.transcript;revisions=workspace?.sources.filter{$0.recordID==record.id} ?? [];loaded=true}}
    private func commit(_ value:String) async {
        do {
            try await store.reviseStorySource(record.id,text:value);saved=true
            revisions=try await store.storyWorkspace().sources.filter{$0.recordID==record.id}
            await health.refresh()
            guard auth.isSignedIn else {return}
            let transport=await auth.openAIChatTransport(byokFallback:"")
            await health.updateHealthStory(transport:transport,onDevice:false,explicitlyRequested:true)
        }catch{self.error=error.localizedDescription}
    }

}

// A native text layout keeps each rounded citation attachment atomic when wrapping.
private struct StoryAnswerText:UIViewRepresentable {
    let text:String
    let evidence:[StoryEvidence]
    let fontSize:CGFloat
    let isAnswer:Bool
    let openSource:(StoryEvidence,CGRect,CGFloat)->Void
    @Environment(\.colorScheme) private var colorScheme
    func makeCoordinator()->Coordinator {Coordinator(self)}
    func makeUIView(context:Context)->UITextView {
        let view=UITextView()
        view.isEditable=false;view.isSelectable=true;view.isScrollEnabled=false
        view.backgroundColor = .clear;view.textContainerInset = .zero;view.textContainer.lineFragmentPadding=0
        view.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        view.delegate=context.coordinator
        return view
    }
    func updateUIView(_ view:UITextView,context:Context) {
        context.coordinator.parent=self
        let traits=UITraitCollection(userInterfaceStyle:colorScheme == .dark ? .dark:.light)
        let font=StoryDesignTokens.readingFont(size: fontSize)
        let paragraph=NSMutableParagraphStyle()
        paragraph.lineSpacing=StoryDesignTokens.readingLineSpacing(for: fontSize)
        paragraph.paragraphSpacing=fontSize*0.4
        let attributes:[NSAttributedString.Key:Any]=[.font:font,.foregroundColor:UIColor(StoryDesignTokens.ink).resolvedColor(with:traits),.paragraphStyle:paragraph]
        let result=NSMutableAttributedString(string:"")
        let raw=text as NSString
        let regex=try! NSRegularExpression(pattern:#"[\[【［]\s*(E\d+(?:\s*[,;]\s*E\d+)*)\s*[\]】］]"#)
        let matches=isAnswer ? regex.matches(in:text,range:NSRange(location:0,length:raw.length)):[]
        var offset=0
        var citationNumbers:[String:Int]=[:]
        for match in matches {
            result.append(NSAttributedString(string:raw.substring(with:NSRange(location:offset,length:match.range.location-offset)),attributes:attributes))
            let ids=raw.substring(with:match.range(at:1)).components(separatedBy:CharacterSet(charactersIn:",; "))
            var seen:Set<String>=[]
            for source in ids.compactMap({id in evidence.first(where:{$0.id==id})}) where seen.insert(source.id).inserted {
                if citationNumbers[source.id] == nil {citationNumbers[source.id]=citationNumbers.count+1}
                let tagFont=StoryDesignTokens.readingFont(size: max(12,fontSize*0.75))
                let label=String(citationNumbers[source.id]!) as NSString
                let labelSize=label.size(withAttributes:[.font:tagFont])
                let diameter=max(24,ceil(max(labelSize.width,labelSize.height)+8))
                let size=CGSize(width:diameter,height:diameter)
                let image=UIGraphicsImageRenderer(size:size).image {_ in
                    UIColor(StoryDesignTokens.softSurface).resolvedColor(with:traits).setFill()
                    UIBezierPath(ovalIn:CGRect(origin:.zero,size:size)).fill()
                    label.draw(at:CGPoint(x:(diameter-labelSize.width)/2,y:(diameter-labelSize.height)/2),
                               withAttributes:[.font:tagFont,.foregroundColor:UIColor(StoryDesignTokens.ink).resolvedColor(with:traits)])
                }
                let attachment=NSTextAttachment();attachment.image=image
                attachment.bounds=CGRect(x:0,y:(font.capHeight-diameter)/2,width:diameter,height:diameter)
                let tag=NSMutableAttributedString(attachment:attachment)
                tag.addAttribute(.paragraphStyle,value:paragraph,range:NSRange(location:0,length:tag.length))
                tag.addAttribute(.link,value:URL(string:"story-source://citation/"+source.id)!,range:NSRange(location:0,length:tag.length))
                result.append(NSAttributedString(string:"\u{00a0}",attributes:attributes))
                result.append(tag)
            }
            offset=NSMaxRange(match.range)
        }
        result.append(NSAttributedString(string:raw.substring(from:offset),attributes:attributes))
        if !view.attributedText.isEqual(to:result) {view.attributedText=result;view.invalidateIntrinsicContentSize()}
    }
    func sizeThatFits(_ proposal:ProposedViewSize,uiView:UITextView,context:Context)->CGSize? {
        guard let width=proposal.width,width>0 else{return nil}
        return uiView.sizeThatFits(CGSize(width:width,height:.greatestFiniteMagnitude))
    }
    final class Coordinator:NSObject,UITextViewDelegate {
        var parent:StoryAnswerText
        init(_ parent:StoryAnswerText){self.parent=parent}
        func textView(_ textView:UITextView,shouldInteractWith URL:URL,in characterRange:NSRange,interaction:UITextItemInteraction)->Bool {
            if URL.scheme=="story-source",let source=parent.evidence.first(where:{$0.id==URL.lastPathComponent}),
               let start=textView.position(from:textView.beginningOfDocument,offset:characterRange.location),
               let end=textView.position(from:start,offset:characterRange.length),
               let range=textView.textRange(from:start,to:end) {
                let anchor=textView.firstRect(for:range)
                var available:CGFloat=300
                if let window=textView.window {
                    let position=textView.convert(anchor,to:window)
                    let above=position.minY-window.safeAreaInsets.top-64
                    let below=window.bounds.height-window.safeAreaInsets.bottom-position.maxY-100
                    available=max(120,min(360,max(above,below)-24))
                }
                parent.openSource(source,anchor,available)
            }
            return false
        }
    }
}

/// A single generated document; the share sheet is the only step that sends it elsewhere.
private struct StoryFirstRecordCapture: View {
    let store: SessionStore
    @ObservedObject var home: HomeViewModel
    @EnvironmentObject private var auth: KindeAuthManager
    @Environment(\.dismiss) private var dismiss
    @State private var record: Session = {
        var value = Session(transcript: "", inputType: .document, sourceAssets: [])
        value.capture = RecordCapture()
        return value
    }()
    var body: some View {
        StoryCaptureView(record: record, store: store, home: home, auth: auth, importDocument: false) { _ in
            dismiss()
        }
    }
}

private struct StoryTemplateShareView:View {
    private struct ReportInput: Equatable, Sendable {
        let summary: StorySharedSummary?
        let patientName: String
    }
    private struct PreparedReport: Sendable {
        let input: ReportInput
        let presentation: FounderSummaryPresentation
        let datesByBlock: [Int: [String]]
        let sourceRecordsByText: [String: Set<UUID>]
    }

    @ObservedObject var home:HomeViewModel
    let records:[Session]
    let store:SessionStore
    @ObservedObject var job:StorySummaryGeneration
    var embedded = false
    @State private var addingFirstRecord = false
    @EnvironmentObject private var auth:KindeAuthManager
    @Environment(\.dismiss) private var dismiss
    @State private var pdfPreview:StorySummaryPreviewItem?
    @State private var preparedReport: PreparedReport?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let template=StorySummaryTemplate.practitioner
    private var hasRecords: Bool { home.sessions.contains { $0.capture?.isDraft != true } }
    var body:some View {
        Group {
            if embedded { summaryContent }
            else { NavigationStack { summaryContent } }
        }
    }
    private var summaryContent: some View {
        let reportInput = ReportInput(summary: job.summary, patientName: job.patientName)
        return ScrollView {
                LazyVStack(alignment:.leading,spacing:20) {
                    VStack(alignment:.leading,spacing:6) {
                        Text(template.title).font(StoryDesignTokens.pageTitle).accessibilityAddTraits(.isHeader)
                        if job.summary != nil || hasRecords { TextField("Patient name",text:Binding(get:{job.patientName},set:{job.patientName=$0;job.nameEdited=true})).font(StoryDesignTokens.label)
                            .textContentType(.name).disabled(job.generating)
                            .onSubmit {job.savePatientName()} }
                    }
                    if job.generating {
                        StoryThinkingStatus(job.generationStatus)
                        Button("Stop"){Task{await job.stop(auth:auth)}}.disabled(job.operationID == nil)
                    }
                    if let error=job.error {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(error).foregroundStyle(StoryDesignTokens.secondaryInk).accessibilityAddTraits(.isStaticText)
                            if job.operationID != nil && !job.generating {
                                Button("Retry unfinished summary", systemImage: "arrow.clockwise") {
                                    job.start(auth: auth, retryUnfinished: true)
                                }.disabled(!auth.isSignedIn || !job.restored)
                            }
                        }
                    }
                    if let summary=job.summary, let report=preparedReport,
                       report.input.summary?.generatedAt == summary.generatedAt {
                        if job.generating || job.operationID != nil {
                            Text("Previously saved summary").font(StoryDesignTokens.section)
                        }
                        let abnormalLabs = (summary.labReadings ?? []).filter { $0.abnormalLabel != nil }
                        let blocks = report.presentation.blocks
                        ForEach(Array(blocks.enumerated()),id:\.offset) {index,block in
                            switch block {
                            case let .heading(title,level):
                                Text(title).font(level==2 ? StoryDesignTokens.sectionHeading:StoryDesignTokens.section).padding(.top,level==2 ? 12:4).accessibilityAddTraits(.isHeader)
                                if level == 2, title == "Labs & Investigations" {
                                    ForEach(StoryLabSeries.grouped(abnormalLabs)) { series in
                                        NavigationLink {
                                            List(series.readings) { reading in
                                                VStack(alignment: .leading, spacing: 6) {
                                                    Text(reading.dateLabel).font(StoryDesignTokens.caption)
                                                    labValue(reading, history: summary.labReadings ?? []).font(StoryDesignTokens.section)
                                                    if !reading.interval.isEmpty { Text("Reference range " + reading.interval) }
                                                    if let source = records.first(where: { $0.id == reading.recordID }) {
                                                        NavigationLink("Open original record") {
                                                            SessionDetailView(session: source, store: store, home: home, initialTab: .source)
                                                        }
                                                    }
                                                }
                                            }
                                            .font(StoryDesignTokens.body).foregroundStyle(StoryDesignTokens.ink)
                                            .storyListCanvas().navigationTitle(series.latest.name)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 6) {
                                                Text(series.title).font(StoryDesignTokens.section)
                                                HStack {
                                                    labValue(series.latest, history: summary.labReadings ?? []).font(StoryDesignTokens.label)
                                                    Spacer()
                                                    Image(systemName: "chevron.right").font(.caption)
                                                }
                                                Text(series.latest.dateLabel).font(StoryDesignTokens.caption)
                                                if !series.latest.interval.isEmpty {Text("Reference range " + series.latest.interval).font(StoryDesignTokens.caption)}
                                            }.frame(maxWidth: .infinity, alignment: .leading)
                                        }.buttonStyle(.plain)
                                        Divider()
                                    }
                                }
                            case let .bullet(text):
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("•").accessibilityHidden(true)
                                    VStack(alignment:.leading,spacing:4) {
                                        Text(StorySummaryDocument.displayNote(text,after:index > 0 ? blocks[index-1] : nil)).textSelection(.enabled)
                                        let dates = report.datesByBlock[index] ?? []
                                        if !dates.isEmpty { Label(dates.joined(separator:" · "),systemImage:"calendar").font(StoryDesignTokens.caption).foregroundStyle(.secondary) }
                                        sourceLinks(for: text, report: report)
                                    }
                                }.font(StoryDesignTokens.body)
                            case let .paragraph(text):
                                Text(text).font(StoryDesignTokens.body).textSelection(.enabled)
                            case let .table(headers, rows) where headers == FounderSummaryPresentation.medicationHeaders || headers == FounderSummaryPresentation.planHeaders:
                                ForEach(rows.indices, id: \.self) { index in
                                    let cells = rows[index]
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(cells[0]).font(StoryDesignTokens.label)
                                        ForEach(1..<cells.count, id: \.self) { column in
                                            if cells[column] != "—" { Text(headers[column] + ": " + cells[column]) }
                                        }
                                        sourceLinks(for: cells.joined(separator: "\n"), report: report)
                                        Divider()
                                    }.textSelection(.enabled)
                                }
                            case let .table(headers, rows) where headers == FounderSummaryPresentation.coordinationHeaders:
                                ForEach(rows.indices, id: \.self) { index in
                                    let cells = rows[index]
                                    if cells.count == headers.count {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(cells[0]).font(StoryDesignTokens.label)
                                            if cells[1] != "—" { Text(cells[1]).font(StoryDesignTokens.body) }
                                            if cells[2] != "—" {
                                                Text(headers[2]).font(StoryDesignTokens.caption).foregroundStyle(.secondary)
                                                Text(cells[2]).font(StoryDesignTokens.body)
                                            }
                                            sourceLinks(for: cells.joined(separator: "\n"), report: report)
                                            Divider()
                                        }.textSelection(.enabled)
                                    }
                                }
                            case let .table(headers,rows) where headers == FounderSummaryPresentation.conditionHeaders && rows.allSatisfy({ $0.count == headers.count }):
                                conditionTable(rows, report: report)
                            case let .table(headers,rows):
                                LazyVStack(alignment: .leading, spacing: 12) {
                                    ForEach(rows.indices, id: \.self) { row in
                                        let cells = rows[row]
                                        VStack(alignment: .leading, spacing: 6) {
                                            if headers.first == "When", cells.count == 2 {
                                                Text(cells[0]).font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                                                Text(cells[1]).font(StoryDesignTokens.body)
                                                sourceLinks(for: cells[1], report: report)
                                            } else if cells.count >= 2 {
                                                Text(cells[0]).font(StoryDesignTokens.label)
                                                Text(cells[1]).font(StoryDesignTokens.body)
                                                Text(cells.dropFirst(2).filter { $0 != "—" }.joined(separator: " · "))
                                                    .font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                                                sourceLinks(for: cells[0] + " — " + cells[1], report: report)
                                            }
                                        }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                                        Divider()
                                    }
                                }

                            }
                        }
                    } else if job.summary != nil || (!job.restored && auth.isSignedIn) {
                        StoryLoadingPlaceholder(label:"Loading saved summary", rows: 3, layout: .summary)
                    } else if !job.generating && !hasRecords && job.operationID == nil {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Add your first record")
                                .font(StoryDesignTokens.sectionHeading)
                            Text("Your practitioner summary brings together your records. Add a visit, note, photo or file from your health story to get started.")
                                .foregroundStyle(StoryDesignTokens.secondaryInk)
                        }
                    } else if !job.generating {
                        Text("Bring your records together into a summary you can preview and share with your care team.")
                            .foregroundStyle(StoryDesignTokens.secondaryInk)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(20)
            }
            .safeAreaInset(edge: .bottom) {
                if job.restored && !hasRecords && !job.generating && job.operationID == nil {
                    Button {
                        addingFirstRecord = true
                    } label: {
                        Label("Add your first record", systemImage: "plus")
                            .font(StoryDesignTokens.label)
                            .foregroundStyle(StoryDesignTokens.onAction)
                            .frame(maxWidth: .infinity, minHeight: StoryDesignTokens.controlHeight)
                    }
                    .storyControlStyle(prominent: true)
                    .padding(.horizontal).padding(.vertical, 8)
                } else if job.restored && job.summary == nil && !job.generating && job.operationID == nil {
                    Button { job.start(auth: auth) } label: {
                        Text("Generate summary")
                            .font(StoryDesignTokens.label)
                            .foregroundStyle(StoryDesignTokens.onAction)
                            .frame(maxWidth: .infinity, minHeight: StoryDesignTokens.controlHeight)
                    }
                    .storyControlStyle(prominent: true)
                    .disabled(!auth.isSignedIn)
                    .padding(.horizontal).padding(.vertical, 8)
                }
            }
            .sheet(isPresented: $addingFirstRecord) {
                StoryFirstRecordCapture(store: store, home: home)
            }
            .font(StoryDesignTokens.body)
            .foregroundStyle(StoryDesignTokens.ink)
            .background(StoryDesignTokens.canvas)
            .storyLoadIn(ready: job.restored || job.summary != nil || !auth.isSignedIn)
            .navigationTitle("").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embedded {
                    ToolbarItem(placement:.topBarLeading) {
                        Button {dismiss()} label:{Image(systemName:"xmark")}.accessibilityLabel("Close summary")
                    }
                }
                ToolbarItem(placement:.topBarTrailing) {
                    Button(job.operationID == nil ? "Regenerate summary" : "Retry unfinished summary",systemImage:"arrow.clockwise") {
                        job.start(auth:auth,retryUnfinished:true)
                    }.labelStyle(.iconOnly)
                        .disabled(job.generating || !auth.isSignedIn || !job.restored || (!hasRecords && job.operationID == nil))
                }
                ToolbarItem(placement:.topBarTrailing){
                    Button {
                        if let summary = job.summary { preparePDF(summary) }
                    } label: { Label("Share PDF",systemImage:"square.and.arrow.up").labelStyle(.iconOnly) }
                        .disabled(job.summary == nil)
                }
            }
            .task(id: reportInput) { await prepareReport(reportInput) }
            .onChange(of:preparedReport?.input.summary?.generatedAt,initial:true){_,date in if let date {job.markViewed(date)}}
            .sheet(item:$pdfPreview) {item in
                if item.share {HealthActivitySheet(urls:[item.url])} else {StorySummaryPDFPreview(item:item)}
            }
            .onDisappear {job.savePatientName()}
    }
    private func prepareReport(_ input: ReportInput) async {
        guard let summary = input.summary else {
            preparedReport = nil
            return
        }
        let worker = Task.detached(priority: .userInitiated) {
            let presentation = FounderSummaryPresentation(
                summary: summary,
                hasAbnormalLabs: (summary.labReadings ?? []).contains { $0.abnormalLabel != nil },
                patientName: input.patientName
            )
            let recordByEvidence = Dictionary(summary.evidence.compactMap { evidence in
                evidence.recordID.map { (evidence.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
            let sourceRecords = presentation.sources.mapValues { ids in Set(ids.compactMap { recordByEvidence[$0] }) }
            let firstDateByText = Dictionary(presentation.dates.map { (StorySummaryDocument.shareShorthand($0.text), $0) },
                                             uniquingKeysWith: { first, _ in first })
            var section: String?
            var datesByBlock: [Int: [String]] = [:]
            for (index, block) in presentation.blocks.enumerated() {
                switch block {
                case let .heading(title, level) where level == 2: section = title
                case let .bullet(text):
                    let date = firstDateByText[text].map { [$0] } ?? []
                    datesByBlock[index] = summary.dates(for: text, section: section, displayDates: date)
                default: break
                }
            }
            return PreparedReport(input: input, presentation: presentation, datesByBlock: datesByBlock,
                                  sourceRecordsByText: sourceRecords)
        }
        let report = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return }
        preparedReport = report
    }

    @ViewBuilder private func conditionTable(_ rows: [[String]], report: PreparedReport) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    VStack(alignment: .leading, spacing: 6) {
                        Text(row[0]).font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                        Text(row[1]).font(StoryDesignTokens.body)
                        if row[2] != "—" {
                            Text("Care team").font(StoryDesignTokens.label)
                            Text(row[2]).font(StoryDesignTokens.body)
                        }
                        sourceLinks(for: row[1], report: report)
                    }
                    Divider()
                }
            }
            .textSelection(.enabled)
        } else {
            let dateWidth: CGFloat = 58
            let careTeamWidth: CGFloat = 92
            LazyVStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    Text("When").frame(width: dateWidth, alignment: .leading)
                    Text("Detail").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Care team").frame(width: careTeamWidth, alignment: .leading)
                }
                .font(StoryDesignTokens.label)
                Divider()
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    HStack(alignment: .top, spacing: 12) {
                        Text(row[0]).font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                            .frame(width: dateWidth, alignment: .leading)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row[1])
                            sourceLinks(for: row[1], report: report)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(row[2]).frame(width: careTeamWidth, alignment: .leading)
                    }
                    Divider()
                }
            }
            .font(StoryDesignTokens.body)
            .textSelection(.enabled)
        }
    }

    @ViewBuilder private func sourceLinks(for text: String, report: PreparedReport) -> some View {
        let recordIDs = report.sourceRecordsByText[text] ?? []
        let sources = records.filter { recordIDs.contains($0.id) }
        if !sources.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(sources) { record in
                    let title = record.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let label = title?.isEmpty == false ? title! : "Original record"
                    NavigationLink {
                        SessionDetailView(session: record, store: store, home: home, initialTab: .source)
                    } label: {
                        StorySourceTag(title: label)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open record: " + label)
                }
            }
        }
    }

    private func labValue(_ reading: StoryLabReading, history: [StoryLabReading]) -> some View {
        let improving = reading.isImproving(in: history)
        return VStack(alignment: .leading, spacing: 4) {
            Text([reading.valueLabel, reading.arrow].compactMap { $0 }.joined(separator: " "))
                .foregroundStyle(improving ? Color.green : Color.red)
            if let label = reading.abnormalLabel {
                Text(label.replacingOccurrences(of: "↑ ", with: "").replacingOccurrences(of: "↓ ", with: "") + (improving ? " · Improving" : ""))
                    .font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
            }
        }
    }

    private func preparePDF(_ summary:StorySharedSummary) {
        do {
            let name = job.patientName.trimmingCharacters(in: .whitespacesAndNewlines)
            let makePDF: (Bool) throws -> StorySummaryPreviewItem = { exclude in
                let data = try StorySummaryPDF.renderSummary(summary, title: template.title, patientName: name, typography: StoryDesignTokens.summaryPDFTypography, excludeSensitiveDetails: exclude)
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("story-summary-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent("Practitioner Summary.pdf")
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                guard let document = PDFDocument(data: data), document.pageCount > 0 else { throw StoryEditError.invalidMutation }
                return StorySummaryPreviewItem(url: url, document: document, share: false)
            }
            var item = try makePDF(job.excludeSensitiveDetails)
            item.excludeSensitiveDetails = job.excludeSensitiveDetails
            item.updateSharing = { exclude in
                let updated = try makePDF(exclude)
                try await store.setPractitionerExcludeSensitiveDetails(exclude)
                job.excludeSensitiveDetails = exclude
                return updated
            }
            job.savePatientName()
            pdfPreview = item
        } catch { job.error = "The PDF couldn’t be prepared. Your summary is still saved." }
    }

}

private struct StoryRequestHTTPFailure:Error {
    let status:Int
    var reason:String? = nil
}

private struct SummaryStageFailure:Error {
    let state:String
    var canRepair:Bool { ["invalid_result","failed","incomplete","expired","not_found"].contains(state) }
}

@MainActor private final class StorySummaryGeneration: ObservableObject {
    let store:SessionStore
    let runner:StoryLabModel
    let template=StorySummaryTemplate.practitioner
    // Readiness follows the saved operation, not prose style. A checked original
    // bullet can intentionally remain longer than the preferred writing format.
    @Published var summary:StorySharedSummary?
    @Published var error:String?
    @Published var patientName=""
    @Published var excludeSensitiveDetails=true
    var nameEdited=false
    @Published var generating=false
    static let preparingLabel = "Preparing summary…"
    @Published var generationStatus="Preparing summary…"
    @Published var restored=false
    @Published var operationID:UUID?
    var stageID:UUID?
    private var restoring=false
    private var generationTask:Task<Void,Never>?
    private var pausedForBackground=false
    private var reconnecting=false
    private static let viewedKey="storyLab.lastViewedPractitionerSummary"
    @Published private var viewedVersion=UserDefaults.standard.string(forKey:viewedKey)
    private func version(_ date:Date)->String { ISO8601DateFormatter().string(from:date) }
    func markViewed(_ date:Date) {
        let value=version(date)
        guard value != viewedVersion else{return}
        viewedVersion=value;UserDefaults.standard.set(value,forKey:Self.viewedKey)
    }
    var homeStatus:String? {
        if generating {return generationStatus}
        if error != nil {return "Summary needs attention"}
        guard let summary,version(summary.generatedAt) != viewedVersion else{return nil}
        return "Summary ready to share"
    }
    init(store:SessionStore){self.store=store;runner=StoryLabModel(store:store)}
    func restore(auth:KindeAuthManager) async {
        guard !restoring,!restored else{return}
        restoring=true;defer{restoring=false}
        excludeSensitiveDetails = (try? await store.storyWorkspace().practitionerExcludeSensitiveDetails) ?? true
        summary=try? await store.recoveredStorySharedSummary()
        await loadName(for:summary)
        operationID = await unfinishedOperation(auth: auth)
        restored=true
        if operationID != nil {start(auth:auth)}
    }
    private func loadName(for saved:StorySharedSummary?) async {
        guard !nameEdited else{return}
        if let name=saved?.patientName {patientName=name;return}
        let inferred = saved?.patientNameEdited == true ? nil : try? await store.recordedSummaryPatientName(for:saved)
        if !nameEdited {patientName=inferred ?? ""}
    }
    func reloadSavedIfIdle() async {
        guard restored,!generating else{return}
        do {
            let latest=try await store.recoveredStorySharedSummary()
            guard !generating else{return}
            if latest?.generatedAt != summary?.generatedAt {nameEdited=false}
            summary=latest;await loadName(for:latest)
            let workspace=try await store.storyWorkspace()
            let latestOperation=workspace.messages.last { $0.role == "system" && $0.text == "Share template: " + template.rawValue }
            if latestOperation?.state == "completed", latest != nil { error=nil }
        } catch {self.error="Your saved summary couldn’t be loaded."}
    }
    func resumeWhenActive(auth:KindeAuthManager) async {
        if !restored { await restore(auth:auth); return }
        guard !reconnecting else { return }
        reconnecting=true
        defer { reconnecting=false }
        // A network wait suspended by phone lock can outlive the foreground event.
        // Replace only that local wait; the frozen operation and service job survive.
        if generating, let pending=generationTask {
            pausedForBackground=true
            pending.cancel()
            await pending.value
        }
        // Resume only persisted unfinished work; completed and explicitly stopped jobs stay stopped.
        operationID = await unfinishedOperation(auth: auth)
        if operationID != nil {start(auth:auth)}
        else {await reloadSavedIfIdle()}
    }
    private func unfinishedOperation(auth: KindeAuthManager) async -> UUID? {
        guard let workspace = try? await store.storyWorkspace(),
              let latest = workspace.messages.last(where: { $0.role == "system" && $0.text == "Share template: " + template.rawValue }) else { return nil }
        if latest.state == "queued" { return latest.id }
        // Older builds incorrectly marked resumable service failures as failed.
        // Recover only the diagnosed latest operation, after checking the service.
        let diagnostic = UserDefaults.standard.dictionary(forKey: "storyLab.lastSummaryFailure")
        guard latest.state == "failed", latest.requestJSON != nil,
              diagnostic?["operationID"] as? String == latest.id.uuidString,
              ((diagnostic?["code"] as? String)?.hasPrefix("SummaryWorkflow:") == true ||
               (diagnostic?["code"] as? String)?.contains("StoryEditError") == true),
              let transport = await auth.openAIChatTransport(byokFallback: ""), transport.usesSummaryWorkflows else { return nil }
        let serviceID = IncrementalRecordUpdate.stableID("service-summary:" + latest.id.uuidString)
        guard diagnostic?["stageID"] as? String == serviceID.uuidString,
              let state = try? await transport.summaryWorkflowState(id: serviceID.uuidString),
              ["queued", "running", "retry_scheduled", "needs_attention", "completed"].contains(state),
              (try? await store.resumeFailedStorySharedSummary(latest.id, templateID: template.rawValue)) == true else { return nil }
        return latest.id
    }
    func start(auth:KindeAuthManager, retryUnfinished: Bool = false){
        guard restored,!generating else{return}
        if retryUnfinished, let operationID {
            PractitionerRetryIntent.request(IncrementalRecordUpdate.stableID("service-summary:" + operationID.uuidString))
        }
        generating=true;generationStatus=Self.preparingLabel;error=nil;pausedForBackground=false
        generationTask=Task {await generate(auth:auth)}
    }
    func stop(auth:KindeAuthManager) async {
        guard let id=operationID else{return}
        PractitionerRetryIntent.finish(IncrementalRecordUpdate.stableID("service-summary:" + id.uuidString))
        let child=stageID
        await runner.stop(id,auth:auth)
        if let child {await runner.stop(child,auth:auth)}
    }
    private func generate(auth:KindeAuthManager) async {
        let backgroundLease=SummaryBackgroundTaskLease(name:"Prepare practitioner summary") { [weak self] in
            // Cancel only the local wait. Saved stage IDs and server jobs remain resumable.
            self?.pausedForBackground=true
            self?.generationTask?.cancel()
        }
        defer {
            backgroundLease.end()
            generating=false;stageID=nil;generationTask=nil
            // Expiration can race with foregrounding; do not require a second app switch.
            if pausedForBackground, !reconnecting, UIApplication.shared.applicationState == .active {
                Task {await resumeWhenActive(auth:auth)}
            }
        }
        do {
            var snapshot=try await store.storySummarySnapshot()
            let serviceTransport=await auth.openAIChatTransport(byokFallback:"")
            if serviceTransport?.usesSummaryWorkflows == true {snapshot.serviceWorkflowVersion="summary-workflow-v1";snapshot.publicationSummary=try await store.storyWorkspace().sharedSummary}
            guard !snapshot.evidence.isEmpty else {error="Add and process a record before generating a summary.";return}
            let id:UUID
            if let existing=operationID {id=existing} else {
                id=try await store.addStoryMessage(role:"system",text:"Share template: "+template.rawValue,state:"queued");operationID=id
            }
            // Freeze the snapshot once. Relaunch/retry resumes the same stages and receipts.
            let saved: String
            if let existing = try await store.storyRequestBody(id) {
                saved = existing
            } else {
                let encoded = try await Task.detached(priority: .userInitiated) { [snapshot] in
                    String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
                }.value
                try Task.checkCancellation()
                saved = try await store.storyRequestBody(id, proposed: encoded) ?? encoded
            }
            let (frozen, evidence) = try await Task.detached(priority: .userInitiated) {
                let data = Data(saved.utf8)
                if let snapshot = try? JSONDecoder().decode(StorySummarySnapshot.self, from: data) {
                    return (Optional(snapshot), snapshot.evidence)
                }
                return (Optional<StorySummarySnapshot>.none, try JSONDecoder().decode([StoryEvidence].self, from: data))
            }.value
            try Task.checkCancellation()
            var current = evidence
            if let frozen, frozen.serviceWorkflowVersion == "summary-workflow-v1",let serviceTransport {
                let serviceID=IncrementalRecordUpdate.stableID("service-summary:"+id.uuidString)
                stageID=serviceID
                let proposed = try await Task.detached(priority: .userInitiated) {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    let sourceKey = SHA256.hash(data: try encoder.encode(frozen)).map { String(format: "%02x", $0) }.joined()
                    var request = ServiceSummaryRequest(id: serviceID, kind: "practitioner", target: "practitioner",
                                                        sourceRevision: sourceKey, publicationRevision: id.uuidString,
                                                        template: "practitioner", evidence: frozen.evidence,
                                                        structuredLabs: !frozen.labs.isEmpty, patientName: frozen.patientName)
                    request.practitionerPolicy = "founder-v1"
                    request.processingTier = "luna-targeted-fast-v1"
                    let preparedFormatter = DateFormatter()
                    preparedFormatter.locale = Locale(identifier: "en_US_POSIX")
                    preparedFormatter.dateFormat = "yyyy-MM-dd"
                    request.preparedDate = preparedFormatter.string(from: Date())
                    return request
                }.value
                try Task.checkCancellation()
                let request = try await store.prepareServiceSummary(proposed)
                let requestData = try await Task.detached(priority: .userInitiated) {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    return try encoder.encode(request)
                }.value
                try Task.checkCancellation()
                let value = try JSONSerialization.jsonObject(with: requestData) as! [String: Any]
                generationStatus=Self.preparingLabel
                let output=try await serviceTransport.summaryWorkflow(value) { [weak self] completed,total,activity in
                    let label="Preparing summary… \(completed)/\(total) · \(activity ?? "Preparing summary")"
                    if self?.generationStatus != label {self?.generationStatus=label}
                }
                guard let text=output["text"] as? String,let valid=template.validatedServiceHandoff(text,preservedCheckedWording:output["preservedCheckedWording"] as? Bool == true) else {
                    throw NSError(domain:"SummaryPublication",code:1,userInfo:[NSLocalizedDescriptionKey:"The completed summary didn’t pass the formatting check. It is saved on this phone; you don’t need to generate it again."])
                }
                guard let citations=output["citationIDs"] as? [String],!citations.isEmpty,
                      Set(citations).isSubset(of:Set(request.evidence.map(\.id))) else {
                    throw NSError(domain:"SummaryPublication",code:2,userInfo:[NSLocalizedDescriptionKey:"The completed summary’s source references couldn’t be verified. Your previous summary is unchanged."])
                }
                var document=StorySharedSummary(templateID:template.rawValue,text:valid,evidence:request.evidence.filter{citations.contains($0.id)},patientName:patientName)
                document.practitionerPolicy = output["practitionerPolicy"] as? String
                if request.practitionerPolicy == "founder-v1", document.practitionerPolicy != "founder-v1" {
                    throw NSError(domain:"SummaryPublication",code:3,userInfo:[NSLocalizedDescriptionKey:"The summary service needs the matching update. Your saved summary is unchanged."])
                }
                if let raw=output["points"],JSONSerialization.isValidJSONObject(raw) {
                    let references=try JSONDecoder().decode([StorySummaryPointReference].self,from:JSONSerialization.data(withJSONObject:raw))
                    guard references.allSatisfy({!$0.citationIDs.isEmpty && Set($0.citationIDs).isSubset(of:Set(citations))}) else {
                        throw NSError(domain:"SummaryPublication",code:2,userInfo:[NSLocalizedDescriptionKey:"The completed summary’s source references couldn’t be verified. Your previous summary is unchanged."])
                    }
                    document.pointReferences=references
                }
                document.providerContacts=frozen.providerContacts
                document.patientNameEdited=nameEdited || summary?.patientNameEdited == true
                if let raw=output["bulletDates"],JSONSerialization.isValidJSONObject(raw) {
                    document.bulletDates=try JSONDecoder().decode([StorySummaryBulletDate].self,from:JSONSerialization.data(withJSONObject:raw))
                }
                document.labReadings=frozen.labs
                try await store.completeStorySharedSummary(id,summary:document,expectedSnapshot:frozen)
                try await store.finishServiceSummary(serviceID)
                summary=document;operationID=nil;nameEdited=false;error=nil
                return
            }
            let labInstructions = frozen?.labs.isEmpty == false ? "\nIn Labs & Investigations, the app inserts saved structured results and dates directly below the heading. Use this section only for other explicitly abnormal findings. Omit repetition of those structured results and omit the missing-information placeholder when there are no additional investigations." : ""
            var provenance=Dictionary(uniqueKeysWithValues:current.map{($0.id,[$0])})
            var round=0;var text="";var accepted:[StoryEvidence]=[]
            while true {
                let batches=try StorySummaryBatching.batches(current)
                var next:[StoryEvidence]=[];var nextProvenance:[String:[StoryEvidence]]=[:]
                for (index,batch) in batches.enumerated() {
                    generationStatus=batches.count>1 ? "Preparing part \(index+1) of \(batches.count)…":"Preparing and checking your summary…"
                    var stage=try await store.prepareSummaryStage(parentID:id,stage:"clinical-fragments-v4:\(round):\(index)")
                    stageID=stage.id
                    var stageText=stage.text;var originals=stage.evidence ?? []
                    if stage.state != "completed" || template.validatedHandoff(stageText) == nil {
                        let context=round>0 ? "\nInputs are independently checked partial summaries of one frozen history. Consolidate them; deduplicate repetition, preserve conflicts and dates. 'Not documented' in a partial summary does not mean absent from other parts. Do not claim exhaustive coverage.":""
                        var result:[String:Any]=[:]
                        do { result=try await runner.request(id:stage.id,kind:"chat",revision:0,before:"",after:template.prompt+labInstructions+context,targets:[],auth:auth,summaryEvidence:batch)
                        } catch let failure as SummaryStageFailure where failure.canRepair {
                            // A terminal receipt will never produce another result under its original ID.
                        }
                        let needsShortening = batches.count == 1 && ((result["text"] as? String).flatMap(template.validatedHandoff)?.count ?? 0) > 3600
                        if needsShortening || result["kind"] as? String != "answer" || (result["text"] as? String).flatMap(template.validatedHandoff) == nil || (result["citationIDs"] as? [String])?.isEmpty != false {
                            stage = try await store.prepareSummaryStage(parentID:id,stage:"clinical-fragments-v4:\(round):\(index):compact")
                            stageID = stage.id
                            let concise = "\nProduce a shorter complete handoff, at most 2500 characters including headings. Rewrite each fact as '- Topic — qualifier', with a short noun phrase followed by one clinical fragment. Split combined topics. Remove sentence subjects, linking verbs and final periods. Leave unsupported sections empty."
                            result = try await runner.request(id:stage.id,kind:"chat",revision:0,before:"",after:template.prompt+labInstructions+context+concise,targets:[],auth:auth,summaryEvidence:batch)
                        }
                        guard result["kind"] as? String == "answer",let raw=result["text"] as? String,let valid=template.validatedHandoff(raw),let citations=result["citationIDs"] as? [String],!citations.isEmpty,Set(citations).isSubset(of:Set(batch.map(\.id))) else {throw StoryEditError.invalidMutation}
                        stageText=valid
                        originals=citations.flatMap{provenance[$0] ?? []}
                        originals=Dictionary(originals.map{($0.id,$0)},uniquingKeysWith:{a,_ in a}).values.sorted{$0.id<$1.id}
                        if stage.state != "completed" {try await store.completeSummaryStage(stage.id,text:stageText,evidence:originals)}
                    }
                    text=stageText;accepted=originals
                    let key="E"+String(index+1)
                    next.append(StoryEvidence(id:key,text:stageText,recordID:nil,title:"Checked partial summary \(index+1)"))
                    nextProvenance[key]=originals
                }
                stageID=nil
                if batches.count==1 {break}
                current=next;provenance=nextProvenance;round+=1
            }
            let identifiedName = !nameEdited && summary?.patientNameEdited != true && patientName.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? StorySummaryDocument.patientName(in:text):patientName
            var document=StorySharedSummary(templateID:template.rawValue,text:StorySummaryDocument.body(text),evidence:accepted,patientName:identifiedName)
            document.patientNameEdited = nameEdited || summary?.patientNameEdited == true
            document.providerContacts = frozen?.providerContacts
            document.labReadings = frozen?.labs
            patientName=identifiedName ?? ""
            try await store.completeStorySharedSummary(id,summary:document)
            summary=document;operationID=nil;nameEdited=false;error=nil
        } catch {
            if pausedForBackground && Task.isCancelled {
                generationStatus=Self.preparingLabel
                return
            }
            // Store codes only: never persist source text, response bodies or credentials in diagnostics.
            let code: String
            if let failure=error as? StoryRequestHTTPFailure {code="http:\(failure.status)"}
            else if let failure=error as? SummaryStageFailure {code="stage:"+failure.state}
            else {let failure=error as NSError;code=failure.domain+":"+String(failure.code)}
            var diagnostic = ["date": ISO8601DateFormatter().string(from: Date()),
                              "operationID": operationID?.uuidString ?? "", "stageID": stageID?.uuidString ?? "",
                              "code": code]
            let workflowError = error as NSError
            if workflowError.domain == "SummaryWorkflow",
               let reason = workflowError.userInfo["workflowReason"] as? String,
               let safeReason = SummaryWorkflowFailureMessage.diagnosticReason(reason) {
                diagnostic["workflowReason"] = safeReason
                if let detail = workflowError.userInfo["incompleteDetail"] as? String { diagnostic["incompleteDetail"] = detail }
            }
            UserDefaults.standard.set(diagnostic, forKey: "storyLab.lastSummaryFailure")
            if let id=operationID,let message=try? await store.storyWorkspace().messages.first(where:{$0.id==id}),message.state=="cancelled" {
                operationID=nil;self.error="Generation stopped. Your previous summary is still available."
            } else if let failure=error as? SummaryStageFailure, failure.state == "budget_exhausted" {
                if let id=operationID {try? await store.failStorySharedSummary(id)};operationID=nil
                self.error="Summary processing has reached its spending limit."
            } else if (error as NSError).domain == "SummaryWorkflow" {
                if !SummaryWorkflowFailureMessage.keepsUnfinishedWork(reason: (error as NSError).userInfo["workflowReason"] as? String ?? "") {
                    if let id=operationID {try? await store.failStorySharedSummary(id)}
                    operationID=nil
                }
                self.error=error.localizedDescription
            } else if (error as NSError).domain == "SummaryPublication" {
                // Keep the frozen request and local receipt for repair; never restart inference.
                self.error=error.localizedDescription
            } else if let edit=error as? StoryEditError, case .staleRevision = edit {
                // A competing successful publication can finish while this wait is cancelled.
                let workspace=try? await store.storyWorkspace()
                if let id=operationID,workspace?.messages.first(where:{$0.id==id})?.state == "completed" {
                    summary=workspace?.sharedSummary;operationID=nil;self.error=nil
                } else {
                    if let id=operationID {try? await store.failStorySharedSummary(id)}
                    operationID=nil
                    self.error = summary == nil
                        ? "Your records changed while the summary was being prepared. Generate a summary to include the current records."
                        : "You’re viewing your last saved summary. Your records or summary changed during the latest attempt. Regenerate to include those changes."
                }
            } else if error is StoryEditError || error is SummaryStageFailure {
                self.error="The completed summary couldn’t be saved. Your previous summary is unchanged. Retry will use the saved work."
            } else {
                let reason:String
                if let failure=error as? StoryRequestHTTPFailure {
                    reason = failure.status == 401 ? "Your sign-in has expired. Sign in again to continue." :
                        "The summary service is unavailable (\(failure.status)). Try again to resume."
                } else if let failure=error as? URLError {
                    switch failure.code {
                    case .timedOut: reason="The summary took too long to respond. Try again to resume."
                    case .notConnectedToInternet,.networkConnectionLost,.cannotConnectToHost:
                        reason="The connection to the summary service was interrupted. Try again when connected."
                    case .cancelled: reason="Summary processing was interrupted. Try again to resume."
                    default: reason="The summary service couldn’t be reached. Try again to resume."
                    }
                } else if error is DecodingError || (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == 3840 {
                    reason="The summary service returned an unreadable response. Try again to resume."
                } else {reason="The summary couldn’t be completed. Try again to resume the saved attempt."}
                self.error=reason+" Your previous summary is still available."
            }
        }
    }
    func savePatientName() {
        guard nameEdited,summary != nil else{return}
        let name=patientName
        Task {try? await store.setSharedSummaryPatientName(name)}
    }
}


private struct StorySummaryPreviewItem:Identifiable {
    let id=UUID()
    let url:URL
    let document:PDFDocument
    let share:Bool
    var excludeSensitiveDetails: Bool = true
    var updateSharing: ((Bool) async throws -> StorySummaryPreviewItem)? = nil
}
private struct StorySummaryPDFPreview:View {
    let item:StorySummaryPreviewItem
    @Environment(\.dismiss) private var dismiss
    @State private var sharing=false
    @State private var excludeSensitiveDetails: Bool
    @State private var current: StorySummaryPreviewItem
    @State private var updating=false
    @State private var error: String?

    init(item: StorySummaryPreviewItem) {
        self.item = item
        _current = State(initialValue: item)
        _excludeSensitiveDetails = State(initialValue: item.excludeSensitiveDetails)
    }
    var body:some View {
        NavigationStack {
            VStack(spacing: 0) {
                if item.updateSharing != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Exclude sensitive details", isOn: $excludeSensitiveDetails)
                            .font(StoryDesignTokens.body).disabled(updating)
                            .tint(StoryDesignTokens.action)
                        Text("Leaves out safety screening, sexual function, and genital or perineal details. Your original records stay unchanged.")
                            .font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                    }
                    .padding().background(StoryDesignTokens.canvas)
                }
                if updating {
                    ProgressView("Updating preview…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error {
                    VStack(spacing: 16) {
                        Text(error)
                        Button("Retry preview") { updatePreview() }
                    }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    StorySummaryPDFCanvas(document:current.document)
                }
            }
            .navigationTitle("PDF preview").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.topBarLeading){Button("Close"){dismiss()}}
                ToolbarItem(placement:.topBarTrailing){Button("Share PDF",systemImage:"square.and.arrow.up"){sharing=true}.disabled(updating || error != nil)}
            }
            .onChange(of: excludeSensitiveDetails) { _, _ in updatePreview() }
            .sheet(isPresented:$sharing){HealthActivitySheet(urls:[current.url])}
        }
    }
    private func updatePreview() {
        guard let update = item.updateSharing, !updating else { return }
        updating = true; error = nil
        let exclude = excludeSensitiveDetails
        Task { @MainActor in
            defer { updating = false }
            do { current = try await update(exclude) }
            catch { self.error = "The PDF couldn’t be updated. Try again before sharing." }
        }
    }
}

private struct StorySummaryPDFCanvas:UIViewRepresentable {
    let document:PDFDocument
    func makeUIView(context:Context)->PDFView {
        let view=PDFView();view.autoScales=true;view.displayMode = .singlePageContinuous
        view.document=document;return view
    }
    func updateUIView(_ view:PDFView,context:Context) {
        if view.document !== document {view.document=document;view.autoScales=true}
    }
}

struct StoryTimelineSections: View {
    let records: [Session]
    var requestDeletion: ((Session) -> Void)? = nil
    @Environment(\.storyRouter) private var captureRouter
    private func recordSymbol(_ record:Session)->String {
        if let kind=record.sourceAssets?.first?.kind {
            switch kind {
            case .audio:return "waveform"
            case .pdf:return "doc.richtext"
            case .image:return "photo"
            case .multiPageScan:return "doc.viewfinder"
            case .plainText:return "doc.text"
            }
        }
        switch record.inputType {
        case .audio:return "waveform"
        case .documentImage:return "photo"
        case .documentScan:return "doc.viewfinder"
        case .document,.documentFile:return "doc.text"
        }
    }
    private var months:[Date] {Array(grouped.keys).sorted(by:>)}
    private var grouped:[Date:[Session]] {
        Dictionary(grouping:records) {Calendar.current.dateInterval(of:.month,for:$0.date)?.start ?? $0.date}
    }
    var body: some View {
            ForEach(months,id:\.self) {month in
                Section {
                    ForEach((grouped[month] ?? []).sorted{$0.date == $1.date ? $0.id.uuidString < $1.id.uuidString:$0.date > $1.date}) {record in
                        Button {
                            if record.capture?.isDraft == true { captureRouter?.capture = record }
                            else { captureRouter?.open(.record(record.id)) }
                        } label: {
                            HStack(alignment:.top,spacing:14) {
                                StoryRecordIcon(symbol: recordSymbol(record))
                                VStack(alignment:.leading,spacing:5) {
                                    Text(record.displayTitle).font(StoryDesignTokens.label).foregroundStyle(StoryDesignTokens.ink).fixedSize(horizontal:false,vertical:true)
                                    Text((record.capture?.isDraft == true ? "Draft · " : "Added ")+record.date.formatted(date:.abbreviated,time:.shortened)).font(StoryDesignTokens.caption).foregroundStyle(StoryDesignTokens.secondaryInk)
                                    if record.processingError != nil {Label("Needs another try",systemImage:"exclamationmark.circle").font(StoryDesignTokens.font(.caption)).foregroundStyle(StoryDesignTokens.secondaryInk)}
                                }
                            }.padding(.vertical,8)
                        }
                        .buttonStyle(.plain)
                        .listRowSeparator(.hidden)
                        .listRowBackground(StoryDesignTokens.canvas)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if let requestDeletion {
                                Button("Delete", systemImage: "trash") { requestDeletion(record) }
                                    .tint(.red)
                            }
                        }
                    }
                } header: {StorySectionHeading(title: month.formatted(.dateTime.month(.wide).year()))}
            }
    }
}

private extension StoryDesignTokens {
    @MainActor static var summaryPDFTypography: StorySummaryPDF.Typography {
        let paper = UITraitCollection(userInterfaceStyle: .light)
        return .init(title: headingFace(size: 22) as CTFont,
                     heading: boldFace(family: bodyFamily, size: 14) as CTFont,
                     body: readingFont(size: 11) as CTFont,
                     ink: UIColor(ink).resolvedColor(with: paper).cgColor,
                     tableFill: UIColor(softSurface).resolvedColor(with: paper).cgColor)
    }
}
