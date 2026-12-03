import Combine
import Foundation
import JournalDomain
import JournalGroups
import PilgrimAPI

/// User-selected scope for opt-in one-way AI(Gemini) MCP mirroring.
struct MCPSyncScope: Codable, Equatable, Sendable {
    var enabled: Bool
    var allowedKindIDs: [String]
    var allowedNotebooks: [String]
    var includeUnassignedNotebook: Bool

    init(
        enabled: Bool = false,
        allowedKindIDs: [String] = [],
        allowedNotebooks: [String] = [],
        includeUnassignedNotebook: Bool = true
    ) {
        self.enabled = enabled
        self.allowedKindIDs = allowedKindIDs
        self.allowedNotebooks = allowedNotebooks
        self.includeUnassignedNotebook = includeUnassignedNotebook
    }

    /// Whether `entry` falls inside the user's selected AI sync scope.
    ///
    /// - Empty `allowedKindIDs` means "all kinds".
    /// - Empty `allowedNotebooks` + `includeUnassignedNotebook == true` means "all notebooks".
    func matches(_ entry: JournalEntryRecord) -> Bool {
        guard enabled, !entry.isDeleted else { return false }

        if !allowedKindIDs.isEmpty {
            let kindSet = Set(allowedKindIDs)
            if !kindSet.contains(entry.kind.id) { return false }
        }

        if let notebook = entry.notebookName {
            if !allowedNotebooks.isEmpty {
                let nbSet = Set(allowedNotebooks.map(Self.normalize))
                if !nbSet.contains(Self.normalize(notebook)) { return false }
            }
        } else {
            if !includeUnassignedNotebook { return false }
        }
        return true
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

/// Converts domain `JournalEntryRecord` values into `PilgrimAPI.MCPSyncEntry` payloads
/// (text and metadata only — never attachments or internal notebook tag prefixes).
enum MCPSyncMapper {
    static func makeSyncEntry(
        from record: JournalEntryRecord,
        catalog: KindCatalog
    ) -> MCPSyncEntry {
        let kindName = catalog.definition(for: record.kind).name
        let topics = record.details.prayerTopics?.map { topic in
            MCPPrayerTopicPayload(
                id: topic.id,
                text: topic.text,
                status: topic.status.rawValue,
                memo: topic.memo,
                answeredAt: topic.answeredAt,
                createdAt: topic.createdAt,
                category: topic.category,
                answerOutcome: topic.answerOutcome?.rawValue,
                answerNote: topic.answerNote
            )
        }
        let details = MCPEntryDetailsPayload(
            prayerStatus: record.details.prayerStatus?.rawValue,
            answeredAt: record.details.answeredAt,
            scriptureReference: record.details.scriptureReference,
            bookTitle: record.details.bookTitle,
            bookAuthor: record.details.bookAuthor,
            mood: record.details.mood,
            prayerTopics: topics,
            prayerCategories: record.details.prayerCategories
        )
        return MCPSyncEntry(
            entryId: record.id,
            kindId: record.kind.id,
            kindName: kindName,
            notebookName: record.notebookName,
            title: record.title,
            body: record.body,
            occurredAt: record.occurredAt,
            originalTimeZone: record.originalTimeZone,
            tags: record.visibleTags,
            isStarred: record.isStarred,
            isPinned: record.isPinned,
            details: details,
            updatedAt: record.updatedAt
        )
    }

    static func makeKindCatalogItems(from catalog: KindCatalog) -> [MCPKindCatalogItem] {
        catalog.activeKinds.map { MCPKindCatalogItem(kindId: $0.kind.id, name: $0.name) }
    }
}

/// Coordinates opt-in one-way mirroring of selected journal entries to the Pilgrim server's
/// remote MCP endpoints, while keeping local SwiftData + iCloud CloudKit as the sole source of
/// truth.
@MainActor
final class MCPSyncCoordinator: ObservableObject {
    static let storageKey = "pilgrim-mcp-sync-scope"
    static let batchSize = 400

    @Published var scope: MCPSyncScope
    @Published private(set) var syncedEntryCount: Int = 0
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var endpointURL: String =
        APIPaths.productionBaseURL.appendingPathComponent("mcp").absoluteString
    @Published private(set) var connections: [MCPConnectionSummary] = []
    @Published private(set) var isSyncing = false
    @Published private(set) var isLoadingStatus = false
    @Published var errorMessage: String?

    private let api: any MCPServerAPI
    private let defaults: UserDefaults

    init(api: any MCPServerAPI, defaults: UserDefaults = .standard) {
        self.api = api
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
            let saved = try? JSONDecoder().decode(MCPSyncScope.self, from: data)
        {
            self.scope = saved
        } else {
            self.scope = MCPSyncScope()
        }
    }

    func loadStatus() async {
        isLoadingStatus = true
        errorMessage = nil
        defer { isLoadingStatus = false }

        do {
            async let statusTask = api.mcpStatus()
            async let connectionsTask = api.mcpConnections()
            let (status, connectionsResp) = try await (statusTask, connectionsTask)

            scope = MCPSyncScope(
                enabled: status.enabled,
                allowedKindIDs: status.allowedKinds,
                allowedNotebooks: status.allowedNotebooks,
                includeUnassignedNotebook: status.includeUnassignedNotebook
            )
            persistScope()
            syncedEntryCount = status.syncedEntryCount
            lastSyncedAt = status.lastSyncedAt
            endpointURL = status.mcpEndpointUrl
            connections = connectionsResp.connections
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func syncFull(entries: [JournalEntryRecord], catalog: KindCatalog) async {
        isSyncing = true
        errorMessage = nil
        persistScope()
        defer { isSyncing = false }

        do {
            let catalogItems = MCPSyncMapper.makeKindCatalogItems(from: catalog)
            if !scope.enabled {
                let response = try await api.mcpSync(
                    MCPSyncRequest(
                        enabled: false,
                        allowedKinds: scope.allowedKindIDs,
                        allowedNotebooks: scope.allowedNotebooks,
                        includeUnassignedNotebook: scope.includeUnassignedNotebook,
                        kindCatalog: [],
                        mode: .full,
                        upserts: [],
                        deletedEntryIds: []
                    )
                )
                syncedEntryCount = response.syncedEntryCount
                lastSyncedAt = response.lastSyncedAt
                return
            }

            let matching =
                entries
                .filter { scope.matches($0) }
                .map { MCPSyncMapper.makeSyncEntry(from: $0, catalog: catalog) }

            let firstSlice = Array(matching.prefix(Self.batchSize))
            var lastResponse = try await api.mcpSync(
                MCPSyncRequest(
                    enabled: true,
                    allowedKinds: scope.allowedKindIDs,
                    allowedNotebooks: scope.allowedNotebooks,
                    includeUnassignedNotebook: scope.includeUnassignedNotebook,
                    kindCatalog: catalogItems,
                    mode: .full,
                    upserts: firstSlice,
                    deletedEntryIds: []
                )
            )

            var offset = firstSlice.count
            while offset < matching.count {
                let end = min(offset + Self.batchSize, matching.count)
                let slice = Array(matching[offset..<end])
                lastResponse = try await api.mcpSync(
                    MCPSyncRequest(
                        enabled: true,
                        allowedKinds: scope.allowedKindIDs,
                        allowedNotebooks: scope.allowedNotebooks,
                        includeUnassignedNotebook: scope.includeUnassignedNotebook,
                        kindCatalog: [],
                        mode: .incremental,
                        upserts: slice,
                        deletedEntryIds: []
                    )
                )
                offset = end
            }

            syncedEntryCount = lastResponse.syncedEntryCount
            lastSyncedAt = lastResponse.lastSyncedAt
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Incrementally mirrors a saved/restored entry when AI sync is enabled.
    /// If the entry moved outside the allowed scope, deletes its mirror from the server.
    func syncEntryChange(_ record: JournalEntryRecord, catalog: KindCatalog) async {
        guard scope.enabled else { return }
        let upserts: [MCPSyncEntry]
        let deletions: [UUID]
        if scope.matches(record) {
            upserts = [MCPSyncMapper.makeSyncEntry(from: record, catalog: catalog)]
            deletions = []
        } else {
            upserts = []
            deletions = [record.id]
        }

        do {
            let response = try await api.mcpSync(
                MCPSyncRequest(
                    enabled: true,
                    allowedKinds: scope.allowedKindIDs,
                    allowedNotebooks: scope.allowedNotebooks,
                    includeUnassignedNotebook: scope.includeUnassignedNotebook,
                    kindCatalog: MCPSyncMapper.makeKindCatalogItems(from: catalog),
                    mode: .incremental,
                    upserts: upserts,
                    deletedEntryIds: deletions
                )
            )
            syncedEntryCount = response.syncedEntryCount
            lastSyncedAt = response.lastSyncedAt
        } catch {
            // Background mirror sync never interrupts local journal editing.
        }
    }

    /// Incrementally removes trashed/deleted entries from the server mirror when AI sync is on.
    func syncEntriesDeleted(_ entryIDs: [UUID], catalog: KindCatalog) async {
        guard scope.enabled, !entryIDs.isEmpty else { return }
        do {
            let response = try await api.mcpSync(
                MCPSyncRequest(
                    enabled: true,
                    allowedKinds: scope.allowedKindIDs,
                    allowedNotebooks: scope.allowedNotebooks,
                    includeUnassignedNotebook: scope.includeUnassignedNotebook,
                    kindCatalog: [],
                    mode: .incremental,
                    upserts: [],
                    deletedEntryIds: entryIDs
                )
            )
            syncedEntryCount = response.syncedEntryCount
            lastSyncedAt = response.lastSyncedAt
        } catch {
            // Background mirror sync never interrupts local journal editing.
        }
    }

    func deleteServerMirror(revokeTokens: Bool) async {
        isSyncing = true
        errorMessage = nil
        defer { isSyncing = false }

        do {
            try await api.mcpDeleteData(revokeTokens: revokeTokens)
            scope.enabled = false
            persistScope()
            syncedEntryCount = 0
            lastSyncedAt = nil
            if revokeTokens {
                connections = []
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func revokeConnection(id: UUID) async {
        errorMessage = nil
        do {
            try await api.mcpRevokeConnection(id: id)
            connections.removeAll { $0.id == id }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func persistScope() {
        if let data = try? JSONEncoder().encode(scope) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

extension GroupsAccountState {
    /// True whenever the user has an authenticated Pilgrim server session (including free users
    /// without a group subscription or group profile).
    var hasServerSession: Bool {
        switch self {
        case .needsProfile, .needsSubscription, .signedIn: true
        case .unknown, .signedOut, .upgradeRequired: false
        }
    }
}

extension AppModel {
    func connectMCPSync() {
        if let api = groups?.api as? any MCPServerAPI {
            mcpSync = MCPSyncCoordinator(api: api, defaults: notebookDefaults)
        } else {
            mcpSync = nil
        }
    }

    func notifyMCPSyncUpsert(_ record: JournalEntryRecord) {
        guard let mcpSync, mcpSync.scope.enabled,
            effectiveMCPServerController?.accountState.hasServerSession == true
        else {
            return
        }
        let catalog = kindCatalog
        Task {
            await mcpSync.syncEntryChange(record, catalog: catalog)
        }
    }

    func notifyMCPSyncDeleted(_ entryIDs: [UUID]) {
        guard let mcpSync, mcpSync.scope.enabled,
            effectiveMCPServerController?.accountState.hasServerSession == true,
            !entryIDs.isEmpty
        else { return }
        let catalog = kindCatalog
        Task {
            await mcpSync.syncEntriesDeleted(entryIDs, catalog: catalog)
        }
    }
}
