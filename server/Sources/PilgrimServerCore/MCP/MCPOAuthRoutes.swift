import Crypto
import Fluent
import Foundation
import PilgrimAPI
import SQLKit
import Vapor

/// OAuth 2.1 + Sign in with Apple Web flow for remote MCP clients (Gemini web/mobile, etc.).
///
/// Endpoints (on `routes.root`):
/// - `GET /.well-known/oauth-protected-resource`
/// - `GET /.well-known/oauth-protected-resource/mcp`
/// - `GET /.well-known/oauth-authorization-server`
/// - `POST /oauth/register` (RFC 7591 Dynamic Client Registration)
/// - `GET /oauth/authorize` (PKCE S256 + Sign in with Apple Web consent screen)
/// - `POST /oauth/apple/callback` (Apple `form_post` verification → auth code redirect)
/// - `POST /oauth/dev/approve` (dev/testing only, refused in production)
/// - `POST /oauth/token` (`authorization_code` + `refresh_token`)
enum MCPOAuthRoutes {
    static let defaultScope = "journal:read"
    static let authRequestTTL: TimeInterval = 600 // 10 minutes
    static let authCodeTTL: TimeInterval = 300 // 5 minutes
    static let accessTokenTTL: TimeInterval = 3600 // 1 hour
    static let refreshTokenTTL: TimeInterval = 90 * 86_400 // 90 days

    static func register(on app: Application) {
        let root = app.pilgrimRoutes.root
        let rateLimited = root.grouped(
            RateLimitMiddleware(bucket: "unauthenticated", scope: .ip) {
                $0.rateLimits.unauthenticatedPerIP
            })

        root.get(".well-known", "oauth-protected-resource", use: protectedResourceMetadata)
        root.get(".well-known", "oauth-protected-resource", "mcp", use: protectedResourceMetadata)
        root.get(".well-known", "oauth-authorization-server", use: authorizationServerMetadata)

        rateLimited.post("oauth", "register", use: registerClient)
        rateLimited.get("oauth", "authorize", use: authorize)
        rateLimited.post("oauth", "apple", "callback", use: appleCallback)
        rateLimited.post("oauth", "token", use: token)

        if app.pilgrimConfig.devLoginEnabled {
            rateLimited.post("oauth", "dev", "approve", use: devApprove)
        }
    }

    // MARK: - Discovery Metadata (RFC 9728 / RFC 8414)

    @Sendable static func protectedResourceMetadata(_ req: Request) throws -> Response {
        let base = req.pilgrimConfig.publicBaseURL.absoluteString
        let payload: MCPJSONValue = .object([
            "resource": .string("\(base)/mcp"),
            "authorization_servers": .array([.string(base)]),
            "scopes_supported": .array([.string(defaultScope)]),
            "bearer_methods_supported": .array([.string("header")]),
        ])
        return try jsonResponse(payload, status: .ok, cacheMaxAge: 3600)
    }

    @Sendable static func authorizationServerMetadata(_ req: Request) throws -> Response {
        let base = req.pilgrimConfig.publicBaseURL.absoluteString
        let payload: MCPJSONValue = .object([
            "issuer": .string(base),
            "authorization_endpoint": .string("\(base)/oauth/authorize"),
            "token_endpoint": .string("\(base)/oauth/token"),
            "registration_endpoint": .string("\(base)/oauth/register"),
            "response_types_supported": .array([.string("code")]),
            "grant_types_supported": .array([
                .string("authorization_code"),
                .string("refresh_token"),
            ]),
            "code_challenge_methods_supported": .array([.string("S256")]),
            "token_endpoint_auth_methods_supported": .array([.string("none")]),
            "scopes_supported": .array([.string(defaultScope)]),
        ])
        return try jsonResponse(payload, status: .ok, cacheMaxAge: 3600)
    }

    // MARK: - Dynamic Client Registration (RFC 7591)

    @Sendable static func registerClient(_ req: Request) async throws -> Response {
        struct RegisterRequest: Decodable {
            var clientName: String?
            var redirectURIs: [String]

            enum CodingKeys: String, CodingKey {
                case clientName = "client_name"
                case redirectURIs = "redirect_uris"
            }
        }

        let body: RegisterRequest
        do {
            body = try JSONDecoder().decode(
                RegisterRequest.self, from: Data(buffer: req.body.data ?? ByteBuffer()))
        } catch {
            return try oauthError("invalid_client_metadata", "malformed registration payload")
        }

        guard !body.redirectURIs.isEmpty, body.redirectURIs.count <= 10 else {
            return try oauthError(
                "invalid_redirect_uri", "redirect_uris must contain 1 to 10 URIs")
        }
        for uri in body.redirectURIs {
            guard isAllowedRedirectURI(uri) else {
                return try oauthError(
                    "invalid_redirect_uri",
                    "redirect_uri must be https or http://localhost: \(uri)")
            }
        }

        let clientID = "pilgrim_mcp_\(randomURLSafeToken(byteCount: 16))"
        let clientName = body.clientName?.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(120).description
        let urisJSON = String(decoding: try JSONEncoder().encode(body.redirectURIs), as: UTF8.self)

        let sql = try PushOutbox.sqlDatabase(req.db)
        try await sql.raw(
            """
            INSERT INTO mcp_oauth_clients (client_id, client_name, redirect_uris)
            VALUES (\(bind: clientID), \(bind: clientName), \(bind: urisJSON)::jsonb)
            """
        ).run()

        let response: MCPJSONValue = .object([
            "client_id": .string(clientID),
            "client_name": clientName.map(MCPJSONValue.string) ?? .null,
            "redirect_uris": .array(body.redirectURIs.map(MCPJSONValue.string)),
            "grant_types": .array([.string("authorization_code"), .string("refresh_token")]),
            "response_types": .array([.string("code")]),
            "token_endpoint_auth_method": .string("none"),
        ])
        return try jsonResponse(response, status: .created)
    }

    // MARK: - Authorization Endpoint

    @Sendable static func authorize(_ req: Request) async throws -> Response {
        guard let responseType = try? req.query.get(String.self, at: "response_type"),
            responseType == "code",
            let clientID = try? req.query.get(String.self, at: "client_id"),
            let redirectURI = try? req.query.get(String.self, at: "redirect_uri"),
            let codeChallenge = try? req.query.get(String.self, at: "code_challenge"),
            !codeChallenge.isEmpty
        else {
            return try oauthError(
                "invalid_request",
                "response_type=code, client_id, redirect_uri, and code_challenge are required")
        }

        let method = (try? req.query.get(String.self, at: "code_challenge_method")) ?? ""
        guard method == "S256" else {
            return try oauthError("invalid_request", "code_challenge_method must be S256")
        }

        let clientState = try? req.query.get(String.self, at: "state")
        let scope = (try? req.query.get(String.self, at: "scope")) ?? defaultScope

        let sql = try PushOutbox.sqlDatabase(req.db)
        struct ClientRow: Decodable {
            var clientName: String?
            var redirectURIs: String
        }
        guard
            let client = try await sql.raw(
                """
                SELECT client_name AS "clientName", redirect_uris::text AS "redirectURIs"
                FROM mcp_oauth_clients
                WHERE client_id = \(bind: clientID)
                """
            ).first(decoding: ClientRow.self)
        else {
            return try oauthError("invalid_client", "unknown client_id")
        }

        let allowedURIs =
            (try? JSONDecoder().decode([String].self, from: Data(client.redirectURIs.utf8))) ?? []
        guard allowedURIs.contains(redirectURI) else {
            return try oauthError("invalid_request", "redirect_uri does not match registered URIs")
        }

        let state = randomURLSafeToken(byteCount: 24)
        let appleNonce = randomURLSafeToken(byteCount: 24)
        let expiresAt = Date().addingTimeInterval(authRequestTTL)

        try await sql.raw(
            """
            INSERT INTO mcp_oauth_auth_requests (
                state, client_id, redirect_uri, code_challenge, code_challenge_method,
                client_state, scope, apple_nonce, expires_at
            ) VALUES (
                \(bind: state), \(bind: clientID), \(bind: redirectURI), \(bind: codeChallenge),
                'S256', \(bind: clientState), \(bind: scope), \(bind: appleNonce), \(bind: expiresAt)
            )
            """
        ).run()

        let appleURL = buildAppleAuthorizeURL(
            serviceID: req.pilgrimConfig.appleWebServiceID,
            baseURL: req.pilgrimConfig.publicBaseURL,
            state: state,
            nonceHash: AppleIdentityTokenVerifier.nonceHash(appleNonce)
        )

        let html = consentPageHTML(
            clientName: client.clientName ?? "AI 클라이언트",
            appleAuthorizeURL: appleURL,
            state: state,
            devLoginEnabled: req.pilgrimConfig.devLoginEnabled
        )
        var headers = HTTPHeaders()
        headers.contentType = .html
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        headers.replaceOrAdd(name: "X-Robots-Tag", value: "noindex")
        return Response(status: .ok, headers: headers, body: .init(string: html))
    }

    // MARK: - Sign in with Apple Web Callback

    @Sendable static func appleCallback(_ req: Request) async throws -> Response {
        struct AppleFormPost: Decodable {
            var state: String
            var idToken: String?
            var error: String?

            enum CodingKeys: String, CodingKey {
                case state
                case idToken = "id_token"
                case error
            }
        }

        let form: AppleFormPost
        do {
            form = try req.content.decode(AppleFormPost.self)
        } catch {
            return try oauthError("invalid_request", "missing Apple callback fields")
        }

        guard let pending = try await consumeAuthRequest(state: form.state, on: req.db) else {
            return try oauthError("invalid_request", "authorization session expired or unknown")
        }

        if let appleError = form.error, !appleError.isEmpty {
            return redirectWithError(
                redirectURI: pending.redirectURI,
                error: "access_denied",
                state: pending.clientState
            )
        }

        guard let idToken = form.idToken, !idToken.isEmpty else {
            return redirectWithError(
                redirectURI: pending.redirectURI,
                error: "access_denied",
                state: pending.clientState
            )
        }

        let serviceID = req.pilgrimConfig.appleWebServiceID
        let verifier = req.application.authServices.appleIdentityVerifier.allowingAudience(
            serviceID)
        let identity: AppleIdentity
        do {
            identity = try await verifier.verify(
                identityToken: idToken,
                bundleID: serviceID,
                rawNonce: pending.appleNonce
            )
        } catch {
            req.logger.warning("MCP Apple web verification failed: \(String(describing: error))")
            return redirectWithError(
                redirectURI: pending.redirectURI,
                error: "access_denied",
                state: pending.clientState
            )
        }

        let user = try await AuthStore.findOrCreateUser(appleSub: identity.subject, on: req.db)
        return try await issueCodeAndRedirect(
            userID: try user.requireID(),
            pending: pending,
            on: req.db
        )
    }

    // MARK: - Dev Approval (non-production only)

    @Sendable static func devApprove(_ req: Request) async throws -> Response {
        struct DevForm: Decodable {
            var state: String
            var devUser: String

            enum CodingKeys: String, CodingKey {
                case state
                case devUser = "dev_user"
            }
        }
        let form = try req.content.decode(DevForm.self)
        guard let pending = try await consumeAuthRequest(state: form.state, on: req.db) else {
            return try oauthError("invalid_request", "authorization session expired or unknown")
        }
        let devUser = form.devUser.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !devUser.isEmpty else {
            return try oauthError("invalid_request", "dev_user is required")
        }
        let user = try await AuthStore.findOrCreateUser(appleSub: "dev:\(devUser)", on: req.db)
        return try await issueCodeAndRedirect(
            userID: try user.requireID(),
            pending: pending,
            on: req.db
        )
    }

    // MARK: - Token Endpoint

    @Sendable static func token(_ req: Request) async throws -> Response {
        struct TokenRequest: Decodable {
            var grantType: String
            var code: String?
            var redirectURI: String?
            var clientID: String?
            var codeVerifier: String?
            var refreshToken: String?

            enum CodingKeys: String, CodingKey {
                case grantType = "grant_type"
                case code
                case redirectURI = "redirect_uri"
                case clientID = "client_id"
                case codeVerifier = "code_verifier"
                case refreshToken = "refresh_token"
            }
        }

        let body: TokenRequest
        do {
            if req.headers.contentType == .json {
                body = try JSONDecoder().decode(
                    TokenRequest.self, from: Data(buffer: req.body.data ?? ByteBuffer()))
            } else {
                body = try req.content.decode(TokenRequest.self)
            }
        } catch {
            return try oauthError("invalid_request", "malformed token request")
        }

        switch body.grantType {
        case "authorization_code":
            return try await exchangeAuthorizationCode(
                code: body.code,
                redirectURI: body.redirectURI,
                clientID: body.clientID,
                codeVerifier: body.codeVerifier,
                on: req.db
            )
        case "refresh_token":
            return try await rotateRefreshToken(
                refreshToken: body.refreshToken,
                clientID: body.clientID,
                on: req.db
            )
        default:
            return try oauthError("unsupported_grant_type", "unsupported grant_type")
        }
    }

    private static func exchangeAuthorizationCode(
        code: String?,
        redirectURI: String?,
        clientID: String?,
        codeVerifier: String?,
        on db: any Database
    ) async throws -> Response {
        guard let code, !code.isEmpty,
            let redirectURI, !redirectURI.isEmpty,
            let clientID, !clientID.isEmpty,
            let codeVerifier, !codeVerifier.isEmpty
        else {
            return try oauthError(
                "invalid_request",
                "code, redirect_uri, client_id, and code_verifier are required")
        }

        let codeHash = sha256Data(code)
        let now = Date()

        struct CodeRow: Decodable {
            var userId: UUID
            var clientId: String
            var redirectUri: String
            var codeChallenge: String
            var scope: String
        }

        let row: CodeRow? = try await db.transaction { tx in
            let sql = try PushOutbox.sqlDatabase(tx)
            return try await sql.raw(
                """
                UPDATE mcp_oauth_codes
                SET used_at = \(bind: now)
                WHERE code_hash = decode(\(bind: codeHash.base64EncodedString()), 'base64')
                  AND used_at IS NULL
                  AND expires_at > \(bind: now)
                RETURNING user_id AS "userId",
                          client_id AS "clientId",
                          redirect_uri AS "redirectUri",
                          code_challenge AS "codeChallenge",
                          scope
                """
            ).first(decoding: CodeRow.self)
        }

        guard let row,
            row.clientId == clientID,
            row.redirectUri == redirectURI
        else {
            return try oauthError("invalid_grant", "invalid or expired authorization code")
        }

        let computedChallenge = base64URL(sha256Data(codeVerifier))
        guard
            AppleIdentityTokenVerifier.constantTimeEquals(
                Data(computedChallenge.utf8),
                Data(row.codeChallenge.utf8)
            )
        else {
            return try oauthError("invalid_grant", "PKCE verification failed")
        }

        return try await mintTokenPair(
            userID: row.userId,
            clientID: row.clientId,
            scope: row.scope,
            on: db,
            now: now
        )
    }

    private static func rotateRefreshToken(
        refreshToken: String?,
        clientID: String?,
        on db: any Database
    ) async throws -> Response {
        guard let refreshToken, !refreshToken.isEmpty else {
            return try oauthError("invalid_request", "refresh_token is required")
        }
        let refreshHash = sha256Data(refreshToken)
        let now = Date()

        let newAccess = randomURLSafeToken(byteCount: 32)
        let newRefresh = randomURLSafeToken(byteCount: 32)
        let newAccessHash = sha256Data(newAccess)
        let newRefreshHash = sha256Data(newRefresh)
        let accessExpires = now.addingTimeInterval(accessTokenTTL)
        let refreshExpires = now.addingTimeInterval(refreshTokenTTL)

        struct RotatedRow: Decodable {
            var clientId: String
            var scope: String
        }

        let sql = try PushOutbox.sqlDatabase(db)
        let rotated = try await sql.raw(
            """
            UPDATE mcp_oauth_tokens
            SET access_token_hash = decode(\(bind: newAccessHash.base64EncodedString()), 'base64'),
                refresh_token_hash = decode(\(bind: newRefreshHash.base64EncodedString()), 'base64'),
                access_expires_at = \(bind: accessExpires),
                refresh_expires_at = \(bind: refreshExpires)
            WHERE refresh_token_hash = decode(\(bind: refreshHash.base64EncodedString()), 'base64')
              AND revoked_at IS NULL
              AND refresh_expires_at > \(bind: now)
              AND (\(bind: clientID)::text IS NULL OR client_id = \(bind: clientID))
            RETURNING client_id AS "clientId", scope
            """
        ).first(decoding: RotatedRow.self)

        guard let rotated else {
            return try oauthError("invalid_grant", "invalid or expired refresh token")
        }

        return try tokenJSONResponse(
            accessToken: newAccess,
            refreshToken: newRefresh,
            scope: rotated.scope
        )
    }

    private static func mintTokenPair(
        userID: UUID,
        clientID: String,
        scope: String,
        on db: any Database,
        now: Date
    ) async throws -> Response {
        let accessToken = randomURLSafeToken(byteCount: 32)
        let refreshToken = randomURLSafeToken(byteCount: 32)
        let accessHash = sha256Data(accessToken)
        let refreshHash = sha256Data(refreshToken)
        let accessExpires = now.addingTimeInterval(accessTokenTTL)
        let refreshExpires = now.addingTimeInterval(refreshTokenTTL)

        let sql = try PushOutbox.sqlDatabase(db)
        try await sql.raw(
            """
            INSERT INTO mcp_oauth_tokens (
                id, user_id, client_id, access_token_hash, refresh_token_hash,
                scope, access_expires_at, refresh_expires_at, created_at
            ) VALUES (
                \(bind: UUID()), \(bind: userID), \(bind: clientID),
                decode(\(bind: accessHash.base64EncodedString()), 'base64'),
                decode(\(bind: refreshHash.base64EncodedString()), 'base64'),
                \(bind: scope), \(bind: accessExpires), \(bind: refreshExpires), \(bind: now)
            )
            """
        ).run()

        return try tokenJSONResponse(
            accessToken: accessToken,
            refreshToken: refreshToken,
            scope: scope
        )
    }

    // MARK: - Helpers

    private struct PendingAuthRequest: Decodable {
        var clientID: String
        var redirectURI: String
        var codeChallenge: String
        var clientState: String?
        var scope: String
        var appleNonce: String
    }

    private static func consumeAuthRequest(
        state: String,
        on db: any Database
    ) async throws -> PendingAuthRequest? {
        let sql = try PushOutbox.sqlDatabase(db)
        return try await sql.raw(
            """
            DELETE FROM mcp_oauth_auth_requests
            WHERE state = \(bind: state) AND expires_at > now()
            RETURNING client_id AS "clientID",
                      redirect_uri AS "redirectURI",
                      code_challenge AS "codeChallenge",
                      client_state AS "clientState",
                      scope,
                      apple_nonce AS "appleNonce"
            """
        ).first(decoding: PendingAuthRequest.self)
    }

    private static func issueCodeAndRedirect(
        userID: UUID,
        pending: PendingAuthRequest,
        on db: any Database
    ) async throws -> Response {
        let code = randomURLSafeToken(byteCount: 32)
        let codeHash = sha256Data(code)
        let expiresAt = Date().addingTimeInterval(authCodeTTL)

        let sql = try PushOutbox.sqlDatabase(db)
        try await sql.raw(
            """
            INSERT INTO mcp_oauth_codes (
                code_hash, user_id, client_id, redirect_uri, code_challenge, scope, expires_at
            ) VALUES (
                decode(\(bind: codeHash.base64EncodedString()), 'base64'),
                \(bind: userID), \(bind: pending.clientID), \(bind: pending.redirectURI),
                \(bind: pending.codeChallenge), \(bind: pending.scope), \(bind: expiresAt)
            )
            """
        ).run()

        var components = URLComponents(string: pending.redirectURI)
        var items = components?.queryItems ?? []
        items.append(URLQueryItem(name: "code", value: code))
        if let clientState = pending.clientState, !clientState.isEmpty {
            items.append(URLQueryItem(name: "state", value: clientState))
        }
        components?.queryItems = items
        let target = components?.string ?? pending.redirectURI

        var headers = HTTPHeaders()
        headers.replaceOrAdd(name: .location, value: target)
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return Response(status: .found, headers: headers)
    }

    private static func redirectWithError(
        redirectURI: String,
        error: String,
        state: String?
    ) -> Response {
        var components = URLComponents(string: redirectURI)
        var items = components?.queryItems ?? []
        items.append(URLQueryItem(name: "error", value: error))
        if let state, !state.isEmpty {
            items.append(URLQueryItem(name: "state", value: state))
        }
        components?.queryItems = items
        var headers = HTTPHeaders()
        headers.replaceOrAdd(name: .location, value: components?.string ?? redirectURI)
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return Response(status: .found, headers: headers)
    }

    private static func buildAppleAuthorizeURL(
        serviceID: String,
        baseURL: URL,
        state: String,
        nonceHash: String
    ) -> String {
        var components = URLComponents(string: "https://appleid.apple.com/auth/authorize")!
        let callback = baseURL.appendingPathComponent("oauth/apple/callback").absoluteString
        components.queryItems = [
            URLQueryItem(name: "client_id", value: serviceID),
            URLQueryItem(name: "redirect_uri", value: callback),
            URLQueryItem(name: "response_type", value: "code id_token"),
            URLQueryItem(name: "response_mode", value: "form_post"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonceHash),
        ]
        return components.string ?? "https://appleid.apple.com/auth/authorize"
    }

    private static func consentPageHTML(
        clientName: String,
        appleAuthorizeURL: String,
        state: String,
        devLoginEnabled: Bool
    ) -> String {
        let escapedClient = WebModule.escapeHTML(clientName)
        let escapedURL = WebModule.escapeHTML(appleAuthorizeURL)
        let escapedState = WebModule.escapeHTML(state)
        let devSection =
            devLoginEnabled
            ? """
            <form method="post" action="/oauth/dev/approve" style="margin-top:16px;padding-top:16px;border-top:1px dashed var(--muted);">
              <input type="hidden" name="state" value="\(escapedState)">
              <label style="display:block;font-size:13px;color:var(--muted);margin-bottom:6px;">Dev Login (non-production only)</label>
              <input type="text" name="dev_user" value="dev-user" style="width:100%;box-sizing:border-box;padding:10px;border-radius:8px;border:1px solid var(--muted);margin-bottom:8px;">
              <button type="submit" style="width:100%;padding:10px;border-radius:10px;border:none;background:var(--accent);color:#fff;font-weight:600;cursor:pointer;">Dev 계정으로 연결</button>
            </form>
            """
            : ""

        return """
            <!doctype html>
            <html lang="ko">
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="robots" content="noindex">
            <title>Pilgrim Journal · AI 연결</title>
            <style>
            :root { color-scheme: light dark; --bg: #faf8f4; --fg: #2b2620; --muted: #6f665b;
                    --card: #ffffff; --accent: #8a5a2b; --apple-bg: #000000; --apple-fg: #ffffff; }
            @media (prefers-color-scheme: dark) {
              :root { --bg: #1c1a17; --fg: #f1ebe2; --muted: #b3a998; --card: #272420;
                      --accent: #d9a46b; --apple-bg: #ffffff; --apple-fg: #000000; } }
            body { margin: 0; background: var(--bg); color: var(--fg);
                   font: 16px/1.5 -apple-system, BlinkMacSystemFont, "Apple SD Gothic Neo", sans-serif; }
            main { max-width: 420px; margin: 0 auto; padding: 48px 16px; }
            section { background: var(--card); border-radius: 16px; padding: 24px; }
            h1 { font-size: 22px; margin: 0 0 8px; }
            p { margin: 0 0 16px; color: var(--muted); font-size: 15px; }
            a.apple { display: block; text-align: center; padding: 14px; border-radius: 12px;
                      text-decoration: none; font-weight: 600;
                      background: var(--apple-bg); color: var(--apple-fg); }
            </style>
            </head>
            <body>
            <main>
            <section>
            <h1>Pilgrim Journal 연결</h1>
            <p><strong>\(escapedClient)</strong>이(가) Pilgrim 앱에서 AI 연동을 허용한 기록(읽기 전용)을 조회할 수 있도록 Apple 계정으로 로그인합니다.</p>
            <a class="apple" href="\(escapedURL)">Apple로 계속하기</a>
            \(devSection)
            </section>
            </main>
            </body>
            </html>
            """
    }

    static func isAllowedRedirectURI(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
            let host = url.host?.lowercased()
        else { return false }
        if scheme == "https" { return !host.isEmpty }
        if scheme == "http" { return host == "localhost" || host == "127.0.0.1" }
        return false
    }

    static func sha256Data(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomURLSafeToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return base64URL(Data(bytes))
    }

    private static func tokenJSONResponse(
        accessToken: String,
        refreshToken: String,
        scope: String
    ) throws -> Response {
        let payload: MCPJSONValue = .object([
            "access_token": .string(accessToken),
            "token_type": .string("Bearer"),
            "expires_in": .int(Int(accessTokenTTL)),
            "refresh_token": .string(refreshToken),
            "scope": .string(scope),
        ])
        return try jsonResponse(payload, status: .ok)
    }

    private static func oauthError(_ error: String, _ description: String) throws -> Response {
        let payload: MCPJSONValue = .object([
            "error": .string(error),
            "error_description": .string(description),
        ])
        return try jsonResponse(payload, status: .badRequest)
    }

    private static func jsonResponse(
        _ value: MCPJSONValue,
        status: HTTPResponseStatus,
        cacheMaxAge: Int? = nil
    ) throws -> Response {
        let data = try value.encodedData(prettyPrinted: false)
        var headers = HTTPHeaders()
        headers.contentType = .json
        if let cacheMaxAge {
            headers.replaceOrAdd(name: .cacheControl, value: "public, max-age=\(cacheMaxAge)")
        } else {
            headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        }
        return Response(status: status, headers: headers, body: .init(data: data))
    }
}
