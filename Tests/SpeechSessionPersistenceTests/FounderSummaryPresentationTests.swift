import XCTest
import PDFKit
@testable import SpeechSessionPersistence

final class FounderSummaryPresentationTests: XCTestCase {
    func fixture() -> StorySharedSummary {
        let statements: [(String,String,String,String?,String?)] = [
            ("Clinical Snapshot","Migraine — attacks limit activity","Migraine",nil,nil),
            ("Clinical Snapshot","Pregnancy — last documented at 30 weeks","Pregnancy",nil,nil),
            ("Care Coordination Summary","Alex Smith, PT — North clinic; treated hip pain; Licence number 12345","",nil,nil),
            ("Care Coordination Summary","Alex Smith — treated ankle pain","",nil,nil),
            ("Care Coordination Summary","Jamie Jones — recommended, not booked","",nil,nil),
            ("Comprehensive Health History","Headache — childhood onset","Migraine",nil,"Childhood"),
            ("Comprehensive Health History","Pelvic weakness — about 10 years before September 2024","Pelvic symptoms",nil,"about 10 years before September 2024"),
            ("Condition-Specific Summary","Headache — childhood onset","Migraine",nil,"Childhood"),
            ("Condition-Specific Summary","Headache — monthly attacks","Migraine",nil,nil),
            ("Care Plan & Interventions","Physiotherapy — partially helpful, discontinued due to discomfort","Pelvic symptoms","Past",nil),
            ("Care Plan & Interventions","Birth preparation — discussed","Pregnancy — birth preparation & contingency plans","Discussed, not started",nil),
            ("Appointment Preparation Brief","Visit — review tomorrow","",nil,nil)
        ]
        let text = StorySummaryTemplate.practitioner.sections.map { heading in "## " + heading + "\n" + statements.filter{$0.0==heading}.map{"- " + $0.1}.joined(separator:"\n") }.joined(separator:"\n\n")
        var summary=StorySharedSummary(templateID:"practitioner-v1",text:text,evidence:statements.enumerated().map { index,item in StoryEvidence(id:"e\(index)",text:item.1,recordID:UUID(),title:"Synthetic source") })
        summary.practitionerPolicy="founder-v1"
        summary.pointReferences=statements.enumerated().map { index,item in
            var ref=StorySummaryPointReference(heading:item.0,text:item.1,citationIDs:["e\(index)"])
            ref.conditionGroup=item.2;ref.careStatus=item.3;ref.timeLabel=item.4;return ref
        }
        summary.bulletDates=[StorySummaryBulletDate(text:"Headache — monthly attacks",labels:[],temporal:StorySummaryTemporal(role:"ongoing",start:"2026-06",end:nil,approximate:false))]
        return summary
    }
    func testHistoryMovedWithoutLosingFactsAndDuplicateCitationsCombined() {
        let summary=fixture(),view=FounderSummaryPresentation(summary:summary,hasAbnormalLabs:false,patientName:nil)
        XCTAssertFalse(view.blocks.contains(.heading("Comprehensive Health History",level:2)))
        XCTAssertFalse(view.blocks.contains(.heading("Appointment Preparation Brief",level:2)))
        let rows=view.blocks.flatMap { if case let .table(_,rows)=$0{return rows};return [] }
        XCTAssertEqual(rows.filter{$0.contains("Headache — childhood onset")}.count,1)
        XCTAssertEqual(view.sources["Headache — childhood onset"], ["e5","e7"])
        XCTAssertTrue(rows.contains{ $0.contains("about 10 years before September 2024") })
        XCTAssertFalse(rows.flatMap{$0}.contains{"2014" == $0})
        XCTAssertTrue(rows.contains{ $0.contains("Past") && $0.contains("partially helpful, discontinued due to discomfort") })
        XCTAssertTrue(summary.text.contains("Comprehensive Health History"))
    }
    func testConditionRowsListEveryAttributedCareTeamMember() {
        var summary = groupedSummary([
            ("Condition-Specific Summary", "Hip pain — improved after seeing Dr. Taylor Chen", "Hip pain", nil),
            ("Condition-Specific Summary", "Walking tolerance — unchanged", "Hip pain", nil)
        ])
        summary.providerContacts = [.init(name: "Taylor Chen"), .init(name: "Unlinked Example")]
        summary.evidence[0].text = """
        Hip pain
        Improved with care.
        Category: chiefComplaint
        Patient-linked care provider: Morgan Bell — Physiotherapist
        Clinical evidence: {"practitioner":"Dr. Taylor Chen"}

        Another concern
        Category: chiefComplaint
        Patient-linked care provider: Unlinked Example
        """
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let rows = view.blocks.flatMap { block -> [[String]] in
            guard case let .table(headers, rows) = block, headers == FounderSummaryPresentation.conditionHeaders else { return [] }
            return rows
        }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?[2], "Morgan Bell\nDr. Taylor Chen")
        XCTAssertEqual(rows.last?[2], "—")
        XCTAssertEqual(view.sources["Hip pain — improved after seeing Dr. Taylor Chen"], ["e0"])
    }

    func testProviderDedupExcludesUnseenAndLicenceNumbers() {
        let view=FounderSummaryPresentation(summary:fixture(),hasAbnormalLabs:false,patientName:nil)
        let rows=view.blocks.flatMap { if case let .table(headers,rows)=$0,headers.first=="Practitioner"{return rows};return [] }
        XCTAssertEqual(rows.count,1)
        XCTAssertEqual(rows[0][0],"Alex Smith, PT")
        XCTAssertTrue(rows[0][2].contains("hip pain"));XCTAssertTrue(rows[0][2].contains("ankle pain"))
        XCTAssertEqual(view.sources[rows[0].joined(separator: "\n")], ["e2","e3"])
        XCTAssertFalse(rows[0][1].contains("12345"))
    }
    func testCoordinationSeparatesRosterContactsFromReasonAndRetainsEpisodeDates() throws {
        var summary = fixture()
        summary.providerContacts = [.init(name: "Alex Smith", role: "PT", organization: "North clinic",
                                         email: "intake@example.test", phone: "555-0123", address: "17 Example St")]
        let points = try XCTUnwrap(summary.pointReferences)
        summary.bulletDates = points.filter { $0.heading == "Care Coordination Summary" }
            .enumerated().map { index, point in
                StorySummaryBulletDate(text: point.text, labels: [], temporal: StorySummaryTemporal(
                    role: "event", start: index == 0 ? "2025-05" : "2026-09", end: nil, approximate: false))
            }
        let presentation = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let row = try XCTUnwrap(presentation.blocks.compactMap { block -> [String]? in
            guard case let .table(headers, rows) = block, headers == FounderSummaryPresentation.coordinationHeaders else { return nil }
            return rows.first
        }.first)
        XCTAssertTrue(row[1].contains("North clinic"))
        XCTAssertTrue(row[1].contains("intake@example.test"))
        XCTAssertTrue(row[1].contains("17 Example St"))
        XCTAssertFalse(row[2].contains("North clinic"))
        XCTAssertTrue(row[2].contains("hip pain"))
        XCTAssertTrue(row[2].contains("ankle pain"))
        XCTAssertTrue(row[2].contains("2025"))
        XCTAssertTrue(row[2].contains("2026"))
    }

    func testLegacyProseAndTablesAreRetained() {
        let summary = StorySharedSummary(templateID: "practitioner-v1", text: "## Comprehensive Health History\n\nA historical account preserved as prose.\n\n| Year | Event |\n| --- | --- |\n| 2020 | Documented milestone |", evidence: [])
        let original = StorySummaryDocument.practitionerPresentation(summary.text, hasAbnormalLabs: false, bulletDates: [], providerContacts: [], patientName: nil)
        XCTAssertEqual(FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil).blocks, original.blocks)
    }
    func testDocumentationDatesNeverBecomeHistoricalEventDates() {
        let metadata=StorySummaryBulletDate(text:"Birth — prior pregnancy",labels:["Record: 2026-11-24"],temporal:StorySummaryTemporal(role:"documented",start:"2026-11-24",end:nil,approximate:false))
        XCTAssertEqual(FounderSummaryPresentation.when(text:metadata.text,metadata:metadata,period:nil).label,"Prior pregnancy")
        XCTAssertNil(FounderSummaryPresentation.when(text:metadata.text,metadata:metadata,period:nil).sort)
    }
    @MainActor func testOrganizedPDFAndPrivacyFilter() throws {
        let summary=fixture()
        let data=try StorySummaryPDF.renderSummary(summary,title:"Practitioner summary",patientName:"Synthetic Patient",excludeSensitiveDetails:true)
        let text=try XCTUnwrap(PDFDocument(data:data)?.string)
        XCTAssertTrue(text.contains("Condition-Specific Summary"));XCTAssertFalse(text.contains("Comprehensive Health History"))
        XCTAssertTrue(text.contains("Status"));XCTAssertTrue(text.contains("Childhood"))
        XCTAssertFalse(text.contains("12345"));XCTAssertFalse(text.contains("Appointment Preparation Brief"))
        try data.write(to:URL(fileURLWithPath:"/tmp/cc-founder-summary.pdf"))
    }
    func groupedSummary(_ items: [(String, String, String, String?)]) -> StorySharedSummary {
        let text = StorySummaryTemplate.practitioner.sections.map { heading in
            "## " + heading + "\n" + items.filter { $0.0 == heading }.map { "- " + $0.1 }.joined(separator: "\n")
        }.joined(separator: "\n\n")
        var summary = StorySharedSummary(templateID: "practitioner-v1", text: text, evidence: items.enumerated().map {
            StoryEvidence(id: "e\($0.offset)", text: $0.element.1, recordID: UUID(), title: "Synthetic source")
        })
        summary.practitionerPolicy = "founder-v1"
        summary.pointReferences = items.enumerated().map { index, item in
            var ref = StorySummaryPointReference(heading: item.0, text: item.1, citationIDs: ["e\(index)"])
            ref.conditionGroup = item.2; ref.careStatus = item.3
            return ref
        }
        return summary
    }

    func testLongReportKeepsEveryRowAndItsIndexedSourceAndDate() {
        let items: [(String, String, String, String?)] = (0..<405).map { index in
            ("Condition-Specific Summary", "Episode \(index) — documented symptoms and follow-up", "Concern \(index / 20)", nil)
        }
        var summary = groupedSummary(items)
        summary.bulletDates = items.enumerated().map { index, item in
            .init(text: item.1, labels: [], temporal: .init(role: "event",
                  start: "2026-\(String(format: "%02d", index % 12 + 1))", end: nil, approximate: false))
        }
        let presentation = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let rows = presentation.blocks.flatMap { block -> [[String]] in
            if case let .table(headers, rows) = block, headers == FounderSummaryPresentation.conditionHeaders { return rows }
            return []
        }
        XCTAssertEqual(rows.count, items.count)
        for (index, item) in items.enumerated() {
            XCTAssertEqual(presentation.sources[item.1], ["e\(index)"])
            let actual = rows.first { $0[1] == item.1 }?.first
            XCTAssertEqual(actual, summary.bulletDates?[index].displayLabel())
        }
    }

    func testAdjacentTreatmentsKeepTheirOwnStatusesAndSources() {
        let summary = groupedSummary([
            ("Care Plan & Interventions", "Physiotherapy — partially helpful", "Hip pain", "Active"),
            ("Care Plan & Interventions", "Physiotherapy — reassessment if symptoms persist", "Hip pain", "Contingency")
        ])
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let rows = view.blocks.flatMap { if case let .table(headers, rows) = $0, headers.contains("Status") { return rows }; return [] }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map { $0[2] }, ["Active", "Contingency"])
        XCTAssertEqual(view.sources["Physiotherapy — partially helpful"], ["e0"])
        XCTAssertEqual(view.sources["Physiotherapy — reassessment if symptoms persist"], ["e1"])
    }

    @MainActor func testRepeatedSnapshotTopicConsolidatesAcrossSubgroupsInPDF() throws {
        let summary = groupedSummary([
            ("Clinical Snapshot", "Walking tolerance — ten minutes with rests; uses cane outdoors", "Mobility — daily activities", nil),
            ("Clinical Snapshot", "Grip strength — improved", "Hand symptoms", nil),
            ("Clinical Snapshot", "Walking tolerance — Uses cane outdoors.; uneven ground remains difficult", "Mobility — rehabilitation", nil),
            ("Clinical Snapshot", "Grip strength — improved", "Hand symptoms", nil),
            ("Condition-Specific Summary", "Walking tolerance — previously limited to five minutes", "Mobility", nil),
            ("Care Plan & Interventions", "Walking tolerance — reassess if symptoms worsen", "Mobility", "Contingency")
        ])
        let shared = "Walking tolerance — uses cane outdoors"
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        XCTAssertTrue(view.blocks.contains(.bullet(shared)))
        XCTAssertFalse(view.blocks.contains { if case let .bullet(text) = $0 { return text.contains(";") }; return false })
        XCTAssertEqual(view.sources[shared], ["e0", "e2"])
        XCTAssertEqual(view.sources["Grip strength — improved"], ["e1", "e3"])
        let data = try StorySummaryPDF.renderSummary(summary, title: "Practitioner summary", patientName: "Synthetic Patient")
        let document = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(document.page(at: 0))
        func leftEdge(_ label: String) throws -> CGFloat {
            let text = try XCTUnwrap(page.string)
            let range = text.range(of: label, options: .literal)
            let selection = try XCTUnwrap(page.selection(for: NSRange(try XCTUnwrap(range), in: text)))
            return selection.bounds(for: page).minX
        }
        XCTAssertEqual(try leftEdge("Musculoskeletal") - leftEdge("Clinical Snapshot"), 12, accuracy: 1)
        XCTAssertEqual(try leftEdge("Walking tolerance") - leftEdge("Musculoskeletal"), 12, accuracy: 1)
        let pdf = try XCTUnwrap(document.string)
        XCTAssertEqual(pdf.components(separatedBy: "uses cane outdoors").count, 2)
        XCTAssertTrue(pdf.contains("previously limited to five minutes"))
        XCTAssertTrue(pdf.contains("Contingency"))
        try data.write(to: URL(fileURLWithPath: "/tmp/cc-founder-consolidated-snapshot.pdf"))
    }

    @MainActor func testExportServerPublicationFixtures() throws {
        guard let path = ProcessInfo.processInfo.environment["SUMMARY_PDF_FIXTURE_DIR"] else {
            throw XCTSkip("Requires synthetic outputs from the server publication test")
        }
        struct Fixture: Decodable {
            struct Record: Decodable { let id, text: String }
            struct Result: Decodable {
                let text, practitionerPolicy: String
                let points: [StorySummaryPointReference]
                let bulletDates: [StorySummaryBulletDate]
            }
            let evidence: [Record]
            let result: Result
        }
        let directory = URL(fileURLWithPath: path)
        for route in ["normal", "recovery"] {
            let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: directory.appendingPathComponent(route + ".json")))
            let text = try XCTUnwrap(StorySummaryTemplate.practitioner.validatedHandoff(fixture.result.text))
            var summary = StorySharedSummary(templateID: StorySummaryTemplate.practitioner.rawValue, text: text, evidence: fixture.evidence.map {
                StoryEvidence(id: $0.id, text: $0.text, recordID: UUID(), title: "Synthetic record " + $0.id)
            })
            summary.practitionerPolicy = fixture.result.practitionerPolicy
            summary.pointReferences = fixture.result.points
            summary.bulletDates = fixture.result.bulletDates
            let data = try StorySummaryPDF.renderSummary(summary, title: "Practitioner summary", patientName: "Synthetic Patient")
            let pdf = try XCTUnwrap(PDFDocument(data: data))
            XCTAssertEqual(pdf.pageCount, 1)
            let content = try XCTUnwrap(pdf.string)
            for expected in ["cause uncertain [1, 2]", "Clinical Snapshot sources", "Synthetic record 1001", "Synthetic record 1002"] {
                XCTAssertTrue(content.contains(expected), expected)
            }
            try data.write(to: directory.appendingPathComponent(route + ".pdf"))
        }
    }

    @MainActor func testClinicalHeadingsKeepDistinctEpisodesAndGroupByConcern() throws {
        let summary = groupedSummary([
            ("Clinical Snapshot", "Pregnancy — last documented in September; later outcome unknown", "Pregnancy — later pregnancy", nil),
            ("Clinical Snapshot", "Function and strain — reduced work and financial pressure", "Pregnancy — current pregnancy", nil),
            ("Clinical Snapshot", "Breathlessness — limits walking", "Asthma — current asthma", nil),
            ("Clinical Snapshot", "Night symptoms — improving", "Asthma — later asthma", nil),
            ("Condition-Specific Summary", "Delivery — prior episode", "Previous pregnancy", nil),
            ("Condition-Specific Summary", "Hospitalization — during the first flare", "Asthma — first flare", nil)
        ])
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        XCTAssertEqual(view.blocks.filter { $0 == .heading("Asthma", level: 3) }.count, 1)
        XCTAssertTrue(view.blocks.contains(.heading("Pregnancy & birth", level: 3)))
        XCTAssertTrue(view.blocks.contains(.heading("Wellbeing & support", level: 3)))
        let pdf = try StorySummaryPDF.renderSummary(summary, title: "Practitioner summary", patientName: nil)
        let text = try XCTUnwrap(PDFDocument(data: pdf)?.string)
        for phrase in ["Prior pregnancy, birth & postpartum", "Asthma — first flare", "later outcome unknown"] {
            XCTAssertTrue(text.contains(phrase), phrase)
        }
        XCTAssertFalse(text.contains("current pregnancy"))
    }

    @MainActor func testSnapshotUsesOnePregnancyCategoryAcrossDifferentTopics() throws {
        let summary = groupedSummary([
            ("Clinical Snapshot", "Pregnancy — last recorded in September, outcome unknown", "Pregnancy & birth", nil),
            ("Clinical Snapshot", "Urinary symptoms — leakage when coughing", "Pregnancy — cough and sleep", nil),
            ("Clinical Snapshot", "Fetal movement — earlier unusual episode did not recur", "Pregnancy — fetal position", nil),
            ("Clinical Snapshot", "Stressors — work and financial strain", "Left upper rib and shoulder discomfort", nil)
        ])
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let headings = view.blocks.compactMap { block -> String? in
            if case let .heading(title, 3) = block { return title }
            return nil
        }
        XCTAssertEqual(headings, ["Pregnancy & birth", "Wellbeing & support"])
        for (index, ref) in (summary.pointReferences ?? []).enumerated() {
            XCTAssertEqual(view.snapshotSources[ref.text], ["e" + String(index)])
        }
        let pdf = try StorySummaryPDF.renderSummary(summary, title: "Practitioner summary", patientName: nil)
        let exported = try XCTUnwrap(PDFDocument(data: pdf)?.string)
        XCTAssertEqual(exported.components(separatedBy: "Reproductive & obstetric").count, 2)
        XCTAssertTrue(exported.contains("Urinary symptoms"))
        XCTAssertFalse(exported.contains("Pregnancy — fetal position"))
        XCTAssertTrue(exported.contains("earlier unusual episode did not recur"))
    }

    @MainActor func testConditionPregnancyHistoryAliasesShareOneTable() throws {
        let summary = groupedSummary([
            ("Condition-Specific Summary", "Fetal position — outcome uncertain", "Pregnancy — fetal position", nil),
            ("Condition-Specific Summary", "Night cough — improving", "Pregnancy — cough and sleep", nil),
            ("Comprehensive Health History", "Delivery — prolonged labour reported", "Pregnancy and birth history", nil),
            ("Condition-Specific Summary", "Placenta — previously anterior", "Pregnancy — prior pregnancy", nil),
            ("Condition-Specific Summary", "Birth pool — supplied by doula", "Prior pregnancy — birth", nil),
            ("Condition-Specific Summary", "Vitamin K — oral form reported", "Prior pregnancy — newborn care", nil),
            ("Condition-Specific Summary", "Follow-up — attended", "Previous pregnancy — 2021", nil),
            ("Condition-Specific Summary", "Follow-up — attended", "Previous pregnancy — 2023", nil)
        ])
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let groups = view.blocks.compactMap { block -> String? in
            if case let .heading(title, 3) = block { return title }
            return nil
        }
        XCTAssertEqual(groups.count, 2)
        XCTAssertTrue(groups.contains { $0.hasSuffix(". Pregnancy & birth") })
        XCTAssertTrue(groups.contains { $0.hasSuffix(". Prior pregnancy, birth & postpartum") })
        let rows = view.blocks.flatMap { block -> [[String]] in
            if case let .table(headers, rows) = block, headers == FounderSummaryPresentation.conditionHeaders { return rows }
            return []
        }
        XCTAssertEqual(rows.count, 8)
        XCTAssertEqual(Set(rows.filter { $0[1] == "Follow-up — attended" }.map { $0[0] }), ["2021", "2023"])
        XCTAssertEqual(view.sources["Vitamin K — oral form reported"], ["e5"])
        let pdf = try StorySummaryPDF.renderSummary(summary, title: "Practitioner summary", patientName: nil)
        let text = try XCTUnwrap(PDFDocument(data: pdf)?.string)
        XCTAssertEqual(text.components(separatedBy: "Prior pregnancy, birth & postpartum").count, 2)
        XCTAssertFalse(text.contains("Pregnancy — cough and sleep"))
    }

    func testPDFSystemParentsUseLinkedFactsAndKeepUnassignedFindings() {
        var summary = groupedSummary([
            ("Clinical Snapshot", "Exercise tolerance — improving", "Daily activities", nil),
            ("Clinical Snapshot", "Cough — worse at night", "Pregnancy & birth", nil),
            ("Clinical Snapshot", "Other symptom — cause unclear", "New concern", nil),
            ("Clinical Snapshot", "Activity — limited", "Perineal pain", nil)
        ])
        summary.evidence[0].text = "Exercise tolerance\nCategory: symptoms\nClinical evidence: {\"bodySystem\":\"respiratory\"}\n\nUnrelated\nCategory: symptoms\nClinical evidence: {\"bodySystem\":\"eye\"}"
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil,
                                              pdfSnapshotBySystem: true, excludeSensitiveDetails: true)
        XCTAssertEqual(view.blocks.compactMap { if case let .heading(name, 3) = $0 { return name }; return nil },
                       ["Respiratory", "General & multisystem"])
        XCTAssertTrue(view.blocks.contains(.bullet("Exercise tolerance — improving")))
        XCTAssertEqual(view.snapshotSources["Cough — worse at night"], ["e1"])
        XCTAssertFalse(view.blocks.contains(.bullet("Activity — limited")))
    }

    @MainActor func testSavedEvidenceRestoresMedicationAndMissingCarePlanSections() throws {
        var summary = groupedSummary([("Clinical Snapshot", "Mobility — walking improving", "Mobility", nil)])
        let medication = """
        Example tablet
        Category: medications
        Clinical evidence: {"sourceAssertion":{"kind":"record"},"medication":{"values":{"name":"Example tablet","strength":"5 mg","recordDate":"2025-09","clinician":"Dr. Lee"}},"reasonStarted":"Documented indication"}
        """
        let plan = """
        Review mobility
        Follow-up discussed, no appointment confirmed.
        Category: followUp
        Patient action status: Not explicitly adopted
        """
        summary.evidence.append(StoryEvidence(id: "m1", text: medication + "\n\n" + plan, recordID: UUID(), title: "Synthetic visit"))
        let treatment = "Recorded examination technique\nCategory: carePlan\nClinical evidence: {\"careInstruction\":{\"recordStatus\":\"performed\"}}"
        summary.evidence.append(StoryEvidence(id: "t1", text: treatment, recordID: UUID(), title: "Synthetic note"))
        summary.evidence.append(StoryEvidence(id: "m2", text: medication, recordID: UUID(), title: "Synthetic copy"))
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let medicationCells = ["Example tablet · 5 mg", "Documented indication", "2025-09", "Dr. Lee"]
        XCTAssertTrue(view.blocks.contains(.table(headers: FounderSummaryPresentation.medicationHeaders, rows: [medicationCells])))
        XCTAssertEqual(view.sources[medicationCells.joined(separator: "\n")], ["m1","m2"])
        XCTAssertTrue(view.blocks.contains(.table(headers: FounderSummaryPresentation.planHeaders,
                                                  rows: [["Review mobility","Follow-up discussed, no appointment confirmed.","—","—"]])))
        let data = try StorySummaryPDF.renderSummary(summary, title: "Practitioner summary", patientName: nil)
        let pdf = try XCTUnwrap(PDFDocument(data: data)?.string)
        for phrase in ["Care Plan & Interventions","Medication history","Example tablet","Dr. Lee"] { XCTAssertTrue(pdf.contains(phrase)) }
    }

    func testMedicationContextKeepsNegativeAdviceAndDistinguishesRecordDatesAndAttribution() {
        var summary = groupedSummary([("Clinical Snapshot", "Mobility — improving", "Mobility", nil)])
        var source = StoryEvidence(id: "med", text: """
        Example tablet
        Category: medications
        Clinical evidence: {"topicNames":["Mobility"],"excerpt":"Do not take the example tablet.","sourceAttribution":"patient reporting pharmacist"}

        Another tablet
        Category: medications
        Record date: 2024-05
        Reason started: Documented indication
        Patient-linked care provider: Dr. Lee
        """, recordID: UUID(), title: "Visit")
        source.timelineLabel = "Record: May 6, 2025"
        summary.evidence.append(source)
        let report = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let first = ["Example tablet · Recorded advice: Do not take the example tablet.", "Mobility*", "Record: May 6, 2025", "Patient reporting pharmacist"]
        let second = ["Another tablet", "Documented indication", "2024-05", "Patient-linked: Dr. Lee"]
        XCTAssertTrue(report.blocks.contains(.table(headers: FounderSummaryPresentation.medicationHeaders, rows: [first, second])))
        XCTAssertEqual(report.sources[first.joined(separator: "\n")], ["med"])
    }

    func testMedicationPurposePrefersExplicitGoalsAndDoesNotTreatSchedulesAsIndications() {
        var summary = groupedSummary([("Clinical Snapshot", "Mobility — improving", "Mobility", nil)])
        summary.evidence.append(StoryEvidence(id: "m", text: """
        Tablet A
        Category: medications
        Clinical evidence: {"reasonStarted":"Prevent recurrence","topicNames":["Pain"],"excerpt":"I took it yesterday."}

        Tablet B
        Category: medications
        Recorded instructions: for two weeks

        Tablet C
        Category: medications
        Recorded instructions: for joint pain
        """, recordID: UUID(), title: "Visit"))
        let report = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        XCTAssertTrue(report.blocks.contains(.table(headers: FounderSummaryPresentation.medicationHeaders,
            rows: [["Tablet A","Prevent recurrence","—","—"],["Tablet B","—","—","—"],["Tablet C","Joint pain","—","—"]])))
    }

    func testFallbackSeparatesCareFromChartDetailAndRetainsTreatmentOutcomes() {
        var summary = groupedSummary([("Clinical Snapshot", "Mobility — improving", "Mobility", nil)])
        let facts = [
            ("Review mobility", "planned", "2025-04", "Review mobility"),
            ("Review mobility", "planned", "2025-06", "Review mobility"),
            ("Previous trial", "historical", "2024", "Stopped due to discomfort"),
            ("Examination manoeuvre", "performed", "2024", "Examination manoeuvre")
        ]
        for (i, fact) in facts.enumerated() {
            let text = [fact.0, "Category: carePlan", "Recorded date: " + fact.2,
                        "Clinical evidence: {\"careInstruction\":{\"recordStatus\":\"" + fact.1 + "\",\"instruction\":\"" + fact.3 + "\"}}"].joined(separator: "\n")
            summary.evidence.append(StoryEvidence(id: "action" + String(i), text: text, recordID: UUID(), title: "Synthetic"))
        }
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let rows = view.blocks.flatMap { block -> [[String]] in
            if case let .table(headers, rows) = block, headers == FounderSummaryPresentation.planHeaders { return rows }
            return []
        }
        XCTAssertEqual(rows, [["Review mobility","—","Planned","2025-04"],["Review mobility","—","Planned","2025-06"],
                              ["Previous trial","Stopped due to discomfort","Past","2024"]])
        XCTAssertEqual(view.sources[rows[1].joined(separator: "\n")], ["action1"])
    }

    func testRecoveredInterventionsGroupByConcernAndDistinguishTrialsFromSupplyLists() {
        var summary = groupedSummary([("Clinical Snapshot", "Balance — improved", "Mobility", nil)])
        let trial = "Brace trial\nStopped after discomfort.\nCategory: carePlan\nRecorded date: 2025-03\nClinical evidence: {\"topicNames\":[\"Ankle pain\"],\"excerpt\":\"I tried the brace and stopped after discomfort.\",\"careInstruction\":{\"recordStatus\":\"historical\"}}"
        for id in ["original", "copy"] {
            summary.evidence.append(StoryEvidence(id: id, text: trial, recordID: UUID(), title: "Visit"))
        }
        let supplies = "Gather spare towels for the visit.\nCategory: carePlan\nClinical evidence: {\"careInstruction\":{\"recordStatus\":\"planned\"}}"
        summary.evidence.append(StoryEvidence(id: "supplies", text: supplies, recordID: UUID(), title: "Visit"))
        let report = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let cells = ["Brace trial", "Stopped after discomfort.", "Past", "2025-03"]
        XCTAssertTrue(report.blocks.contains(.heading("Ankle pain", level: 3)))
        XCTAssertTrue(report.blocks.contains(.table(headers: FounderSummaryPresentation.planHeaders, rows: [cells])))
        XCTAssertEqual(report.sources[cells.joined(separator: "\n")], ["copy", "original"])
        XCTAssertFalse(report.sources.values.contains(where: { $0.contains("supplies") }))
    }

    func testSingleHistoricalRowsKeepTheirConcernAndLinksWhenGrouped() {
        let summary = groupedSummary([
            ("Condition-Specific Summary", "Swelling — improved", "Ankle", nil),
            ("Condition-Specific Summary", "Dryness — intermittent", "Eyes", nil),
            ("Condition-Specific Summary", "Skin — itching", "Skin", nil)
        ])
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        XCTAssertTrue(view.blocks.contains(.heading("1. Other recorded history", level: 3)))
        XCTAssertEqual(view.sources["Ankle · Swelling — improved"], ["e0"])
        XCTAssertEqual(view.sources["Eyes · Dryness — intermittent"], ["e1"])
        XCTAssertEqual(view.sources["Skin — itching"], ["e2"])
    }

    func testSnapshotKeepsSeparateDatesStatusesAndSensitiveDetails() {
        var summary = groupedSummary([
            ("Clinical Snapshot", "Mobility — walking uphill now possible", "Mobility", "Active"),
            ("Clinical Snapshot", "Mobility — walking downhill remains difficult", "Mobility", "Active"),
            ("Clinical Snapshot", "Mobility — return to running if cleared", "Mobility", "Contingency"),
            ("Clinical Snapshot", "Mobility — discussed perineal pain", "Mobility", "Active")
        ])
        summary.bulletDates = zip(summary.pointReferences ?? [], ["2026-06", "2026-07", "2026-06", "2026-06"]).map { point, date in
            .init(text: point.text, labels: [], temporal: .init(role: "event", start: date, end: nil, approximate: false))
        }
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let filtered = StorySummarySharing.excludingSensitiveDetails(view.blocks)
        XCTAssertEqual(filtered, [
            .heading("Clinical Snapshot", level: 2), .heading("Mobility", level: 3),
            .bullet("walking uphill now possible"), .bullet("walking downhill remains difficult"),
            .bullet("return to running if cleared")
        ])
        XCTAssertEqual(view.dates.prefix(2).compactMap { $0.displayLabel() }, ["Jun 2026", "Jul 2026"])
        XCTAssertEqual(view.sources["walking uphill now possible"], ["e0"])
        XCTAssertEqual(view.sources["discussed perineal pain"], ["e3"])
    }

    func testAdjacentTopicsCannotMergeDifferentConditionGroups() {
        let summary = groupedSummary([
            ("Clinical Snapshot", "Pain — limits walking", "Hip pain", nil),
            ("Clinical Snapshot", "Pain — limits gripping", "Wrist pain", nil)
        ])
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        XCTAssertTrue(view.blocks.contains(.heading("Hip pain", level: 3)))
        XCTAssertTrue(view.blocks.contains(.heading("Wrist pain", level: 3)))
        XCTAssertEqual(view.sources["Pain — limits walking"], ["e0"])
        XCTAssertEqual(view.sources["Pain — limits gripping"], ["e1"])
    }



    @MainActor func testMultiPageHandoffRetainsCompleteRowsAndProviderAlignment() throws {
        var items: [(String, String, String, String?)] = [
            ("Clinical Snapshot", "Migraine — attacks prevent activity", "Migraine", nil),
            ("Clinical Snapshot", "Hip pain — limits walking", "Hip pain", nil)
        ]
        for number in 1...26 {
            items.append(("Care Coordination Summary", "Clinician \(number), PT — Clinic \(number); treated concern \(number); coordinated follow-up with the rehabilitation team; clinic\(number)@example.com", "", nil))
        }
        for number in 1...24 {
            let clinicians = number == 1 ? "; treated by Clinician 1 and Clinician 2" : ""
            items.append(("Condition-Specific Summary", "Episode \(number) — symptoms affected work; improvement with documented treatment; residual discomfort during activity" + clinicians, "Concern \((number - 1) / 6 + 1)", nil))
        }
        items.append(("Care Plan & Interventions", "Physiotherapy — partially helpful; stopped due to discomfort", "Hip pain", "Past"))
        let summary = groupedSummary(items)
        let data = try StorySummaryPDF.renderSummary(summary, title: "Practitioner summary", patientName: "Synthetic Patient")
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertGreaterThan(pdf.pageCount, 1)
        let text = try XCTUnwrap(pdf.string)
        for number in 1...24 { XCTAssertTrue(text.contains("Episode \(number)"), "Missing episode \(number)") }
        let pages = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.string }
        let coordinationPages = pages.filter { $0.contains("Practice & contact") }
        XCTAssertGreaterThanOrEqual(coordinationPages.count, 2)
        XCTAssertTrue(coordinationPages[0].contains("Care Coordination Summary"))
        XCTAssertTrue(pages[0].contains("Care Coordination Summary"))
        XCTAssertTrue(text.contains("Care team"))
        let firstCondition = try XCTUnwrap(pages.first { $0.contains("Episode 1") && $0.contains("Care team") })
        XCTAssertTrue(firstCondition.contains("Condition-Specific Summary"))
        XCTAssertTrue(firstCondition.contains("Clinician 1"))
        XCTAssertTrue(firstCondition.contains("Clinician 2"))
        for number in 1...26 {
            let page = pages.first { $0.contains("Clinician \(number), PT") }
            XCTAssertNotNil(page)
            XCTAssertTrue(page?.contains("clinic\(number)@example.com") == true)
            XCTAssertTrue(page?.contains("treated concern \(number)") == true)
        }
        XCTAssertFalse(text.contains("Appointment Preparation Brief"))
        XCTAssertFalse(text.contains("Comprehensive Health History"))
        try data.write(to: URL(fileURLWithPath: "/tmp/cc-founder-audit-multipage.pdf"))
    }

    func testLegacyStructuredSummaryKeepsItsSectionsAndSourceLinksUntilRegenerated() {
        var summary = groupedSummary([
            ("Clinical Snapshot", "Pain — limits walking", "Hip pain", nil),
            ("Appointment Preparation Brief", "Visit purpose — discuss walking tolerance", "Hip pain", nil)
        ])
        summary.practitionerPolicy = nil
        let original = StorySummaryDocument.practitionerPresentation(summary.text, hasAbnormalLabs: false, bulletDates: [])
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        XCTAssertEqual(view.blocks, original.blocks)
        XCTAssertTrue(view.blocks.contains(.heading("Appointment Preparation Brief", level: 2)))
        XCTAssertEqual(view.sources["Pain — limits walking"], ["e0"])
        XCTAssertEqual(view.sources["Visit purpose — discuss walking tolerance"], ["e1"])
    }

    func testFragmentsOfOneTreatmentRemainCompactWithTheirStatusAndSources() {
        let summary = groupedSummary([
            ("Care Plan & Interventions", "Physiotherapy — partially helpful; stopped due to discomfort", "Hip pain", "Past")
        ])
        let view = FounderSummaryPresentation(summary: summary, hasAbnormalLabs: false, patientName: nil)
        let rows = view.blocks.flatMap { if case let .table(headers, rows) = $0, headers.contains("Status") { return rows }; return [] }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?[2], "Past")
        XCTAssertTrue(rows.first?[1].contains("partially helpful; stopped due to discomfort") == true)
        XCTAssertEqual(view.sources["Physiotherapy — partially helpful; stopped due to discomfort"], ["e0"])
    }

}
