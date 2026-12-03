import Fluent
import Foundation
import PilgrimAPI
import SQLKit
import Vapor

/// Streamable HTTP MCP endpoint (`/mcp`) authenticated by OAuth 2.1 Bearer tokens.
enum MCPHTTPRoutes {
    static let serverName = "pilgrim-journal"
    static let serverVersion = "1.0.0"
    static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    static func register(on app: Application) {
        let root = app.pilgrimRoutes.root
        root.on(.POST, "mcp", body: .collect(maxSize: "1mb"), use: handlePost)
        root.get("mcp") { _ -> HTTPStatus in .methodNotAllowed }
        root.delete("mcp") { _ -> HTTPStatus in .noContent }
    }

    @Sendable static func handlePost(_ req: Request) async throws -> Response {
        guard let userID = try await authenticateBearer(req) else {
            return unauthorizedChallenge(for: req)
        }

        let bodyData = Data(buffer: req.body.data ?? ByteBuffer())
        let rpc: MCPJSONValue
        do {
            rpc = try JSONDecoder().decode(MCPJSONValue.self, from: bodyData)
        } catch {
            return try rpcJSONResponse(
                errorEnvelope(id: .null, code: -32700, message: "Parse error"),
                status: .badRequest
            )
        }

        guard let obj = rpc.objectValue, let method = obj["method"]?.stringValue else {
            return try rpcJSONResponse(
                errorEnvelope(
                    id: rpc["id"] ?? .null, code: -32600, message: "Invalid JSON-RPC request"),
                status: .badRequest
            )
        }

        // Notifications (no `id`) get 202 Accepted with empty body per Streamable HTTP spec.
        guard let id = obj["id"] else {
            return Response(status: .accepted)
        }

        let params = obj["params"] ?? .object([:])
        let responsePayload: MCPJSONValue

        switch method {
        case "initialize":
            responsePayload = successEnvelope(id: id, result: handleInitialize(params: params))
        case "ping":
            responsePayload = successEnvelope(id: id, result: .object([:]))
        case "tools/list":
            responsePayload = successEnvelope(id: id, result: handleToolsList())
        case "tools/call":
            let result = try await handleToolsCall(userID: userID, params: params, on: req.db)
            responsePayload = successEnvelope(id: id, result: result)
        default:
            responsePayload = errorEnvelope(
                id: id, code: -32601, message: "Method not found: \(method)")
        }

        return try rpcJSONResponse(responsePayload, status: .ok)
    }

    // MARK: - Auth

    private static func authenticateBearer(_ req: Request) async throws -> UUID? {
        guard let bearer = req.headers.bearerAuthorization?.token, !bearer.isEmpty else {
            return nil
        }
        let hash = MCPOAuthRoutes.sha256Data(bearer)
        let sql = try PushOutbox.sqlDatabase(req.db)
        struct TokenRow: Decodable { var userId: UUID }
        let row = try await sql.raw(
            """
            SELECT user_id AS "userId"
            FROM mcp_oauth_tokens
            WHERE access_token_hash = decode(\(bind: hash.base64EncodedString()), 'base64')
              AND revoked_at IS NULL
              AND access_expires_at > now()
            """
        ).first(decoding: TokenRow.self)
        return row?.userId
    }

    private static func unauthorizedChallenge(for req: Request) -> Response {
        let base = req.pilgrimConfig.publicBaseURL.absoluteString
        let metadataURL = "\(base)/.well-known/oauth-protected-resource"
        var headers = HTTPHeaders()
        headers.replaceOrAdd(
            name: .wwwAuthenticate,
            value: #"Bearer resource_metadata="\#(metadataURL)""#
        )
        headers.contentType = .json
        let body = #"{"error":"unauthorized","error_description":"Valid Bearer token required"}"#
        return Response(status: .unauthorized, headers: headers, body: .init(string: body))
    }

    // MARK: - MCP Handlers

    private static func handleInitialize(params: MCPJSONValue) -> MCPJSONValue {
        let requested = params["protocolVersion"]?.stringValue
        let negotiated =
            if let requested, supportedProtocolVersions.contains(requested) {
                requested
            } else {
                "2024-11-05"
            }

        let instructions =
            "Pilgrim Journal(필그림 저널)의 개인 기록 중 사용자가 AI 연동을 허용한 글을 읽기 전용으로 조회하는 MCP 서버입니다. "
            + "먼저 list_catalog로 사용 가능한 유형과 노트북 목록을 확인한 뒤, list_entries나 search_entries로 글을 찾고 "
            + "get_entries로 전체 본문을 읽어 정리·요약하세요."

        return .object([
            "protocolVersion": .string(negotiated),
            "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
            "serverInfo": .object([
                "name": .string(serverName),
                "version": .string(serverVersion),
            ]),
            "instructions": .string(instructions),
        ])
    }

    private static func handleToolsCall(
        userID: UUID,
        params: MCPJSONValue,
        on db: any Database
    ) async throws -> MCPJSONValue {
        guard let toolName = params["name"]?.stringValue else {
            return toolError("tools/call 요청에 'name'이 없습니다.")
        }
        let args = params["arguments"] ?? .object([:])

        let sql = try PushOutbox.sqlDatabase(db)

        struct UserRow: Decodable { var timeZone: String }
        let userTimeZoneName =
            try await sql.raw(
                #"SELECT time_zone AS "timeZone" FROM users WHERE id = \#(bind: userID)"#
            ).first(decoding: UserRow.self)?.timeZone ?? "Asia/Seoul"
        let timeZone = TimeZone(identifier: userTimeZoneName) ?? TimeZone(identifier: "Asia/Seoul")!

        struct EntryRow: Decodable {
            var entryId: UUID
            var kindId: String
            var kindName: String
            var notebookName: String?
            var title: String
            var body: String
            var occurredAt: Date
            var originalTimeZone: String?
            var tags: String
            var isStarred: Bool
            var isPinned: Bool
            var details: String
            var entryUpdatedAt: Date
        }

        let rows = try await sql.raw(
            """
            SELECT entry_id AS "entryId",
                   kind_id AS "kindId",
                   kind_name AS "kindName",
                   notebook_name AS "notebookName",
                   title,
                   body,
                   occurred_at AS "occurredAt",
                   original_time_zone AS "originalTimeZone",
                   tags::text AS tags,
                   is_starred AS "isStarred",
                   is_pinned AS "isPinned",
                   details::text AS details,
                   entry_updated_at AS "entryUpdatedAt"
            FROM mcp_entries
            WHERE user_id = \(bind: userID)
            ORDER BY occurred_at DESC, entry_id ASC
            """
        ).all(decoding: EntryRow.self)

        let entries: [MirroredMCPEntry] = rows.map { row in
            let tags =
                (try? PilgrimJSON.decode([String].self, from: Data(row.tags.utf8))) ?? []
            let details =
                (try? PilgrimJSON.decode(
                    MCPEntryDetailsPayload.self, from: Data(row.details.utf8)))
                ?? MCPEntryDetailsPayload()
            return MirroredMCPEntry(
                entryID: row.entryId,
                kindID: row.kindId,
                kindName: row.kindName,
                notebookName: row.notebookName,
                title: row.title,
                body: row.body,
                occurredAt: row.occurredAt,
                originalTimeZone: row.originalTimeZone,
                tags: tags,
                isStarred: row.isStarred,
                isPinned: row.isPinned,
                details: details,
                entryUpdatedAt: row.entryUpdatedAt
            )
        }

        let engine = RemoteMCPQueryEngine(entries: entries, timeZone: timeZone)
        do {
            let payload = try engine.callTool(name: toolName, arguments: args)
            let text = try payload.encodedString(prettyPrinted: true)
            return .object([
                "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
                "isError": .bool(false),
            ])
        } catch {
            return toolError(error.localizedDescription)
        }
    }

    private static func handleToolsList() -> MCPJSONValue {
        let readOnlyAnnotations: MCPJSONValue = .object([
            "readOnlyHint": .bool(true),
            "destructiveHint": .bool(false),
            "idempotentHint": .bool(true),
            "openWorldHint": .bool(false),
        ])

        let tools: [MCPJSONValue] = [
            .object([
                "name": .string("list_catalog"),
                "description": .string(
                    "AI 연동이 허용된 필그림 저널의 유형, 노트북, 주요 태그 목록과 각 글 수·기간을 조회합니다."),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object(["type": .string("object"), "properties": .object([:])]),
            ]),
            .object([
                "name": .string("list_entries"),
                "description": .string(
                    "유형(kind), 노트북(notebook), 태그, 기간, 즐겨찾기/고정 조건으로 글 목록을 조회합니다."),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": filterProperties(includeListOptions: true),
                ]),
            ]),
            .object([
                "name": .string("search_entries"),
                "description": .string(
                    "제목, 본문, 태그, 노트북, 성경구절, 책 제목/저자, 기도제목 대상 키워드 AND 검색을 수행합니다."),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "required": .array([.string("query")]),
                    "properties": merging(
                        [
                            "query": .object([
                                "type": .string("string"),
                                "description": .string("검색어 (공백 구분 다중 단어 AND 검색)"),
                            ])
                        ],
                        filterProperties(includeListOptions: false)
                    ),
                ]),
            ]),
            .object([
                "name": .string("get_entries"),
                "description": .string(
                    "하나 또는 여러 개의 글 UUID로 전체 마크다운 본문, 태그, 노트북, 기도제목 체크리스트를 조회합니다."),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "required": .array([.string("ids")]),
                    "properties": .object([
                        "ids": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("조회할 글 UUID 목록 (1~50개)"),
                        ])
                    ]),
                ]),
            ]),
            .object([
                "name": .string("list_prayer_topics"),
                "description": .string(
                    "기도노트의 개별 기도제목들을 상태(ongoing/answered), 카테고리, 노트북, 기간, 키워드별로 조회합니다."),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "status": .object([
                            "type": .string("string"),
                            "enum": .array([
                                .string("all"), .string("ongoing"), .string("answered"),
                            ]),
                        ]),
                        "category": .object(["type": .string("string")]),
                        "notebook": .object(["type": .string("string")]),
                        "notebooks": .object([
                            "type": .string("array"), "items": .object(["type": .string("string")]),
                        ]),
                        "from_date": .object(["type": .string("string")]),
                        "to_date": .object(["type": .string("string")]),
                        "query": .object(["type": .string("string")]),
                        "limit": .object(["type": .string("integer")]),
                    ]),
                ]),
            ]),
            .object([
                "name": .string("get_journal_stats"),
                "description": .string(
                    "기간별(월별/연별), 유형별, 노트북별 작성 개수, 글자 수, 주요 태그, 기도제목 응답 현황을 요약합니다."),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "kind": .object(["type": .string("string")]),
                        "kinds": .object([
                            "type": .string("array"), "items": .object(["type": .string("string")]),
                        ]),
                        "notebook": .object(["type": .string("string")]),
                        "notebooks": .object([
                            "type": .string("array"), "items": .object(["type": .string("string")]),
                        ]),
                        "from_date": .object(["type": .string("string")]),
                        "to_date": .object(["type": .string("string")]),
                        "group_by": .object([
                            "type": .string("string"),
                            "enum": .array([.string("month"), .string("year")]),
                        ]),
                    ]),
                ]),
            ]),
        ]
        return .object(["tools": .array(tools)])
    }

    private static func filterProperties(includeListOptions: Bool) -> MCPJSONValue {
        var props: [String: MCPJSONValue] = [
            "kind": .object(["type": .string("string")]),
            "kinds": .object([
                "type": .string("array"), "items": .object(["type": .string("string")]),
            ]),
            "notebook": .object(["type": .string("string")]),
            "notebooks": .object([
                "type": .string("array"), "items": .object(["type": .string("string")]),
            ]),
            "tags": .object([
                "type": .string("array"), "items": .object(["type": .string("string")]),
            ]),
            "from_date": .object(["type": .string("string")]),
            "to_date": .object(["type": .string("string")]),
            "include_body": .object(["type": .string("boolean")]),
            "limit": .object(["type": .string("integer")]),
            "offset": .object(["type": .string("integer")]),
        ]
        if includeListOptions {
            props["starred_only"] = .object(["type": .string("boolean")])
            props["pinned_only"] = .object(["type": .string("boolean")])
            props["sort"] = .object([
                "type": .string("string"),
                "enum": .array([.string("newest"), .string("oldest")]),
            ])
        }
        return .object(props)
    }

    private static func merging(
        _ extra: [String: MCPJSONValue], _ base: MCPJSONValue
    ) -> MCPJSONValue {
        var dict = base.objectValue ?? [:]
        for (k, v) in extra { dict[k] = v }
        return .object(dict)
    }

    private static func successEnvelope(id: MCPJSONValue, result: MCPJSONValue) -> MCPJSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    private static func errorEnvelope(
        id: MCPJSONValue, code: Int, message: String
    ) -> MCPJSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object(["code": .int(code), "message": .string(message)]),
        ])
    }

    private static func toolError(_ message: String) -> MCPJSONValue {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(message)])]),
            "isError": .bool(true),
        ])
    }

    private static func rpcJSONResponse(
        _ value: MCPJSONValue, status: HTTPResponseStatus
    ) throws -> Response {
        let data = try value.encodedData(prettyPrinted: false)
        var headers = HTTPHeaders()
        headers.contentType = .json
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return Response(status: status, headers: headers, body: .init(data: data))
    }
}
