import Foundation

public enum SessionStoreError: Error, Equatable {
    case missingApplicationSupport
    case encodingFailed
    case decodingFailed
    case ioFailed(String)
}

/// File-backed persistence for sessions + folders using one JSON file and atomic replace writes.
public actor SessionStore {
    public static let sessionsFileName = "sessions.json"

    private let fileManager: FileManager
    private let directoryURL: URL
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    var synchronizedStoryRevision: UInt64?
    public private(set) var contentRevision: UInt64 = 0
    private var cachedEnvelope: SessionsEnvelope?
    private let sqliteEnabled: Bool

    /// Root directory containing `sessions.json` and `sources/`.
    public nonisolated var storageDirectory: URL { directoryURL }

    /// - Parameters:
    ///   - fileManager: inject for tests.
    ///   - storageDirectory: directory that will hold `sessions.json` (created if needed).
    public init(fileManager: FileManager = .default, storageDirectory: URL, sqliteEnabled: Bool = false) throws {
        self.sqliteEnabled = sqliteEnabled || FileManager.default.fileExists(atPath: storageDirectory.appendingPathComponent(SQLiteSessionStorage.filename).path)
        self.fileManager = fileManager
        self.directoryURL = storageDirectory
        self.fileURL = storageDirectory.appendingPathComponent(Self.sessionsFileName, isDirectory: false)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        try DataTransferArchive.recoverReplacement(at: storageDirectory)
        try fileManager.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
    }

    /// Application Support subdirectory suitable for production (iOS or macOS).
    public static func makeDefaultStorageDirectory(
        fileManager: FileManager = .default,
        subdirectory: String = "SpeechSessions"
    ) throws -> URL {
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw SessionStoreError.missingApplicationSupport
        }
        return appSupport.appendingPathComponent(subdirectory, isDirectory: true)
    }

    /// Convenience factory using `makeDefaultStorageDirectory`.
    public static func appDefault(fileManager: FileManager = .default) throws -> SessionStore {
        let dir = try makeDefaultStorageDirectory(fileManager: fileManager)
        return try SessionStore(fileManager: fileManager, storageDirectory: dir, sqliteEnabled: (Bundle.main.object(forInfoDictionaryKey: "TransactionalRecordStorageEnabled") as? Bool == true) || (Bundle.main.object(forInfoDictionaryKey: "TransactionalRecordStorageEnabled") as? String == "YES"))
    }

    func matchingStorySourceIDs(query: String) throws -> Set<String>? {
        guard sqliteEnabled, query.split(whereSeparator: {!$0.isLetter && !$0.isNumber}).contains(where: {$0.count > 2}) else {return nil}
        return Set(try SQLiteSessionStorage(directory: directoryURL).searchStorySources(query: query, limit: 200))
    }

    func loadEnvelope() throws -> SessionsEnvelope {
        if let cachedEnvelope { return cachedEnvelope }
        if sqliteEnabled, let data = try SQLiteSessionStorage(directory:directoryURL).load() {
            let envelope = try decoder.decode(SessionsEnvelope.self, from:data)
            guard envelope.version <= SessionsEnvelope.currentVersion else { throw SessionStoreError.decodingFailed }
            cachedEnvelope = envelope
            return envelope
        }
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return SessionsEnvelope(sessions: [], folders: [])
        }
        do {
            let data = try Data(contentsOf: fileURL)
            var envelope = try decoder.decode(SessionsEnvelope.self, from: data)
            guard envelope.version <= SessionsEnvelope.currentVersion else { throw SessionStoreError.decodingFailed }
            if envelope.version < SessionsEnvelope.currentVersion {
                let backup = directoryURL.appendingPathComponent("sessions-v\(envelope.version)-backup.json")
                if !fileManager.fileExists(atPath: backup.path) {
                    try data.write(to: backup, options: [.atomic])
                    guard try Data(contentsOf: backup) == data else { throw SessionStoreError.ioFailed("Could not verify the backup.") }
                }
                for i in envelope.sessions.indices {
                    guard var entries = envelope.sessions[i].summaryEntries else { continue }
                    for j in entries.indices where entries[j].origin == .generated || entries[j].origin == .legacyImported {
                        // Old generated dates were upload dates, not validated clinical dates.
                        entries[j].relevantDate = nil
                        entries[j].dateNeedsReview = true
                        entries[j].sourceExcerpt = nil
                    }
                    envelope.sessions[i].summaryEntries = entries
                }
                try saveEnvelope(envelope)
                envelope.version = SessionsEnvelope.currentVersion
            }
            if sqliteEnabled {
                let backup = directoryURL.appendingPathComponent("pre-sqlite-sessions.json")
                if !fileManager.fileExists(atPath:backup.path) {
                    try data.write(to:backup,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
                    guard try Data(contentsOf:backup) == data else { throw SessionStoreError.ioFailed("Could not verify migration backup.") }
                }
                try SQLiteSessionStorage(directory:directoryURL).save(encoder.encode(envelope))
            }
            cachedEnvelope = envelope
            return envelope
        } catch is DecodingError {
            throw SessionStoreError.decodingFailed
        } catch {
            throw SessionStoreError.ioFailed(error.localizedDescription)
        }
    }

    // Transfer operations are actor-isolated alongside ordinary record writes.
    func transferEnvelope() throws -> SessionsEnvelope { try loadEnvelope() }
    func invalidateTransferCache() { cachedEnvelope = nil; contentRevision &+= 1 }

    func saveEnvelope(_ envelope: SessionsEnvelope) throws {
        var env = envelope
        env.version = SessionsEnvelope.currentVersion
        let data: Data
        do {
            data = try encoder.encode(env)
        } catch {
            throw SessionStoreError.encodingFailed
        }
        if sqliteEnabled { try SQLiteSessionStorage(directory:directoryURL).save(data) }
        else { try atomicWrite(data) }
        cachedEnvelope = env
        contentRevision &+= 1
    }

    func saveMetadata(_ env: SessionsEnvelope, recordID: UUID? = nil,
                      fields: SQLiteSessionStorage.MetadataEdit = .init(),
                      newFolders: ArraySlice<SessionFolder> = [], member: (Int, CareTeamMember)? = nil,
                      draft: (position: Int, record: Session, insert: Bool)? = nil) throws {
        if sqliteEnabled, try SQLiteSessionStorage(directory: directoryURL).saveMetadata(
            recordID: recordID, fields: fields, newFolders: newFolders, member: member, draft: draft, encoder: encoder) {
            cachedEnvelope = env
            contentRevision &+= 1
        } else {
            try saveEnvelope(env)
        }
    }

    private func invalidateFolderSummary(_ envelope: inout SessionsEnvelope, folderID: UUID?) {
        guard let fid = folderID,
              let i = envelope.folders.firstIndex(where: { $0.id == fid })
        else { return }
        envelope.folders[i].cachedSummaryJSON = nil
        envelope.folders[i].cachedSummaryBackend = nil
    }

    /// Loads all sessions (every folder). Missing file yields an empty array.
    public func loadAll() throws -> [Session] {
        try loadEnvelope().sessions
    }

    public func loadFolders() throws -> [SessionFolder] {
        try loadEnvelope().folders.filter { $0.isDeleted != true }
    }

    /// Replaces the on-disk session list with `sessions`, preserving folders.
    public func save(_ sessions: [Session]) throws {
        var env = try loadEnvelope()
        env.sessions = sessions
        try saveEnvelope(env)
    }

    /// Removes the session with the given `id`, its source files, and saves.
    public func delete(id: UUID) throws {
        var env = try loadEnvelope()
        if let removed = env.sessions.first(where: { $0.id == id }) {
            invalidateFolderSummary(&env, folderID: removed.folderID)
        }
        for index in env.story.messages.indices where env.story.messages[index].text.hasPrefix("Service summary:") &&
            (env.story.messages[index].scopeRecordID == id || env.story.messages[index].evidence?.contains(where:{$0.recordID == id}) == true) {
            env.story.messages[index].state="cancelled"
            env.story.messages[index].cancellationPending=true
            env.story.messages[index].requestJSON=nil
            env.story.messages[index].evidence=nil
        }
        env.sessions.removeAll { $0.id == id }
        env.carePlanCards.removeAll { $0.sessionID == id }
        try saveEnvelope(env)
        let sourceStore = SessionSourceStore(fileManager: fileManager, storageDirectory: directoryURL)
        try sourceStore.deleteSources(for: id)
        // Receipts can contain facts from multiple records. Purge the entire local
        // recovery cache when any original is deleted rather than keep a stale copy.
        let receipts = directoryURL.appendingPathComponent("cloud-result-receipts", isDirectory: true)
        if fileManager.fileExists(atPath: receipts.path) { try fileManager.removeItem(at: receipts) }
    }

    /// Merges `session` by `id` (insert or replace), sorts by `date` descending, then saves.
    public func upsert(_ session: Session) throws {
        var env = try loadEnvelope()
        let previous = env.sessions.first { $0.id == session.id }
        let originalOrder = env.sessions.map(\.id)
        invalidateFolderSummary(&env, folderID: previous?.folderID)
        if previous?.folderID != session.folderID {
            invalidateFolderSummary(&env, folderID: session.folderID)
        }
        if let index = env.sessions.firstIndex(where: { $0.id == session.id }) {
            var updated = session
            if let prior = previous?.capture, prior.isDraft, var capture = updated.capture {
                for asset in updated.sourceAssets ?? [] {
                    if let text = prior.textByAsset[asset.id] {
                        capture.textByAsset[asset.id] = text
                        capture.failedAssets.remove(asset.id)
                    } else if prior.failedAssets.contains(asset.id) {
                        capture.failedAssets.insert(asset.id)
                    }
                }
                updated.capture = capture
            }
            updated.removedRecordDetails = env.sessions[index].removedRecordDetails
            if let hidden = updated.removedRecordDetails, !hidden.isEmpty {
                let retained = Set((updated.summaryEntries ?? []).flatMap(Session.removalKeys))
                let absent = (env.sessions[index].summaryEntries ?? []).filter {
                    retained.isDisjoint(with: Session.removalKeys($0)) && !hidden.isDisjoint(with: Session.removalKeys($0))
                }
                if !absent.isEmpty { updated.summaryEntries = (updated.summaryEntries ?? []) + absent }
            }
            updated.recordBullets = env.sessions[index].recordBullets
            updated.recordTemplateSelection = env.sessions[index].recordTemplateSelection
            updated.appliedRecordTemplate = env.sessions[index].appliedRecordTemplate
            updated.recordSummarySource = env.sessions[index].recordSummarySource
            updated.recordSummaryWork = env.sessions[index].recordSummaryWork
            if previous?.capture?.isDraft == false {
                updated.capture?.needsRecordSummary = previous?.capture?.needsRecordSummary
            }
            updated.summaryParagraphEdits = env.sessions[index].summaryParagraphEdits ?? session.summaryParagraphEdits
            if let selection = env.sessions[index].selectedFolderIDs {
                updated.selectedFolderIDs = selection
                updated.folderID = env.sessions[index].folderID
            }
            env.sessions[index] = updated
        } else {
            env.sessions.append(session)
        }
        env.sessions.sort { $0.date > $1.date }
        // Only a plain capture draft lives entirely in the records table.
        // Folder-cache invalidations or normalized child changes use the full transaction.
        if session.capture?.isDraft == true, session.folderID == nil, previous?.folderID == nil,
           let index = env.sessions.firstIndex(where: { $0.id == session.id }) {
            let saved = env.sessions[index]
            let simple = [previous, saved].compactMap { $0 }.allSatisfy {
                $0.capture?.isDraft == true && $0.summaryEntries == nil && $0.summaryRun == nil && $0.summaryRevisions == nil
            }
            var expected = originalOrder
            if previous == nil { expected.insert(saved.id, at: index) }
            if simple && expected == env.sessions.map(\.id) {
                try saveMetadata(env, draft: (index, saved, previous == nil))
                return
            }
        }
        try saveEnvelope(env)
    }

    public func upsertFolder(_ folder: SessionFolder) throws {
        var env = try loadEnvelope()
        if let index = env.folders.firstIndex(where: { $0.id == folder.id }) {
            env.folders[index] = folder
        } else {
            env.folders.append(folder)
        }
        env.folders.sort {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        try saveEnvelope(env)
    }

    public func deleteFolder(id: UUID) throws {
        var env = try loadEnvelope()
        if let folder = env.folders.first(where: { $0.id == id }), folder.conditionID != nil {
            try setRecordFolderDeleted(true, folder: folder)
            return
        }
        for i in env.sessions.indices { env.sessions[i].selectedFolderIDs?.remove(id) }
        env.folders.removeAll { $0.id == id }
        invalidateFolderSummary(&env, folderID: id)
        for idx in env.sessions.indices where env.sessions[idx].folderID == id {
            env.sessions[idx].folderID = nil
        }
        try saveEnvelope(env)
    }

    public func healthSnapshot(recordID: UUID? = nil) throws -> HealthMemorySnapshot {
        var env = try loadEnvelope()
        let indices = env.sessions.indices.filter { recordID == nil || env.sessions[$0].id == recordID }

        let protected = Set(env.preferences.map(\.id))
        var changed = false
        var keys = HealthFactKeyCache()
        for i in indices where !protected.isEmpty {
            guard var entries = env.sessions[i].summaryEntries else { continue }
            for j in entries.indices {
                let currentKey = keys.key(entries[j])
                let legacyKey = HealthMemoryProjection.legacyKey(for: entries[j])
                let key = protected.contains(currentKey) ? currentKey : legacyKey
                if protected.contains(key), entries[j].evidence?.factIdentity == nil, entries[j].evidence?.instructionIdentity == nil {
                    if entries[j].evidence == nil { entries[j].evidence = ClinicalEvidence() }
                    entries[j].evidence?.factIdentity = key; changed = true
                }
            }
            env.sessions[i].summaryEntries = entries
        }
        if changed { try saveEnvelope(env) }
        var preferences = env.preferences
        for index in preferences.indices {
            var visited = Set<UUID>()
            while let id = preferences[index].practitionerContactID, visited.insert(id).inserted,
                  let parent = env.careTeam.first(where: { $0.id == id })?.duplicateOf {
                preferences[index].practitionerContactID = parent
            }
        }
        for i in indices {
            guard let removed = env.sessions[i].removedRecordDetails, !removed.isEmpty else { continue }
            env.sessions[i].summaryEntries?.removeAll { !removed.isDisjoint(with: Session.removalKeys($0)) }
        }
        return HealthMemorySnapshot(sessions: indices.map { env.sessions[$0] }, folders: env.folders, topics: env.topics,
                                  careTeam: HealthFactMatching.displayContacts(env.careTeam), preferences: preferences, profile: env.profile)
    }

    /// Upgrade old implicit groups and link equivalent facts without deleting their occurrences.
    public func consolidateHealthFacts() throws {
        _ = try healthSnapshot() // Anchor existing choices before any identity changes.
        try consolidateCareInstructions()
        var env = try loadEnvelope()
        var changed = false
        let entries = env.sessions.flatMap { $0.summaryEntries ?? [] }.filter { !$0.isDeleted }
        var assignments: [UUID: String] = [:]
        var keys = HealthFactKeyCache()
        // Older versions trusted generated fact keys. Split incompatible legacy groups, carrying choices forward.
        for (key, group) in Dictionary(grouping: entries, by: { keys.key($0) }) {
            guard let first = group.first, !CareInstructionPresentation.applies(first),
                  !group.contains(where: { $0.evidence?.combinationPrimary == true || $0.evidence?.combinationExcluded == true || $0.origin == .userEdited || $0.origin == .userAdded }) else { continue }
            let partitions = Dictionary(grouping: group, by: HealthFactMatching.key)
            guard partitions.count > 1 else { continue }
            for (signature, members) in partitions {
                let identity = key + "|split|" + signature
                for member in members { assignments[member.id] = identity }
                if !env.preferences.contains(where: { $0.id == identity }), var preference = env.preferences.first(where: { $0.id == key }) {
                    preference.id = identity; preference.reviewedRevision = nil
                    env.preferences.append(preference)
                }
            }
        }
        func apply(_ identities: [UUID: String]) {
            for i in env.sessions.indices {
                guard var rows = env.sessions[i].summaryEntries else { continue }
                for j in rows.indices {
                    guard let id = identities[rows[j].id], rows[j].evidence?.factIdentity != id else { continue }
                    if rows[j].evidence == nil { rows[j].evidence = ClinicalEvidence() }
                    rows[j].evidence?.factIdentity = id; changed = true
                }
                env.sessions[i].summaryEntries = rows
            }
        }
        apply(assignments)
        let savedIDs = Set(env.preferences.map(\.id))
        let snapshot = HealthMemorySnapshot(sessions: env.sessions, topics: env.topics, preferences: env.preferences)
        // A display group may contain different prescription events or complementary
        // contacts. Persisting that group's ID onto every occurrence caused the next
        // consolidation to split them, then regroup them, endlessly changing identity.
        let facts = HealthMemoryProjection.facts(in: snapshot, includingHidden: true, verifiedOnly: false, groupHistoryForDisplay: false)
            .filter { !CareInstructionPresentation.applies($0.latest) }
        assignments = [:]
        for fact in facts where fact.occurrences.count > 1 {
            for entry in fact.occurrences { assignments[entry.id] = fact.id }
        }
        for bucket in Dictionary(grouping: facts, by: { HealthFactMatching.candidateKey($0.latest) }).values {
            let ordered = bucket.sorted {
                if savedIDs.contains($0.id) != savedIDs.contains($1.id) { return savedIDs.contains($0.id) }
                return $0.id < $1.id
            }
            var representatives: [HealthFact] = []
            for fact in ordered {
                if let root = representatives.first(where: { candidate in
                    HealthFactConsolidation.preferencesAgree(candidate, fact, savedIDs: savedIDs)
                    && fact.occurrences.allSatisfy { HealthFactMatching.equivalent(candidate.latest, $0) }
                    && candidate.occurrences.allSatisfy { HealthFactMatching.equivalent(fact.latest, $0) }
                }) {
                    for entry in root.occurrences + fact.occurrences { assignments[entry.id] = root.id }
                } else { representatives.append(fact) }
            }
        }
        apply(assignments)
        // Link extracted provider occurrences to compatible saved contacts, preventing two displayed copies.
        for i in env.careTeam.indices where env.careTeam[i].duplicateOf == nil && env.careTeam[i].combinationExcluded != true {
            let member = env.careTeam[i]
            for entry in entries where entry.category == .practitionerContact {
                if HealthFactMatching.contactsMatch(member, HealthFactMatching.contact(entry)),
                   !env.careTeam[i].sourceEntryIDs.contains(entry.id) {
                    env.careTeam[i].sourceEntryIDs.append(entry.id); changed = true
                }
            }
        }
        // Saved contacts retain their original rows; aliases are suppressed only in the displayed snapshot.
        var contactBuckets: [String: [Int]] = [:]
        for i in env.careTeam.indices where env.careTeam[i].duplicateOf == nil && env.careTeam[i].combinationExcluded != true {
            let member = env.careTeam[i]
            let key = HealthFactMatching.canonical(member.name)
            if let root = contactBuckets[key, default: []].first(where: { index in
                HealthFactMatching.contactsMatch(env.careTeam[index], member)
                && env.careTeam.filter { $0.duplicateOf == env.careTeam[index].id }.allSatisfy { HealthFactMatching.contactsCompatible($0, member) }
            }) {
                env.careTeam[i].duplicateOf = env.careTeam[root].id; changed = true
            } else { contactBuckets[key, default: []].append(i) }
        }
        if changed { try saveEnvelope(env) }
    }

    public func combineHealthFacts(keeping rootID: String, duplicateID: String) throws -> HealthCombinationUndo {
        var env = try loadEnvelope()
        let facts = HealthMemoryProjection.facts(in: .init(sessions: env.sessions, topics: env.topics, preferences: env.preferences), verifiedOnly: false)
        guard let root = facts.first(where: { $0.id == rootID }), let other = facts.first(where: { $0.id == duplicateID }),
              root.id != other.id, root.category == other.category, root.isAction == other.isAction else {
            throw SessionStoreError.ioFailed("Choose two details from the same category.")
        }
        if CareInstructionPresentation.applies(root.latest) {
            return .care(try combineCareInstructions(keeping: rootID, duplicateID: duplicateID))
        }
        let savedIDs = Set(env.preferences.map(\.id))
        guard HealthFactConsolidation.preferencesAgree(root, other, savedIDs: savedIDs),
              !other.preference.reminderEnabled,
              !savedIDs.contains(other.id) || savedIDs.contains(root.id) ||
                (other.preference.clinicalStatus == nil && other.preference.actionStatus == nil && other.preference.dueDate == nil && other.preference.topicIDs == nil && other.preference.practitionerContactID == nil) else {
            throw SessionStoreError.ioFailed("These details have different saved settings. Keep them separate, or make their settings agree before combining.")
        }
        var previous: [UUID: FactCombinationUndo.Identity] = [:]
        let ids = Set((root.occurrences + other.occurrences).map(\.id))
        for i in env.sessions.indices {
            guard var rows = env.sessions[i].summaryEntries else { continue }
            for j in rows.indices where ids.contains(rows[j].id) {
                previous[rows[j].id] = .init(key: HealthMemoryProjection.key(for: rows[j]), factIdentity: rows[j].evidence?.factIdentity, primary: rows[j].evidence?.combinationPrimary)
                if rows[j].evidence == nil { rows[j].evidence = ClinicalEvidence() }
                rows[j].evidence?.factIdentity = rootID
                let isPrimary = rows[j].id == root.latest.id
                rows[j].evidence?.combinationPrimary = isPrimary
            }
            env.sessions[i].summaryEntries = rows
        }
        try saveEnvelope(env)
        return .facts(.init(identities: previous, combinedID: rootID))
    }

    public func undoHealthCombination(_ undo: HealthCombinationUndo) throws {
        switch undo {
        case .care(let value): try undoCareCombination(value)
        case .facts(let value):
            var env = try loadEnvelope()
            for i in env.sessions.indices {
                guard var rows = env.sessions[i].summaryEntries else { continue }
                for j in rows.indices {
                    guard let previous = value.identities[rows[j].id] else { continue }
                    guard HealthMemoryProjection.key(for: rows[j]) == value.combinedID else {
                        throw SessionStoreError.ioFailed("These details have been combined again. Undo the most recent combination first.")
                    }
                    rows[j].evidence?.factIdentity = previous.factIdentity ?? previous.key
                    rows[j].evidence?.combinationPrimary = previous.primary
                    rows[j].evidence?.combinationExcluded = true
                }
                env.sessions[i].summaryEntries = rows
            }
            try saveEnvelope(env)
        case .contacts(let value):
            var env = try loadEnvelope()
            for original in value.members {
                if let i = env.careTeam.firstIndex(where: { $0.id == original.id }) {
                    env.careTeam[i].duplicateOf = original.duplicateOf
                    env.careTeam[i].combinationExcluded = true
                }
            }
            try saveEnvelope(env)
        }
    }

    /// Link duplicates without deleting occurrences or changing original records.
    public func consolidateCareInstructions() throws {
        var env = try loadEnvelope()
        let snapshot = HealthMemorySnapshot(sessions: env.sessions, preferences: env.preferences)
        let facts = HealthMemoryProjection.facts(in: snapshot, includingHidden: true, verifiedOnly: false)
            .filter { CareInstructionPresentation.applies($0.latest) }
        let checkedIDs = Set(env.sessions.flatMap { session in
            (session.summaryEntries ?? []).filter { $0.evidence?.assessment?.admission == .supported && SummaryVerification.isVisible($0, source: session.transcript) }
                .map(\.id)
        })
        let savedIDs = Set(env.preferences.map(\.id))
        var identities: [UUID: String] = [:]
        for bucket in Dictionary(grouping: facts, by: { HealthFactMatching.candidateKey($0.latest) }).values {
            // Prefer the existing patient identity so its reminder identifier and saved choices remain intact.
            let ordered = bucket.sorted {
                if savedIDs.contains($0.id) != savedIDs.contains($1.id) { return savedIDs.contains($0.id) }
                return $0.id < $1.id
            }
            var groups: [(root: HealthFact, entries: [SummaryEntry])] = []
            for fact in ordered {
                if let index = groups.firstIndex(where: { group in
                    HealthFactConsolidation.preferencesAgree(group.root, fact, savedIDs: savedIDs)
                    && group.entries.allSatisfy { a in fact.occurrences.allSatisfy { b in
                        CareInstructionPresentation.equivalent(a, b, allowDifferentEvidence: checkedIDs.contains(a.id) && checkedIDs.contains(b.id))
                    } }
                }) {
                    for entry in groups[index].entries + fact.occurrences { identities[entry.id] = groups[index].root.id }
                    groups[index].entries += fact.occurrences
                } else { groups.append((fact, fact.occurrences)) }
            }
        }
        var changed = false
        for i in env.sessions.indices {
            guard var entries = env.sessions[i].summaryEntries else { continue }
            for j in entries.indices {
                if let identity = identities[entries[j].id], entries[j].evidence?.instructionIdentity != identity {
                    if entries[j].evidence == nil { entries[j].evidence = ClinicalEvidence() }
                    entries[j].evidence?.instructionIdentity = identity; changed = true
                }
            }
            env.sessions[i].summaryEntries = entries
        }
        if changed { try saveEnvelope(env) }
    }

    public func combineCareInstructions(keeping rootID: String, duplicateID: String) throws -> CareCombinationUndo {
        var env = try loadEnvelope()
        let snapshot = HealthMemorySnapshot(sessions: env.sessions, preferences: env.preferences)
        let facts = HealthMemoryProjection.facts(in: snapshot, verifiedOnly: false)
        guard let root = facts.first(where: { $0.id == rootID }), let other = facts.first(where: { $0.id == duplicateID }),
              root.id != other.id, CareInstructionPresentation.applies(root.latest), root.category == other.category,
              root.isAction == other.isAction,
              !env.preferences.contains(where: { preference in
                  guard preference.id == other.id else { return false }
                  let kept = root.preference
                  return preference.reminderEnabled || preference.clinicalStatus != kept.clinicalStatus
                      || preference.actionStatus != kept.actionStatus || preference.dueDate != kept.dueDate
                      || preference.hidden != kept.hidden || preference.topicIDs != kept.topicIDs
                      || preference.practitionerContactID != kept.practitionerContactID
                      || preference.reviewedRevision != kept.reviewedRevision
              }) else {
            throw SessionStoreError.ioFailed("This duplicate has saved edits or settings. Keep the instructions separate to preserve them.")
        }
        let ids = Set((root.occurrences + other.occurrences).map(\.id))
        var previous: [UUID: String] = [:], absent = Set<UUID>()
        for i in env.sessions.indices {
            guard var entries = env.sessions[i].summaryEntries else { continue }
            for j in entries.indices where ids.contains(entries[j].id) {
                if let old = entries[j].evidence?.instructionIdentity { previous[entries[j].id] = old }
                else { absent.insert(entries[j].id) }
                if entries[j].evidence == nil { entries[j].evidence = ClinicalEvidence() }
                entries[j].evidence?.instructionIdentity = rootID
            }
            env.sessions[i].summaryEntries = entries
        }
        try saveEnvelope(env)
        return CareCombinationUndo(identities: previous, absentIdentities: absent)
    }

    public func undoCareCombination(_ undo: CareCombinationUndo) throws {
        var env = try loadEnvelope()
        for i in env.sessions.indices {
            guard var entries = env.sessions[i].summaryEntries else { continue }
            for j in entries.indices where undo.identities[entries[j].id] != nil || undo.absentIdentities.contains(entries[j].id) {
                let previousIdentity = undo.identities[entries[j].id]
                entries[j].evidence?.instructionIdentity = previousIdentity
                entries[j].evidence?.combinationExcluded = true
            }
            env.sessions[i].summaryEntries = entries
        }
        try saveEnvelope(env)
    }

    public func saveTopic(_ topic: HealthTopic) throws {
        var env = try loadEnvelope()
        if let index = env.topics.firstIndex(where: { $0.id == topic.id }) { env.topics[index] = topic }
        else { env.topics.append(topic) }
        try saveEnvelope(env)
    }

    /// Links selected facts atomically without changing their source evidence.
    public func assignPractitioner(_ contactID: UUID?, factIDs: [String]) throws {
        var env = try loadEnvelope()
        if let contactID, !env.careTeam.contains(where: { $0.id == contactID }) {
            throw SessionStoreError.ioFailed("The selected contact is no longer available.")
        }
        for id in Set(factIDs) {
            var preference = env.preferences.first(where: { $0.id == id }) ?? HealthFactPreference(id: id)
            preference.practitionerContactID = contactID
            preference.updatedAt = Date()
            if let index = env.preferences.firstIndex(where: { $0.id == id }) { env.preferences[index] = preference }
            else { env.preferences.append(preference) }
        }
        try saveEnvelope(env)
    }

    @discardableResult public func saveCareTeamMember(_ member: CareTeamMember) throws -> [CareTeamMember] {
        var env = try loadEnvelope()
        let index = env.careTeam.firstIndex(where: { $0.id == member.id }) ?? env.careTeam.endIndex
        if index == env.careTeam.endIndex { env.careTeam.append(member) } else { env.careTeam[index] = member }
        try saveMetadata(env, member: (index, member))
        return HealthFactMatching.displayContacts(env.careTeam)
    }

    public func deleteCareTeamMember(id: UUID) throws {
        var env = try loadEnvelope()
        let removed = Set(env.careTeam.filter { $0.id == id || $0.duplicateOf == id }.map(\.id))
        for index in env.preferences.indices where env.preferences[index].practitionerContactID.map(removed.contains) == true {
            env.preferences[index].practitionerContactID = nil
        }
        for i in env.sessions.indices { env.sessions[i].linkedMemberIDs?.subtract(removed) }
        env.careTeam.removeAll { removed.contains($0.id) }
        try saveEnvelope(env)
    }

    public func combineCareTeamMembers(keeping rootID: UUID, duplicateID: UUID) throws -> HealthCombinationUndo {
        var env = try loadEnvelope()
        let displayed = HealthFactMatching.displayContacts(env.careTeam)
        guard rootID != duplicateID, let root = displayed.first(where: { $0.id == rootID }),
              let other = displayed.first(where: { $0.id == duplicateID }),
              HealthFactMatching.contactsCompatible(root, other) else {
            throw SessionStoreError.ioFailed("These contacts have conflicting contact details. Edit them before combining so no information is lost.")
        }
        let affected = env.careTeam.filter { $0.id == rootID || $0.id == duplicateID || $0.duplicateOf == rootID || $0.duplicateOf == duplicateID }
        for i in env.careTeam.indices where env.careTeam[i].id == duplicateID || env.careTeam[i].duplicateOf == duplicateID {
            env.careTeam[i].duplicateOf = rootID
        }
        try saveEnvelope(env)
        return .contacts(.init(members: affected, combinedID: rootID))
    }

    public func savePreference(_ preference: HealthFactPreference) throws {
        var env = try loadEnvelope()
        // Anchor patient decisions to their existing facts before a later extraction changes wording.
        for i in env.sessions.indices {
            guard var entries = env.sessions[i].summaryEntries else { continue }
            for j in entries.indices where HealthMemoryProjection.key(for: entries[j]) == preference.id && entries[j].evidence?.instructionIdentity == nil {
                if entries[j].evidence == nil { entries[j].evidence = ClinicalEvidence() }
                entries[j].evidence?.factIdentity = preference.id
            }
            env.sessions[i].summaryEntries = entries
        }
        if let index = env.preferences.firstIndex(where: { $0.id == preference.id }) { env.preferences[index] = preference }
        else { env.preferences.append(preference) }
        try saveEnvelope(env)
    }

    public func saveProfile(_ profile: PatientProfile) throws {
        var env = try loadEnvelope()
        env.profile = profile
        try saveEnvelope(env)
    }

    /// Patch one occurrence inside the actor; concurrent edits cannot overwrite each other's session snapshots.
    /// An old markdown-only summary becomes visible without requiring cloud processing.
    public func importLegacySummary(sessionID: UUID, expectedSummary: String, entries: [SummaryEntry]) throws {
        var env = try loadEnvelope()
        guard !entries.isEmpty, let index = env.sessions.firstIndex(where: { $0.id == sessionID }),
              env.sessions[index].summary == expectedSummary,
              env.sessions[index].summaryEntries?.isEmpty != false else { return }
        env.sessions[index].summaryEntries = entries
        try saveEnvelope(env)
    }

    public func carePlanCards() -> [CarePlanCard] { (try? loadEnvelope().carePlanCards) ?? [] }

    public func saveCarePlanCard(_ card: CarePlanCard, input: CarePlanCardInput) throws {
        var env = try loadEnvelope()
        guard card.id == input.id, card.fingerprint == input.fingerprint,
              let current = env.sessions.first(where: { $0.id == input.session.id }),
              current.transcript == input.session.transcript,
              current.summaryEntries == input.session.summaryEntries,
              Set(input.entries.map(\.id)).isSubset(of: Set((current.summaryEntries ?? []).map(\.id))) else {
            throw SessionStoreError.ioFailed("Care details changed while the plan was being prepared.")
        }
        env.carePlanCards.removeAll { $0.id == card.id }
        env.carePlanCards.append(card)
        try saveEnvelope(env)
    }

    public func publishCareOrganization(sessionID: UUID, source: String, originals: [SummaryEntry], replacements: [SummaryEntry]) throws {
        var env = try loadEnvelope()
        guard let index = env.sessions.firstIndex(where: { $0.id == sessionID }),
              env.sessions[index].transcript == source,
              originals.count == replacements.count,
              Set(originals.map(\.id)) == Set(replacements.map(\.id)) else {
            throw SessionStoreError.ioFailed("Care details changed during organization. Retry with the latest records.")
        }
        var entries = env.sessions[index].summaryEntries ?? []
        for original in originals {
            guard let i = entries.firstIndex(where: { $0.id == original.id }), entries[i] == original,
                  let replacement = replacements.first(where: { $0.id == original.id }),
                  replacement.evidence?.assessment?.admission == .supported,
                  replacement.evidence?.assessment?.sourceHash == SummaryVerification.hash(source),
                  replacement.evidence?.assessment?.contentHash == SummaryVerification.contentHash(replacement) else {
                throw SessionStoreError.ioFailed("Care details changed or could not be checked. Previous details are unchanged.")
            }
            var restored = replacement
            restored.updatedAt = original.updatedAt
            restored.evidence?.careInstruction = original.evidence?.careInstruction
            restored.evidence?.careOrganizationVersion = original.evidence?.careOrganizationVersion
            restored.evidence?.assessment = original.evidence?.assessment
            guard restored == original else {
                throw SessionStoreError.ioFailed("Care organization attempted to change original facts.")
            }
            entries[i] = replacement
        }
        env.sessions[index].summaryEntries = entries
        try saveEnvelope(env)
    }

    public func saveSummaryEntry(_ entry: SummaryEntry) throws {
        var env = try loadEnvelope()
        guard let index = env.sessions.firstIndex(where: { $0.id == entry.sourceSessionID }) else {
            throw SessionStoreError.ioFailed("The original record is no longer available.")
        }
        var updated = entry
        let previous = env.sessions[index].summaryEntries?.first { $0.id == entry.id }
        if let previous, previous.category != updated.category {
            updated.originalCategory = previous.originalCategory ?? previous.category
            updated.origin = previous.origin == .userAdded ? .userAdded : .userEdited
            let identity = HealthMemoryProjection.key(for: previous)
            let sharesIdentity = env.sessions.contains { session in
                (session.summaryEntries ?? []).contains { $0.id != entry.id && HealthMemoryProjection.key(for: $0) == identity }
            }
            let newIdentity = sharesIdentity ? "record-detail|" + entry.id.uuidString : identity
            if updated.evidence == nil { updated.evidence = ClinicalEvidence() }
            updated.evidence?.factIdentity = newIdentity
            let isInstruction = CareInstructionPresentation.applies(updated)
            updated.evidence?.instructionIdentity = isInstruction ? newIdentity : nil
            if var bullets = env.sessions[index].recordBullets {
                for i in bullets.indices where bullets[i].heading == previous.category.displayTitle &&
                    (bullets[i].detailEntryIDs?.contains(entry.id) == true || bullets[i].supports(previous)) {
                    if bullets[i].detailEntryIDs?.contains(entry.id) != true {
                        bullets[i].detailEntryIDs = (bullets[i].detailEntryIDs ?? []) + [entry.id]
                    }
                    bullets[i].heading = updated.category == .followUp ? SummaryEntryCategory.carePlan.displayTitle : updated.category.displayTitle
                }
                env.sessions[index].recordBullets = RecordBullet.groupedByCategory(bullets)
            }
        } else if let previous, !CareInstructionPresentation.applies(previous) {
            let identity = HealthMemoryProjection.key(for: previous)
            for i in env.sessions.indices {
                guard var rows = env.sessions[i].summaryEntries else { continue }
                for j in rows.indices where HealthMemoryProjection.key(for: rows[j]) == identity {
                    if rows[j].evidence == nil { rows[j].evidence = ClinicalEvidence() }
                    rows[j].evidence?.factIdentity = identity
                }
                env.sessions[i].summaryEntries = rows
            }
            if updated.evidence == nil { updated.evidence = ClinicalEvidence() }
            updated.evidence?.factIdentity = identity
        }
        var entries = env.sessions[index].summaryEntries ?? []
        if let i = entries.firstIndex(where: { $0.id == updated.id }) { entries[i] = updated }
        else { entries.append(updated) }
        env.sessions[index].summaryEntries = entries
        invalidateFolderSummary(&env, folderID: env.sessions[index].folderID)
        try saveEnvelope(env)
    }

    public func verifiedPairDecision(_ key: String) throws -> Bool? { try loadEnvelope().verifiedPairDecisions[key] }

    @discardableResult
    public func saveVerifiedPairDecision(_ key: String, equivalent: Bool, root: HealthFact, other: HealthFact) throws -> HealthCombinationUndo? {
        var env = try loadEnvelope()
        let snapshot = HealthMemorySnapshot(sessions: env.sessions, preferences: env.preferences)
        let facts = HealthMemoryProjection.facts(in: snapshot, verifiedOnly: true)
        guard let a = facts.first(where: { $0.id == root.id }), let b = facts.first(where: { $0.id == other.id }),
              a.revision == root.revision, b.revision == other.revision,
              (a.occurrences + b.occurrences).allSatisfy({ $0.evidence?.combinationExcluded != true }) else { return nil }
        var undo: HealthCombinationUndo?
        if equivalent {
            // Reuse the patient-preference guards and preserve every original occurrence.
            // A conflict is a valid reason to retain separate cards, not to retry the model forever.
            undo = try? combineHealthFacts(keeping: a.id, duplicateID: b.id)
            env = try loadEnvelope()
        }
        env.verifiedPairDecisions[key] = equivalent
        try saveEnvelope(env)
        return undo
    }

    public func saveContactGroupReview(_ key: String, groups: [[String]], expected: [HealthFact], sources: [Session]) throws -> [HealthCombinationUndo] {
        let env = try loadEnvelope()
        let current = HealthMemoryProjection.facts(in: .init(sessions: env.sessions, preferences: env.preferences))
        let ids = expected.map(\.id), flattened = groups.flatMap { $0 }
        guard flattened.count == ids.count, Set(flattened) == Set(ids), groups.allSatisfy({ !$0.isEmpty }),
              expected.allSatisfy({ old in current.contains { $0.id == old.id && $0.revision == old.revision &&
                  $0.category == .practitionerContact && $0.occurrences.allSatisfy { $0.evidence?.combinationExcluded != true } } }) else { return [] }
        let sourceIDs = Set(expected.flatMap(\.occurrences).compactMap(\.sourceSessionID))
        guard sourceIDs.allSatisfy({ id in
            guard let old = sources.first(where: { $0.id == id }), let live = env.sessions.first(where: { $0.id == id }) else { return false }
            return old.transcript == live.transcript
        }) else { return [] }
        // No actor suspension between revision checks and preference-guarded combinations.
        var undos: [HealthCombinationUndo] = []
        for group in groups {
            for other in group.dropFirst() {
                if let undo = try? combineHealthFacts(keeping: group[0], duplicateID: other) { undos.append(undo) }
            }
        }
        var updated = try loadEnvelope()
        updated.verifiedPairDecisions[key] = true
        try saveEnvelope(updated)
        return undos
    }

    /// A durable run token prevents stale or overlapping extraction from publishing.
    public func beginSummaryRun(sessionID: UUID, expected: Session, promptVersion: String = SummaryVerification.promptVersion) throws -> SummaryRun {
        var env = try loadEnvelope()
        guard let i = env.sessions.firstIndex(where: { $0.id == sessionID }),
              env.sessions[i].transcript == expected.transcript else { throw SummaryCommitError.sourceChanged }
        if var existing = env.sessions[i].summaryRun,
           existing.stage != .complete,
           existing.sourceHash == SummaryVerification.hash(expected.transcript),
           existing.version == SummaryVerification.version,
           existing.promptVersion == promptVersion,
           env.sessions[i].summaryDrafts != nil {
            existing.stage = .fetching
            existing.updatedAt = Date()
            env.sessions[i].summaryRun = existing
            try saveEnvelope(env)
            return existing
        }
        let run = SummaryRun(source: expected.transcript, promptVersion: promptVersion)
        env.sessions[i].summaryRun = run
        env.sessions[i].summaryDrafts = []
        try saveEnvelope(env)
        return run
    }

    public func summaryWorkUnits(sessionID: UUID, runID: UUID) throws -> [String: FastDetailsWorkUnit] {
        let env = try loadEnvelope()
        guard let session = env.sessions.first(where: { $0.id == sessionID }),
              session.summaryRun?.id == runID,
              session.summaryRun?.sourceHash == SummaryVerification.hash(session.transcript) else { throw SummaryCommitError.sourceChanged }
        return session.summaryRun?.workUnits ?? [:]
    }

    /// Per-unit merge, never a read/replace of another concurrently completed section.
    public func checkpointSummaryUnit(sessionID: UUID, runID: UUID, key: String, unit: FastDetailsWorkUnit) throws {
        var env = try loadEnvelope()
        guard let i = env.sessions.firstIndex(where: { $0.id == sessionID }),
              env.sessions[i].summaryRun?.id == runID,
              env.sessions[i].summaryRun?.stage != .complete,
              env.sessions[i].summaryRun?.sourceHash == SummaryVerification.hash(env.sessions[i].transcript) else { throw SummaryCommitError.sourceChanged }
        var units = env.sessions[i].summaryRun?.workUnits ?? [:]
        if let previous = units[key], previous != unit { throw SummaryCommitError.sourceChanged }
        units[key] = unit
        env.sessions[i].summaryRun?.workUnits = units
        env.sessions[i].summaryRun?.updatedAt = Date()
        try saveEnvelope(env)
    }

    public func summaryDrafts(sessionID: UUID, runID: UUID) throws -> [SummaryEntry] {
        let env = try loadEnvelope()
        guard let session = env.sessions.first(where: { $0.id == sessionID }), session.summaryRun?.id == runID,
              session.summaryRun?.sourceHash == SummaryVerification.hash(session.transcript) else { throw SummaryCommitError.sourceChanged }
        return session.summaryDrafts ?? []
    }

    public func checkpointSummaryDraft(sessionID: UUID, runID: UUID, entries: [SummaryEntry],
                                       completedSourceChunks: Int? = nil) throws {
        var env = try loadEnvelope()
        guard let i = env.sessions.firstIndex(where: { $0.id == sessionID }), env.sessions[i].summaryRun?.id == runID,
              env.sessions[i].summaryRun?.sourceHash == SummaryVerification.hash(env.sessions[i].transcript) else { throw SummaryCommitError.sourceChanged }
        env.sessions[i].summaryDrafts = entries
        if let completedSourceChunks {
            let previous = env.sessions[i].summaryRun?.completedSourceChunks ?? 0
            env.sessions[i].summaryRun?.completedSourceChunks = max(previous, completedSourceChunks)
        }
        env.sessions[i].summaryRun?.updatedAt = Date()
        try saveEnvelope(env)
    }

    public func updateSummaryRun(sessionID: UUID, runID: UUID, stage: SummaryRun.Stage) throws {
        var env = try loadEnvelope()
        guard let i = env.sessions.firstIndex(where: { $0.id == sessionID }), env.sessions[i].summaryRun?.id == runID else { return }
        env.sessions[i].summaryRun?.stage = stage
        env.sessions[i].summaryRun?.updatedAt = Date()
        try saveEnvelope(env)
    }

    public func wholeHistoryIsCurrent() throws -> Bool {
        let env = try loadEnvelope()
        return env.wholeHistorySourceFingerprint == WholeHistoryPublication.fingerprint(env.sessions)
    }
    public func wholeHistoryOverview() throws -> String? { try loadEnvelope().wholeHistoryOverview }
    public func wholeHistoryOverviewIsCurrent() throws -> Bool {
        let env = try loadEnvelope()
        return env.wholeHistoryOverview != nil && env.wholeHistoryOverviewSourceFingerprint == WholeHistoryPublication.fingerprint(env.sessions)
    }

    /// Narrow recovery for the v7 category-collapse regression. Caller gates protocol version.
    /// Full backup and revisions make this reversible; transcripts and the new record stay intact.
    public func recoverWholeHistoryCategories() throws -> Int {
        var env=try loadEnvelope();var changed=0
        for index in env.sessions.indices {
            let session=env.sessions[index]
            guard let recovered=WholeHistoryPublication.categoryRecovery(for:session) else {continue}
            if changed==0 {
                let backup=directoryURL.appendingPathComponent("pre-category-recovery-v7.json")
                if !fileManager.fileExists(atPath:backup.path) {try encoder.encode(env).write(to:backup,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])}
            }
            env.sessions[index].summaryRevisions=(session.summaryRevisions ?? []) + [SummaryRevision(runID:UUID(),entries:session.summaryEntries ?? [])]
            env.sessions[index].summaryEntries=SummaryEntryMerge.merging(generated:recovered,existing:session.summaryEntries,supersedeUnmatchedGenerated:true)
            env.sessions[index].summary=(env.sessions[index].summaryEntries ?? []).filter{!$0.isDeleted && $0.evidence?.assessment?.admission != .superseded}.map{"- "+$0.title+($0.details.isEmpty ? "":": "+$0.details)}.joined(separator:"\n")
            invalidateFolderSummary(&env,folderID:session.folderID);changed+=1
        }
        if changed>0 {try saveEnvelope(env)}
        return changed
    }

    /// Commit the full source snapshot atomically. Preserve edits, preferences and
    /// original transcripts, and retain a local pre-B backup and per-record revisions.
    @discardableResult
    public func publishWholeHistory(_ publication: WholeHistoryPublication, expected: [Session],
                                    retainRecordsWithMissingCategories: Bool = false,
                                    acceptedCategoryChanges: [UUID:String] = [:]) throws -> Int {
        try Task.checkCancellation()
        var env = try loadEnvelope()
        let ready = env.sessions.filter { !$0.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.processingState != .failed && $0.processingState != .transcribing }
        guard Set(ready.map(\.id)) == Set(expected.map(\.id)),
              WholeHistoryPublication.fingerprint(ready) == WholeHistoryPublication.fingerprint(expected),
              Set(publication.entries.keys) == Set(expected.map(\.id)) else { throw SummaryCommitError.sourceChanged }
        let fingerprint = WholeHistoryPublication.fingerprint(expected)
        let reviews=Dictionary(uniqueKeysWithValues:ready.compactMap {session -> (UUID,WholeHistoryCategoryReview)? in
            guard let review=WholeHistoryPublication.categoryReview(previous:session.summaryEntries ?? [],generated:publication.entries[session.id] ?? [],session:session) else {return nil}
            return (session.id,review)
        })
        guard acceptedCategoryChanges.allSatisfy({reviews[$0.key]?.token == $0.value}) else {throw SummaryCommitError.sourceChanged}
        let retainedIDs = Set(ready.filter { session in
            acceptedCategoryChanges[session.id] == nil && !WholeHistoryPublication.missingCategories(
                previous: session.summaryEntries ?? [],
                generated: publication.entries[session.id] ?? [],
                session: session
            ).isEmpty
        }.map(\.id))
        guard retainedIDs.isEmpty || retainRecordsWithMissingCategories else {
            throw SummaryCommitError.categoryCoverageChanged
        }
        for session in ready {
            for entry in publication.entries[session.id] ?? [] {
                guard entry.sourceSessionID == session.id,
                      entry.evidence?.assessment?.admission == .sourceLinked,
                      entry.evidence?.assessment?.sourceHash == SummaryVerification.hash(session.transcript),
                      entry.evidence?.assessment?.contentHash == SummaryVerification.contentHash(entry),
                      entry.evidence?.assessment?.citations.isEmpty == false,
                      entry.evidence?.assessment?.citations.allSatisfy({ !$0.excerpt.isEmpty && session.transcript.contains($0.excerpt) }) == true else { throw SummaryCommitError.sourceChanged }
            }
        }
        let backup = directoryURL.appendingPathComponent("pre-whole-history-sessions.json")
        if !fileManager.fileExists(atPath: backup.path) {
            try encoder.encode(env).write(to: backup, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        for index in env.sessions.indices where publication.entries[env.sessions[index].id] != nil && !retainedIDs.contains(env.sessions[index].id) {
            let previous = env.sessions[index].summaryEntries ?? []
            let source = env.sessions[index].transcript
            var run = SummaryRun(source: source, stage: .complete, promptVersion: WholeHistoryPublication.version)
            run.categoryChangeReviewToken=acceptedCategoryChanges[env.sessions[index].id]
            run.updatedAt = Date()
            env.sessions[index].summaryRevisions = (env.sessions[index].summaryRevisions ?? []) + [SummaryRevision(runID: run.id, entries: previous)]
            env.sessions[index].summaryEntries = SummaryEntryMerge.merging(generated: publication.entries[env.sessions[index].id] ?? [], existing: previous, supersedeUnmatchedGenerated: true)
            env.sessions[index].summaryRun = run
            env.sessions[index].summaryDrafts = nil
            env.sessions[index].extractionVersion = SummaryVerification.version
            env.sessions[index].summary = (env.sessions[index].summaryEntries ?? []).filter { !$0.isDeleted && $0.evidence?.assessment?.admission != .superseded }.map { "- " + $0.title + ($0.details.isEmpty ? "" : ": " + $0.details) }.joined(separator: "\n")
            let folderID = env.sessions[index].folderID
            invalidateFolderSummary(&env, folderID: folderID)
        }
        for topic in publication.topics where !env.topics.contains(where: { $0.id == topic.id }) { env.topics.append(topic) }
        env.wholeHistorySourceFingerprint = fingerprint
        if retainedIDs.isEmpty, let overview = publication.overview { env.wholeHistoryOverview = overview }
        env.wholeHistoryOverviewSourceFingerprint = retainedIDs.isEmpty && publication.overview != nil ? fingerprint : nil
        try saveEnvelope(env)
        return retainedIDs.count
    }

    public func publishVerifiedSummary(expected: Session, runID: UUID, entries: [SummaryEntry]) throws {
        _ = try healthSnapshot()
        var env = try loadEnvelope()
        guard let i = env.sessions.firstIndex(where: { $0.id == expected.id }),
              env.sessions[i].summaryRun?.id == runID,
              env.sessions[i].transcript == expected.transcript else { throw SummaryCommitError.sourceChanged }
        let previous = env.sessions[i].summaryEntries ?? []
        // Compare patient edits rather than identities, which may have been anchored during refresh.
        let edits = { (entries: [SummaryEntry]) in entries.filter { $0.origin == .userAdded || $0.origin == .userEdited || $0.isDeleted } }
        guard edits(previous) == edits(expected.summaryEntries ?? []) else { throw SummaryCommitError.patientChanged }
        guard entries.allSatisfy({ $0.evidence?.assessment?.sourceHash == SummaryVerification.hash(expected.transcript) }) else {
            throw SummaryCommitError.sourceChanged
        }
        let merged = SummaryEntryMerge.merging(generated: entries, existing: previous, supersedeUnmatchedGenerated: true)
        // Reconciliation keeps stable IDs; content hashes deliberately exclude those IDs.
        env.sessions[i].summaryRevisions = (env.sessions[i].summaryRevisions ?? []) + [SummaryRevision(runID: runID, entries: previous)]
        env.sessions[i].summaryEntries = merged
        env.sessions[i].summaryDrafts = nil
        env.sessions[i].title = env.sessions[i].displayTitle
        let visible = merged.filter { SummaryVerification.isVisible($0, source: expected.transcript) }
        env.sessions[i].summary = SummaryEntryCategory.allCases.compactMap { category in
            let rows = visible.filter { $0.category == category }
            return rows.isEmpty ? nil : "## \(category.displayTitle)\n" + rows.map { "- \($0.title)\($0.details.isEmpty ? "" : ": " + $0.details)" }.joined(separator: "\n")
        }.joined(separator: "\n\n")
        env.sessions[i].extractionVersion = SummaryVerification.version
        env.sessions[i].summaryRun?.stage = .complete
        env.sessions[i].summaryRun?.updatedAt = Date()
        invalidateFolderSummary(&env, folderID: env.sessions[i].folderID)
        try saveEnvelope(env)
    }

    /// Merge generated data against the latest saved edits, never the view's stale copy.
    public func applyExtraction(sessionID: UUID, transcript: String, title: String, summary: String, entries: [SummaryEntry], version: Int) throws {
        _ = try healthSnapshot() // Anchor preferences from older saved files before replacing generated entries.
        var env = try loadEnvelope()
        guard let index = env.sessions.firstIndex(where: { $0.id == sessionID }), env.sessions[index].transcript == transcript else { return }
        env.sessions[index].summary = summary
        env.sessions[index].title = title
        env.sessions[index].summaryEntries = SummaryEntryMerge.merging(generated: entries, existing: env.sessions[index].summaryEntries)
        env.sessions[index].extractionVersion = version
        // Only explicit topic links from the source enter the topic list. No keyword association.
        for entry in entries {
            for name in entry.evidence?.topicNames ?? [] where !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if !env.topics.contains(where: { HealthMemoryProjection.normalize($0.name) == HealthMemoryProjection.normalize(name) }) {
                    env.topics.append(HealthTopic(name: name, bodySystem: entry.evidence?.bodySystem ?? ""))
                }
            }
        }
        invalidateFolderSummary(&env, folderID: env.sessions[index].folderID)
        try saveEnvelope(env)
    }

    public func moveSession(id: UUID, to folderID: UUID?) throws {
        var env = try loadEnvelope()
        guard let index = env.sessions.firstIndex(where: { $0.id == id }) else { return }
        invalidateFolderSummary(&env, folderID: env.sessions[index].folderID)
        env.sessions[index].selectedFolderIDs = folderID.map { [$0] } ?? []
        env.sessions[index].folderID = folderID
        invalidateFolderSummary(&env, folderID: folderID)
        try saveEnvelope(env)
    }

    public func editRecordMetadata(id: UUID, title: String? = nil, time: Date? = nil, members: Set<UUID>? = nil) throws {
        var env = try loadEnvelope()
        guard let i = env.sessions.firstIndex(where: { $0.id == id }) else { throw StoryEditError.notFound }
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedTitle { env.sessions[i].editedRecordTitle = trimmedTitle }
        if let time { env.sessions[i].visitTime = time }
        if let members { env.sessions[i].linkedMemberIDs = members }
        try saveMetadata(env, recordID: id, fields: .init(editedRecordTitle: trimmedTitle,
                                                          visitTime: time, linkedMemberIDs: members))
    }

    public func beginCaptureExtraction(id: UUID, asset: UUID) throws {
        var envelope = try loadEnvelope()
        guard let index = envelope.sessions.firstIndex(where: { $0.id == id }),
              envelope.sessions[index].sourceAssets?.contains(where: { $0.id == asset }) == true,
              envelope.sessions[index].capture?.failedAssets.remove(asset) != nil else { return }
        try saveEnvelope(envelope)
    }

    /// Commit one extraction checkpoint against the current row, preserving simultaneous filing and detail edits.
    public func checkpointCapture(id: UUID, asset: UUID?, text: String?, publish: Bool,
                                  finishIfExtracted: Bool = false) throws {
        var envelope = try loadEnvelope()
        guard let index = envelope.sessions.firstIndex(where: { $0.id == id }),
              var capture = envelope.sessions[index].capture, !publish || !capture.isDraft else { return }
        if let asset {
            guard envelope.sessions[index].sourceAssets?.contains(where: { $0.id == asset }) == true else { return }
            if let text {
                if !capture.isDraft, capture.textByAsset[asset] == nil,
                   envelope.story.sources.contains(where: { $0.recordID == id && $0.patientEdited }),
                   let source = envelope.sessions[index].sourceAssets?.first(where: { $0.id == asset }) {
                    envelope.sessions[index].transcript += "\n\n" + source.displayName + "\n" + text
                }
                capture.textByAsset[asset] = text
                capture.failedAssets.remove(asset)
            } else {
                capture.failedAssets.insert(asset)
            }
        }
        if !capture.isDraft && !envelope.story.sources.contains(where: { $0.recordID == id && $0.patientEdited }) {
            var passages: [String] = []
            if !capture.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                passages.append("Patient notes\n" + capture.notes)
            }
            for source in envelope.sessions[index].sourceAssets ?? [] {
                if let text = capture.textByAsset[source.id] {
                    passages.append(source.displayName + "\n" + text)
                }
            }
            envelope.sessions[index].transcript = passages.joined(separator: "\n\n")
        }
        let finished = finishIfExtracted && !capture.isDraft && capture.pending &&
            (envelope.sessions[index].sourceAssets ?? []).allSatisfy { capture.textByAsset[$0.id] != nil }
        if publish || finished {
            envelope.sessions[index].processingState = .ready
            capture.pending = false
        }
        envelope.sessions[index].capture = capture
        try saveEnvelope(envelope)
    }

    public func updateTranscript(sessionID: UUID, transcript: String?, error: String?) throws {
        var env = try loadEnvelope()
        guard let index = env.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        if let transcript {
            env.sessions[index].transcript = transcript
            env.sessions[index].extractionVersion = nil
        }
        env.sessions[index].processingState = error == nil ? .ready : .failed
        env.sessions[index].processingError = error
        try saveEnvelope(env)
    }

    public func recordOverviewReceipt() throws -> RecordUpdateReceipt? {try loadEnvelope().recordOverview}
    public func saveRecordOverviewReceipt(_ receipt:RecordUpdateReceipt) throws {var env=try loadEnvelope();env.recordOverview=receipt;try saveEnvelope(env)}
    public func recordUpdateReceipt() throws -> RecordUpdateReceipt? { try loadEnvelope().recordUpdate }
    public func saveRecordUpdateReceipt(_ receipt: RecordUpdateReceipt) throws {
        var env=try loadEnvelope();env.recordUpdate=receipt;try saveEnvelope(env)
    }
    public func invalidateIncrementalRecordRevision(_ id:UUID?) throws {
        var env=try loadEnvelope()
        if let id {env.completedRecordRevisions.removeValue(forKey:id.uuidString)}else{env.completedRecordRevisions=[:]}
        try saveEnvelope(env)
    }
    public func recordsNeedingIncrementalUpdate() throws -> [Session] {
        let env=try loadEnvelope()
        let undone=Set(env.story.edits.filter{$0.state=="undone"}.compactMap(\.addedRecordID))
        return env.sessions.filter {!undone.contains($0.id) && !$0.transcript.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && $0.processingState != .transcribing && $0.processingState != .failed && env.completedRecordRevisions[$0.id.uuidString] != IncrementalRecordUpdate.sourceHash($0.transcript)}
    }
    /// A unit receipt and its visible facts commit together; replay cannot append revisions twice.
    public func publishRecordUnit(_ facts:[IncrementalRecordFact],recordID:UUID,sourceHash:String,unitKey:String,updateID:UUID) throws {
        var env=try loadEnvelope()
        guard !env.story.edits.contains(where:{$0.state=="undone" && $0.addedRecordID==recordID}),var receipt=env.recordUpdate,receipt.id==updateID,receipt.state != "cancelled",let i=env.sessions.firstIndex(where:{$0.id==recordID}),IncrementalRecordUpdate.sourceHash(env.sessions[i].transcript)==sourceHash else {throw SummaryCommitError.sourceChanged}
        if receipt.publishedUnits.contains(unitKey) {return}
        var generated=try IncrementalRecordUpdate.entries(facts,session:env.sessions[i])
        if let revision=env.story.sources.last(where:{$0.recordID==recordID}),revision.patientEdited {
            for index in generated.indices {
                generated[index].provenance="Patient-corrected source text"
                let attribution=generated[index].evidence?.sourceAttribution ?? "not recorded"
                generated[index].evidence?.sourceAttribution="Patient-corrected text; original attribution: "+attribution
            }
        }
        let prior=env.sessions[i].summaryEntries ?? []
        for index in generated.indices {
            let previous=AssertionReconciler.match(generated[index],in:prior)
            env.assertionReconciliations.append(AssertionReconciliation(updateID:updateID,recordID:recordID,occurrenceID:previous?.id ?? generated[index].id,previousID:previous?.id,outcome:previous == nil && prior.contains(where: {$0.evidence?.sourceAssertion?.name != nil && $0.evidence?.sourceAssertion?.name == generated[index].evidence?.sourceAssertion?.name && $0.sourceExcerpt == generated[index].sourceExcerpt}) ? "conflicting":AssertionReconciler.outcome(generated[index],previous:previous)))
            if let old=previous {
                if old.origin == .userEdited || old.origin == .userAdded || old.isDeleted {generated[index]=old}
                else {generated[index].id=old.id;generated[index].createdAt=old.createdAt}
            }
        }
        for entry in generated where entry.category == .medications {
            guard let id=entry.evidence?.medicationProductID,let key=BClinicalPresentation.productKey(entry),let name=BClinicalPresentation.medication(entry)["name"] else {continue}
            if !env.medicationProducts.contains(where:{$0.id==id}) {
                let fields=BClinicalPresentation.medication(entry)
                env.medicationProducts.append(MedicationProduct(id:id,key:key,name:name,strength:fields["strength"],form:fields["form"]))
            }
        }
        let replacedIDs=Set(generated.map(\.id))
        var merged=SummaryEntryMerge.merging(generated:generated,existing:prior.filter {!replacedIDs.contains($0.id)})
        let kept=Set(merged.map(\.id))
        merged += prior.filter {!kept.contains($0.id)}
        // An unchanged source omission is unresolved, never an instruction to erase history.
        env.sessions[i].summaryEntries=merged
        env.sessions[i].summary=merged.filter {HealthStoryEligibility.includes($0)}.map {"- " + $0.title}.joined(separator:"\n")
        env.sessions[i].summaryRevisions=(env.sessions[i].summaryRevisions ?? [])+[SummaryRevision(runID:updateID,entries:prior)]
        for fact in facts {for name in fact.conditions {
            let system=fact.conditionSystems?.first(where:{$0.name==name})?.system ?? ""
            let topic=HealthTopic(id:IncrementalRecordUpdate.stableID("condition:"+name.lowercased()),name:name,bodySystem:system)
            if let existing=env.topics.firstIndex(where:{$0.id==topic.id}) {
                if ["","unknown","other"].contains(env.topics[existing].bodySystem), !["","unknown"].contains(system) {env.topics[existing].bodySystem=system}
            } else {env.topics.append(topic)}
        }}
        receipt.publishedUnits.append(unitKey);env.recordUpdate=receipt
        env.wholeHistorySourceFingerprint=nil;env.wholeHistoryOverviewSourceFingerprint=nil
        try saveEnvelope(env)
    }
    public func finishRecordUpdate(_ id:UUID,state:String) throws {
        var env=try loadEnvelope()
        guard var receipt=env.recordUpdate,receipt.id==id,receipt.state != "cancelled" else {throw SummaryCommitError.sourceChanged}
        receipt.state=state;env.recordUpdate=receipt
        let reconciled=Set(env.assertionReconciliations.filter {$0.updateID==id}.map(\.occurrenceID))
        for session in env.sessions where receipt.sources[session.id.uuidString] != nil {
            for entry in session.summaryEntries ?? [] where !reconciled.contains(entry.id) {
                env.assertionReconciliations.append(AssertionReconciliation(updateID:id,recordID:session.id,occurrenceID:entry.id,previousID:entry.id,outcome:"unresolved"))
            }
        }
        for (id,hash) in receipt.sources {
            guard let session=env.sessions.first(where:{$0.id.uuidString==id}),IncrementalRecordUpdate.sourceHash(session.transcript)==hash else {continue}
            env.completedRecordRevisions[id]=hash
        }
        try saveEnvelope(env)
    }

    private func atomicWrite(_ data: Data) throws {
        let tempURL = directoryURL.appendingPathComponent("\(Self.sessionsFileName).tmp", isDirectory: false)
        do {
            #if os(iOS)
            try data.write(to: tempURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: tempURL, options: [.atomic])
            #endif
            if fileManager.fileExists(atPath: fileURL.path) {
                _ = try fileManager.replaceItemAt(fileURL, withItemAt: tempURL, backupItemName: nil, options: [])
            } else {
                try fileManager.moveItem(at: tempURL, to: fileURL)
            }
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw SessionStoreError.ioFailed(error.localizedDescription)
        }
    }
}

public enum SummaryCommitError: LocalizedError {
    case sourceChanged, patientChanged, categoryCoverageChanged
    public var errorDescription: String? {
        switch self {
        case .categoryCoverageChanged: return "This update left out a previously saved category from unchanged records. Your saved details have been kept. The new result needs review before replacing them."
        case .sourceChanged: return "The original changed while its summary was being checked. Please retry."
        case .patientChanged: return "Your edits were saved. Please retry the summary so it includes those changes."
        }
    }
}

extension SessionStore {
    // A replacement or cleared history receives fresh scopes, even for the same account.
    public func watchCaptureScope(accountKey: UUID) throws -> UUID {
        let file = storageDirectory.appendingPathComponent(".watch-scope-" + accountKey.uuidString)
        if FileManager.default.fileExists(atPath: file.path) {
            return try JSONDecoder().decode(UUID.self, from: Data(contentsOf: file))
        }
        let scope = UUID()
        try JSONEncoder().encode(scope).write(to: file, options: .atomic)
        return scope
    }

    /// The Watch capture ID identifies both the private draft and its single original source.
    public func importWatchRecording(id: UUID, date: Date, duration: TimeInterval, audio: URL,
                                     accountKey: UUID, expectedScope: UUID) throws {
        guard try watchCaptureScope(accountKey: accountKey) == expectedScope else {
            throw CocoaError(.fileReadNoPermission)
        }
        guard try !loadAll().contains(where: { $0.id == id }) else { return }
        let sources = SessionSourceStore(storageDirectory: storageDirectory)
        let asset = SessionSourceAsset(id: id, kind: .audio, relativePath: "watch.caf", displayName: "Watch recording", createdAt: date)
        let destination = sources.url(for: asset, sessionID: id)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: destination.path) {
            let temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try FileManager.default.copyItem(at: audio, to: temporary)
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: temporary.path)
            #endif
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        var draft = Session(id: id, date: date, transcript: "", title: "Watch recording", sourceAssets: [asset])
        draft.capture = RecordCapture()
        draft.capture?.patientTitle = "Watch recording"
        draft.capture?.duration = duration
        try upsert(draft)
    }
}
