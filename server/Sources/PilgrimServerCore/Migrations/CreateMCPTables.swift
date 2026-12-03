import Fluent

/// docs/mcp-server-design.md "Postgres 스키마":
/// mcp_settings, mcp_kind_catalog, mcp_entries, mcp_oauth_clients, mcp_oauth_auth_requests,
/// mcp_oauth_codes, mcp_oauth_tokens.
struct CreateMCPTables: AsyncMigration {
    var name: String { "0008_CreateMCPTables" }

    func prepare(on database: any Database) async throws {
        try await SchemaSQL.run(
            [
                """
                CREATE TABLE mcp_settings (
                    user_id uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
                    enabled boolean NOT NULL DEFAULT false,
                    allowed_kinds jsonb NOT NULL DEFAULT '[]'::jsonb,
                    allowed_notebooks jsonb NOT NULL DEFAULT '[]'::jsonb,
                    include_unassigned_notebook boolean NOT NULL DEFAULT true,
                    last_synced_at timestamptz NULL,
                    updated_at timestamptz NOT NULL DEFAULT now()
                )
                """,
                """
                CREATE TABLE mcp_kind_catalog (
                    user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    kind_id text NOT NULL,
                    name text NOT NULL,
                    updated_at timestamptz NOT NULL DEFAULT now(),
                    PRIMARY KEY (user_id, kind_id)
                )
                """,
                """
                CREATE TABLE mcp_entries (
                    user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    entry_id uuid NOT NULL,
                    kind_id text NOT NULL,
                    kind_name text NOT NULL,
                    notebook_name text NULL,
                    title text NOT NULL,
                    body text NOT NULL,
                    occurred_at timestamptz NOT NULL,
                    original_time_zone text NULL,
                    tags jsonb NOT NULL DEFAULT '[]'::jsonb,
                    is_starred boolean NOT NULL DEFAULT false,
                    is_pinned boolean NOT NULL DEFAULT false,
                    details jsonb NOT NULL DEFAULT '{}'::jsonb,
                    entry_updated_at timestamptz NOT NULL,
                    synced_at timestamptz NOT NULL DEFAULT now(),
                    PRIMARY KEY (user_id, entry_id)
                )
                """,
                """
                CREATE INDEX mcp_entries_user_occurred_idx
                    ON mcp_entries (user_id, occurred_at DESC, entry_id)
                """,
                "CREATE INDEX mcp_entries_user_kind_idx ON mcp_entries (user_id, kind_id)",
                "CREATE INDEX mcp_entries_user_notebook_idx ON mcp_entries (user_id, notebook_name)",
                """
                CREATE TABLE mcp_oauth_clients (
                    client_id text PRIMARY KEY,
                    client_name text NULL,
                    redirect_uris jsonb NOT NULL DEFAULT '[]'::jsonb,
                    created_at timestamptz NOT NULL DEFAULT now()
                )
                """,
                """
                CREATE TABLE mcp_oauth_auth_requests (
                    state text PRIMARY KEY,
                    client_id text NOT NULL REFERENCES mcp_oauth_clients(client_id) ON DELETE CASCADE,
                    redirect_uri text NOT NULL,
                    code_challenge text NOT NULL,
                    code_challenge_method text NOT NULL,
                    client_state text NULL,
                    scope text NOT NULL,
                    apple_nonce text NOT NULL,
                    expires_at timestamptz NOT NULL
                )
                """,
                "CREATE INDEX mcp_oauth_auth_requests_expires_idx ON mcp_oauth_auth_requests (expires_at)",
                """
                CREATE TABLE mcp_oauth_codes (
                    code_hash bytea PRIMARY KEY,
                    user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    client_id text NOT NULL REFERENCES mcp_oauth_clients(client_id) ON DELETE CASCADE,
                    redirect_uri text NOT NULL,
                    code_challenge text NOT NULL,
                    scope text NOT NULL,
                    expires_at timestamptz NOT NULL,
                    used_at timestamptz NULL
                )
                """,
                "CREATE INDEX mcp_oauth_codes_expires_idx ON mcp_oauth_codes (expires_at)",
                """
                CREATE TABLE mcp_oauth_tokens (
                    id uuid PRIMARY KEY,
                    user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    client_id text NOT NULL REFERENCES mcp_oauth_clients(client_id) ON DELETE CASCADE,
                    access_token_hash bytea NOT NULL UNIQUE,
                    refresh_token_hash bytea NOT NULL UNIQUE,
                    scope text NOT NULL,
                    access_expires_at timestamptz NOT NULL,
                    refresh_expires_at timestamptz NOT NULL,
                    revoked_at timestamptz NULL,
                    created_at timestamptz NOT NULL DEFAULT now()
                )
                """,
                "CREATE INDEX mcp_oauth_tokens_user_idx ON mcp_oauth_tokens (user_id)",
            ], on: database)
    }

    func revert(on database: any Database) async throws {
        try await SchemaSQL.run(
            [
                "DROP TABLE IF EXISTS mcp_oauth_tokens",
                "DROP TABLE IF EXISTS mcp_oauth_codes",
                "DROP TABLE IF EXISTS mcp_oauth_auth_requests",
                "DROP TABLE IF EXISTS mcp_oauth_clients",
                "DROP TABLE IF EXISTS mcp_entries",
                "DROP TABLE IF EXISTS mcp_kind_catalog",
                "DROP TABLE IF EXISTS mcp_settings",
            ], on: database)
    }
}
