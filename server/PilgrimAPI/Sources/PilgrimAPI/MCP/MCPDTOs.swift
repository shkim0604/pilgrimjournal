import Foundation

/// How a sync batch from the Pilgrim app updates the server's read-only MCP mirror.
public enum MCPSyncMode: String, Codable, Sendable, Equatable {
    /// Upserts `upserts` and deletes any previously synced entries not present in `upserts`.
    case full
    /// Upserts `upserts` and deletes only `deletedEntryIds`.
    case incremental
}

/// A kind definition sent by the app so the MCP server can display custom kind names.
public struct MCPKindCatalogItem: Codable, Sendable, Equatable {
    public var kindId: String
    public var name: String

    public init(kindId: String, name: String) {
        self.kindId = kindId
        self.name = name
    }
}

/// A prayer topic mirrored for read-only MCP queries.
public struct MCPPrayerTopicPayload: Codable, Sendable, Equatable {
    public var id: UUID
    public var text: String
    public var status: String
    public var memo: String?
    public var answeredAt: Date?
    public var createdAt: Date?
    public var category: String?
    public var answerOutcome: String?
    public var answerNote: String?

    public init(
        id: UUID,
        text: String,
        status: String,
        memo: String? = nil,
        answeredAt: Date? = nil,
        createdAt: Date? = nil,
        category: String? = nil,
        answerOutcome: String? = nil,
        answerNote: String? = nil
    ) {
        self.id = id
        self.text = text
        self.status = status
        self.memo = memo
        self.answeredAt = answeredAt
        self.createdAt = createdAt
        self.category = category
        self.answerOutcome = answerOutcome
        self.answerNote = answerNote
    }
}

/// Structured per-kind details mirrored for read-only MCP queries.
public struct MCPEntryDetailsPayload: Codable, Sendable, Equatable {
    public var prayerStatus: String?
    public var answeredAt: Date?
    public var scriptureReference: String?
    public var bookTitle: String?
    public var bookAuthor: String?
    public var mood: String?
    public var prayerTopics: [MCPPrayerTopicPayload]?
    public var prayerCategories: [String]?

    public init(
        prayerStatus: String? = nil,
        answeredAt: Date? = nil,
        scriptureReference: String? = nil,
        bookTitle: String? = nil,
        bookAuthor: String? = nil,
        mood: String? = nil,
        prayerTopics: [MCPPrayerTopicPayload]? = nil,
        prayerCategories: [String]? = nil
    ) {
        self.prayerStatus = prayerStatus
        self.answeredAt = answeredAt
        self.scriptureReference = scriptureReference
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.mood = mood
        self.prayerTopics = prayerTopics
        self.prayerCategories = prayerCategories
    }
}

/// A single journal entry mirrored (text + metadata only, never attachments) for MCP queries.
public struct MCPSyncEntry: Codable, Sendable, Equatable {
    public var entryId: UUID
    public var kindId: String
    public var kindName: String
    public var notebookName: String?
    public var title: String
    public var body: String
    public var occurredAt: Date
    public var originalTimeZone: String?
    public var tags: [String]
    public var isStarred: Bool
    public var isPinned: Bool
    public var details: MCPEntryDetailsPayload
    public var updatedAt: Date

    public init(
        entryId: UUID,
        kindId: String,
        kindName: String,
        notebookName: String? = nil,
        title: String,
        body: String,
        occurredAt: Date,
        originalTimeZone: String? = nil,
        tags: [String] = [],
        isStarred: Bool = false,
        isPinned: Bool = false,
        details: MCPEntryDetailsPayload = MCPEntryDetailsPayload(),
        updatedAt: Date
    ) {
        self.entryId = entryId
        self.kindId = kindId
        self.kindName = kindName
        self.notebookName = notebookName
        self.title = title
        self.body = body
        self.occurredAt = occurredAt
        self.originalTimeZone = originalTimeZone
        self.tags = tags
        self.isStarred = isStarred
        self.isPinned = isPinned
        self.details = details
        self.updatedAt = updatedAt
    }
}

/// `PUT /api/v1/mcp/sync` request body from the Pilgrim app.
public struct MCPSyncRequest: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var allowedKinds: [String]
    public var allowedNotebooks: [String]
    public var includeUnassignedNotebook: Bool
    public var kindCatalog: [MCPKindCatalogItem]
    public var mode: MCPSyncMode
    public var upserts: [MCPSyncEntry]
    public var deletedEntryIds: [UUID]

    public init(
        enabled: Bool,
        allowedKinds: [String] = [],
        allowedNotebooks: [String] = [],
        includeUnassignedNotebook: Bool = true,
        kindCatalog: [MCPKindCatalogItem] = [],
        mode: MCPSyncMode = .full,
        upserts: [MCPSyncEntry] = [],
        deletedEntryIds: [UUID] = []
    ) {
        self.enabled = enabled
        self.allowedKinds = allowedKinds
        self.allowedNotebooks = allowedNotebooks
        self.includeUnassignedNotebook = includeUnassignedNotebook
        self.kindCatalog = kindCatalog
        self.mode = mode
        self.upserts = upserts
        self.deletedEntryIds = deletedEntryIds
    }
}

/// `PUT /api/v1/mcp/sync` response body.
public struct MCPSyncResponse: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var syncedEntryCount: Int
    public var lastSyncedAt: Date?

    public init(enabled: Bool, syncedEntryCount: Int, lastSyncedAt: Date?) {
        self.enabled = enabled
        self.syncedEntryCount = syncedEntryCount
        self.lastSyncedAt = lastSyncedAt
    }
}

/// `GET /api/v1/mcp/status` response body.
public struct MCPStatusResponse: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var allowedKinds: [String]
    public var allowedNotebooks: [String]
    public var includeUnassignedNotebook: Bool
    public var syncedEntryCount: Int
    public var lastSyncedAt: Date?
    public var connectedClientsCount: Int
    public var mcpEndpointUrl: String

    public init(
        enabled: Bool,
        allowedKinds: [String],
        allowedNotebooks: [String],
        includeUnassignedNotebook: Bool,
        syncedEntryCount: Int,
        lastSyncedAt: Date?,
        connectedClientsCount: Int,
        mcpEndpointUrl: String
    ) {
        self.enabled = enabled
        self.allowedKinds = allowedKinds
        self.allowedNotebooks = allowedNotebooks
        self.includeUnassignedNotebook = includeUnassignedNotebook
        self.syncedEntryCount = syncedEntryCount
        self.lastSyncedAt = lastSyncedAt
        self.connectedClientsCount = connectedClientsCount
        self.mcpEndpointUrl = mcpEndpointUrl
    }
}

/// Summary of an active OAuth 2.1 AI client connection (e.g. Gemini).
public struct MCPConnectionSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var clientId: String
    public var clientName: String?
    public var scope: String
    public var createdAt: Date
    public var accessExpiresAt: Date
    public var refreshExpiresAt: Date

    public init(
        id: UUID,
        clientId: String,
        clientName: String?,
        scope: String,
        createdAt: Date,
        accessExpiresAt: Date,
        refreshExpiresAt: Date
    ) {
        self.id = id
        self.clientId = clientId
        self.clientName = clientName
        self.scope = scope
        self.createdAt = createdAt
        self.accessExpiresAt = accessExpiresAt
        self.refreshExpiresAt = refreshExpiresAt
    }
}

/// `GET /api/v1/mcp/connections` response body.
public struct MCPConnectionsResponse: Codable, Sendable, Equatable {
    public var connections: [MCPConnectionSummary]

    public init(connections: [MCPConnectionSummary]) {
        self.connections = connections
    }
}
