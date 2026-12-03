#if canImport(XCTest)
import Foundation
import CloudKit
import DayOneImport
import JournalData
import JournalDomain
import JournalSearch
@testable import PilgrimJournal
import XCTest

extension AppModelNavigationTests {
    @MainActor
    func testCreatingAndSelectingNotebookFiltersEntriesAndPersistsCatalog() throws {
        let identifier = "pilgrim-notebook-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: "pilgrim-notebook-navigation-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = JournalPaths(root: root)
        try paths.prepare()
        let repository = InMemoryJournalRepository()
        var notebookDraft = JournalEntryDraft(kind: .diary, title: "여행 기록")
        notebookDraft.notebookName = "여행"
        let notebookEntry = try repository.save(
            notebookDraft,
            deviceID: "test-device",
            at: .now
        )
        _ = try repository.save(
            JournalEntryDraft(kind: .diary, title: "일반 기록"),
            deviceID: "test-device",
            at: .now
        )
        let model = try AppModel(
            repository: repository,
            importStore: InMemoryImportStore(),
            searchIndex: JournalSearchIndex(
                url: paths.search.appending(path: "notebooks.sqlite")
            ),
            paths: paths,
            cloudAccountMonitor: nil,
            notebookDefaults: defaults
        )

        XCTAssertEqual(model.createNotebook(named: "  여행  "), "여행")
        model.selectNotebook("여행")

        XCTAssertEqual(model.entries.map(\.id), [notebookEntry.id])
        XCTAssertEqual(model.selectedNotebookName, "여행")
        XCTAssertEqual(defaults.stringArray(forKey: "journal-notebooks"), ["여행"])
    }

    @MainActor
    func testNotebookCatalogRecoversNamesBeyondInitialTimelineLimit() throws {
        let identifier = "pilgrim-notebook-recovery-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: "pilgrim-notebook-recovery-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = JournalPaths(root: root)
        try paths.prepare()
        let repository = InMemoryJournalRepository()

        var archivedDraft = JournalEntryDraft(
            kind: .diary,
            title: "오래된 노트북 기록",
            occurredAt: Date(timeIntervalSince1970: 0)
        )
        archivedDraft.notebookName = "보관함"
        _ = try repository.save(
            archivedDraft,
            deviceID: "test-device",
            at: Date(timeIntervalSince1970: 0)
        )
        for index in 1...500 {
            _ = try repository.save(
                JournalEntryDraft(
                    kind: .memo,
                    title: "최근 기록 \(index)",
                    occurredAt: Date(timeIntervalSince1970: TimeInterval(index))
                ),
                deviceID: "test-device",
                at: Date(timeIntervalSince1970: TimeInterval(index))
            )
        }

        let model = try AppModel(
            repository: repository,
            importStore: InMemoryImportStore(),
            searchIndex: JournalSearchIndex(
                url: paths.search.appending(path: "notebook-recovery.sqlite")
            ),
            paths: paths,
            cloudAccountMonitor: nil,
            notebookDefaults: defaults
        )

        model.refresh()
        XCTAssertFalse(model.notebooks.contains("보관함"))

        model.refreshNotebookCatalog()

        XCTAssertEqual(model.notebooks, ["보관함"])
        XCTAssertEqual(defaults.stringArray(forKey: "journal-notebooks"), ["보관함"])
    }

    @MainActor
    func testDeletingNotebookKeepsEntriesAndClearsAssignments() throws {
        let identifier = "pilgrim-notebook-delete-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: "pilgrim-notebook-delete-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = JournalPaths(root: root)
        try paths.prepare()
        let repository = InMemoryJournalRepository()
        var draft = JournalEntryDraft(kind: .memo, title: "보존할 문서")
        draft.notebookName = "임시"
        let entry = try repository.save(
            draft,
            deviceID: "test-device",
            at: .now
        )
        let model = try AppModel(
            repository: repository,
            importStore: InMemoryImportStore(),
            searchIndex: JournalSearchIndex(
                url: paths.search.appending(path: "notebook-delete.sqlite")
            ),
            paths: paths,
            cloudAccountMonitor: nil,
            notebookDefaults: defaults
        )
        _ = model.createNotebook(named: "임시")
        model.selectNotebook("임시")

        XCTAssertTrue(model.deleteNotebook(named: "임시"))

        XCTAssertTrue(model.notebooks.isEmpty)
        XCTAssertNil(model.selectedNotebookName)
        XCTAssertNil(try repository.entry(id: entry.id)?.notebookName)
        XCTAssertEqual(model.entries.map(\.id), [entry.id])
        XCTAssertEqual(
            defaults.stringArray(forKey: "journal-deleted-notebooks"),
            ["임시"]
        )

        XCTAssertNotNil(
            model.saveAndReturnRecord(
                draft,
                closeEditor: false,
                selectSavedEntry: false
            ))
        XCTAssertNil(try repository.entry(id: entry.id)?.notebookName)
    }

    @MainActor
    private func makeNotebookModel(
        repository: InMemoryJournalRepository,
        defaults: UserDefaults
    ) throws -> AppModel {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "pilgrim-notebook-order-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = JournalPaths(root: root)
        try paths.prepare()
        return try AppModel(
            repository: repository,
            importStore: InMemoryImportStore(),
            searchIndex: JournalSearchIndex(
                url: paths.search.appending(path: "notebook-order.sqlite")
            ),
            paths: paths,
            cloudAccountMonitor: nil,
            notebookDefaults: defaults
        )
    }

    private func makeNotebookDefaults() throws -> UserDefaults {
        let identifier = "pilgrim-notebook-order-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        addTeardownBlock {
            UserDefaults(suiteName: identifier)?.removePersistentDomain(forName: identifier)
        }
        return defaults
    }

    @MainActor
    func testRenamingNotebookMovesEntriesAndKeepsItsPlace() throws {
        let defaults = try makeNotebookDefaults()
        let repository = InMemoryJournalRepository()
        var draft = JournalEntryDraft(kind: .memo, title: "옮겨질 문서")
        draft.notebookName = "나"
        let entry = try repository.save(draft, deviceID: "test-device", at: .now)
        let model = try makeNotebookModel(repository: repository, defaults: defaults)
        for name in ["가", "나", "다"] { _ = model.createNotebook(named: name) }
        model.reorderNotebooks(["다", "나", "가"])
        model.selectNotebook("나")

        XCTAssertEqual(model.renameNotebook("나", to: "  라  "), "라")

        XCTAssertEqual(model.notebooks, ["다", "라", "가"])
        XCTAssertEqual(model.selectedNotebookName, "라")
        XCTAssertEqual(try repository.entry(id: entry.id)?.notebookName, "라")
        XCTAssertEqual(model.entries.map(\.id), [entry.id])
        XCTAssertEqual(defaults.stringArray(forKey: "journal-notebooks"), ["다", "라", "가"])
        XCTAssertEqual(defaults.stringArray(forKey: "journal-deleted-notebooks"), ["나"])
    }

    @MainActor
    func testRenamingNotebookRefusesAnotherNotebooksNameButAllowsCaseChange() throws {
        let defaults = try makeNotebookDefaults()
        let model = try makeNotebookModel(
            repository: InMemoryJournalRepository(),
            defaults: defaults
        )
        _ = model.createNotebook(named: "bible")
        _ = model.createNotebook(named: "memo")

        XCTAssertNil(model.renameNotebook("memo", to: "BIBLE"))
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.notebooks, ["bible", "memo"])

        XCTAssertEqual(model.renameNotebook("bible", to: "Bible"), "Bible")
        XCTAssertEqual(model.notebooks, ["Bible", "memo"])
        // A case-only change must not hide the renamed notebook as deleted.
        XCTAssertEqual(defaults.stringArray(forKey: "journal-deleted-notebooks"), [])
    }

    @MainActor
    func testArrangedNotebooksKeepTheirOrderAcrossLaunchesAndNewOnesGoLast() throws {
        let defaults = try makeNotebookDefaults()
        let repository = InMemoryJournalRepository()
        let model = try makeNotebookModel(repository: repository, defaults: defaults)
        for name in ["다", "가", "나"] { _ = model.createNotebook(named: name) }
        XCTAssertEqual(model.notebooks, ["가", "나", "다"], "sorted until arranged by hand")

        model.reorderNotebooks(["다", "가"])
        XCTAssertEqual(model.notebooks, ["가", "나", "다"], "a partial order is ignored")

        model.reorderNotebooks(["다", "가", "나"])
        _ = model.createNotebook(named: "라")
        XCTAssertEqual(model.notebooks, ["다", "가", "나", "라"])

        let relaunched = try makeNotebookModel(repository: repository, defaults: defaults)
        XCTAssertEqual(relaunched.notebooks, ["다", "가", "나", "라"])
    }

    func testMergedNotebookOrderPrefersTheNewerArrangement() {
        let older = Date(timeIntervalSince1970: 100)
        let newer = Date(timeIntervalSince1970: 200)

        let unarranged = AppModel.mergedNotebookOrder(
            local: ["다", "가"], localUpdatedAt: nil, cloud: ["나"], cloudUpdatedAt: nil
        )
        XCTAssertEqual(unarranged.names, ["가", "나", "다"])
        XCTAssertNil(unarranged.updatedAt)

        let cloudNewer = AppModel.mergedNotebookOrder(
            local: ["가", "나", "라"], localUpdatedAt: older,
            cloud: ["나", "가"], cloudUpdatedAt: newer
        )
        XCTAssertEqual(cloudNewer.names, ["나", "가", "라"])
        XCTAssertEqual(cloudNewer.updatedAt, newer)

        let localNewer = AppModel.mergedNotebookOrder(
            local: ["나", "가"], localUpdatedAt: newer,
            cloud: ["가", "나", "Memo"], cloudUpdatedAt: nil
        )
        XCTAssertEqual(localNewer.names, ["나", "가", "Memo"])
        XCTAssertEqual(localNewer.updatedAt, newer)

        let tie = AppModel.mergedNotebookOrder(
            local: ["나", "memo"], localUpdatedAt: newer,
            cloud: ["Memo", "나"], cloudUpdatedAt: newer
        )
        XCTAssertEqual(tie.names, ["나", "memo"], "a tie keeps the local order and casing")
    }

    func testReorderSlotsMovesPastFrozenMidlines() {
        let slots = [
            ReorderSlots.Slot(id: "a", midY: 10),
            ReorderSlots.Slot(id: "b", midY: 30),
            ReorderSlots.Slot(id: "c", midY: 50),
        ]
        var items = ["a", "b", "c"]

        let down = ReorderSlots.moveOffset(dragging: "a", from: 0, slots: slots, pointerY: 40)
        XCTAssertEqual(down, 2)
        items.move(fromOffsets: IndexSet(integer: 0), toOffset: down ?? 0)
        XCTAssertEqual(items, ["b", "a", "c"])

        let up = ReorderSlots.moveOffset(dragging: "c", from: 2, slots: slots, pointerY: 5)
        XCTAssertEqual(up, 0)
        XCTAssertNil(
            ReorderSlots.moveOffset(dragging: "b", from: 1, slots: slots, pointerY: 31),
            "still between its neighbours"
        )
        XCTAssertNil(ReorderSlots.moveOffset(dragging: "a", from: 0, slots: [], pointerY: 99))
    }
}

#endif
