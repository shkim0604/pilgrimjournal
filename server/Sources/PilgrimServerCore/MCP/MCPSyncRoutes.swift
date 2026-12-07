import Fluent
import Foundation
import PilgrimAPI
import SQLKit
import Vapor

/// App-facing MCP sync & management routes under `/api/v1/mcp` (authenticated via Sign in with
/// Apple JWT, open to all Pilgrim users without a subscription gate).
enum MCPSyncRoutes {
    static let maxUpsertsPerBatch = 500
    static let maxDeletesPerBatch = 1000

    static func register(on authenticated: any RoutesBuilder) {
        let mcp = authenticated.grouped("mcp")
        mcp.get("status", use: status)
        mcp.on(.PUT, "sync", body: .collect(maxSize: "10mb"), use: sync)
        mcp.delete("data", use: deleteAllData)
        mcp.get("connections", use: listConnections)
        mcp.delete("connections", ":connectionID", use: revokeConnection)
        mcp.get("inbox", use: listInbox)
        mcp.post("inbox", "ack", use: ackInbox)
    }

    // MARK: - GET /api/v1/mcp/status

    @Sendable static func status(_ req: Request) async throws -> Response {
        let userID = try req.userID
        let sql = try PushOutbox.sqlDatabase(req.db)

        struct SettingsRow: Decodable {
            var enabled: Bool
            var allowWrite: Bool
            var allowedKinds: String
            var allowedNotebooks: String
            var includeUnassignedNotebook: Bool
            var lastSyncedAt: Date?
        }

        let settings = try await sql.raw(
            """
            SELECT enabled,
                   allow_write AS "allowWrite",
                   allowed_kinds::text AS "allowedKinds",
                   allowed_notebooks::text AS "allowedNotebooks",
                   include_unassigned_notebook AS "includeUnassignedNotebook",
                   last_synced_at AS "lastSyncedAt"
            FROM mcp_settings
            WHERE user_id = \(bind: userID)
            """
        ).first(decoding: SettingsRow.self)

        struct CountRow: Decodable { var count: Int }

        let entryCount =
            try await sql.raw(
                "SELECT COUNT(*)::int AS count FROM mcp_entries WHERE user_id = \(bind: userID)"
            ).first(decoding: CountRow.self)?.count ?? 0

        let connectedCount =
            try await sql.raw(
                """
                SELECT COUNT(*)::int AS count
                FROM mcp_oauth_tokens
                WHERE user_id = \(bind: userID)
                  AND revoked_at IS NULL
                  AND refresh_expires_at > now()
                """
            ).first(decoding: CountRow.self)?.count ?? 0

        let allowedKinds =
            settings.flatMap {
                try? PilgrimJSON.decode([String].self, from: Data($0.allowedKinds.utf8))
            }
            ?? []
        let allowedNotebooks =
            settings.flatMap {
                try? PilgrimJSON.decode([String].self, from: Data($0.allowedNotebooks.utf8))
            } ?? []

        let endpoint = req.pilgrimConfig.publicBaseURL.appendingPathComponent("mcp").absoluteString
        let body = MCPStatusResponse(
            enabled: settings?.enabled ?? false,
            allowWrite: settings?.allowWrite ?? true,
            allowedKinds: allowedKinds,
            allowedNotebooks: allowedNotebooks,
            includeUnassignedNotebook: settings?.includeUnassignedNotebook ?? true,
            syncedEntryCount: entryCount,
            lastSyncedAt: settings?.lastSyncedAt,
            connectedClientsCount: connectedCount,
            mcpEndpointUrl: endpoint
        )
        return try .pilgrimJSON(body)
    }

    // MARK: - PUT /api/v1/mcp/sync

    @Sendable static func sync(_ req: Request) async throws -> Response {
        let userID = try req.userID
        let body = try req.content.decode(MCPSyncRequest.self)
        guard body.upserts.count <= maxUpsertsPerBatch else {
            throw APIError.validationFailed(
                field: "upserts", "at most \(maxUpsertsPerBatch) entries per sync request")
        }
        guard body.deletedEntryIds.count <= maxDeletesPerBatch else {
            throw APIError.validationFailed(
                field: "deletedEntryIds",
                "at most \(maxDeletesPerBatch) deletions per sync request")
        }

        let now = Date()
        let allowedKindsJSON = try encodeJSONString(body.allowedKinds)
        let allowedNotebooksJSON = try encodeJSONString(body.allowedNotebooks)

        let syncedCount: Int = try await req.db.transaction { tx in
            let sql = try PushOutbox.sqlDatabase(tx)

            if !body.enabled {
                try await sql.raw("DELETE FROM mcp_entries WHERE user_id = \(bind: userID)").run()
                try await sql.raw("DELETE FROM mcp_kind_catalog WHERE user_id = \(bind: userID)")
                    .run()
                try await sql.raw("DELETE FROM mcp_pending_ops WHERE user_id = \(bind: userID)")
                    .run()
                try await sql.raw(
                    """
                    INSERT INTO mcp_settings (
                        user_id, enabled, allow_write, allowed_kinds, allowed_notebooks,
                        include_unassigned_notebook, last_synced_at, updated_at
                    ) VALUES (
                        \(bind: userID), false, \(bind: body.allowWrite), \(bind: allowedKindsJSON)::jsonb,
                        \(bind: allowedNotebooksJSON)::jsonb, \(bind: body.includeUnassignedNotebook),
                        NULL, \(bind: now)
                    )
                    ON CONFLICT (user_id) DO UPDATE SET
                        enabled = false,
                        allow_write = EXCLUDED.allow_write,
                        allowed_kinds = EXCLUDED.allowed_kinds,
                        allowed_notebooks = EXCLUDED.allowed_notebooks,
                        include_unassigned_notebook = EXCLUDED.include_unassigned_notebook,
                        last_synced_at = NULL,
                        updated_at = EXCLUDED.updated_at
                    """
                ).run()
                return 0
            }

            // Upsert settings.
            try await sql.raw(
                """
                INSERT INTO mcp_settings (
                    user_id, enabled, allow_write, allowed_kinds, allowed_notebooks,
                    include_unassigned_notebook, last_synced_at, updated_at
                ) VALUES (
                    \(bind: userID), true, \(bind: body.allowWrite), \(bind: allowedKindsJSON)::jsonb,
                    \(bind: allowedNotebooksJSON)::jsonb, \(bind: body.includeUnassignedNotebook),
                    \(bind: now), \(bind: now)
                )
                ON CONFLICT (user_id) DO UPDATE SET
                    enabled = true,
                    allow_write = EXCLUDED.allow_write,
                    allowed_kinds = EXCLUDED.allowed_kinds,
                    allowed_notebooks = EXCLUDED.allowed_notebooks,
                    include_unassigned_notebook = EXCLUDED.include_unassigned_notebook,
                    last_synced_at = EXCLUDED.last_synced_at,
                    updated_at = EXCLUDED.updated_at
                """
            ).run()

            // Replace kind catalog when supplied.
            if !body.kindCatalog.isEmpty {
                try await sql.raw("DELETE FROM mcp_kind_catalog WHERE user_id = \(bind: userID)")
                    .run()
                for item in body.kindCatalog {
                    try await sql.raw(
                        """
                        INSERT INTO mcp_kind_catalog (user_id, kind_id, name, updated_at)
                        VALUES (\(bind: userID), \(bind: item.kindId), \(bind: item.name), \(bind: now))
                        ON CONFLICT (user_id, kind_id) DO UPDATE SET
                            name = EXCLUDED.name,
                            updated_at = EXCLUDED.updated_at
                        """
                    ).run()
                }
            }

            if body.mode == .full {
                let keepIDs = body.upserts.map(\.entryId)
                if keepIDs.isEmpty {
                    try await sql.raw("DELETE FROM mcp_entries WHERE user_id = \(bind: userID)")
                        .run()
                } else {
                    try await sql.raw(
                        """
                        DELETE FROM mcp_entries
                        WHERE user_id = \(bind: userID)
                          AND NOT (entry_id = ANY(\(bind: keepIDs)::uuid[]))
                        """
                    ).run()
                }
            } else if !body.deletedEntryIds.isEmpty {
                try await sql.raw(
                    """
                    DELETE FROM mcp_entries
                    WHERE user_id = \(bind: userID)
                      AND entry_id = ANY(\(bind: body.deletedEntryIds)::uuid[])
                    """
                ).run()
            }

            for entry in body.upserts {
                let tagsJSON = try encodeJSONString(entry.tags)
                let detailsJSON = try encodeJSONString(entry.details)
                try await sql.raw(
                    """
                    INSERT INTO mcp_entries (
                        user_id, entry_id, kind_id, kind_name, notebook_name,
                        title, body, occurred_at, original_time_zone, tags,
                        is_starred, is_pinned, details, entry_updated_at, synced_at
                    ) VALUES (
                        \(bind: userID), \(bind: entry.entryId), \(bind: entry.kindId),
                        \(bind: entry.kindName), \(bind: entry.notebookName),
                        \(bind: entry.title), \(bind: entry.body), \(bind: entry.occurredAt),
                        \(bind: entry.originalTimeZone), \(bind: tagsJSON)::jsonb,
                        \(bind: entry.isStarred), \(bind: entry.isPinned),
                        \(bind: detailsJSON)::jsonb, \(bind: entry.updatedAt), \(bind: now)
                    )
                    ON CONFLICT (user_id, entry_id) DO UPDATE SET
                        kind_id = EXCLUDED.kind_id,
                        kind_name = EXCLUDED.kind_name,
                        notebook_name = EXCLUDED.notebook_name,
                        title = EXCLUDED.title,
                        body = EXCLUDED.body,
                        occurred_at = EXCLUDED.occurred_at,
                        original_time_zone = EXCLUDED.original_time_zone,
                        tags = EXCLUDED.tags,
                        is_starred = EXCLUDED.is_starred,
                        is_pinned = EXCLUDED.is_pinned,
                        details = EXCLUDED.details,
                        entry_updated_at = EXCLUDED.entry_updated_at,
                        synced_at = EXCLUDED.synced_at
                    """
                ).run()
            }

            struct CountRow: Decodable { var count: Int }
            return
                try await sql.raw(
                    "SELECT COUNT(*)::int AS count FROM mcp_entries WHERE user_id = \(bind: userID)"
                ).first(decoding: CountRow.self)?.count ?? 0
        }

        return try .pilgrimJSON(
            MCPSyncResponse(
                enabled: body.enabled,
                allowWrite: body.allowWrite,
                syncedEntryCount: syncedCount,
                lastSyncedAt: body.enabled ? now : nil
            )
        )
    }

    // MARK: - DELETE /api/v1/mcp/data

    @Sendable static func deleteAllData(_ req: Request) async throws -> HTTPStatus {
        let userID = try req.userID
        let revokeTokens = (try? req.query.get(Bool.self, at: "revokeTokens")) ?? false
        let now = Date()

        try await req.db.transaction { tx in
            let sql = try PushOutbox.sqlDatabase(tx)
            try await sql.raw("DELETE FROM mcp_entries WHERE user_id = \(bind: userID)").run()
            try await sql.raw("DELETE FROM mcp_kind_catalog WHERE user_id = \(bind: userID)").run()
            try await sql.raw("DELETE FROM mcp_pending_ops WHERE user_id = \(bind: userID)").run()
            try await sql.raw(
                """
                UPDATE mcp_settings
                SET enabled = false, last_synced_at = NULL, updated_at = \(bind: now)
                WHERE user_id = \(bind: userID)
                """
            ).run()
            if revokeTokens {
                try await sql.raw(
                    """
                    UPDATE mcp_oauth_tokens
                    SET revoked_at = \(bind: now)
                    WHERE user_id = \(bind: userID) AND revoked_at IS NULL
                    """
                ).run()
            }
        }
        return .noContent
    }

    // MARK: - GET /api/v1/mcp/connections & DELETE /api/v1/mcp/connections/:connectionID

    @Sendable static func listConnections(_ req: Request) async throws -> Response {
        let userID = try req.userID
        let sql = try PushOutbox.sqlDatabase(req.db)

        struct Row: Decodable {
            var id: UUID
            var clientId: String
            var clientName: String?
            var scope: String
            var createdAt: Date
            var accessExpiresAt: Date
            var refreshExpiresAt: Date
        }

        let rows = try await sql.raw(
            """
            SELECT t.id,
                   t.client_id AS "clientId",
                   c.client_name AS "clientName",
                   t.scope,
                   t.created_at AS "createdAt",
                   t.access_expires_at AS "accessExpiresAt",
                   t.refresh_expires_at AS "refreshExpiresAt"
            FROM mcp_oauth_tokens t
            JOIN mcp_oauth_clients c ON c.client_id = t.client_id
            WHERE t.user_id = \(bind: userID)
              AND t.revoked_at IS NULL
              AND t.refresh_expires_at > now()
            ORDER BY t.created_at DESC
            """
        ).all(decoding: Row.self)

        let items = rows.map {
            MCPConnectionSummary(
                id: $0.id,
                clientId: $0.clientId,
                clientName: $0.clientName,
                scope: $0.scope,
                createdAt: $0.createdAt,
                accessExpiresAt: $0.accessExpiresAt,
                refreshExpiresAt: $0.refreshExpiresAt
            )
        }
        return try .pilgrimJSON(MCPConnectionsResponse(connections: items))
    }

    @Sendable static func revokeConnection(_ req: Request) async throws -> HTTPStatus {
        let userID = try req.userID
        guard let rawID = req.parameters.get("connectionID"),
            let connectionID = UUID(uuidString: rawID)
        else {
            throw APIError.invalidRequest("invalid connectionID")
        }
        let sql = try PushOutbox.sqlDatabase(req.db)
        try await sql.raw(
            """
            UPDATE mcp_oauth_tokens
            SET revoked_at = now()
            WHERE id = \(bind: connectionID) AND user_id = \(bind: userID) AND revoked_at IS NULL
            """
        ).run()
        return .noContent
    }

    // MARK: - GET /api/v1/mcp/inbox & POST /api/v1/mcp/inbox/ack

    @Sendable static func listInbox(_ req: Request) async throws -> Response {
        let userID = try req.userID
        let sql = try PushOutbox.sqlDatabase(req.db)

        struct OpRow: Decodable {
            var id: UUID
            var opType: String
            var entryId: UUID
            var kindId: String?
            var notebookName: String?
            var title: String?
            var body: String
            var occurredAt: Date?
            var tags: String?
            var isStarred: Bool?
            var isPinned: Bool?
            var details: String?
            var createdAt: Date
        }

        let rows = try await sql.raw(
            """
            SELECT id,
                   op_type AS "opType",
                   entry_id AS "entryId",
                   kind_id AS "kindId",
                   notebook_name AS "notebookName",
                   title,
                   body,
                   occurred_at AS "occurredAt",
                   tags::text AS tags,
                   is_starred AS "isStarred",
                   is_pinned AS "isPinned",
                   details::text AS details,
                   created_at AS "createdAt"
            FROM mcp_pending_ops
            WHERE user_id = \(bind: userID) AND applied_at IS NULL
            ORDER BY created_at ASC
            LIMIT 200
            """
        ).all(decoding: OpRow.self)

        let ops: [MCPPendingOp] = rows.compactMap { row in
            guard let opType = MCPPendingOpType(rawValue: row.opType) else { return nil }
            let tags = row.tags.flatMap {
                try? PilgrimJSON.decode([String].self, from: Data($0.utf8))
            }
            let details = row.details.flatMap {
                try? PilgrimJSON.decode(MCPEntryDetailsPayload.self, from: Data($0.utf8))
            }
            return MCPPendingOp(
                id: row.id,
                opType: opType,
                entryId: row.entryId,
                kindId: row.kindId,
                notebookName: row.notebookName,
                title: row.title,
                body: row.body,
                occurredAt: row.occurredAt,
                tags: tags,
                isStarred: row.isStarred,
                isPinned: row.isPinned,
                details: details,
                createdAt: row.createdAt
            )
        }
        return try .pilgrimJSON(MCPInboxResponse(operations: ops))
    }

    @Sendable static func ackInbox(_ req: Request) async throws -> HTTPStatus {
        let userID = try req.userID
        let body = try req.content.decode(MCPInboxAckRequest.self)
        guard !body.operationIds.isEmpty else { return .noContent }
        let sql = try PushOutbox.sqlDatabase(req.db)
        try await sql.raw(
            """
            UPDATE mcp_pending_ops
            SET applied_at = now()
            WHERE user_id = \(bind: userID)
              AND applied_at IS NULL
              AND id = ANY(\(bind: body.operationIds)::uuid[])
            """
        ).run()
        return .noContent
    }

    private static func encodeJSONString<T: Encodable>(_ value: T) throws -> String {
        let data = try PilgrimJSON.encode(value)
        return String(decoding: data, as: UTF8.self)
    }
}
