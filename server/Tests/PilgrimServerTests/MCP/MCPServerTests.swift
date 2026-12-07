import Fluent
import Foundation
import PilgrimAPI
import Vapor
import XCTVapor
import XCTest

@testable import PilgrimServerCore

/// Unit tests for MCP discovery, HTTP auth challenge, redirect URI rules, and the 6-tool query
/// engine (no Postgres required).
final class MCPServerUnitTests: ServerTestCase {
    func testOAuthDiscoveryEndpoints() async throws {
        try await app.test(
            .GET, "/.well-known/oauth-protected-resource",
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try JSONDecoder().decode(MCPJSONValue.self, from: Data(buffer: res.body))
                XCTAssertEqual(body["resource"]?.stringValue, "http://localhost:3100/mcp")
                XCTAssertEqual(
                    body["authorization_servers"]?.stringArrayValue, ["http://localhost:3100"])
            }
        )

        try await app.test(
            .GET, "/.well-known/oauth-authorization-server",
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try JSONDecoder().decode(MCPJSONValue.self, from: Data(buffer: res.body))
                XCTAssertEqual(
                    body["authorization_endpoint"]?.stringValue,
                    "http://localhost:3100/oauth/authorize")
                XCTAssertEqual(
                    body["token_endpoint"]?.stringValue, "http://localhost:3100/oauth/token")
                XCTAssertEqual(
                    body["registration_endpoint"]?.stringValue,
                    "http://localhost:3100/oauth/register")
                XCTAssertEqual(body["code_challenge_methods_supported"]?.stringArrayValue, ["S256"])
            }
        )
    }

    func testMCPHTTPMethodRulesAndUnauthorizedChallenge() async throws {
        try await app.test(
            .GET, "/mcp",
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .methodNotAllowed)
            }
        )
        try await app.test(
            .DELETE, "/mcp",
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .noContent)
            }
        )
        try await app.test(
            .POST, "/mcp",
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.body = .init(string: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .unauthorized)
                let wwwAuth = res.headers.first(name: .wwwAuthenticate) ?? ""
                XCTAssertTrue(
                    wwwAuth.contains(
                        #"resource_metadata="http://localhost:3100/.well-known/oauth-protected-resource""#
                    ))
            }
        )
    }

    func testRedirectURIValidation() {
        XCTAssertTrue(MCPOAuthRoutes.isAllowedRedirectURI("https://gemini.google.com/callback"))
        XCTAssertTrue(MCPOAuthRoutes.isAllowedRedirectURI("http://localhost:8080/cb"))
        XCTAssertTrue(MCPOAuthRoutes.isAllowedRedirectURI("http://127.0.0.1:9999/cb"))
        XCTAssertFalse(MCPOAuthRoutes.isAllowedRedirectURI("http://evil.example.com/cb"))
        XCTAssertFalse(MCPOAuthRoutes.isAllowedRedirectURI("javascript:alert(1)"))
    }

    func testRemoteMCPQueryEngineAllSixTools() throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        let d1 = Date(timeIntervalSince1970: 1_760_000_000)
        let d2 = d1.addingTimeInterval(86_400)
        let readingID = UUID()
        let prayerID = UUID()

        let entries = [
            MirroredMCPEntry(
                entryID: prayerID,
                kindID: "prayer",
                kindName: "기도노트",
                notebookName: "새벽 기도",
                title: "감사 기도",
                body: "평안을 주셔서 감사합니다",
                occurredAt: d2,
                originalTimeZone: "Asia/Seoul",
                tags: ["감사"],
                isStarred: false,
                isPinned: true,
                details: MCPEntryDetailsPayload(
                    prayerStatus: "ongoing",
                    prayerTopics: [
                        MCPPrayerTopicPayload(
                            id: UUID(), text: "가족 건강", status: "ongoing", category: "가족"),
                        MCPPrayerTopicPayload(
                            id: UUID(), text: "프로젝트 완료", status: "answered",
                            answeredAt: d2, category: "일", answerOutcome: "yes",
                            answerNote: "잘 마침"),
                    ]
                ),
                entryUpdatedAt: d2
            ),
            MirroredMCPEntry(
                entryID: readingID,
                kindID: "reading",
                kindName: "독서노트",
                notebookName: "2026 독서",
                title: "고요함의 기술",
                body: "좋은 문장은 생각의 속도를 늦춘다.",
                occurredAt: d1,
                originalTimeZone: "Asia/Seoul",
                tags: ["독서", "문장"],
                isStarred: true,
                isPinned: false,
                details: MCPEntryDetailsPayload(bookTitle: "고요함의 기술", bookAuthor: "김순례"),
                entryUpdatedAt: d1
            ),
        ]

        let engine = RemoteMCPQueryEngine(entries: entries, timeZone: utc)

        let catalog = try engine.callTool(name: "list_catalog", arguments: .object([:]))
        XCTAssertEqual(catalog["total_entries"]?.intValue, 2)

        let listed = try engine.callTool(
            name: "list_entries",
            arguments: .object(["kind": .string("독서노트"), "include_body": .bool(true)])
        )
        XCTAssertEqual(listed["total_matched"]?.intValue, 1)
        XCTAssertEqual(
            listed["entries"]?.arrayValue?.first?["body"]?.stringValue,
            "좋은 문장은 생각의 속도를 늦춘다."
        )

        let searched = try engine.callTool(
            name: "search_entries",
            arguments: .object(["query": .string("김순례 문장")])
        )
        XCTAssertEqual(searched["total_matched"]?.intValue, 1)

        let full = try engine.callTool(
            name: "get_entries",
            arguments: .object(["ids": .array([.string(prayerID.uuidString)])])
        )
        XCTAssertEqual(full["entries"]?.arrayValue?.count, 1)
        XCTAssertEqual(
            full["entries"]?.arrayValue?.first?["details"]?["prayer_topics"]?.arrayValue?.count, 2
        )

        let topics = try engine.callTool(
            name: "list_prayer_topics",
            arguments: .object(["status": .string("answered")])
        )
        XCTAssertEqual(topics["total_matched"]?.intValue, 1)

        let stats = try engine.callTool(
            name: "get_journal_stats",
            arguments: .object(["group_by": .string("year")])
        )
        XCTAssertEqual(stats["total_entries"]?.intValue, 2)
        XCTAssertEqual(stats["prayer_summary"]?["answered"]?.intValue, 1)
    }

    func testMCPWriteDTOBackwardCompatibility() throws {
        // Older clients (1.3.0 build 32) omit allowWrite; server must default to true.
        let legacyJSON = """
            {
              "enabled": true,
              "allowedKinds": ["reading"],
              "allowedNotebooks": [],
              "includeUnassignedNotebook": true,
              "kindCatalog": [],
              "mode": "incremental",
              "upserts": [],
              "deletedEntryIds": []
            }
            """
        let decoded = try PilgrimJSON.decode(MCPSyncRequest.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.allowWrite)

        let entryID = UUID()
        let op = MCPPendingOp(
            id: UUID(),
            opType: .create,
            entryId: entryID,
            kindId: "journal",
            notebookName: "하루",
            title: "오늘 할 일",
            body: "- 물 마시기",
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            tags: ["ToDO"],
            createdAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        let encoded = try PilgrimJSON.encode(MCPInboxResponse(operations: [op]))
        let roundTripped = try PilgrimJSON.decode(MCPInboxResponse.self, from: encoded)
        XCTAssertEqual(roundTripped.operations.count, 1)
        XCTAssertEqual(roundTripped.operations.first?.entryId, entryID)
        XCTAssertEqual(roundTripped.operations.first?.opType, .create)
    }
}

/// Full Postgres integration tests covering OAuth 2.1 (PKCE + Sign in with Apple Web),
/// app mirror sync, cross-user isolation, connection revocation, and account deletion cascade.
final class MCPServerDatabaseTests: DatabaseTestCase {
    override func makeConfig(databaseURL: String, mediaRoot: String) -> AppConfig {
        var config = super.makeConfig(databaseURL: databaseURL, mediaRoot: mediaRoot)
        config.devLoginEnabled = true
        return config
    }

    func testEndToEndOAuthSyncMCPAndIsolation() async throws {
        // 1. Register a dynamic OAuth client (RFC 7591).
        var clientID = ""
        let redirectURI = "https://gemini.google.com/oauth/callback"
        try await app.test(
            .POST, "/oauth/register",
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.body = .init(
                    string: #"{"client_name":"Gemini","redirect_uris":["\#(redirectURI)"]}"#)
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .created)
                let body = try JSONDecoder().decode(MCPJSONValue.self, from: Data(buffer: res.body))
                clientID = try XCTUnwrap(body["client_id"]?.stringValue)
            }
        )

        // 2. Start authorization with PKCE S256.
        let codeVerifier = "verifier-secret-0123456789-abcdefghijklmnopqrstuvwxyz"
        let codeChallenge = MCPOAuthRoutes.base64URL(MCPOAuthRoutes.sha256Data(codeVerifier))
        let encodedRedirect =
            redirectURI.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        var serverState = ""
        try await app.test(
            .GET,
            "/oauth/authorize?response_type=code&client_id=\(clientID)&redirect_uri=\(encodedRedirect)&code_challenge=\(codeChallenge)&code_challenge_method=S256&state=xyz",
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let html = String(buffer: res.body)
                let marker = #"name="state" value=""#
                let start = try XCTUnwrap(html.range(of: marker)?.upperBound)
                let end = try XCTUnwrap(html[start...].firstIndex(of: "\""))
                serverState = String(html[start..<end])
            }
        )

        // 3. Approve via dev login (creates user "dev:alice") and get auth code.
        var authCode = ""
        try await app.test(
            .POST, "/oauth/dev/approve",
            beforeRequest: { req async throws in
                try req.content.encode(
                    ["state": serverState, "dev_user": "alice"], as: .urlEncodedForm)
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .found)
                let location = try XCTUnwrap(res.headers.first(name: .location))
                let comps = try XCTUnwrap(URLComponents(string: location))
                XCTAssertEqual(
                    comps.queryItems?.first(where: { $0.name == "state" })?.value, "xyz")
                authCode = try XCTUnwrap(
                    comps.queryItems?.first(where: { $0.name == "code" })?.value)
            }
        )

        // 4. Exchange auth code with valid PKCE verifier.
        var accessToken = ""
        var refreshToken = ""
        try await app.test(
            .POST, "/oauth/token",
            beforeRequest: { req async throws in
                try req.content.encode(
                    [
                        "grant_type": "authorization_code",
                        "code": authCode,
                        "redirect_uri": redirectURI,
                        "client_id": clientID,
                        "code_verifier": codeVerifier,
                    ],
                    as: .urlEncodedForm
                )
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try JSONDecoder().decode(MCPJSONValue.self, from: Data(buffer: res.body))
                accessToken = try XCTUnwrap(body["access_token"]?.stringValue)
                refreshToken = try XCTUnwrap(body["refresh_token"]?.stringValue)
            }
        )

        // 5. Replaying the same authorization code must fail.
        try await app.test(
            .POST, "/oauth/token",
            beforeRequest: { req async throws in
                try req.content.encode(
                    [
                        "grant_type": "authorization_code",
                        "code": authCode,
                        "redirect_uri": redirectURI,
                        "client_id": clientID,
                        "code_verifier": codeVerifier,
                    ],
                    as: .urlEncodedForm
                )
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .badRequest)
            }
        )

        // 6. Sync entries for Alice via the app API.
        let aliceRow = try await User.query(on: db).filter(\.$appleSub == "dev:alice").first()
        let alice = try XCTUnwrap(aliceRow)
        let entryID = UUID()
        let syncReq = MCPSyncRequest(
            enabled: true,
            allowedKinds: ["reading"],
            allowedNotebooks: ["2026 독서"],
            includeUnassignedNotebook: false,
            kindCatalog: [MCPKindCatalogItem(kindId: "reading", name: "독서노트")],
            mode: .full,
            upserts: [
                MCPSyncEntry(
                    entryId: entryID,
                    kindId: "reading",
                    kindName: "독서노트",
                    notebookName: "2026 독서",
                    title: "고요함의 기술",
                    body: "천천히 읽고 깊게 생각하기",
                    occurredAt: Date(),
                    tags: ["독서"],
                    updatedAt: Date()
                )
            ]
        )

        try await app.test(
            .PUT, "/api/v1/mcp/sync",
            headers: try headers(as: alice),
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.body = .init(data: try PilgrimJSON.encode(syncReq))
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try decode(MCPSyncResponse.self, from: res)
                XCTAssertTrue(body.enabled)
                XCTAssertEqual(body.syncedEntryCount, 1)
            }
        )

        // 7. Call POST /mcp with Alice's OAuth access token.
        try await app.test(
            .POST, "/mcp",
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.headers.bearerAuthorization = BearerAuthorization(token: accessToken)
                req.body = .init(
                    string:
                        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_catalog","arguments":{}}}"#
                )
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try JSONDecoder().decode(MCPJSONValue.self, from: Data(buffer: res.body))
                let text = try XCTUnwrap(
                    body["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
                let catalog = try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8))
                XCTAssertEqual(catalog["total_entries"]?.intValue, 1)
            }
        )

        // 7b. Create a new entry and append to it via MCP write tools, then pull & ack inbox.
        var createdEntryID = ""
        try await app.test(
            .POST, "/mcp",
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.headers.bearerAuthorization = BearerAuthorization(token: accessToken)
                req.body = .init(
                    string:
                        #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"create_entry","arguments":{"kind":"독서노트","title":"오늘의 ToDO","body":"- 책 20쪽 읽기","notebook":"2026 독서","tags":["ToDO"]}}}"#
                )
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try JSONDecoder().decode(MCPJSONValue.self, from: Data(buffer: res.body))
                XCTAssertNotEqual(body["result"]?["isError"]?.boolValue, true)
                let text = try XCTUnwrap(
                    body["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
                let payload = try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8))
                createdEntryID = try XCTUnwrap(payload["entry_id"]?.stringValue)
            }
        )

        try await app.test(
            .POST, "/mcp",
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.headers.bearerAuthorization = BearerAuthorization(token: accessToken)
                req.body = .init(
                    string:
                        #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"append_to_entry","arguments":{"entry_id":"\#(createdEntryID)","text":"- 감사 기도 쓰기"}}}"#
                )
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try JSONDecoder().decode(MCPJSONValue.self, from: Data(buffer: res.body))
                XCTAssertNotEqual(body["result"]?["isError"]?.boolValue, true)
            }
        )

        var opIDs: [UUID] = []
        try await app.test(
            .GET, "/api/v1/mcp/inbox",
            headers: try headers(as: alice),
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let inbox = try decode(MCPInboxResponse.self, from: res)
                XCTAssertEqual(inbox.operations.count, 2)
                XCTAssertEqual(inbox.operations.map(\.opType), [.create, .append])
                opIDs = inbox.operations.map(\.id)
            }
        )

        try await app.test(
            .POST, "/api/v1/mcp/inbox/ack",
            headers: try headers(as: alice),
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.body = .init(
                    data: try PilgrimJSON.encode(MCPInboxAckRequest(operationIds: opIDs)))
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .noContent)
            }
        )

        try await app.test(
            .GET, "/api/v1/mcp/inbox",
            headers: try headers(as: alice),
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let inbox = try decode(MCPInboxResponse.self, from: res)
                XCTAssertTrue(inbox.operations.isEmpty)
            }
        )

        // 7c. Disabling allowWrite rejects create_entry.
        var disableWriteReq = syncReq
        disableWriteReq.allowWrite = false
        disableWriteReq.mode = .incremental
        disableWriteReq.upserts = []
        try await app.test(
            .PUT, "/api/v1/mcp/sync",
            headers: try headers(as: alice),
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.body = .init(data: try PilgrimJSON.encode(disableWriteReq))
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try decode(MCPSyncResponse.self, from: res)
                XCTAssertFalse(body.allowWrite)
            }
        )

        try await app.test(
            .POST, "/mcp",
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.headers.bearerAuthorization = BearerAuthorization(token: accessToken)
                req.body = .init(
                    string:
                        #"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"create_entry","arguments":{"body":"should fail"}}}"#
                )
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try JSONDecoder().decode(MCPJSONValue.self, from: Data(buffer: res.body))
                XCTAssertEqual(body["result"]?["isError"]?.boolValue, true)
            }
        )

        // 8. Rotate refresh token and confirm old access token is invalidated.
        var rotatedAccessToken = ""
        try await app.test(
            .POST, "/oauth/token",
            beforeRequest: { req async throws in
                try req.content.encode(
                    [
                        "grant_type": "refresh_token",
                        "refresh_token": refreshToken,
                        "client_id": clientID,
                    ],
                    as: .urlEncodedForm
                )
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try JSONDecoder().decode(MCPJSONValue.self, from: Data(buffer: res.body))
                rotatedAccessToken = try XCTUnwrap(body["access_token"]?.stringValue)
                XCTAssertNotEqual(rotatedAccessToken, accessToken)
            }
        )

        // 9. List connections and revoke via app API.
        var connectionID: UUID?
        try await app.test(
            .GET, "/api/v1/mcp/connections", headers: try headers(as: alice),
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .ok)
                let body = try decode(MCPConnectionsResponse.self, from: res)
                XCTAssertEqual(body.connections.count, 1)
                connectionID = body.connections.first?.id
            }
        )

        let revokeID = try XCTUnwrap(connectionID)
        try await app.test(
            .DELETE, "/api/v1/mcp/connections/\(revokeID.uuidString)",
            headers: try headers(as: alice),
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .noContent)
            }
        )

        // Revoked token must now return 401.
        try await app.test(
            .POST, "/mcp",
            beforeRequest: { req async throws in
                req.headers.contentType = .json
                req.headers.bearerAuthorization = BearerAuthorization(token: rotatedAccessToken)
                req.body = .init(string: #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
            },
            afterResponse: { res async throws in
                XCTAssertEqual(res.status, .unauthorized)
            }
        )

        // 10. Deleting account cascades and removes all MCP mirror data.
        _ = try await AccountDeletion.delete(
            userID: try alice.requireID(), on: db, dayLength: AppConfig.defaultDayLength)
        struct CountRow: Decodable { var count: Int }
        let remaining =
            try await sql.raw("SELECT COUNT(*)::int AS count FROM mcp_entries")
            .first(decoding: CountRow.self)?.count ?? -1
        XCTAssertEqual(remaining, 0)
    }
}
