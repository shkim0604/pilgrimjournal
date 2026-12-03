import Foundation
import JournalDomain
import JournalGroups
import PilgrimAPI
import XCTest

@testable import PilgrimJournal

@MainActor
final class MCPSyncCoordinatorTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "MCPSyncCoordinatorTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testMapperStripsInternalNotebookTagAndPreservesPrayerTopics() {
        let topic = PrayerTopic(
            text: "가족 건강",
            status: .answered,
            memo: "아침 기도",
            answeredAt: Date(timeIntervalSince1970: 1_760_003_600),
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            category: "가족",
            answerOutcome: .yes,
            answerNote: "감사합니다"
        )
        let entry = makeEntry(
            kind: .prayer,
            title: "기도 기록",
            body: "본문",
            notebook: "새벽 기도",
            tags: ["감사", "가족"],
            details: EntryDetails(
                prayerStatus: .ongoing,
                prayerTopics: [topic],
                prayerCategories: ["가족"]
            )
        )

        let mapped = MCPSyncMapper.makeSyncEntry(from: entry, catalog: KindCatalog())
        XCTAssertEqual(mapped.kindId, "prayer")
        XCTAssertEqual(mapped.kindName, "기도노트")
        XCTAssertEqual(mapped.notebookName, "새벽 기도")
        XCTAssertEqual(mapped.tags, ["감사", "가족"])
        XCTAssertFalse(mapped.tags.contains { $0.contains("__pilgrim_notebook__") })
        XCTAssertEqual(mapped.details.prayerTopics?.count, 1)
        XCTAssertEqual(mapped.details.prayerTopics?.first?.answerOutcome, "yes")
        XCTAssertEqual(mapped.details.prayerTopics?.first?.answerNote, "감사합니다")
    }

    func testFullSyncIncrementalMoveOutOfScopeAndDelete() async {
        let api = InMemoryMCPServerAPI(
            connections: [
                MCPConnectionSummary(
                    id: UUID(),
                    clientId: "gemini-client",
                    clientName: "Gemini",
                    scope: "journal:read",
                    createdAt: Date(),
                    accessExpiresAt: Date().addingTimeInterval(3600),
                    refreshExpiresAt: Date().addingTimeInterval(86_400)
                )
            ]
        )
        let coordinator = MCPSyncCoordinator(api: api, defaults: defaults)

        let reading = makeEntry(
            kind: .reading,
            title: "고요함의 기술",
            body: "독서 메모",
            notebook: "2026 독서"
        )
        let diary = makeEntry(
            kind: .diary,
            title: "비밀 일기",
            body: "비공개",
            notebook: nil
        )
        let catalog = KindCatalog()

        // Enable only reading kind in "2026 독서"
        coordinator.scope = MCPSyncScope(
            enabled: true,
            allowedKindIDs: [JournalKind.reading.id],
            allowedNotebooks: ["2026 독서"],
            includeUnassignedNotebook: false
        )

        await coordinator.syncFull(entries: [reading, diary], catalog: catalog)
        XCTAssertEqual(coordinator.syncedEntryCount, 1)
        let storedAfterFull = await api.entries
        XCTAssertEqual(Set(storedAfterFull.keys), [reading.id])

        // Moving `reading` to `.diary` must incrementally delete it from the mirror
        var moved = reading
        moved.kind = .diary
        await coordinator.syncEntryChange(moved, catalog: catalog)
        XCTAssertEqual(coordinator.syncedEntryCount, 0)
        let storedAfterMove = await api.entries
        XCTAssertTrue(storedAfterMove.isEmpty)

        // Load status & connections, then delete mirror & revoke tokens
        await coordinator.loadStatus()
        XCTAssertEqual(coordinator.connections.count, 1)

        await coordinator.deleteServerMirror(revokeTokens: true)
        XCTAssertFalse(coordinator.scope.enabled)
        XCTAssertEqual(coordinator.syncedEntryCount, 0)
        XCTAssertTrue(coordinator.connections.isEmpty)
    }

    private func makeEntry(
        kind: JournalKind,
        title: String,
        body: String,
        notebook: String?,
        tags: [String] = [],
        details: EntryDetails = EntryDetails()
    ) -> JournalEntryRecord {
        JournalEntryRecord(
            id: UUID(),
            kind: kind,
            title: title,
            body: body,
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            originalTimeZone: "Asia/Seoul",
            tags: NotebookTagCodec.assigning(notebook, to: tags),
            isStarred: false,
            isPinned: false,
            details: details,
            sourceUUID: nil,
            sourceMetadata: nil,
            currentRevisionID: UUID(),
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000),
            modifiedByDeviceID: "test",
            deletedAt: nil
        )
    }
}
