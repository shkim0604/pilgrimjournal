import Foundation

/// Pure JSON-RPC 2.0 MCP server handling `initialize`, `ping`, `tools/list`, and `tools/call`.
public final class MCPServer: Sendable {
    public static let serverName = "pilgrim-journal"
    public static let serverVersion = "1.0.0"
    public static let supportedProtocolVersions = [
        "2025-06-18",
        "2025-03-26",
        "2024-11-05",
    ]

    private let snapshotProvider: @Sendable () throws -> JournalSnapshot
    private let policy: AccessPolicy
    private let timeZone: TimeZone

    public init(
        policy: AccessPolicy = .unrestricted,
        timeZone: TimeZone = .current,
        snapshotProvider: @escaping @Sendable () throws -> JournalSnapshot
    ) {
        self.policy = policy
        self.timeZone = timeZone
        self.snapshotProvider = snapshotProvider
    }

    /// Processes a single JSON-RPC line. Returns `nil` for notifications (no response required).
    public func handleLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let request: JSONValue
        do {
            request = try JSONValue.decode(from: trimmed)
        } catch {
            return encodeResponse(
                errorResponse(
                    id: .null, code: -32700, message: "Parse error: \(error.localizedDescription)")
            )
        }

        guard let obj = request.objectValue,
            let method = obj["method"]?.stringValue
        else {
            let id = request["id"] ?? .null
            return encodeResponse(
                errorResponse(id: id, code: -32600, message: "Invalid JSON-RPC request")
            )
        }

        // Notifications have no `id` and must not receive a response.
        guard let id = obj["id"] else {
            return nil
        }

        let params = obj["params"] ?? .object([:])
        let response: JSONValue

        switch method {
        case "initialize":
            response = successResponse(id: id, result: handleInitialize(params: params))
        case "ping":
            response = successResponse(id: id, result: .object([:]))
        case "tools/list":
            response = successResponse(id: id, result: handleToolsList())
        case "tools/call":
            response = successResponse(id: id, result: handleToolsCall(params: params))
        default:
            response = errorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }

        return encodeResponse(response)
    }

    // MARK: - Lifecycle

    private func handleInitialize(params: JSONValue) -> JSONValue {
        let requested = params["protocolVersion"]?.stringValue
        let negotiated =
            if let requested, Self.supportedProtocolVersions.contains(requested) {
                requested
            } else {
                "2024-11-05"
            }

        let instructions =
            "Pilgrim Journal(필그림 저널)의 개인 기록을 읽기 전용으로 조회하는 MCP 서버입니다. "
            + "먼저 list_catalog로 사용 가능한 유형(기도노트, 성경공부, 독서노트, 일기, 메모 등)과 노트북 목록을 확인한 뒤, "
            + "list_entries나 search_entries로 원하는 범위의 글을 찾고, 필요 시 get_entries로 전체 본문을 읽어 정리·요약하세요."

        return .object([
            "protocolVersion": .string(negotiated),
            "capabilities": .object([
                "tools": .object(["listChanged": .bool(false)])
            ]),
            "serverInfo": .object([
                "name": .string(Self.serverName),
                "version": .string(Self.serverVersion),
            ]),
            "instructions": .string(instructions),
        ])
    }

    // MARK: - Tool Definitions

    private func handleToolsList() -> JSONValue {
        let readOnlyAnnotations: JSONValue = .object([
            "readOnlyHint": .bool(true),
            "destructiveHint": .bool(false),
            "idempotentHint": .bool(true),
            "openWorldHint": .bool(false),
        ])

        let tools: [JSONValue] = [
            .object([
                "name": .string("list_catalog"),
                "description": .string(
                    "접근 가능한 필그림 저널의 유형(기도노트, 성경공부, 독서노트, 일기, 메모 및 커스텀 유형), "
                        + "노트북, 주요 태그 목록과 각 글 수·기간을 조회합니다. 작업 시작 시 전체 구조를 파악하는 데 사용하세요."
                ),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "include_empty_kinds": .object([
                            "type": .string("boolean"),
                            "description": .string("글이 없는 유형도 목록에 포함할지 여부 (기본값: false)"),
                        ])
                    ]),
                ]),
            ]),
            .object([
                "name": .string("list_entries"),
                "description": .string(
                    "유형(kind), 노트북(notebook), 태그, 기간, 즐겨찾기/고정 조건으로 필그림 글 목록을 조회합니다. "
                        + "기본적으로 240자 미리보기(excerpt)를 반환하며, include_body=true로 전체 본문을 바로 받을 수 있습니다."
                ),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": filterProperties(includeListOptions: true),
                ]),
            ]),
            .object([
                "name": .string("search_entries"),
                "description": .string(
                    "제목, 본문, 태그, 노트북, 성경구절, 책 제목/저자, 기도제목(내용·메모·응답메모)을 대상으로 "
                        + "키워드 검색을 수행합니다. 공백으로 구분된 여러 단어는 AND 조건으로 검색됩니다."
                ),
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
                    "하나 또는 여러 개의 글 UUID로 전체 마크다운 본문, 태그, 노트북, 상세 메타데이터(기도제목 체크리스트 포함)를 조회합니다."
                ),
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
                    "기도노트의 개별 기도제목들을 상태(ongoing/answered), 카테고리, 노트북, 기간, 키워드별로 모아 조회합니다."
                ),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "status": .object([
                            "type": .string("string"),
                            "enum": .array([
                                .string("all"), .string("ongoing"), .string("answered"),
                            ]),
                            "description": .string("기도 상태 필터 (기본값: all)"),
                        ]),
                        "category": .object([
                            "type": .string("string"),
                            "description": .string("기도제목 섹션/카테고리 이름 필터"),
                        ]),
                        "notebook": .object([
                            "type": .string("string"),
                            "description": .string("단일 노트북 필터 (노트북 없는 글은 '__none__')"),
                        ]),
                        "notebooks": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("노트북 이름 목록 필터"),
                        ]),
                        "from_date": .object([
                            "type": .string("string"),
                            "description": .string("시작 날짜 (YYYY-MM-DD 또는 ISO-8601)"),
                        ]),
                        "to_date": .object([
                            "type": .string("string"),
                            "description": .string(
                                "종료 날짜 (YYYY-MM-DD 또는 ISO-8601, 날짜만 지정 시 해당일 끝까지 포함)"),
                        ]),
                        "query": .object([
                            "type": .string("string"),
                            "description": .string("기도제목 내용·메모·응답메모·글 제목 검색어"),
                        ]),
                        "limit": .object([
                            "type": .string("integer"),
                            "description": .string("최대 반환 개수 (기본값: 100, 최대: 500)"),
                        ]),
                    ]),
                ]),
            ]),
            .object([
                "name": .string("get_journal_stats"),
                "description": .string(
                    "기간별(월별/연별), 유형별, 노트북별 작성 개수, 글자 수, 주요 태그, 기도제목 응답 현황 등 통계를 요약합니다."
                ),
                "annotations": readOnlyAnnotations,
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "kind": .object([
                            "type": .string("string"),
                            "description": .string("단일 유형 필터 (예: 독서노트, reading)"),
                        ]),
                        "kinds": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("유형 이름 또는 ID 목록 필터"),
                        ]),
                        "notebook": .object([
                            "type": .string("string"),
                            "description": .string("단일 노트북 필터"),
                        ]),
                        "notebooks": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("노트북 이름 목록 필터"),
                        ]),
                        "from_date": .object([
                            "type": .string("string"),
                            "description": .string("시작 날짜 (YYYY-MM-DD 또는 ISO-8601)"),
                        ]),
                        "to_date": .object([
                            "type": .string("string"),
                            "description": .string("종료 날짜 (YYYY-MM-DD 또는 ISO-8601)"),
                        ]),
                        "group_by": .object([
                            "type": .string("string"),
                            "enum": .array([.string("month"), .string("year")]),
                            "description": .string("기간 집계 단위 (기본값: month)"),
                        ]),
                    ]),
                ]),
            ]),
        ]

        return .object(["tools": .array(tools)])
    }

    // MARK: - Tool Execution

    private func handleToolsCall(params: JSONValue) -> JSONValue {
        guard let name = params["name"]?.stringValue else {
            return toolErrorResult("tools/call 요청에 'name'이 없습니다.")
        }
        let args = params["arguments"] ?? .object([:])

        do {
            let snapshot = try snapshotProvider()
            let service = JournalQueryService(
                snapshot: snapshot,
                policy: policy,
                timeZone: timeZone
            )

            let payload: JSONValue
            switch name {
            case "list_catalog":
                let includeEmpty = args["include_empty_kinds"]?.boolValue ?? false
                payload = service.listCatalog(includeEmptyKinds: includeEmpty)

            case "list_entries":
                let filter = try parseFilter(from: args)
                let sort = args["sort"]?.stringValue?.lowercased() ?? "newest"
                let includeBody = args["include_body"]?.boolValue ?? false
                let limit = args["limit"]?.intValue ?? 30
                let offset = args["offset"]?.intValue ?? 0
                payload = service.listEntries(
                    filter: filter,
                    sortAscending: sort == "oldest",
                    includeBody: includeBody,
                    limit: limit,
                    offset: offset
                )

            case "search_entries":
                guard let query = args["query"]?.stringValue else {
                    throw QueryServiceError.missingParameter("query")
                }
                let filter = try parseFilter(from: args)
                let includeBody = args["include_body"]?.boolValue ?? false
                let limit = args["limit"]?.intValue ?? 20
                let offset = args["offset"]?.intValue ?? 0
                payload = try service.searchEntries(
                    query: query,
                    filter: filter,
                    includeBody: includeBody,
                    limit: limit,
                    offset: offset
                )

            case "get_entries":
                let ids: [String]
                if let list = args["ids"]?.stringArrayValue {
                    ids = list
                } else if let single = args["id"]?.stringValue {
                    ids = [single]
                } else {
                    throw QueryServiceError.missingParameter("ids")
                }
                payload = try service.getEntries(ids: ids)

            case "list_prayer_topics":
                let status = args["status"]?.stringValue ?? "all"
                let category = args["category"]?.stringValue
                let notebooks = parseStringList(
                    args, pluralKey: "notebooks", singularKey: "notebook")
                let fromDate = try args["from_date"]?.stringValue.map {
                    try JournalQueryService.parseDate(
                        $0, field: "from_date", isEndOfDay: false, timeZone: timeZone)
                }
                let toDate = try args["to_date"]?.stringValue.map {
                    try JournalQueryService.parseDate(
                        $0, field: "to_date", isEndOfDay: true, timeZone: timeZone)
                }
                let query = args["query"]?.stringValue
                let limit = args["limit"]?.intValue ?? 100
                payload = try service.listPrayerTopics(
                    status: status,
                    category: category,
                    notebooks: notebooks,
                    fromDate: fromDate,
                    toDate: toDate,
                    query: query,
                    limit: limit
                )

            case "get_journal_stats":
                let filter = try parseFilter(from: args)
                let groupBy = args["group_by"]?.stringValue ?? "month"
                payload = try service.getJournalStats(filter: filter, groupBy: groupBy)

            default:
                return toolErrorResult("알 수 없는 도구입니다: \(name)")
            }

            let text = try payload.encodedString(prettyPrinted: true)
            return .object([
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string(text),
                    ])
                ]),
                "isError": .bool(false),
            ])
        } catch {
            return toolErrorResult(error.localizedDescription)
        }
    }

    // MARK: - Helpers

    private func parseFilter(from args: JSONValue) throws -> EntryFilter {
        let kinds = parseStringList(args, pluralKey: "kinds", singularKey: "kind")
        let notebooks = parseStringList(args, pluralKey: "notebooks", singularKey: "notebook")
        let tags = parseStringList(args, pluralKey: "tags", singularKey: "tag")
        let fromDate = try args["from_date"]?.stringValue.map {
            try JournalQueryService.parseDate(
                $0, field: "from_date", isEndOfDay: false, timeZone: timeZone)
        }
        let toDate = try args["to_date"]?.stringValue.map {
            try JournalQueryService.parseDate(
                $0, field: "to_date", isEndOfDay: true, timeZone: timeZone)
        }
        let starredOnly = args["starred_only"]?.boolValue ?? false
        let pinnedOnly = args["pinned_only"]?.boolValue ?? false
        return EntryFilter(
            kinds: kinds,
            notebooks: notebooks,
            tags: tags,
            fromDate: fromDate,
            toDate: toDate,
            starredOnly: starredOnly,
            pinnedOnly: pinnedOnly
        )
    }

    private func parseStringList(
        _ args: JSONValue,
        pluralKey: String,
        singularKey: String
    ) -> [String] {
        var values: [String] = []
        if let list = args[pluralKey]?.stringArrayValue {
            values.append(contentsOf: list)
        }
        if let single = args[singularKey]?.stringValue {
            values.append(single)
        }
        return
            values
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func filterProperties(includeListOptions: Bool) -> JSONValue {
        var props: [String: JSONValue] = [
            "kind": .object([
                "type": .string("string"),
                "description": .string("단일 유형 이름 또는 ID (예: 기도노트, 독서노트, reading)"),
            ]),
            "kinds": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "description": .string("유형 이름 또는 ID 목록 (OR 조건)"),
            ]),
            "notebook": .object([
                "type": .string("string"),
                "description": .string("단일 노트북 이름 (노트북 없는 글은 '__none__')"),
            ]),
            "notebooks": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "description": .string("노트북 이름 목록 (OR 조건)"),
            ]),
            "tags": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "description": .string("포함해야 할 태그 목록 (AND 조건)"),
            ]),
            "from_date": .object([
                "type": .string("string"),
                "description": .string("시작 날짜 (YYYY-MM-DD 또는 ISO-8601)"),
            ]),
            "to_date": .object([
                "type": .string("string"),
                "description": .string("종료 날짜 (YYYY-MM-DD 또는 ISO-8601, 날짜만 지정 시 해당일 끝까지 포함)"),
            ]),
            "include_body": .object([
                "type": .string("boolean"),
                "description": .string("true면 전체 본문을 포함, false면 240자 미리보기만 반환 (기본값: false)"),
            ]),
            "limit": .object([
                "type": .string("integer"),
                "description": .string(
                    includeListOptions ? "반환 개수 (기본값: 30, 최대: 200)" : "반환 개수 (기본값: 20, 최대: 100)"),
            ]),
            "offset": .object([
                "type": .string("integer"),
                "description": .string("페이지네이션 오프셋 (기본값: 0)"),
            ]),
        ]
        if includeListOptions {
            props["starred_only"] = .object([
                "type": .string("boolean"),
                "description": .string("즐겨찾기한 글만 조회"),
            ])
            props["pinned_only"] = .object([
                "type": .string("boolean"),
                "description": .string("고정된 글만 조회"),
            ])
            props["sort"] = .object([
                "type": .string("string"),
                "enum": .array([.string("newest"), .string("oldest")]),
                "description": .string("정렬 순서 (기본값: newest)"),
            ])
        }
        return .object(props)
    }

    private func merging(_ extra: [String: JSONValue], _ base: JSONValue) -> JSONValue {
        var dict = base.objectValue ?? [:]
        for (key, value) in extra {
            dict[key] = value
        }
        return .object(dict)
    }

    private func successResponse(id: JSONValue, result: JSONValue) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result,
        ])
    }

    private func errorResponse(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message),
            ]),
        ])
    }

    private func toolErrorResult(_ message: String) -> JSONValue {
        .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(message),
                ])
            ]),
            "isError": .bool(true),
        ])
    }

    private func encodeResponse(_ value: JSONValue) -> String {
        (try? value.encodedString(prettyPrinted: false))
            ?? #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal encoding error"}}"#
    }
}
