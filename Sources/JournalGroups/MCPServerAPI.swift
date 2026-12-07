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
    func mcpInbox() async throws -> MCPInboxResponse
    func mcpAckInbox(_ request: MCPInboxAckRequest) async throws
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

    public func mcpInbox() async throws -> MCPInboxResponse {
        try await send(GroupEndpoint(.get, ["mcp", "inbox"]), as: MCPInboxResponse.self)
    }

    public func mcpAckInbox(_ request: MCPInboxAckRequest) async throws {
        try await send(try GroupEndpoint.json(.post, ["mcp", "inbox", "ack"], request))
    }
}

/// In-memory `MCPServerAPI` for SwiftUI previews and unit tests.
public actor InMemoryMCPServerAPI: MCPServerAPI {
    public private(set) var enabled = false
    public private(set) var allowWrite = true
    public private(set) var allowedKinds: [String] = []
    public private(set) var allowedNotebooks: [String] = []
    public private(set) var includeUnassignedNotebook = true
    public private(set) var entries: [UUID: MCPSyncEntry] = [:]
    public private(set) var pendingOps: [MCPPendingOp] = []
    public private(set) var ackedOpIDs: Set<UUID> = []
    public private(set) var lastSyncedAt: Date?
    public private(set) var connections: [MCPConnectionSummary]
    public private(set) var lastSyncRequests: [MCPSyncRequest] = []
    public var endpointURL: String

    public init(
        endpointURL: String = "https://pilgrim.delight-house.org/mcp",
        connections: [MCPConnectionSummary] = [],
        pendingOps: [MCPPendingOp] = []
    ) {
        self.endpointURL = endpointURL
        self.connections = connections
        self.pendingOps = pendingOps
    }

    public func enqueuePendingOp(_ op: MCPPendingOp) {
        pendingOps.append(op)
    }

    public func mcpStatus() async throws -> MCPStatusResponse {
        MCPStatusResponse(
            enabled: enabled,
            allowWrite: allowWrite,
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
        allowWrite = request.allowWrite
        allowedKinds = request.allowedKinds
        allowedNotebooks = request.allowedNotebooks
        includeUnassignedNotebook = request.includeUnassignedNotebook

        if !request.enabled {
            entries.removeAll()
            pendingOps.removeAll()
            lastSyncedAt = nil
            return MCPSyncResponse(
                enabled: false, allowWrite: allowWrite, syncedEntryCount: 0, lastSyncedAt: nil)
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
            allowWrite: allowWrite,
            syncedEntryCount: entries.count,
            lastSyncedAt: now
        )
    }

    public func mcpDeleteData(revokeTokens: Bool) async throws {
        enabled = false
        entries.removeAll()
        pendingOps.removeAll()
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

    public func mcpInbox() async throws -> MCPInboxResponse {
        MCPInboxResponse(operations: pendingOps.filter { !ackedOpIDs.contains($0.id) })
    }

    public func mcpAckInbox(_ request: MCPInboxAckRequest) async throws {
        ackedOpIDs.formUnion(request.operationIds)
    }
}
