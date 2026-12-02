import Foundation
import JournalBackup
import JournalData
import JournalDomain
import PilgrimMCPCore
import XCTest

final class PilgrimMCPTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    // MARK: - 1. Real SwiftData Round-Trip Fidelity Test

    #if PILGRIM_SWIFTDATA
    @MainActor
    func testReadOnlySQLiteMatchesSwiftDataRepository() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "PilgrimMCPTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try JournalContainerFactory.make(
            inMemory: false,
            cloudKitContainerIdentifier: nil,
            storageDirectory: tempDir
        )
        let repo = SwiftDataJournalRepository(container: container)

        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let answeredDate = baseDate.addingTimeInterval(3600)
        let customKind = JournalKind.custom()

        let topicOngoing = PrayerTopic(
            text: "가족의 건강과 평안",
            status: .ongoing,
            memo: "매주 아침 기도",
            createdAt: baseDate,
            category: "가족"
        )
        let topicAnswered = PrayerTopic(
            text: "프로젝트 마무리 지혜",
            status: .answered,
            memo: "10월 마감",
            answeredAt: answeredDate,
            createdAt: baseDate,
            category: "사역",
            answerOutcome: .yes,
            answerNote: "무사히 완료됨"
        )

        var prayerDraft = JournalEntryDraft(
            kind: .prayer,
            title: "아침 기도",
            body: "감사합니다.",
            occurredAt: baseDate,
            originalTimeZone: "Asia/Seoul",
            tags: ["감사", "가족"],
            isStarred: true,
            isPinned: true,
            details: EntryDetails(
                prayerStatus: .ongoing,
                prayerTopics: [topicOngoing, topicAnswered],
                prayerCategories: ["가족", "사역"]
            )
        )
        prayerDraft.notebookName = "새벽 기도"
        let savedPrayer = try repo.save(prayerDraft, deviceID: "test-mac", at: baseDate)

        var readingDraft = JournalEntryDraft(
            kind: .reading,
            title: "고요함의 기술 요약",
            body: "좋은 문장은 생각의 속도를 늦춘다.",
            occurredAt: baseDate.addingTimeInterval(-86400),
            tags: ["독서", "인용"],
            details: EntryDetails(bookTitle: "고요함의 기술", bookAuthor: "김순례")
        )
        readingDraft.notebookName = "2026 독서"
        let savedReading = try repo.save(readingDraft, deviceID: "test-mac", at: baseDate)

        let bibleDraft = JournalEntryDraft(
            kind: .bibleStudy,
            title: "로마서 8장",
            body: "로마서 8장 강해",
            occurredAt: baseDate.addingTimeInterval(-172_800),
            tags: ["말씀"],
            details: EntryDetails(scriptureReference: "로마서 8:1-17")
        )
        let savedBible = try repo.save(bibleDraft, deviceID: "test-mac", at: baseDate)

        let customDraft = JournalEntryDraft(
            kind: customKind,
            title: "설교 노트",
            body: "주일 예배 요약",
            occurredAt: baseDate.addingTimeInterval(-259_200),
            tags: ["주일"]
        )
        let savedCustom = try repo.save(customDraft, deviceID: "test-mac", at: baseDate)

        let trashedDraft = JournalEntryDraft(
            kind: .diary,
            title: "삭제될 일기",
            body: "휴지통으로 이동됨",
            occurredAt: baseDate.addingTimeInterval(-3600)
        )
        let savedTrashed = try repo.save(trashedDraft, deviceID: "test-mac", at: baseDate)
        try repo.moveToTrash(entryID: savedTrashed.id, deviceID: "test-mac", at: baseDate)

        let storeURL = tempDir.appending(path: "Canonical.store")
        let snapshot = try ReadOnlyStoreReader().load(
            from: .sqlite(storeURL: storeURL, kindCatalogPlistURL: nil)
        )

        XCTAssertEqual(snapshot.entries.count, 4)
        XCTAssertFalse(snapshot.entries.contains { $0.id == savedTrashed.id })

        let byID = Dictionary(uniqueKeysWithValues: snapshot.entries.map { ($0.id, $0) })

        let readPrayer = try XCTUnwrap(byID[savedPrayer.id])
        XCTAssertEqual(readPrayer.kind, .prayer)
        XCTAssertEqual(readPrayer.title, "아침 기도")
        XCTAssertEqual(readPrayer.body, "감사합니다.")
        XCTAssertEqual(readPrayer.notebookName, "새벽 기도")
        XCTAssertEqual(readPrayer.visibleTags, ["가족", "감사"])
        XCTAssertTrue(readPrayer.isStarred)
        XCTAssertTrue(readPrayer.isPinned)
        XCTAssertEqual(readPrayer.originalTimeZone, "Asia/Seoul")
        XCTAssertEqual(readPrayer.details.prayerCategories, ["가족", "사역"])
        XCTAssertEqual(readPrayer.details.prayerTopics?.count, 2)
        XCTAssertEqual(readPrayer.details.prayerTopics?[0].text, "가족의 건강과 평안")
        XCTAssertEqual(readPrayer.details.prayerTopics?[1].answerOutcome, .yes)
        XCTAssertEqual(readPrayer.details.prayerTopics?[1].answerNote, "무사히 완료됨")

        let readReading = try XCTUnwrap(byID[savedReading.id])
        XCTAssertEqual(readReading.details.bookTitle, "고요함의 기술")
        XCTAssertEqual(readReading.details.bookAuthor, "김순례")
        XCTAssertEqual(readReading.notebookName, "2026 독서")

        let readBible = try XCTUnwrap(byID[savedBible.id])
        XCTAssertEqual(readBible.kind, .bibleStudy)
        XCTAssertEqual(readBible.details.scriptureReference, "로마서 8:1-17")

        let readCustom = try XCTUnwrap(byID[savedCustom.id])
        XCTAssertEqual(readCustom.kind, customKind)
        XCTAssertEqual(readCustom.title, "설교 노트")
        XCTAssertEqual(readCustom.visibleTags, ["주일"])
    }
    #endif

    // MARK: - 2. Backup .zip Reading Test

    func testReadOnlyReaderLoadsBackupWithCustomKindCatalog() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(
                path: "PilgrimMCPBackupTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let customKind = JournalKind.custom()
        let customDef = KindDefinition(
            kind: customKind,
            name: "설교노트",
            colorToken: .rose,
            iconToken: "lightbulb",
            order: 10,
            state: .active,
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000),
            modifiedByDeviceID: "mac"
        )
        let catalog = KindCatalog(definitions: [customDef])
        let entry = makeEntry(
            kind: customKind,
            title: "주일 설교 정리",
            body: "은혜로 구원받음",
            notebook: "2026 설교",
            tags: ["은혜"]
        )
        let deletedEntry = makeEntry(
            kind: .diary,
            title: "지운 글",
            body: "안 보여야 함",
            deletedAt: Date()
        )

        let backupURL = tempDir.appending(path: "test-backup.zip")
        try JournalBackupService().create(
            at: backupURL,
            entries: [entry, deletedEntry],
            revisions: [],
            rules: [],
            attachments: [],
            kindCatalog: catalog
        )

        let snapshot = try ReadOnlyStoreReader().load(from: .backup(backupURL))
        XCTAssertEqual(snapshot.entries.count, 1)
        XCTAssertEqual(snapshot.entries.first?.title, "주일 설교 정리")
        XCTAssertEqual(snapshot.kindCatalog.definition(for: customKind).name, "설교노트")
    }

    // MARK: - 3. AccessPolicy & Scope Enforcement

    func testAccessPolicyRestrictsKindsAndNotebooksAcrossAllTools() throws {
        let fixture = makeSampleSnapshot()

        // Allow only 독서노트 & 성경공부, deny private 일기
        let policy = AccessPolicy(
            allowedKinds: ["독서노트", "bibleStudy"],
            deniedKinds: ["일기"],
            allowedNotebooks: ["2026 독서", "로마서"],
            deniedNotebooks: []
        )
        let service = JournalQueryService(snapshot: fixture.snapshot, policy: policy, timeZone: utc)

        let catalog = service.listCatalog()
        XCTAssertEqual(catalog["total_entries"]?.intValue, 2)
        XCTAssertEqual(catalog["scope"]?["unrestricted"]?.boolValue, false)

        let listed = service.listEntries()
        XCTAssertEqual(listed["total_matched"]?.intValue, 2)

        // Direct get_entries on denied diary & prayer IDs must report them as missing
        let fetched = try service.getEntries(ids: [
            fixture.diaryID.uuidString,
            fixture.prayerID.uuidString,
            fixture.readingID.uuidString,
        ])
        XCTAssertEqual(fetched["entries"]?.arrayValue?.count, 1)
        XCTAssertEqual(fetched["missing_ids"]?.arrayValue?.count, 2)

        // Prayer topics must also be empty because prayer kind is excluded
        let topics = try service.listPrayerTopics()
        XCTAssertEqual(topics["total_matched"]?.intValue, 0)

        // Search must not return denied entries
        let search = try service.searchEntries(query: "비밀")
        XCTAssertEqual(search["total_matched"]?.intValue, 0)

        // Unassigned notebook sentinel filtering
        let noneOnlyPolicy = AccessPolicy(allowedNotebooks: ["__none__"])
        let noneService = JournalQueryService(
            snapshot: fixture.snapshot, policy: noneOnlyPolicy, timeZone: utc)
        XCTAssertEqual(noneService.listCatalog()["total_entries"]?.intValue, 1)
    }

    // MARK: - 4. Query, Search, Pagination & Date Filtering

    func testQuerySearchDateRangeAndPagination() throws {
        let fixture = makeSampleSnapshot()
        let service = JournalQueryService(
            snapshot: fixture.snapshot, policy: .unrestricted, timeZone: utc)

        // Date-only to_date includes full day
        let from = try JournalQueryService.parseDate(
            "2026-10-02", field: "from_date", isEndOfDay: false, timeZone: utc)
        let to = try JournalQueryService.parseDate(
            "2026-10-03", field: "to_date", isEndOfDay: true, timeZone: utc)
        let ranged = service.listEntries(
            filter: EntryFilter(fromDate: from, toDate: to),
            includeBody: false
        )
        XCTAssertEqual(ranged["total_matched"]?.intValue, 2)
        let firstEntry = try XCTUnwrap(ranged["entries"]?.arrayValue?.first)
        XCTAssertNotNil(firstEntry["excerpt"]?.stringValue)
        XCTAssertNil(firstEntry["body"]?.stringValue)

        // Pagination
        let page1 = service.listEntries(limit: 2, offset: 0)
        XCTAssertEqual(page1["returned"]?.intValue, 2)
        XCTAssertEqual(page1["has_more"]?.boolValue, true)

        let page2 = service.listEntries(limit: 2, offset: 2)
        XCTAssertEqual(page2["returned"]?.intValue, 2)
        XCTAssertEqual(page2["has_more"]?.boolValue, false)

        // Multi-word search across prayer topics and book metadata
        let bookSearch = try service.searchEntries(query: "김순례 문장")
        XCTAssertEqual(bookSearch["total_matched"]?.intValue, 1)
        XCTAssertEqual(
            bookSearch["entries"]?.arrayValue?.first?["id"]?.stringValue,
            fixture.readingID.uuidString
        )

        let topicSearch = try service.searchEntries(query: "가족 건강")
        XCTAssertEqual(topicSearch["total_matched"]?.intValue, 1)
        XCTAssertEqual(
            topicSearch["entries"]?.arrayValue?.first?["id"]?.stringValue,
            fixture.prayerID.uuidString
        )

        // Prayer topics filtering
        let ongoingTopics = try service.listPrayerTopics(status: "ongoing")
        XCTAssertEqual(ongoingTopics["total_matched"]?.intValue, 1)
        XCTAssertEqual(ongoingTopics["ongoing_count"]?.intValue, 1)
        XCTAssertEqual(ongoingTopics["answered_count"]?.intValue, 0)

        let answeredTopics = try service.listPrayerTopics(status: "answered")
        XCTAssertEqual(answeredTopics["total_matched"]?.intValue, 1)

        // Stats
        let stats = try service.getJournalStats(groupBy: "month")
        XCTAssertEqual(stats["total_entries"]?.intValue, 4)
        XCTAssertEqual(stats["prayer_summary"]?["total_topics"]?.intValue, 2)
        XCTAssertEqual(stats["prayer_summary"]?["answered"]?.intValue, 1)
    }

    // MARK: - 5. MCP JSON-RPC Protocol Tests

    func testMCPServerProtocolLifecycleAndAllTools() throws {
        let fixture = makeSampleSnapshot()
        let server = MCPServer(policy: .unrestricted, timeZone: utc) {
            fixture.snapshot
        }

        // initialize
        let initRaw = try XCTUnwrap(
            server.handleLine(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"gemini-cli","version":"1.0"}}}"#
            )
        )
        let initResp = try JSONValue.decode(from: initRaw)
        XCTAssertEqual(initResp["result"]?["protocolVersion"]?.stringValue, "2025-03-26")
        XCTAssertEqual(initResp["result"]?["serverInfo"]?["name"]?.stringValue, "pilgrim-journal")

        // notifications/initialized returns nil
        XCTAssertNil(
            server.handleLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        )

        // ping
        let pingRaw = try XCTUnwrap(
            server.handleLine(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        )
        let pingResp = try JSONValue.decode(from: pingRaw)
        XCTAssertEqual(pingResp["result"], .object([:]))

        // tools/list
        let listRaw = try XCTUnwrap(
            server.handleLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#)
        )
        let listResp = try JSONValue.decode(from: listRaw)
        let toolNames = Set(
            (listResp["result"]?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        )
        XCTAssertEqual(
            toolNames,
            [
                "list_catalog",
                "list_entries",
                "search_entries",
                "get_entries",
                "list_prayer_topics",
                "get_journal_stats",
            ]
        )

        // tools/call for all 6 tools
        let calls: [(Int, String)] = [
            (
                10,
                #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"list_catalog","arguments":{}}}"#
            ),
            (
                11,
                #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"list_entries","arguments":{"kind":"독서노트","include_body":true}}}"#
            ),
            (
                12,
                #"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"search_entries","arguments":{"query":"로마서"}}}"#
            ),
            (
                13,
                #"{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"get_entries","arguments":{"ids":["\#(fixture.prayerID.uuidString)"]}}}"#
            ),
            (
                14,
                #"{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"list_prayer_topics","arguments":{"status":"all"}}}"#
            ),
            (
                15,
                #"{"jsonrpc":"2.0","id":15,"method":"tools/call","params":{"name":"get_journal_stats","arguments":{"group_by":"year"}}}"#
            ),
        ]

        for (expectedID, line) in calls {
            let raw = try XCTUnwrap(server.handleLine(line))
            let resp = try JSONValue.decode(from: raw)
            XCTAssertEqual(resp["id"]?.intValue, expectedID)
            XCTAssertEqual(resp["result"]?["isError"]?.boolValue, false)
            let text = try XCTUnwrap(
                resp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
            XCTAssertFalse(text.isEmpty)
        }

        // Unknown tool returns isError = true
        let unknownToolRaw = try XCTUnwrap(
            server.handleLine(
                #"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"no_such_tool","arguments":{}}}"#
            )
        )
        let unknownToolResp = try JSONValue.decode(from: unknownToolRaw)
        XCTAssertEqual(unknownToolResp["result"]?["isError"]?.boolValue, true)

        // Unknown method returns -32601
        let unknownMethodRaw = try XCTUnwrap(
            server.handleLine(#"{"jsonrpc":"2.0","id":21,"method":"resources/list"}"#)
        )
        let unknownMethodResp = try JSONValue.decode(from: unknownMethodRaw)
        XCTAssertEqual(unknownMethodResp["error"]?["code"]?.intValue, -32601)

        // Malformed JSON returns -32700
        let parseErrRaw = try XCTUnwrap(server.handleLine("{not valid json"))
        let parseErrResp = try JSONValue.decode(from: parseErrRaw)
        XCTAssertEqual(parseErrResp["error"]?["code"]?.intValue, -32700)
    }

    // MARK: - Fixtures

    private struct SampleFixture {
        var snapshot: JournalSnapshot
        var prayerID: UUID
        var bibleID: UUID
        var readingID: UUID
        var diaryID: UUID
    }

    private func makeSampleSnapshot() -> SampleFixture {
        let d1 = isoDate("2026-10-01T08:00:00Z")
        let d2 = isoDate("2026-10-02T09:00:00Z")
        let d3 = isoDate("2026-10-03T15:30:00Z")
        let d4 = isoDate("2026-10-04T21:00:00Z")

        let prayer = makeEntry(
            kind: .prayer,
            title: "아침 감사 기도",
            body: "오늘도 인도하심에 감사",
            occurredAt: d4,
            notebook: "아침 묵상",
            tags: ["감사"],
            isPinned: true,
            details: EntryDetails(
                prayerStatus: .ongoing,
                prayerTopics: [
                    PrayerTopic(text: "가족 건강", status: .ongoing, category: "가족"),
                    PrayerTopic(
                        text: "좋은 만남",
                        status: .answered,
                        answeredAt: d4,
                        category: "관계",
                        answerOutcome: .yes,
                        answerNote: "응답받음"
                    ),
                ]
            )
        )
        let bible = makeEntry(
            kind: .bibleStudy,
            title: "로마서 8장 묵상",
            body: "그리스도 예수 안에 있는 자에게는 결코 정죄함이 없나니",
            occurredAt: d3,
            notebook: "로마서",
            tags: ["말씀", "은혜"],
            isStarred: true,
            details: EntryDetails(scriptureReference: "로마서 8:1-39")
        )
        let reading = makeEntry(
            kind: .reading,
            title: "고요함의 기술",
            body: "좋은 문장은 생각의 속도를 늦춘다.",
            occurredAt: d2,
            notebook: "2026 독서",
            tags: ["독서", "문장"],
            details: EntryDetails(bookTitle: "고요함의 기술", bookAuthor: "김순례")
        )
        let diary = makeEntry(
            kind: .diary,
            title: "개인 비밀 일기",
            body: "오늘 있었던 개인적인 생각들",
            occurredAt: d1,
            notebook: nil,
            tags: ["일상"],
            details: EntryDetails(mood: "평온")
        )

        let snapshot = JournalSnapshot(
            entries: [prayer, bible, reading, diary],
            kindCatalog: KindCatalog(),
            sourceDescription: "in-memory-test"
        )
        return SampleFixture(
            snapshot: snapshot,
            prayerID: prayer.id,
            bibleID: bible.id,
            readingID: reading.id,
            diaryID: diary.id
        )
    }

    private func makeEntry(
        kind: JournalKind,
        title: String,
        body: String,
        occurredAt: Date = Date(timeIntervalSince1970: 1_760_000_000),
        notebook: String? = nil,
        tags: [String] = [],
        isStarred: Bool = false,
        isPinned: Bool = false,
        details: EntryDetails = EntryDetails(),
        deletedAt: Date? = nil
    ) -> JournalEntryRecord {
        let encodedTags = NotebookTagCodec.assigning(notebook, to: tags)
        return JournalEntryRecord(
            id: UUID(),
            kind: kind,
            title: title,
            body: body,
            occurredAt: occurredAt,
            originalTimeZone: "Asia/Seoul",
            tags: encodedTags,
            isStarred: isStarred,
            isPinned: isPinned,
            details: details,
            sourceUUID: nil,
            sourceMetadata: nil,
            currentRevisionID: UUID(),
            updatedAt: occurredAt,
            modifiedByDeviceID: "test",
            deletedAt: deletedAt
        )
    }

    private func isoDate(_ value: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)!
    }
}
