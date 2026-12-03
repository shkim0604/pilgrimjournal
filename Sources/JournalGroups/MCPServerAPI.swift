import Foundation
import PilgrimAPI

/// App-facing client for the Pilgrim server's opt-in remote MCP endpoints (`/api/v1/mcp/*`).
/// Open to all signed-in Pilgrim users without a subscription gate.
public protocol MCPServerAPI: Sendable {
    func mcpStatus() async throws -> MCPStatusResponse
    func mcpSync(_ request: MCPSyncRequest) async throws -> MCPSyncResponse
    func mcpDeleteData(revokeTokens: Bool) async throws
    func mcpConnections() async throws -> MCPConnectionsResponse
    func mcpRevokeConnection(id: UUID) async throws
}

extension URLSessionGroupAPI: MCPServerAPI {
    public func mcpStatus() async throws -> MCPStatusResponse {
        try await send(GroupEndpoint(.get, ["mcp", "status"]), as: MCPStatusResponse.self)
    }

    public func mcpSync(_ request: MCPSyncRequest) async throws -> MCPSyncResponse {
        try await send(
            try GroupEndpoint.json(.put, ["mcp", "sync"], request),
            as: MCPSyncResponse.self
        )
    }

    public func mcpDeleteData(revokeTokens: Bool) async throws {
        let query = revokeTokens ? [URLQueryItem(name: "revokeTokens", value: "true")] : []
        try await send(GroupEndpoint(.delete, ["mcp", "data"], query: query))
    }

    public func mcpConnections() async throws -> MCPConnectionsResponse {
        try await send(
            GroupEndpoint(.get, ["mcp", "connections"]),
            as: MCPConnectionsResponse.self
        )
    }

    public func mcpRevokeConnection(id: UUID) async throws {
        try await send(GroupEndpoint(.delete, ["mcp", "connections", id.uuidString]))
    }
}

/// In-memory `MCPServerAPI` for SwiftUI previews and unit tests.
public actor InMemoryMCPServerAPI: MCPServerAPI {
    public private(set) var enabled = false
    public private(set) var allowedKinds: [String] = []
    public private(set) var allowedNotebooks: [String] = []
    public private(set) var includeUnassignedNotebook = true
    public private(set) var entries: [UUID: MCPSyncEntry] = [:]
    public private(set) var lastSyncedAt: Date?
    public private(set) var connections: [MCPConnectionSummary]
    public private(set) var lastSyncRequests: [MCPSyncRequest] = []
    public var endpointURL: String

    public init(
        endpointURL: String = "https://pilgrim.delight-house.org/mcp",
        connections: [MCPConnectionSummary] = []
    ) {
        self.endpointURL = endpointURL
        self.connections = connections
    }

    public func mcpStatus() async throws -> MCPStatusResponse {
        MCPStatusResponse(
            enabled: enabled,
            allowedKinds: allowedKinds,
            allowedNotebooks: allowedNotebooks,
            includeUnassignedNotebook: includeUnassignedNotebook,
            syncedEntryCount: entries.count,
            lastSyncedAt: lastSyncedAt,
            connectedClientsCount: connections.count,
            mcpEndpointUrl: endpointURL
        )
    }

    public func mcpSync(_ request: MCPSyncRequest) async throws -> MCPSyncResponse {
        lastSyncRequests.append(request)
        enabled = request.enabled
        allowedKinds = request.allowedKinds
        allowedNotebooks = request.allowedNotebooks
        includeUnassignedNotebook = request.includeUnassignedNotebook

        if !request.enabled {
            entries.removeAll()
            lastSyncedAt = nil
            return MCPSyncResponse(enabled: false, syncedEntryCount: 0, lastSyncedAt: nil)
        }

        if request.mode == .full {
            let keep = Set(request.upserts.map(\.entryId))
            entries = entries.filter { keep.contains($0.key) }
        } else {
            for id in request.deletedEntryIds {
                entries.removeValue(forKey: id)
            }
        }
        for entry in request.upserts {
            entries[entry.entryId] = entry
        }
        let now = Date()
        lastSyncedAt = now
        return MCPSyncResponse(
            enabled: true,
            syncedEntryCount: entries.count,
            lastSyncedAt: now
        )
    }

    public func mcpDeleteData(revokeTokens: Bool) async throws {
        enabled = false
        entries.removeAll()
        lastSyncedAt = nil
        if revokeTokens {
            connections.removeAll()
        }
    }

    public func mcpConnections() async throws -> MCPConnectionsResponse {
        MCPConnectionsResponse(connections: connections)
    }

    public func mcpRevokeConnection(id: UUID) async throws {
        connections.removeAll { $0.id == id }
    }
}
