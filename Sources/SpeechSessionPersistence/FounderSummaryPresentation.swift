import Foundation

/// Read-only organization for the founder V1 handoff. Original statements and
/// citations are retained; this layer never invents a diagnosis, date or status.
public struct FounderSummaryPresentation: Sendable {
    // Frozen report evidence deliberately strips internal assertion fields.
    // Decode just the clinical fields used by the handoff.
    private struct HandoffEvidence: Decodable {
        var medication: StructuredMedication?
        var careInstruction: CareInstruction?
        var practitioner: String?
        var sourceAttribution: String?
        var dose: String?
        var frequency: String?
        var reasonStarted: String?
        var reasonStopped: String?
        var conditionGroup: String?
        var actionKind: String?
        var bodySystem: String?
        var topicNames: [String]?
        var excerpt: String?
    }

    public static let planHeaders = ["Item", "Detail", "Status", "Date"]
    public static let medicationHeaders = ["Medication / supplement", "Condition / purpose", "Recorded date", "Practitioner / source"]
    public static let coordinationHeaders = ["Practitioner", "Practice & contact", "Reason for care"]
    public static let careTeamLegend = "A dash in Care team means the records do not link a practitioner or service to that item."
    public static let conditionHeaders = ["When", "Detail", "Care team"]

    public let blocks: [StorySummaryBlock]
    public let dates: [StorySummaryBulletDate]
    public private(set) var snapshotSources: [String: [String]] = [:]
    public let sources: [String: [String]]

    public init(summary: StorySharedSummary, hasAbnormalLabs: Bool, patientName: String?, pdfSnapshotBySystem: Bool = false, excludeSensitiveDetails: Bool = false) {
        let isFounder = summary.practitionerPolicy == "founder-v1"
        let references = summary.pointReferences ?? []
        var partIndex: [String: [Int]] = [:]
        var providerNotes: [(index: Int, note: String)] = []
        func bulletParts(_ text: String) -> [String] {
            StorySummaryDocument.splitShareItems(.bullet(text)).compactMap {
                if case let .bullet(value) = $0 { return value }
                return nil
            }
        }
        for (index, reference) in references.enumerated() {
            for part in bulletParts(StorySummaryDocument.shareShorthand(reference.text)) {
                partIndex[part, default: []].append(index)
                if reference.heading == "Care Coordination Summary" {
                    let note = StorySummaryDocument.topicAndNote(part).note
                    if note.count > 8 { providerNotes.append((index, note)) }
                }
            }
        }
        func matchingReferences(_ text: String, section: String? = nil) -> [StorySummaryPointReference] {
            var indices = Set(bulletParts(text).flatMap { partIndex[$0] ?? [] })
            if section == "Care Coordination Summary" {
                for item in providerNotes where text.contains(item.note) { indices.insert(item.index) }
            }
            return indices.sorted().map { references[$0] }.filter { section == nil || $0.heading == section }
        }
        // Merge semicolon fragments only when their clinical metadata agrees.
        func mergeIdentity(_ text: String) -> Set<[String?]> {
            Set(matchingReferences(text).map { [$0.heading, $0.conditionGroup?.lowercased(), $0.careStatus, $0.timeLabel] })
        }
        let original = StorySummaryDocument.practitionerPresentation(summary.text, hasAbnormalLabs: hasAbnormalLabs, bulletDates: summary.bulletDates ?? [], providerContacts: summary.providerContacts ?? [], patientName: patientName, canMergeAdjacentPoints: { first, second in
            guard isFounder else { return true }
            let identity = mergeIdentity(first)
            return identity.count == 1 && identity.first?.first != "Clinical Snapshot" && identity == mergeIdentity(second)
        })
        // Preserve legacy prose/tables wholesale until regenerated into the structured
        // contract. A presentation upgrade must never silently discard saved content.
        if !isFounder || original.blocks.contains(where: { block in
            switch block { case .paragraph, .table: return true; default: return false }
        }) {
            blocks = original.blocks; dates = original.dates
            var links: [String: [String]] = [:]
            var section = ""
            let allowed = Set(summary.evidence.map(\.id))
            for block in original.blocks {
                if case let .heading(title, 2) = block { section = title }
                guard case let .bullet(text) = block else { continue }
                let refs = matchingReferences(text, section: section)
                links[text] = Array(Set((links[text] ?? []) + refs.flatMap(\.citationIDs).filter { allowed.contains($0) })).sorted()
            }
            sources = links
            return
        }
        struct PointContext: Hashable {
            var date: String
            var sortDate: String?
            var status: String
            var sensitive: Bool
        }
        struct Row {
            var text: String
            var group: String
            var date: String
            var sortDate: String?
            var status: String
            var citations: [String]
            var attributedTeam: [String]? = nil

            var context: PointContext {
                PointContext(date: date, sortDate: sortDate, status: status, sensitive: StorySummarySharing.isSensitive(group + " " + text))
            }
        }
        struct PointIdentity: Hashable {
            var group: String
            var text: String
            var context: PointContext
        }
        func wordingKey(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        }
        var sections: [String: [Row]] = [:]
        var section = ""
        let allowed = Set(summary.evidence.map(\.id))
        let datesByText = Dictionary(original.dates.map { ($0.text, $0) }, uniquingKeysWith: { first, _ in first })
        for block in original.blocks {
            if case let .heading(title, level) = block, level == 2 { section = title; continue }
            guard section != "Appointment Preparation Brief", case let .bullet(text) = block else { continue }
            let matches = matchingReferences(text, section: section)
            // Identically worded rows can come from different historical episodes.
            // Partition their source metadata before projecting them into broader headings.
            let historical = section == "Condition-Specific Summary" || section == "Comprehensive Health History"
            var sets: [[StorySummaryPointReference]] = []
            if historical {
                var positions: [String?: Int] = [:]
                for ref in matches {
                    if let index = positions[ref.conditionGroup] { sets[index].append(ref) }
                    else { positions[ref.conditionGroup] = sets.count; sets.append([ref]) }
                }
            }
            if sets.isEmpty { sets = [matches] }
            for refs in sets {
                let fields = StorySummaryDocument.topicAndNote(text)
                let groups = Set(refs.compactMap(\.conditionGroup).filter { !$0.isEmpty })
                let suppliedGroup = groups.count == 1 ? groups.first! : (fields.topic.isEmpty ? "Other recorded history" : fields.topic)
                let period = refs.compactMap(\.timeLabel).first
                let group = Self.handoffGroup(suppliedGroup, topic: fields.topic, section: section, episodeContext: [text, period].compactMap { $0 }.joined(separator: " "))
                let metadata = datesByText[text]
                var when = Self.when(text: text, metadata: metadata, period: period)
                if section == "Comprehensive Health History" || section == "Condition-Specific Summary",
                   group != suppliedGroup, group == "Prior pregnancy, birth & postpartum" || group == "Pregnancy & birth",
                   let qualifier = suppliedGroup.components(separatedBy: " — ").dropFirst().last,
                   qualifier.range(of: #"(?i)\b(?:[12]\d{3}|first|second|third|trimester|postpartum|newborn|labou?r|birth)\b"#, options: .regularExpression) != nil,
                   !when.label.localizedCaseInsensitiveContains(qualifier), !text.localizedCaseInsensitiveContains(qualifier) {
                    when.label = when.label == "History" ? qualifier : when.label + " · " + qualifier
                }
                let statuses = Set(refs.compactMap(\.careStatus))
                let displayedText: String
                if section == "Care Coordination Summary" {
                    let anonymous = ["referring colleague", "headache clinician", "antenatal follow-up", "previous midwife", "home-birth midwives", "home birth midwives"]
                    if anonymous.contains(fields.topic.lowercased()) { continue }
                    if fields.note.range(of:#"(?i)\b(?:recommended|suggested|proposed|considering|not booked|never seen)\b"#,options:.regularExpression) != nil,
                       fields.note.range(of:#"(?i)\b(?:treated|consulted|attended|received care|previously saw)\b"#,options:.regularExpression) == nil { continue }
                    displayedText = Self.cleanProviderText(text)
                } else { displayedText = text }
                let row = Row(text: displayedText, group: group, date: when.label, sortDate: when.sort, status: statuses.count == 1 ? statuses.first! : "—", citations: Array(Set(refs.flatMap(\.citationIDs).filter { allowed.contains($0) })).sorted())
                sections[section, default: []].append(row)
            }
        }
        var result: [StorySummaryBlock] = []
        var sourceMap: [String: [String]] = [:]
        var displayDates: [StorySummaryBulletDate] = []
        func remember(_ row: Row) {
            sourceMap[row.text] = Array(Set((sourceMap[row.text] ?? []) + row.citations)).sorted()
            var date = StorySummaryBulletDate(text:row.text,labels:[])
            date.displayOverride = row.date
            displayDates.append(date)
        }
        func unique(_ rows: [Row]) -> [Row] {
            var output: [Row] = [], indices: [PointIdentity: Int] = [:]
            for row in rows {
                let key = PointIdentity(group: wordingKey(row.group), text: wordingKey(row.text), context: row.context)
                if let index = indices[key] { output[index].citations = Array(Set(output[index].citations + row.citations)).sorted() }
                else { indices[key] = output.count; output.append(row) }
            }
            return output
        }
        var groupOrder: [String: Int] = [:]
        for section in ["Clinical Snapshot","Comprehensive Health History","Condition-Specific Summary","Care Plan & Interventions"] {
            for row in sections[section] ?? [] where groupOrder[row.group.lowercased()] == nil { groupOrder[row.group.lowercased()] = groupOrder.count }
        }
        func groups(_ rows: [Row], useReportOrder: Bool = true) -> [(String, [Row])] {
            var output: [(String, [Row])] = [], indices: [String: Int] = [:]
            for row in rows {
                let key = row.group.lowercased()
                if let index = indices[key] { output[index].1.append(row) }
                else { indices[key] = output.count; output.append((row.group, [row])) }
            }
            guard useReportOrder else { return output }
            return output.enumerated().sorted {
                let first = groupOrder[$0.element.0.lowercased()] ?? Int.max
                let second = groupOrder[$1.element.0.lowercased()] ?? Int.max
                return first == second ? $0.offset < $1.offset : first < second
            }.map(\.element)
        }
        let snapshot = unique(sections["Clinical Snapshot"] ?? [])
        if !snapshot.isEmpty {
            struct Topic: Hashable {
                var parent: String
                var name: String
            }
            let entries = snapshot.map { row in
                let fields = StorySummaryDocument.topicAndNote(row.text)
                let parent = row.group.components(separatedBy: " — ").first ?? row.group
                return (row: row, topic: Topic(parent: wordingKey(parent), name: wordingKey(fields.topic)), parent: parent)
            }
            var groupsByTopic: [Topic: Set<String>] = [:]
            for entry in entries where !entry.topic.name.isEmpty {
                groupsByTopic[entry.topic, default: []].insert(wordingKey(entry.row.group))
            }

            let evidenceByID = Dictionary(summary.evidence.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
            var points: [Row] = []
            for entry in entries {
                var row = entry.row
                let fields = StorySummaryDocument.topicAndNote(row.text)
                if (groupsByTopic[entry.topic]?.count ?? 0) > 1, !StorySummarySharing.isSensitive(row.group) {
                    row.group = entry.parent
                }
                if pdfSnapshotBySystem {
                    if excludeSensitiveDetails && StorySummarySharing.isSensitive(entry.row.group + " " + row.text) { continue }
                    let label = fields.topic.isEmpty ? row.group : fields.topic
                    let evidence = row.citations.compactMap { evidenceByID[$0] }
                    let concern = row.group.components(separatedBy: " — ").first ?? row.group
                    row.group = Self.snapshotSystem(topic: label, group: row.group, evidence: evidence)
                    if fields.topic.isEmpty { row.text = label + " — " + fields.note }
                    else if ["pattern", "impact", "course", "status", "onset", "severity", "frequency"].contains(wordingKey(label)),
                            wordingKey(concern) != wordingKey(label) {
                        row.text = concern + " · " + label + " — " + fields.note
                    }
                } else if !fields.topic.isEmpty, wordingKey(fields.topic) == wordingKey(row.group) {
                    row.text = fields.note
                }
                points.append(row)
            }
            let compact = unique(points)
            if !compact.isEmpty { result.append(.heading("Clinical Snapshot", level: 2)) }
            for (group, rows) in groups(compact, useReportOrder: false) {
                result.append(.heading(group, level: 3))
                for row in rows { result.append(.bullet(row.text)); remember(row) }
            }
        }
        snapshotSources = sourceMap
        struct Provider {
            var title: String
            var contact: [String] = []
            var reasons: [String] = []
            var citations = Set<String>()
        }
        var providers: [Provider] = []
        var providerIndices: [String: Int] = [:]
        for row in unique(sections["Care Coordination Summary"] ?? []) {
            let fields = StorySummaryDocument.topicAndNote(row.text)
            let name = Self.careTeamKey(fields.topic.components(separatedBy: ",").first ?? fields.topic)
            let index = providerIndices[name] ?? providers.count
            if index == providers.count {
                providerIndices[name] = index
                providers.append(Provider(title: fields.topic))
            }
            if fields.topic.count > providers[index].title.count { providers[index].title = fields.topic }
            let contacts = (summary.providerContacts ?? []).filter { Self.careTeamKey($0.name) == name }
            let organization = contacts.count == 1 ? contacts[0].organization : ""
            if contacts.count == 1, let contact = contacts.first {
                for (label, value) in [("", contact.organization), ("Address: ", contact.address ?? ""),
                                       ("Phone: ", contact.phone), ("Email: ", contact.email)] where !value.isEmpty {
                    let line = label + value
                    if !providers[index].contact.contains(line) { providers[index].contact.append(line) }
                }
            }
            var reason: [String] = []
            for part in fields.note.components(separatedBy: ";").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !part.isEmpty {
                let contact = (!organization.isEmpty && organization.caseInsensitiveCompare(part) == .orderedSame)
                    || part.range(of: #"(?i)^(?:(?:phone|fax|tel)[: ]+)?\+?\d[\d ().–—-]{6,}\d$"#, options: .regularExpression) != nil
                    || part.range(of: #"(?i)^(?:phone|email|address|fax|practice|clinic|website):|^https?://|^[^\s@]+@[^\s@]+$"#, options: .regularExpression) != nil
                if contact {
                    if !providers[index].contact.contains(part) { providers[index].contact.append(part) }
                } else { reason.append(part) }
            }
            var episode = reason.joined(separator: "; ")
            if !row.date.isEmpty, row.date != "History", row.date != "—", !episode.contains(row.date) {
                episode += episode.isEmpty ? row.date : " (" + row.date + ")"
            }
            if !episode.isEmpty, !providers[index].reasons.contains(episode) { providers[index].reasons.append(episode) }
            providers[index].citations.formUnion(row.citations)
        }
        if !providers.isEmpty {
            result.append(.heading("Care Coordination Summary", level: 2))
            let rows = providers.map { provider -> [String] in
                let cells = [provider.title, provider.contact.isEmpty ? "—" : provider.contact.joined(separator: "\n"),
                             provider.reasons.isEmpty ? "—" : provider.reasons.joined(separator: "\n")]
                sourceMap[cells.joined(separator: "\n")] = provider.citations.sorted()
                return cells
            }
            result.append(.table(headers: Self.coordinationHeaders, rows: rows))
        }
        let providerNames = (summary.providerContacts ?? []).map(\.name) + providers.map {
            $0.title.components(separatedBy: ",").first ?? ""
        }
        let evidenceByID = Dictionary(summary.evidence.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        var historyRows = (sections["Comprehensive Health History"] ?? []) + (sections["Condition-Specific Summary"] ?? [])
        var combinedLabels: [String: Set<String>] = [:]
        for row in historyRows where !StorySummarySharing.isSensitive(row.group) {
            let parts = row.group.components(separatedBy: "/")
            guard parts.count == 2, parts.allSatisfy({ $0.contains(where: \.isLetter) }) else { continue }
            for part in parts {
                combinedLabels[ConditionSummaryProjection.normalized(part), default: []].insert(row.group)
            }
        }
        for index in historyRows.indices {
            let key = ConditionSummaryProjection.normalized(historyRows[index].group)
            if let candidates = combinedLabels[key], candidates.count == 1, let combined = candidates.first {
                historyRows[index].group = combined
            }
        }
        let history = unique(historyRows)
        if !history.isEmpty {
            result.append(.heading("Condition-Specific Summary", level: 2))
            var conditionGroups = groups(history)
            let snapshotGroups = Set(snapshot.map { wordingKey($0.group) })
            let minor = conditionGroups.filter { $0.1.count == 1 && !snapshotGroups.contains(wordingKey($0.0))
                && !StorySummarySharing.isSensitive($0.0) }
            if minor.count >= 3 {
                let titles = Set(minor.map { $0.0 })
                conditionGroups.removeAll { titles.contains($0.0) }
                // Keep one-off concerns and their clinical labels, without printing
                // a separate heading and a fresh table header for every single row.
                conditionGroups.append(("Other recorded history", minor.flatMap { label, rows in
                    rows.map { original in
                        var row = original
                        if !wordingKey(row.text).contains(wordingKey(label)) {
                            let team = Self.careTeam(for: original.text, knownNames: providerNames,
                                                         patientName: patientName ?? summary.patientName,
                                                         citedEvidence: original.citations.compactMap { evidenceByID[$0] })
                            row.attributedTeam = team
                            row.text = label + " · " + original.text
                        }
                        return row
                    }
                }))
            }
            for (index, entry) in conditionGroups.enumerated() {
                result.append(.heading("\(index + 1). \(entry.0)", level: 3))
                let ordered = entry.1.enumerated().sorted { a, b in
                    if a.element.sortDate != b.element.sortDate { return (a.element.sortDate ?? "") < (b.element.sortDate ?? "") }
                    return a.offset < b.offset
                }.map(\.element)
                result.append(.table(headers: Self.conditionHeaders, rows: ordered.map { row in
                    remember(row)
                    let careTeam = row.attributedTeam ?? Self.careTeam(for: row.text, knownNames: providerNames, patientName: patientName ?? summary.patientName,
                                                 citedEvidence: row.citations.compactMap { evidenceByID[$0] })
                    return [row.date, row.text, careTeam.isEmpty ? "—" : careTeam.joined(separator: "\n")]
                }))
            }
        }
        // Use the evidence frozen with this report, including older saved handoffs.
        // Each fact has its own category, details, attribution and date. Do not
        // borrow metadata from the neighbouring fact in the same cited record.
        struct MedicationMention: Hashable {
            let name: String
            let date: String
            let record: UUID?
            let assertion: String
        }
        struct MedicationRow {
            var purposes: [String]
            var topics: [String]
            var attributions: [String]
            var citations: Set<String>
        }
        var medicationOrder: [MedicationMention] = []
        var medications: [MedicationMention: MedicationRow] = [:]
        struct InterventionAssertion: Hashable {
            let excerpt: String
            let item: String
            let group: String
            let status: String
            let date: String
            let qualifiers: [String]
        }
        var recoveredActions: [InterventionAssertion: Int] = [:]
        let needsPlan = (sections["Care Plan & Interventions"] ?? []).isEmpty
        for evidence in summary.evidence {
            for fact in evidence.text.components(separatedBy: "\n\n") {
                let lines = fact.components(separatedBy: .newlines)
                guard let title = lines.first, !title.isEmpty,
                      let boundary = lines.firstIndex(where: { $0.hasPrefix("Category: ") }), boundary > 0,
                      !excludeSensitiveDetails || !StorySummarySharing.isSensitive(fact) else { continue }
                let category = String(lines[boundary].dropFirst("Category: ".count))
                guard category == "medications" || (needsPlan && ["carePlan", "followUp"].contains(category)) else { continue }
                func field(_ label: String) -> String? {
                    let prefix = label + ": "
                    guard let line = lines.dropFirst(boundary + 1).first(where: { $0.hasPrefix(prefix) }) else { return nil }
                    let value = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                    return value.isEmpty ? nil : value
                }
                let clinical = field("Clinical evidence").flatMap { try? JSONDecoder().decode(HandoffEvidence.self, from: Data($0.utf8)) }
                let date = field("Recorded date") ?? field("Clinical date")
                if category == "medications" {
                    let med = clinical?.medication
                    var name = med?["name"] ?? title
                    for value in [med?["strength"], med?["form"]].compactMap({ $0 }) where !name.localizedCaseInsensitiveContains(value) {
                        name += " · " + value
                    }
                    func firstValue(_ values: String?...) -> String? {
                        values.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                    }
                    let instructions = firstValue(med?["instructions"], field("Recorded instructions"))
                    let explicitPurpose = firstValue(clinical?.reasonStarted, field("Reason started"), field("Indication"), field("Purpose"))
                    let purpose = explicitPurpose ?? Self.statedMedicationPurpose(instructions)
                    let quote = firstValue(clinical?.excerpt)
                    let wording = [instructions, quote].compactMap { $0 }
                    // Keep qualifications with the drug, outside the indication column.
                    if let qualification = Self.medicationQualification(wording, name: med?["name"] ?? title) {
                        name += " · " + qualification
                    }
                    if let instructions,
                       instructions.range(of: #"(?i)\b(?:if|unless|only when|as needed|as required)\b"#, options: .regularExpression) != nil,
                       !name.localizedCaseInsensitiveContains(instructions) {
                        name += " · " + instructions
                    }
                    let regimen = [
                        firstValue(med?["dose"], clinical?.dose, field("Recorded dose"), field("Dose")),
                        firstValue(med?["frequency"], clinical?.frequency, field("Recorded frequency"), field("Frequency")),
                        med?["duration"]
                    ].compactMap { $0 }
                    if !regimen.isEmpty { name += " · Recorded: " + regimen.joined(separator: ", ") }
                    if let stopped = firstValue(clinical?.reasonStopped) { name += " · Stopped: " + stopped }
                    if let uncertainty = med?["uncertainty"] { name += " · " + uncertainty }
                    let timeline = evidence.timelineLabel
                    let recordDate = timeline.flatMap { $0.hasPrefix("Record: ") ? $0 : nil }
                    let when = firstValue(med?["recordDate"], field("Record date"), date, recordDate) ?? "—"
                    let linked = field("Patient-linked care provider").map { "Patient-linked: " + $0 }
                    var provider = firstValue(med?["clinician"], clinical?.practitioner, field("Practitioner"), linked)
                    if provider == nil, let attribution = firstValue(clinical?.sourceAttribution) {
                        if attribution.caseInsensitiveCompare("clinician") == .orderedSame { provider = "Unnamed clinician" }
                        else if attribution.caseInsensitiveCompare("patient") == .orderedSame { provider = "Patient report" }
                        else if attribution.lowercased().hasPrefix("patient reporting "),
                                attribution.range(of: #"(?i)\b(?:midwife|doctor|nurse|pharmacist|therapist)\b"#, options: .regularExpression) != nil {
                            provider = attribution.prefix(1).uppercased() + attribution.dropFirst()
                        }
                    }
                    let key = MedicationMention(name: name, date: when,
                                                record: evidence.recordID, assertion: quote ?? fact)
                    if medications[key] == nil { medicationOrder.append(key) }
                    var entry = medications[key] ?? MedicationRow(purposes: [], topics: [], attributions: [], citations: [])
                    if let provider, !entry.attributions.contains(provider) { entry.attributions.append(provider) }
                    if let purpose, !entry.purposes.contains(purpose) { entry.purposes.append(purpose) }
                    if purpose == nil {
                        for topic in clinical?.topicNames ?? [] where !entry.topics.contains(where: { $0.caseInsensitiveCompare(topic) == .orderedSame }) {
                            entry.topics.append(topic)
                        }
                    }
                    entry.citations.insert(evidence.id)
                    medications[key] = entry
                } else {
                    let instruction = clinical?.careInstruction
                    let explicitStatus = field("Patient action status").flatMap { $0 == "Not explicitly adopted" ? nil : $0 }
                    let recordStatus = instruction?.recordStatus?.lowercased()
                    // A source carePlan tag also covers examination techniques, teaching,
                    // general discussion and past encounters. Only promote documented
                    // plans, conditional plans, follow-ups and patient-selected actions.
                    guard explicitStatus != nil || category == "followUp" || instruction?.bucket == .followUp
                            || ["planned", "conditional", "historical"].contains(recordStatus)
                            || clinical?.reasonStopped?.isEmpty == false
                            || clinical?.actionKind == "homecare" else { continue }
                    let detail = lines[1..<boundary].joined(separator: " ").trimmingCharacters(in: .whitespaces)
                    let topics = (clinical?.topicNames ?? []).filter { !$0.isEmpty }
                    let suppliedGroup = [clinical?.conditionGroup, topics.isEmpty ? nil : topics.joined(separator: " & "), clinical?.bodySystem]
                        .compactMap { $0 }.first { !$0.isEmpty }
                    let isFollowUp = category == "followUp" || instruction?.bucket == .followUp
                    let kind = Self.interventionLabel(title, followUp: isFollowUp)
                    let narrative = title + " " + detail
                    let documented = Self.interventionStatus(narrative, recordStatus: recordStatus)
                    // Rebuild handoff rows from decisions, trials, documented next
                    // steps and actionable contingencies. A planned tag by itself
                    // also covers equipment lists and general procedural teaching.
                    let hasDecision = explicitStatus != nil || clinical?.reasonStopped?.isEmpty == false
                        || documented != nil || clinical?.actionKind == "homecare"
                    let hasInstruction = clinical?.medication != nil || clinical?.reasonStarted?.isEmpty == false
                        || narrative.range(of: #"(?i)\b(?:dose|prescribed|titrate|discontinu\w*|reassess\w*|refer(?:red|ral)|return precautions)\b"#, options: .regularExpression) != nil
                        || suppliedGroup != nil || instruction?.directions?.isEmpty == false
                        || instruction?.schedule?.isEmpty == false || instruction?.reviewTiming?.isEmpty == false
                    let followUp = isFollowUp && narrative.range(of: #"(?i)\b(?:review|reassess|call|book|schedul\w*|visit|follow[- ]?up|appointment)\b"#, options: .regularExpression) != nil
                    guard hasDecision || hasInstruction || followUp ||
                            (recordStatus == "planned" && date != nil) else { continue }
                    let item = title.split(whereSeparator: \.isWhitespace).count <= 6 && !detail.isEmpty && wordingKey(detail) != wordingKey(title)
                        ? title.trimmingCharacters(in: CharacterSet(charactersIn: ".")) : kind
                    var parts: [String] = []
                    for value in [title, instruction?.instruction, detail, instruction?.consideration, instruction?.directions,
                                  instruction?.schedule, instruction?.reviewTiming, clinical?.reasonStopped].compactMap({ $0 }) {
                        let key = CareInstructionPresentation.canonical(value)
                        guard !key.isEmpty, key != CareInstructionPresentation.canonical(item),
                              !parts.contains(where: { CareInstructionPresentation.canonical($0) == key }) else { continue }
                        // Retain independent qualifiers. Only absorb a verbatim shorter field.
                        if parts.contains(where: { $0.localizedCaseInsensitiveContains(value) }) { continue }
                        parts.removeAll { value.localizedCaseInsensitiveContains($0) }
                        parts.append(value)
                    }
                    let status: String
                    if let explicitStatus { status = CareActionStatus(rawValue: explicitStatus)?.title ?? explicitStatus }
                    else if let documented { status = documented }
                    else if recordStatus == "historical" { status = "Past" }
                    else if recordStatus == "conditional" { status = "Contingency" }
                    else if recordStatus == "planned" { status = "Planned" }
                    else { status = "—" }
                    let system = Self.snapshotSystem(topic: title, group: "", evidence: [])
                    let defaultGroup = Self.interventionGroup(narrative, followUp: isFollowUp, historical: recordStatus == "historical")
                    let groupName = suppliedGroup ?? (system == "General & multisystem" ? defaultGroup : system)
                    let group = groupName.prefix(1).uppercased() + groupName.dropFirst()
                    let row = Row(text: item + " — " + (parts.isEmpty ? "—" : parts.joined(separator: " · ")),
                                  group: group, date: date ?? "History", sortDate: nil, status: status, citations: [evidence.id])
                    if let quote = clinical?.excerpt, !quote.isEmpty {
                        let excerpt = CareInstructionPresentation.canonical(quote.replacingOccurrences(of: #"(?i)\bmm[- ]hmm\b"#, with: "", options: .regularExpression))
                        let qualifiers = [detail, instruction?.consideration, instruction?.directions, instruction?.schedule,
                                          instruction?.reviewTiming, clinical?.reasonStopped].compactMap { $0 }.filter { !$0.isEmpty }
                        let key = InterventionAssertion(excerpt: excerpt, item: wordingKey(item), group: wordingKey(group),
                                                        status: status, date: row.date, qualifiers: qualifiers)
                        if let index = recoveredActions[key] {
                            sections["Care Plan & Interventions"]?[index].citations.append(evidence.id)
                            continue
                        }
                        recoveredActions[key] = sections["Care Plan & Interventions"]?.count ?? 0
                    }
                    sections["Care Plan & Interventions", default: []].append(row)
                }
            }
        }
        let care = unique(sections["Care Plan & Interventions"] ?? [])
        if !care.isEmpty {
            result.append(.heading("Care Plan & Interventions", level: 2))
            // Preserve supplied group order; source-backed current pregnancy groups first.
            let grouped = groups(care).enumerated().sorted { a,b in
                func pregnancy(_ value: String) -> Bool { value.localizedCaseInsensitiveContains("pregnancy") && !value.localizedCaseInsensitiveContains("prior") && !value.localizedCaseInsensitiveContains("previous") }
                if pregnancy(a.element.0) != pregnancy(b.element.0) { return pregnancy(a.element.0) }
                return a.offset < b.offset
            }.map(\.element)
            result.append(.paragraph("Dates reflect when an item was documented or scheduled."))
            for (group, rows) in grouped {
                result.append(.heading(group, level: 3))
                result.append(.table(headers: Self.planHeaders, rows: rows.map { row in
                    remember(row)
                    let fields = StorySummaryDocument.topicAndNote(row.text)
                    let item = fields.topic.isEmpty ? Self.interventionLabel(fields.note, followUp: false) : fields.topic
                    let cells = [item, fields.note, row.status, row.date == "History" ? "—" : row.date]
                    let key = cells.joined(separator: "\n")
                    sourceMap[key] = Array(Set((sourceMap[key] ?? []) + row.citations)).sorted()
                    return cells
                }))
            }
        }
        let labs = unique(sections["Labs & Investigations"] ?? [])
        if hasAbnormalLabs || !labs.isEmpty {
            result.append(.heading("Labs & Investigations", level: 2))
            for row in labs { result.append(.bullet(row.text)); remember(row) }
        }
        if !medicationOrder.isEmpty {
            var medicationRows: [[String]] = []
            var hasInferredPurpose = false
            for key in medicationOrder {
                guard let entry = medications[key] else { continue }
                var purpose = entry.purposes.joined(separator: " / ")
                if purpose.isEmpty {
                    let topics = entry.topics.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !topics.isEmpty {
                        let label = topics.joined(separator: " / ")
                        purpose = label.prefix(1).uppercased() + label.dropFirst() + "*"
                        hasInferredPurpose = true
                    }
                }
                let cells = [key.name, purpose.isEmpty ? "—" : purpose, key.date, entry.attributions.isEmpty ? "—" : entry.attributions.joined(separator: "\n")]
                let link = cells.joined(separator: "\n")
                if !medicationRows.contains(cells) { medicationRows.append(cells) }
                sourceMap[link] = entry.citations.union(sourceMap[link] ?? []).sorted()
            }
            result.append(.heading("Medication history", level: 2))
            if hasInferredPurpose { result.append(.paragraph("* Condition inferred from the medication’s linked record topic. Medication mentions include discussions and past use.")) }
            result.append(.table(headers: Self.medicationHeaders, rows: medicationRows))
        }
        blocks = result; dates = displayDates; sources = sourceMap
    }

    private static func statedMedicationPurpose(_ instruction: String?) -> String? {
        guard let text = instruction?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        // Use an explicit goal or indication. Exclude schedules such as
        // “for two weeks” and dose directions such as “for oral use”.
        if text.range(of: #"(?i)^to (?:reduce|relieve|treat|prevent|control|improve|manage) .+"#, options: .regularExpression) != nil { return text }
        guard text.lowercased().hasPrefix("for "),
              text.range(of: #"(?i)\b(?:\d+|one|two|three|four|days?|weeks?|months?|hours?|minutes?|doses?|use|route|duration|now|as needed|external|oral|topical)\b"#, options: .regularExpression) == nil else { return nil }
        let purpose = String(text.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !purpose.isEmpty else { return nil }
        return purpose.prefix(1).uppercased() + purpose.dropFirst()
    }

    private static func medicationQualification(_ statements: [String], name: String) -> String? {
        let product = NSRegularExpression.escapedPattern(for: name)
        for text in statements {
            if text.range(of: #"(?i)\b(?:do not|don['’]t) (?:use|take) (?:the )?"# + product + #"\b"#, options: .regularExpression) != nil {
                return "Recorded advice: " + text
            }
            if text.range(of: #"(?i)\b(?:haven['’]t|have not|had not) (?:taken|started) (?:it|this) yet\b"#, options: .regularExpression) != nil { return "Not started at that visit" }
        }
        return nil
    }

    private static func interventionStatus(_ text: String, recordStatus: String?) -> String? {
        func mentions(_ pattern: String) -> Bool {
            text.range(of: pattern, options: [.caseInsensitive, .regularExpression]) != nil
        }
        if mentions(#"\b(?:was scheduled|is booked|booked for)\b"#) && !mentions(#"\b(?:not|thought|unsure|uncertain|cancelled)\b"#) { return "Scheduled" }
        if mentions(#"\b(?:would probably be helpful|would consider|willing to try)\b"#) { return "Discussed" }
        if recordStatus == "historical", mentions(#"\b(?:tried|trial|benefit|helped|stopped|discontinued|relief|response)\b"#) { return "Past" }
        if recordStatus == "conditional", mentions(#"\b(?:if|unless|when)\b"#),
           mentions(#"\b(?:monitor\w*|assessment|seek|return|call|treat\w*|induction|refer\w*|test\w*|dose|start|stop)\b"#) { return "Contingency" }
        if mentions(#"\b(?:would consider|willing to try|would like to try|consider taking|consider seeing)\b"#) { return "Discussed" }
        if mentions(#"\b(?:will continue|will start|will stop|agreed to)\b"#) { return "Planned" }
        return nil
    }

    private static func interventionGroup(_ text: String, followUp: Bool, historical: Bool) -> String {
        let groups = [
            ("Pelvic floor", #"\bpelvic[- ]floor\b|\bkegels?\b"#),
            ("Pregnancy & birth", #"\b(?:labou?r|midwi(?:fe|ves)|prenatal|antenatal|fetal|newborn|membranes rupture|gestational)\b"#),
            ("Wellbeing & support", #"\bcounsell?ing\b"#),
            ("Medications & supplements", #"\b(?:dose|tablet|aspirin|medication|supplement)\b"#),
            ("Physical therapy & self-care", #"\b(?:belt|manual therapy|exercises?|cold pack|heating pad)\b"#)
        ]
        return groups.first { text.range(of: $0.1, options: [.regularExpression, .caseInsensitive]) != nil }?.0
            ?? (followUp ? "Follow-up" : historical ? "Prior treatment trials" : "Other documented care")
    }

    private static func interventionLabel(_ text: String, followUp: Bool) -> String {
        let label = RecordDetailTagLabel.make(text)
        if followUp, ["Weeks", "Days", "Midwife", "Call", "Appointment"].contains(label) { return "Follow-up" }
        if label != "…" { return label }
        return followUp ? "Follow-up" : "Intervention"
    }

    private static func careTeam(for item: String, knownNames: [String], patientName: String?, citedEvidence: [String]) -> [String] {
        let topic = StorySummaryDocument.topicAndNote(item).topic
        let anchors = Set([item, topic].map(careTeamKey).filter { !$0.isEmpty })
        let explicitNames = citedEvidence.flatMap { source in
            source.components(separatedBy: "\n\n").flatMap { passage -> [String] in
                let lines = passage.split(separator: "\n")
                // Citations can point to several facts in one saved record. Match
                // the fact's title before reading its structured attribution.
                guard let title = lines.first, anchors.contains(careTeamKey(String(title))),
                      lines.contains(where: { $0.hasPrefix("Category: ") }) else { return [] }
                return lines.compactMap { line in
                    let linkedPrefix = "Patient-linked care provider: "
                    if line.hasPrefix(linkedPrefix) {
                        return String(line.dropFirst(linkedPrefix.count)).components(separatedBy: " — ").first
                    }
                    let evidencePrefix = "Clinical evidence: "
                    guard line.hasPrefix(evidencePrefix),
                          let fields = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(evidencePrefix.count).utf8)) as? [String: Any] else { return nil }
                    return fields["practitioner"] as? String
                }
            }
        }
        let itemKey = " " + careTeamKey(item) + " "
        var seen: Set<String> = ["unknown", "not documented", "not specified", "unspecified"]
        if let patientName { seen.insert(careTeamKey(patientName)) }
        return (explicitNames + knownNames.filter {
            let key = careTeamKey($0)
            return key.contains(" ") && itemKey.contains(" " + key + " ")
        }).compactMap { name in
            let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = careTeamKey(cleaned)
            guard !key.isEmpty, seen.insert(key).inserted else { return nil }
            return cleaned
        }
    }

    private static func careTeamKey(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: #"^(?:dr\.?|mr\.?|ms\.?|mrs\.?)\s+"#, with: "", options: .regularExpression)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    // This is a filing choice for the PDF. A cited record can contain several
    // systems, so use structured metadata only from a fact with a matching title.
    private static func snapshotSystem(topic: String, group: String, evidence: [String]) -> String {
        let labels: [String: String] = [
            "musculoskeletal": "Musculoskeletal", "eye": "Eyes & vision", "neurological": "Neurological",
            "cardiovascular": "Cardiovascular", "respiratory": "Respiratory", "digestive": "Digestive",
            "endocrine": "Endocrine & metabolic", "reproductive": "Reproductive & obstetric",
            "urinary": "Urinary", "mental": "Mental health & psychosocial", "skin": "Skin",
            "immune": "Immune", "ear": "Ears & hearing"
        ]
        let key = careTeamKey(topic)
        var matched = Set<String>()
        for source in evidence {
            for passage in source.components(separatedBy: "\n\n") {
                let lines = passage.components(separatedBy: .newlines)
                guard let title = lines.first, careTeamKey(title) == key,
                      lines.contains(where: { $0.hasPrefix("Category: ") }) else { continue }
                let prefix = "Clinical evidence: "
                for line in lines where line.hasPrefix(prefix) {
                    if let fact = try? JSONDecoder().decode(HandoffEvidence.self, from: Data(line.dropFirst(prefix.count).utf8)),
                       let system = fact.bodySystem?.lowercased(), let label = labels[system] { matched.insert(label) }
                }
            }
        }
        if matched.count == 1, let label = matched.first { return label }
        let general = "General & multisystem"
        if matched.count > 1 { return general }
        // Older handoffs may only carry a finding label and a condition group.
        // Match whole words; a specific finding takes precedence over its context.
        let terms: [(String, Set<String>)] = [
            ("musculoskeletal", ["musculoskeletal","joint","mobility","wrist","shoulder","hip","knee","spine","muscle","grip"]),
            ("neurological", ["neurological","neurologic","migraine","headache","headaches","seizure","neuropathy"]),
            ("cardiovascular", ["cardiovascular","cardiac","heart","hypertension","palpitations"]),
            ("respiratory", ["respiratory","asthma","cough","breathlessness","breathing","wheezing"]),
            ("digestive", ["digestive","gastrointestinal","reflux","bowel","constipation"]),
            ("endocrine", ["endocrine","diabetes","thyroid","metabolic"]),
            ("reproductive", ["reproductive","pregnancy","pregnant","fetal","birth","postpartum","obstetric","menstrual"]),
            ("urinary", ["urinary","bladder","urination","incontinence"]),
            ("mental", ["mental","psychosocial","stressors","wellbeing","mood","anxiety","depression"]),
            ("eye", ["eye","eyes","vision","ocular"]), ("ear", ["ear","ears","hearing"]),
            ("immune", ["immune","immunity","allergy","allergies"]), ("skin", ["skin","dermatologic","rash","eczema"])
        ]
        for value in [topic, group] {
            let words = Set(careTeamKey(value).split(separator: " ").map(String.init))
            let systems = terms.filter { !$0.1.isDisjoint(with: words) }
            if systems.count > 1 { return general }
            if let system = systems.first, let label = labels[system.0] { return label }
        }
        return general
    }

    private static func cleanProviderText(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?i)(?:[;,]\s*)?\b(?:licen[cs]e|registration|reg\.)(?:\s*(?:number|no\.?|#))?\s*[:#]?\s*[A-Z]*[- ]?\d[\w-]*"#, with: "", options:.regularExpression)
            .replacingOccurrences(of:#"(?i)(?:;\s*)?(?:now a colleague|declined because of (?:the )?colleague relationship|\w+ practice since \d{4}[^;]*|at (?:this |the )?location [^;]*)"#,with:"",options:.regularExpression)
            .trimmingCharacters(in:.whitespacesAndNewlines)
    }

    private static func handoffGroup(_ supplied: String, topic: String, section: String, episodeContext: String) -> String {
        guard ["Clinical Snapshot", "Comprehensive Health History", "Condition-Specific Summary"].contains(section),
              !StorySummarySharing.isSensitive(supplied) else { return supplied }
        let parts = supplied.components(separatedBy: " — ")
        let parent = parts[0].trimmingCharacters(in: .whitespaces)
        let name = parent.lowercased()
        let qualifier = parts.count == 2 ? parts[1].lowercased() : ""
        let repeatedPhase = ["current", "later", "recent"].contains { qualifier == $0 + " " + name }
        let priorBirth = ["prior pregnancy", "previous pregnancy", "prior pregnancy/postpartum", "prior pregnancy and birth"]
        let pregnancyParent = ["pregnancy", "pregnancy & birth", "pregnancy and birth"].contains(name)
        if section != "Clinical Snapshot" {
            // Resolve the saved obstetric hierarchy before numbering the rows.
            // Dates and phases stay with their findings; group names do not establish an outcome.
            let historyNames = ["pregnancy history", "pregnancy and birth history", "pregnancy & birth history",
                                "obstetric history"]
            let previousEpisode = parts.dropFirst().contains { part in
                part.range(of: #"(?i)^(?:prior|previous|past) (?:pregnancy|birth|delivery|postpartum)\b"#,
                           options: .regularExpression) != nil
            }
            if priorBirth.contains(name) || name == "prior pregnancy, birth & postpartum" || (pregnancyParent && previousEpisode) {
                return "Prior pregnancy, birth & postpartum"
            }
            if historyNames.contains(name) {
                let explicitlyPrior = episodeContext.range(of: #"(?i)\b(?:(?:prior|previous) (?:pregnancy|labou?r|birth|delivery)|last time)\b"#, options: .regularExpression) != nil
                return explicitlyPrior ? "Prior pregnancy, birth & postpartum" : "Pregnancy & birth"
            }
            if pregnancyParent { return "Pregnancy & birth" }
        }
        if parts.count == 1 && priorBirth.contains(name) || name == "pregnancy" && qualifier == "prior birth" {
            return "Prior pregnancy, birth & postpartum"
        }
        if section == "Clinical Snapshot" {
            let supportTopics = ["function and strain", "current pressures", "family support", "rest priority", "stressors"]
            if supportTopics.contains(topic.lowercased()) { return "Wellbeing & support" }
            // Snapshot findings share a category even when the generator gives
            // each clinical topic its own qualifier under the pregnancy parent.
            if pregnancyParent {
                return "Pregnancy & birth"
            }
        }
        // Only collapse a redundant time label that repeats its own parent.
        // Named episodes, dated courses and qualifiers such as acute/chronic
        // can carry independent clinical meaning.
        return repeatedPhase ? parent : supplied
    }

    public static func when(text: String, metadata: StorySummaryBulletDate?, period: String?) -> (label: String, sort: String?) {
        let relative = #"(?i)\b(?:\d+|ten|five|six)\s*(?:[–-]\s*\d+\s*)?years?\s+(?:before|after|ago|prior to)\b"#
        let hasRelative = text.range(of: relative, options: .regularExpression) != nil
        if !hasRelative, let temporal = metadata?.temporal, ["event", "ongoing"].contains(temporal.role), let start = temporal.start {
            let label = metadata?.displayLabel() ?? start
            return (label, start)
        }
        if let period, !period.isEmpty { return (period, nil) }
        for stage in ["Before prior pregnancy", "Prior pregnancy", "Previous pregnancy", "Prior postpartum", "Childhood", "First pregnancy"] where text.localizedCaseInsensitiveContains(stage) { return (stage, nil) }
        if !hasRelative, metadata?.temporal == nil, let year = StorySummaryBulletDate.historyDisplayDate(text:text,labels:[]) { return (year,year) }
        // A label inferred from a note or upload is never an event date.
        return ("History", nil)
    }
}
