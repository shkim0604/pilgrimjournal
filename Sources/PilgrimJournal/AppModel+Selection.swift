import Combine
import DayOneImport
import Foundation
import JournalBackup
import JournalData
import JournalDomain
import JournalSearch
import UniformTypeIdentifiers

extension AppModel {
    /// Drops selected ids that the current filter no longer shows.
    ///
    /// The list highlight only covers visible rows, so a stale id would arm the
    /// trash button for a note the user cannot see.
    func pruneSelectionToVisibleEntries() {
        let visible = Set(entries.map(\.id))
        selectedEntryIDs.formIntersection(visible)
        if let selectedEntryID, !visible.contains(selectedEntryID) {
            self.selectedEntryID = nil
        }
    }

    func refreshNotebookCatalog() {
        mergeNotebookCatalogFromCloud()
        do {
            var cursor: JournalTimelineCursor?
            repeat {
                let page = try repository.page(
                    kind: nil,
                    includeDeleted: false,
                    after: cursor,
                    limit: 500
                )
                refreshNotebookCatalog(from: page.entries)
                cursor = page.nextCursor
            } while cursor != nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clearSearchCriteria() {
        searchText = ""
        searchTagsText = ""
        searchStartDate = nil
        searchEndDate = nil
        selectedKind = nil
        selectedNotebookName = nil
        selectedSharedSpaceID = nil
        clearGroupSelection()
        refresh()
    }

    func selectKind(_ kind: JournalKind?) {
        selectedKind = kind
        prayerScope = .notes
        selectedNotebookName = nil
        selectedSharedSpaceID = nil
        clearGroupSelection()
        newEntryNotebookName = nil
        editingEntry = nil
        isPresentingEditor = false
        endBatchSelection()
        refresh()
        selectedEntryID = entries.first?.id
    }

    func selectNotebook(_ name: String) {
        selectedKind = nil
        selectedNotebookName = name
        selectedSharedSpaceID = nil
        clearGroupSelection()
        newEntryNotebookName = nil
        editingEntry = nil
        isPresentingEditor = false
        endBatchSelection()
        refresh()
        selectedEntryID = entries.first?.id
    }

    @discardableResult
    func createNotebook(named name: String) -> String? {
        guard let normalized = NotebookTagCodec.normalizedName(name) else {
            errorMessage = String(localized: "노트북 이름을 입력해 주세요.")
            return nil
        }
        if let existing = notebooks.first(where: {
            $0.caseInsensitiveCompare(normalized) == .orderedSame
        }) {
            return existing
        }
        deletedNotebookNames.removeAll {
            $0.caseInsensitiveCompare(normalized) == .orderedSame
        }
        notebooks = arrangedNotebooks(notebooks + [normalized])
        persistNotebookCatalog()
        return normalized
    }

    /// Renames a notebook and moves its entries to the new name, keeping the
    /// notebook's place in the list. Refuses a name another notebook already
    /// uses (ignoring case); changing only the case is allowed.
    @discardableResult
    func renameNotebook(_ oldName: String, to newName: String) -> String? {
        guard
            let notebook = notebooks.first(where: {
                $0.caseInsensitiveCompare(oldName) == .orderedSame
            })
        else { return nil }
        guard let normalized = NotebookTagCodec.normalizedName(newName) else {
            errorMessage = String(localized: "노트북 이름을 입력해 주세요.")
            return nil
        }
        guard normalized != notebook else { return notebook }
        let isCaseOnlyChange = normalized.caseInsensitiveCompare(notebook) == .orderedSame
        guard isCaseOnlyChange || !Self.containsNotebook(normalized, in: notebooks) else {
            errorMessage = String(localized: "이미 있는 노트북 이름입니다.")
            return nil
        }

        do {
            try reassignEntries(inNotebook: notebook, to: normalized)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }

        if let index = notebooks.firstIndex(of: notebook) {
            notebooks[index] = normalized
        }
        notebooks = arrangedNotebooks(notebooks)
        deletedNotebookNames.removeAll {
            $0.caseInsensitiveCompare(normalized) == .orderedSame
        }
        // Remember the old name as deleted so another device's catalog does
        // not bring it back. Not for a case-only change: names match without
        // case, so that would hide the renamed notebook too.
        if !isCaseOnlyChange, !Self.containsNotebook(notebook, in: deletedNotebookNames) {
            deletedNotebookNames.append(notebook)
        }
        if selectedNotebookName?.caseInsensitiveCompare(notebook) == .orderedSame {
            selectedNotebookName = normalized
        }
        if newEntryNotebookName?.caseInsensitiveCompare(notebook) == .orderedSame {
            newEntryNotebookName = normalized
        }
        persistNotebookCatalog()
        markLocalMutation()
        refresh()
        return normalized
    }

    /// Puts the notebooks in the order the user arranged. `ordered` must hold
    /// the same notebooks (ignoring case); anything else is ignored.
    func reorderNotebooks(_ ordered: [String]) {
        guard ordered != notebooks, ordered.count == notebooks.count,
            ordered.allSatisfy({ Self.containsNotebook($0, in: notebooks) }),
            notebooks.allSatisfy({ Self.containsNotebook($0, in: ordered) })
        else { return }
        notebooks = ordered
        notebookOrderUpdatedAt = .now
        persistNotebookCatalog()
    }

    @discardableResult
    func deleteNotebook(named name: String) -> Bool {
        guard
            let notebook = notebooks.first(where: {
                $0.caseInsensitiveCompare(name) == .orderedSame
            })
        else { return false }

        do {
            try reassignEntries(inNotebook: notebook, to: nil)

            forgetNotebook(notebook)
            markLocalMutation()
            refresh()
            selectedEntryID = entries.first?.id
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Moves every entry in `notebook` to `target` (nil: no notebook). The
    /// open editor is saved first and told to reload the moved entries, so
    /// it never writes the old notebook back.
    private func reassignEntries(inNotebook notebook: String, to target: String?) throws {
        flushOpenEditor()
        var moved: [JournalEntryRecord] = []
        var cursor: JournalTimelineCursor?
        repeat {
            let page = try repository.page(
                kind: nil,
                includeDeleted: false,
                after: cursor,
                limit: 500
            )
            for entry in page.entries
            where entry.notebookName?.caseInsensitiveCompare(notebook) == .orderedSame {
                var draft = entry.draft
                draft.notebookName = target
                moved.append(try repository.save(draft, deviceID: deviceID, at: .now))
            }
            cursor = page.nextCursor
        } while cursor != nil
        try applyMovedEntries(moved)
    }

    /// Drops a notebook name from the catalog (and keeps it from coming back from
    /// iCloud) without touching entries; the caller has already moved them.
    func forgetNotebook(_ notebook: String) {
        notebooks.removeAll {
            $0.caseInsensitiveCompare(notebook) == .orderedSame
        }
        if !Self.containsNotebook(notebook, in: deletedNotebookNames) {
            deletedNotebookNames.append(notebook)
        }
        if selectedNotebookName?.caseInsensitiveCompare(notebook)
            == .orderedSame
        {
            selectedNotebookName = nil
        }
        if newEntryNotebookName?.caseInsensitiveCompare(notebook)
            == .orderedSame
        {
            newEntryNotebookName = nil
        }
        persistNotebookCatalog()
    }

    func beginNewEntry() {
        // A new note belongs to the journal: leave the group feed for the entry list, which
        // the group selection left untouched.
        if selectedGroupID != nil {
            clearGroupSelection()
            refresh()
        }
        editingEntry = nil
        selectedEntryID = nil
        selectedEntryIDs.removeAll()
        newEntryNotebookName = selectedNotebookName
        // Captured now rather than read at save time: the new-note editor still saves
        // on its way out after the sidebar selection has already moved on.
        newEntrySharedSpaceID = selectedSharedSpaceID
        editorSessionID = UUID()
        isPresentingEditor = true
        // The macOS detail column checks settings first, so leaving this set
        // keeps settings on screen and the new note never appears.
        isPresentingSettings = false
    }

    func selectEntry(_ entryID: UUID?) {
        selectedEntryID = entryID
        if !isBatchSelecting {
            selectedEntryIDs = entryID.map { Set([$0]) } ?? []
        }
        guard entryID != nil else { return }
        editingEntry = nil
        isPresentingEditor = false
        isPresentingSettings = false
    }

    /// Applies a list selection that may hold more than one row.
    ///
    /// macOS `List` lets shift- and command-click extend the selection even
    /// when the binding carries a single optional id. The extra rows stay
    /// highlighted while the model only knows about one, so the window shows
    /// two green cards for one selected note. Holding the whole set keeps the
    /// highlight and the model in agreement, and gives the trash button
    /// something to act on without entering batch mode first.
    func selectEntries(_ entryIDs: Set<UUID>) {
        guard entryIDs.count != 1 else {
            selectEntry(entryIDs.first)
            return
        }
        selectedEntryIDs = entryIDs
        selectedEntryID = nil
        guard !entryIDs.isEmpty else { return }
        editingEntry = nil
        isPresentingEditor = false
        isPresentingSettings = false
    }

    func showSettings() {
        if selectedGroupID != nil {
            clearGroupSelection()
            refresh()
        }
        selectedEntryID = nil
        editingEntry = nil
        isPresentingEditor = false
        isPresentingSettings = true
        endBatchSelection()
    }

    // MARK: Groups

    /// Shows a group's feed instead of the entry list. Clears every other sidebar selection
    /// and any open entry, editor or settings, the way `selectSharedSpace` does.
    func selectGroup(_ groupID: UUID) {
        selectedKind = nil
        prayerScope = .notes
        selectedNotebookName = nil
        selectedSharedSpaceID = nil
        newEntryNotebookName = nil
        editingEntry = nil
        isPresentingEditor = false
        isPresentingSettings = false
        endBatchSelection()
        selectedEntryID = nil
        if selectedGroupID != groupID {
            selectedGroupPostID = nil
        }
        selectedGroupID = groupID
    }

    /// Opens a post of the selected group in the detail column (nil closes it).
    func selectGroupPost(_ postID: UUID?) {
        guard selectedGroupID != nil else { return }
        selectedGroupPostID = postID
    }

    func clearGroupSelection() {
        if selectedGroupID != nil { selectedGroupID = nil }
        if selectedGroupPostID != nil { selectedGroupPostID = nil }
    }

    /// Follows a tapped group notification. The Daily Report screen arrives with A7; until
    /// then that route leaves the selection alone.
    func openGroupNotificationRoute(_ route: GroupNotificationRoute) {
        switch route {
        case .post(let groupID, let postID):
            selectGroup(groupID)
            selectGroupPost(postID)
        case .group(let groupID):
            selectGroup(groupID)
        case .dailyReport:
            break
        }
    }

    func beginBatchSelection() {
        selectedEntryIDs = selectedEntryID.map { Set([$0]) } ?? []
        isBatchSelecting = true
        // Batch mode always acts on the note list; leaving an aggregate scope
        // also drops the uncapped all-prayer-notes array it loaded.
        if prayerScope != .notes {
            prayerScope = .notes
            refresh()
        }
    }

    func endBatchSelection() {
        selectedEntryIDs.removeAll()
        isBatchSelecting = false
    }

    func organizeSelectedEntries(
        targetKind: JournalKind?,
        addingTags: [String]
    ) -> Bool {
        do {
            let result = try JournalBatchOrganizer().apply(
                entryIDs: selectedEntryIDs,
                targetKind: targetKind,
                addingTags: addingTags,
                repository: repository,
                deviceID: deviceID,
                at: .now
            )
            for entry in result.updatedEntries {
                try searchIndex.upsert(entry)
            }
            markLocalMutation()
            isPresentingBatchOrganizer = false
            endBatchSelection()
            refresh()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func refreshNotebookCatalog(from records: [JournalEntryRecord]) {
        let discovered = records.compactMap(\.notebookName)
        var merged = notebooks
        for name in discovered
        where !Self.containsNotebook(
            name,
            in: deletedNotebookNames
        )
            && !merged.contains(where: {
                $0.caseInsensitiveCompare(name) == .orderedSame
            })
        {
            merged.append(name)
        }
        merged = arrangedNotebooks(merged)
        guard merged != notebooks else { return }
        notebooks = merged
        persistNotebookCatalog()
    }

    private func persistNotebookCatalog() {
        notebookDefaults.set(notebooks, forKey: Self.notebookDefaultsKey)
        notebookDefaults.set(
            deletedNotebookNames,
            forKey: Self.deletedNotebookDefaultsKey
        )
        notebookCloudStore?.set(notebooks, forKey: Self.notebookDefaultsKey)
        notebookCloudStore?.set(
            deletedNotebookNames,
            forKey: Self.deletedNotebookDefaultsKey
        )
        if let notebookOrderUpdatedAt {
            let stamp = notebookOrderUpdatedAt.timeIntervalSince1970
            notebookDefaults.set(stamp, forKey: Self.notebookOrderUpdatedAtKey)
            notebookCloudStore?.set(stamp, forKey: Self.notebookOrderUpdatedAtKey)
        }
        notebookCloudStore?.synchronize()
    }

    func mergeNotebookCatalogFromCloud() {
        guard let notebookCloudStore else { return }
        notebookCloudStore.synchronize()
        let previousDeletedNotebookNames = deletedNotebookNames
        let previousOrderUpdatedAt = notebookOrderUpdatedAt
        deletedNotebookNames = Self.mergedNotebookNames(
            deletedNotebookNames,
            notebookCloudStore.array(forKey: Self.deletedNotebookDefaultsKey)
                as? [String] ?? []
        )
        let order = Self.mergedNotebookOrder(
            local: notebooks,
            localUpdatedAt: notebookOrderUpdatedAt,
            cloud: notebookCloudStore.array(forKey: Self.notebookDefaultsKey)
                as? [String] ?? [],
            cloudUpdatedAt: Self.storedDate(
                notebookCloudStore.object(forKey: Self.notebookOrderUpdatedAtKey)
            )
        )
        let merged = order.names.filter {
            !Self.containsNotebook($0, in: deletedNotebookNames)
        }
        notebookOrderUpdatedAt = order.updatedAt
        guard
            merged != notebooks
                || previousDeletedNotebookNames != deletedNotebookNames
                || previousOrderUpdatedAt != notebookOrderUpdatedAt
        else {
            return
        }
        notebooks = merged
        persistNotebookCatalog()
    }

    /// Keeps the user's arrangement once there is one; until then the list
    /// stays sorted by name.
    private func arrangedNotebooks(_ names: [String]) -> [String] {
        guard notebookOrderUpdatedAt == nil else { return names }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Merges this device's notebook list with the iCloud copy. The side whose
    /// arrangement is newer keeps its order and the other side's extra names
    /// follow it; a tie keeps the local order. While neither side has been
    /// arranged by hand, the result is sorted by name as before.
    nonisolated static func mergedNotebookOrder(
        local: [String],
        localUpdatedAt: Date?,
        cloud: [String],
        cloudUpdatedAt: Date?
    ) -> (names: [String], updatedAt: Date?) {
        let cloudIsNewer =
            (cloudUpdatedAt ?? .distantPast) > (localUpdatedAt ?? .distantPast)
        let updatedAt = cloudIsNewer ? cloudUpdatedAt : localUpdatedAt
        var names: [String] = []
        for name in cloudIsNewer ? cloud + local : local + cloud {
            guard let normalized = NotebookTagCodec.normalizedName(name),
                !containsNotebook(normalized, in: names)
            else { continue }
            names.append(normalized)
        }
        if updatedAt == nil {
            names.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        return (names, updatedAt)
    }

    static func storedDate(_ value: Any?) -> Date? {
        (value as? Double).map(Date.init(timeIntervalSince1970:))
    }

    static func mergedNotebookNames(
        _ collections: [String]...
    ) -> [String] {
        var result: [String] = []
        for name in collections.joined() {
            guard let normalized = NotebookTagCodec.normalizedName(name),
                !result.contains(where: {
                    $0.caseInsensitiveCompare(normalized) == .orderedSame
                })
            else { continue }
            result.append(normalized)
        }
        return result.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    nonisolated static func containsNotebook(
        _ name: String,
        in names: [String]
    ) -> Bool {
        names.contains {
            $0.caseInsensitiveCompare(name) == .orderedSame
        }
    }
}
