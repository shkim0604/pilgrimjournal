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
            "Pilgrim Journal(필그림 저널)의 개인 기록 중 사용자가 AI 연동을 허용한 글을 조회·검색·요약하고, "
            + "글 작성이 허용된 경우 새 글을 만들거나(create_entry) 기존 글 끝에 내용을 추가(append_to_entry)할 수 있는 MCP 서버입니다. "
            + "먼저 list_catalog로 사용 가능한 유형과 노트북 목록을 확인하세요."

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

        if toolName == "create_entry" {
            return await handleCreateEntry(userID: userID, args: args, on: db)
        }
        if toolName == "append_to_entry" {
            return await handleAppendToEntry(userID: userID, args: args, on: db)
        }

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

        let writeAnnotations: MCPJSONValue = .object([
            "readOnlyHint": .bool(false),
            "destructiveHint": .bool(false),
            "idempotentHint": .bool(false),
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
            .object([
                "name": .string("create_entry"),
                "description": .string(
                    "필그림 저널에 새 글을 생성합니다. 생성된 글은 즉시 조회 가능하며, 사용자가 Pilgrim 앱을 열면 기기와 iCloud 기록장에 자동 저장됩니다."
                ),
                "annotations": writeAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "required": .array([.string("body")]),
                    "properties": .object([
                        "kind": .object([
                            "type": .string("string"),
                            "description": .string(
                                "유형 이름 또는 ID (예: 메모, 기도노트, 성경공부, 독서노트, 일기, memo, prayer, bibleStudy, reading, diary 또는 커스텀 유형 이름. 기본값: 메모)"
                            ),
                        ]),
                        "title": .object([
                            "type": .string("string"),
                            "description": .string("글 제목"),
                        ]),
                        "body": .object([
                            "type": .string("string"),
                            "description": .string("글 본문 (Markdown 지원)"),
                        ]),
                        "notebook": .object([
                            "type": .string("string"),
                            "description": .string("저장할 노트북 이름 (선택)"),
                        ]),
                        "tags": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("태그 목록 (선택)"),
                        ]),
                        "occurred_at": .object([
                            "type": .string("string"),
                            "description": .string("작성 일시 (ISO-8601 또는 YYYY-MM-DD, 생략 시 현재 시각)"),
                        ]),
                        "is_starred": .object(["type": .string("boolean")]),
                        "is_pinned": .object(["type": .string("boolean")]),
                        "scripture_reference": .object([
                            "type": .string("string"),
                            "description": .string("성경공부 유형일 때 성경 구절 (선택)"),
                        ]),
                        "book_title": .object([
                            "type": .string("string"),
                            "description": .string("독서노트 유형일 때 책 제목 (선택)"),
                        ]),
                        "book_author": .object([
                            "type": .string("string"),
                            "description": .string("독서노트 유형일 때 저자 (선택)"),
                        ]),
                        "mood": .object([
                            "type": .string("string"),
                            "description": .string("일기 유형일 때 기분 (선택)"),
                        ]),
                        "prayer_topics": .object([
                            "type": .string("array"),
                            "items": .object([
                                "type": .string("object"),
                                "required": .array([.string("text")]),
                                "properties": .object([
                                    "text": .object(["type": .string("string")]),
                                    "category": .object(["type": .string("string")]),
                                    "memo": .object(["type": .string("string")]),
                                ]),
                            ]),
                            "description": .string("기도노트 유형일 때 추가할 기도제목 체크리스트 항목 (선택)"),
                        ]),
                    ]),
                ]),
            ]),
            .object([
                "name": .string("append_to_entry"),
                "description": .string(
                    "기존 필그림 글(예: ToDO 노트나 진행 중인 기록)의 본문 끝에 새 텍스트를 덧붙입니다. 기존 내용은 삭제하거나 덮어쓰지 않습니다."
                ),
                "annotations": writeAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "required": .array([.string("entry_id"), .string("text")]),
                    "properties": .object([
                        "entry_id": .object([
                            "type": .string("string"),
                            "description": .string("내용을 추가할 기존 글의 UUID"),
                        ]),
                        "text": .object([
                            "type": .string("string"),
                            "description": .string("기존 본문 끝에 덧붙일 Markdown 텍스트"),
                        ]),
                        "separator": .object([
                            "type": .string("string"),
                            "description": .string("기존 본문과 새 내용 사이의 구분 문자열 (기본값: '\\n\\n')"),
                        ]),
                    ]),
                ]),
            ]),
        ]
        return .object(["tools": .array(tools)])
    }

    // MARK: - Write Tools (create_entry / append_to_entry)

    private static let builtInKinds: [(id: String, name: String)] = [
        ("prayer", "기도노트"),
        ("bibleStudy", "성경공부"),
        ("reading", "독서노트"),
        ("diary", "일기"),
        ("memo", "메모"),
    ]

    private static func verifyWriteEnabled(
        userID: UUID, on db: any Database
    ) async throws -> TimeZone {
        let sql = try PushOutbox.sqlDatabase(db)
        struct Row: Decodable {
            var enabled: Bool
            var allowWrite: Bool
        }
        let settings = try await sql.raw(
            """
            SELECT enabled, allow_write AS "allowWrite"
            FROM mcp_settings
            WHERE user_id = \(bind: userID)
            """
        ).first(decoding: Row.self)

        guard let settings, settings.enabled else {
            throw MCPQueryError.invalidParameter(
                "Pilgrim 앱 설정 → AI 연동(Gemini MCP)에서 연동을 먼저 켜 주세요.")
        }
        guard settings.allowWrite else {
            throw MCPQueryError.invalidParameter(
                "Pilgrim 앱 설정 → AI 연동에서 'AI 글 작성 허용'이 꺼져 있습니다.")
        }

        struct UserRow: Decodable { var timeZone: String }
        let tzName =
            try await sql.raw(
                #"SELECT time_zone AS "timeZone" FROM users WHERE id = \#(bind: userID)"#
            ).first(decoding: UserRow.self)?.timeZone ?? "Asia/Seoul"
        return TimeZone(identifier: tzName) ?? TimeZone(identifier: "Asia/Seoul")!
    }

    private static func resolveWritableKind(
        raw: String?, userID: UUID, on db: any Database
    ) async throws -> (id: String, name: String) {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return ("memo", "메모")
        }
        let norm = RemoteMCPQueryEngine.normalize(trimmed)

        let sql = try PushOutbox.sqlDatabase(db)
        struct CatalogRow: Decodable {
            var kindId: String
            var name: String
        }
        let catalog = try await sql.raw(
            """
            SELECT kind_id AS "kindId", name
            FROM mcp_kind_catalog
            WHERE user_id = \(bind: userID)
            """
        ).all(decoding: CatalogRow.self)

        for item in catalog {
            if RemoteMCPQueryEngine.normalize(item.kindId) == norm
                || RemoteMCPQueryEngine.normalize(item.name) == norm
            {
                return (item.kindId, item.name)
            }
        }
        for builtIn in builtInKinds {
            if RemoteMCPQueryEngine.normalize(builtIn.id) == norm
                || RemoteMCPQueryEngine.normalize(builtIn.name) == norm
            {
                return builtIn
            }
        }
        return ("memo", "메모")
    }

    private static func handleCreateEntry(
        userID: UUID, args: MCPJSONValue, on db: any Database
    ) async -> MCPJSONValue {
        do {
            let timeZone = try await verifyWriteEnabled(userID: userID, on: db)
            let title = (args["title"]?.stringValue ?? "").trimmingCharacters(
                in: .whitespacesAndNewlines)
            let body = (args["body"]?.stringValue ?? "").trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard body.count <= 100_000 else {
                throw MCPQueryError.invalidParameter("본문은 최대 100,000자까지 작성할 수 있습니다.")
            }

            let rawTopics = args["prayer_topics"]?.arrayValue ?? []
            let prayerTopics: [MCPPrayerTopicPayload]? =
                rawTopics.isEmpty
                ? nil
                : rawTopics.compactMap { item -> MCPPrayerTopicPayload? in
                    guard
                        let text = item["text"]?.stringValue?.trimmingCharacters(
                            in: .whitespacesAndNewlines), !text.isEmpty
                    else { return nil }
                    return MCPPrayerTopicPayload(
                        id: UUID(),
                        text: text,
                        status: "ongoing",
                        memo: item["memo"]?.stringValue,
                        createdAt: Date(),
                        category: item["category"]?.stringValue
                    )
                }

            guard !title.isEmpty || !body.isEmpty || (prayerTopics?.isEmpty == false) else {
                throw MCPQueryError.missingParameter("title, body 또는 prayer_topics 중 하나는 필요합니다.")
            }

            let kind = try await resolveWritableKind(
                raw: args["kind"]?.stringValue, userID: userID, on: db)
            let notebook = args["notebook"]?.stringValue?.trimmingCharacters(
                in: .whitespacesAndNewlines)
            let notebookName = (notebook?.isEmpty == false) ? notebook : nil
            let tags = Array(
                Set(
                    (args["tags"]?.stringArrayValue ?? [])
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                )
            ).sorted()
            let now = Date()
            let occurredAt: Date
            if let rawDate = args["occurred_at"]?.stringValue, !rawDate.isEmpty {
                occurredAt = try RemoteMCPQueryEngine.parseDate(
                    rawDate, field: "occurred_at", isEndOfDay: false, timeZone: timeZone)
            } else {
                occurredAt = now
            }
            let isStarred = args["is_starred"]?.boolValue ?? false
            let isPinned = args["is_pinned"]?.boolValue ?? false

            let details = MCPEntryDetailsPayload(
                prayerStatus: kind.id == "prayer" ? "ongoing" : nil,
                scriptureReference: args["scripture_reference"]?.stringValue,
                bookTitle: args["book_title"]?.stringValue,
                bookAuthor: args["book_author"]?.stringValue,
                mood: args["mood"]?.stringValue,
                prayerTopics: prayerTopics
            )

            let entryID = UUID()
            let opID = UUID()
            let tagsJSON = String(decoding: try PilgrimJSON.encode(tags), as: UTF8.self)
            let detailsJSON = String(decoding: try PilgrimJSON.encode(details), as: UTF8.self)

            try await db.transaction { tx in
                let sql = try PushOutbox.sqlDatabase(tx)
                try await sql.raw(
                    """
                    INSERT INTO mcp_pending_ops (
                        id, user_id, op_type, entry_id, kind_id, notebook_name,
                        title, body, occurred_at, tags, is_starred, is_pinned, details, created_at
                    ) VALUES (
                        \(bind: opID), \(bind: userID), 'create', \(bind: entryID),
                        \(bind: kind.id), \(bind: notebookName), \(bind: title), \(bind: body),
                        \(bind: occurredAt), \(bind: tagsJSON)::jsonb,
                        \(bind: isStarred), \(bind: isPinned), \(bind: detailsJSON)::jsonb,
                        \(bind: now)
                    )
                    """
                ).run()

                try await sql.raw(
                    """
                    INSERT INTO mcp_entries (
                        user_id, entry_id, kind_id, kind_name, notebook_name,
                        title, body, occurred_at, original_time_zone, tags,
                        is_starred, is_pinned, details, entry_updated_at, synced_at
                    ) VALUES (
                        \(bind: userID), \(bind: entryID), \(bind: kind.id), \(bind: kind.name),
                        \(bind: notebookName), \(bind: title), \(bind: body), \(bind: occurredAt),
                        \(bind: timeZone.identifier), \(bind: tagsJSON)::jsonb,
                        \(bind: isStarred), \(bind: isPinned), \(bind: detailsJSON)::jsonb,
                        \(bind: now), \(bind: now)
                    )
                    """
                ).run()
            }

            let payload: MCPJSONValue = .object([
                "created": .bool(true),
                "entry_id": .string(entryID.uuidString),
                "operation_id": .string(opID.uuidString),
                "kind_id": .string(kind.id),
                "kind_name": .string(kind.name),
                "title": .string(title),
                "notebook": notebookName.map(MCPJSONValue.string) ?? .null,
                "synced_to_device_pending": .bool(true),
                "message": .string(
                    "새 글이 생성되었습니다. Pilgrim 앱을 열면 기기와 iCloud 기록장에 자동 반영됩니다."),
            ])
            let text = try payload.encodedString(prettyPrinted: true)
            return .object([
                "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
                "isError": .bool(false),
            ])
        } catch {
            return toolError(error.localizedDescription)
        }
    }

    private static func handleAppendToEntry(
        userID: UUID, args: MCPJSONValue, on db: any Database
    ) async -> MCPJSONValue {
        do {
            _ = try await verifyWriteEnabled(userID: userID, on: db)
            guard let rawID = args["entry_id"]?.stringValue,
                let entryID = UUID(
                    uuidString: rawID.trimmingCharacters(in: .whitespacesAndNewlines))
            else {
                throw MCPQueryError.invalidParameter("유효한 entry_id(UUID)가 필요합니다.")
            }
            let appendText = (args["text"]?.stringValue ?? "").trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !appendText.isEmpty else {
                throw MCPQueryError.missingParameter("text")
            }
            guard appendText.count <= 50_000 else {
                throw MCPQueryError.invalidParameter("추가할 텍스트는 최대 50,000자까지 가능합니다.")
            }
            let separator = args["separator"]?.stringValue ?? "\n\n"
            let now = Date()
            let opID = UUID()

            struct ExistingRow: Decodable {
                var title: String
                var body: String
            }

            let title: String = try await db.transaction { tx in
                let sql = try PushOutbox.sqlDatabase(tx)
                guard
                    let existing = try await sql.raw(
                        """
                        SELECT title, body
                        FROM mcp_entries
                        WHERE user_id = \(bind: userID) AND entry_id = \(bind: entryID)
                        FOR UPDATE
                        """
                    ).first(decoding: ExistingRow.self)
                else {
                    throw MCPQueryError.invalidParameter("해당 entry_id의 글을 찾을 수 없습니다.")
                }

                let newBody =
                    existing.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? appendText
                    : existing.body + separator + appendText

                try await sql.raw(
                    """
                    INSERT INTO mcp_pending_ops (
                        id, user_id, op_type, entry_id, body, created_at
                    ) VALUES (
                        \(bind: opID), \(bind: userID), 'append', \(bind: entryID),
                        \(bind: appendText), \(bind: now)
                    )
                    """
                ).run()

                try await sql.raw(
                    """
                    UPDATE mcp_entries
                    SET body = \(bind: newBody),
                        entry_updated_at = \(bind: now),
                        synced_at = \(bind: now)
                    WHERE user_id = \(bind: userID) AND entry_id = \(bind: entryID)
                    """
                ).run()

                return existing.title
            }

            let payload: MCPJSONValue = .object([
                "updated": .bool(true),
                "entry_id": .string(entryID.uuidString),
                "operation_id": .string(opID.uuidString),
                "title": .string(title),
                "synced_to_device_pending": .bool(true),
                "message": .string(
                    "기존 글 끝에 내용을 추가했습니다. Pilgrim 앱을 열면 기기와 iCloud 기록장에 자동 반영됩니다."),
            ])
            let text = try payload.encodedString(prettyPrinted: true)
            return .object([
                "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
                "isError": .bool(false),
            ])
        } catch {
            return toolError(error.localizedDescription)
        }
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
