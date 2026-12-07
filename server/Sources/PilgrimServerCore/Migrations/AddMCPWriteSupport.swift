import Fluent

/// Adds `allow_write` to `mcp_settings` and creates `mcp_pending_ops` (server-side inbox queue
/// for entries created or appended by AI MCP clients, pulled into iCloud by the Pilgrim app).
struct AddMCPWriteSupport: AsyncMigration {
    var name: String { "0009_AddMCPWriteSupport" }

    func prepare(on database: any Database) async throws {
        try await SchemaSQL.run(
            [
                """
                ALTER TABLE mcp_settings
                    ADD COLUMN IF NOT EXISTS allow_write boolean NOT NULL DEFAULT true
                """,
                """
                CREATE TABLE mcp_pending_ops (
                    id uuid PRIMARY KEY,
                    user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    op_type text NOT NULL CHECK (op_type IN ('create', 'append')),
                    entry_id uuid NOT NULL,
                    kind_id text NULL,
                    notebook_name text NULL,
                    title text NULL,
                    body text NOT NULL,
                    occurred_at timestamptz NULL,
                    tags jsonb NULL,
                    is_starred boolean NULL,
                    is_pinned boolean NULL,
                    details jsonb NULL,
                    created_at timestamptz NOT NULL DEFAULT now(),
                    applied_at timestamptz NULL
                )
                """,
                """
                CREATE INDEX mcp_pending_ops_user_pending_idx
                    ON mcp_pending_ops (user_id, created_at ASC)
                    WHERE applied_at IS NULL
                """,
            ], on: database)
    }

    func revert(on database: any Database) async throws {
        try await SchemaSQL.run(
            [
                "DROP TABLE IF EXISTS mcp_pending_ops",
                "ALTER TABLE mcp_settings DROP COLUMN IF EXISTS allow_write",
            ], on: database)
    }
}
