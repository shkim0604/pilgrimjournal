import Vapor

/// Remote MCP module (docs/mcp-server-design.md).
///
/// Registers:
/// - App-facing opt-in mirror sync & connection management under `/api/v1/mcp/*` (all users).
/// - OAuth 2.1 + Sign in with Apple Web flow under `/.well-known/*` and `/oauth/*`.
/// - Streamable HTTP MCP endpoint at `/mcp`.
enum MCPModule {
    static func register(_ app: Application) throws {
        MCPSyncRoutes.register(on: app.pilgrimRoutes.authenticated)
        MCPOAuthRoutes.register(on: app)
        MCPHTTPRoutes.register(on: app)
    }
}
