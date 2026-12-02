import XCTest
import AVFoundation
import SpeechSessionPersistence

final class SessionStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try await super.tearDown()
    }

    func testWatchRecordingRedeliveryPreservesOriginalAndReviewedDraftAfterRestart() async throws {
        let store = try SessionStore(storageDirectory: tempDir, sqliteEnabled: true)
        let account = UUID()
        let scope = try await store.watchCaptureScope(accountKey: account)
        let source = tempDir.appendingPathComponent("fixture.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
            buffer.frameLength = 16000
            buffer.floatChannelData?[0].initialize(repeating: 0, count: 16000)
            try file.write(from: buffer)
        }
        let id = UUID()
        let date = Date(timeIntervalSince1970: 1700000000)
        try await store.importWatchRecording(id: id, date: date, duration: 1, audio: source, accountKey: account, expectedScope: scope)
        try await store.checkpointCapture(id: id, asset: id, text: "Synthetic test", publish: false)
        try FileManager.default.removeItem(at: source)
        let reopened = try SessionStore(storageDirectory: tempDir, sqliteEnabled: true)
        try await reopened.importWatchRecording(id: id, date: date, duration: 1, audio: source, accountKey: account, expectedScope: scope)
        let records = try await reopened.loadAll()
        XCTAssertEqual(records.count, 1)
        let draft = try XCTUnwrap(records.first)
        XCTAssertEqual(draft.capture?.isDraft, true)
        XCTAssertEqual(draft.capture?.textByAsset[id], "Synthetic test")
        XCTAssertEqual(draft.capture?.duration, 1)
        XCTAssertEqual(draft.date, date)
        let asset = try XCTUnwrap(draft.sourceAssets?.first)
        let url = SessionSourceStore(storageDirectory: tempDir).url(for: asset, sessionID: id)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 16000)
        let otherAccount = UUID()
        do {
            try await reopened.importWatchRecording(id: id, date: date, duration: 1, audio: url,
                                                    accountKey: otherAccount, expectedScope: scope)
            XCTFail("A different account must reject the original scope")
        } catch { XCTAssertEqual((error as NSError).code, CocoaError.fileReadNoPermission.rawValue) }
        try await reopened.clearLocalStoryHistory()
        let replacedScope = try await reopened.watchCaptureScope(accountKey: account)
        XCTAssertNotEqual(scope, replacedScope)
        do {
            try await reopened.importWatchRecording(id: id, date: date, duration: 1, audio: url,
                                                    accountKey: account, expectedScope: scope)
            XCTFail("A replaced history must reject the original scope")
        } catch { XCTAssertEqual((error as NSError).code, CocoaError.fileReadNoPermission.rawValue) }
    }

    func testWatchRecordingMissingFileLeavesNoDraft() async throws {
        let store = try SessionStore(storageDirectory: tempDir)
        let account = UUID()
        let scope = try await store.watchCaptureScope(accountKey: account)
        do {
            try await store.importWatchRecording(id: UUID(), date: Date(), duration: 1,
                                                 audio: tempDir.appendingPathComponent("missing.caf"), accountKey: account, expectedScope: scope)
            XCTFail("Missing audio should fail import")
        } catch {
            let records = try await store.loadAll()
            XCTAssertTrue(records.isEmpty)
        }
    }

    func testLoadAll_missingFile_returnsEmpty() async throws {
        let store = try SessionStore(storageDirectory: tempDir)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
    }

    func testUpsert_insert_sortsNewestFirst() async throws {
        let store = try SessionStore(storageDirectory: tempDir)
        let older = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        let s1 = Session(date: older, transcript: "a")
        let s2 = Session(date: newer, transcript: "b")
        try await store.upsert(s1)
        try await store.upsert(s2)
        let loaded = try await store.loadAll()
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].transcript, "b")
        XCTAssertEqual(loaded[1].transcript, "a")
    }

    func testUpsert_replaceSameId() async throws {
        let store = try SessionStore(storageDirectory: tempDir)
        let id = UUID()
        try await store.upsert(Session(id: id, date: Date(), transcript: "first"))
        try await store.upsert(Session(id: id, date: Date(), transcript: "second"))
        let loaded = try await store.loadAll()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].transcript, "second")
    }

    func testSave_roundTrip_preservesVersionAndDates() async throws {
        let store = try SessionStore(storageDirectory: tempDir)
        let date = Date(timeIntervalSince1970: 1_704_067_200)
        let original = [Session(date: date, transcript: "hello")]
        try await store.save(original)
        let fileURL = tempDir.appendingPathComponent(SessionStore.sessionsFileName)
        let data = try Data(contentsOf: fileURL)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["version"] as? Int, 4)
        let loaded = try await store.loadAll()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].transcript, "hello")
        XCTAssertEqual(loaded[0].date.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
    }

    func testAtomicWrite_replacesExistingFile() async throws {
        let store = try SessionStore(storageDirectory: tempDir)
        try await store.save([Session(transcript: "v1")])
        try await store.save([Session(transcript: "v2")])
        let loaded = try await store.loadAll()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].transcript, "v2")
    }

    func testSessionDecoding_legacyWithoutSummaryEntries_defaultsNil() throws {
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "date": "2024-01-01T00:00:00Z",
          "transcript": "legacy transcript",
          "title": "Legacy",
          "summary": "## Symptoms\\nHeadache"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let session = try decoder.decode(Session.self, from: Data(json.utf8))
        XCTAssertEqual(session.transcript, "legacy transcript")
        XCTAssertNil(session.summaryEntries)
    }

    func testUpsert_roundTripsSummaryEntries() async throws {
        let store = try SessionStore(storageDirectory: tempDir)
        let sourceDate = Date(timeIntervalSince1970: 1_704_067_200)
        let entry = SummaryEntry(
            category: .practitionerContact,
            title: "Dr. Jane Smith",
            details: "Cardiology",
            fields: [
                SummaryEntryField(label: "Name", value: "Dr. Jane Smith"),
                SummaryEntryField(label: "Phone", value: "555-123-4567"),
            ],
            relevantDate: sourceDate,
            sourceSessionID: UUID(uuidString: "00000000-0000-0000-0000-000000000001"),
            provenance: "Source entry - Jan 1, 2024",
            needsReview: false
        )
        let session = Session(date: sourceDate, transcript: "contact note", summaryEntries: [entry])
        try await store.upsert(session)

        let loaded = try await store.loadAll()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].summaryEntries?.count, 1)
        XCTAssertEqual(loaded[0].summaryEntries?.first?.category, .practitionerContact)
        XCTAssertEqual(loaded[0].summaryEntries?.first?.fields.first?.value, "Dr. Jane Smith")
    }
}
