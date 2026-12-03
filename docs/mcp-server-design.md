# Pilgrim 원격 MCP 서버 설계 (Gemini 앱 연동)

> 상태: Phase 1–2 구현 (2026-12-02)
> 대상: 무료 포함 Pilgrim Journal 전체 사용자

## 1. 목표와 핵심 원칙

- **Gemini 웹(`gemini.google.com`) 및 모바일 앱**에서 필그림 사용자가 직접 쓴 글을 불러와 정리·검색·요약할 수 있도록 원격 **Streamable HTTP MCP (`/mcp`)**를 제공한다.
- **원본(Source of Truth)은 여전히 기기 로컬 + 개인 iCloud(CloudKit Private DB)**이다.
  - 서버(`server/`, Vapor + Postgres)에 올라가는 데이터는 **AI 조회 전용 단방향 미러(복제본)**이다.
  - 기본값은 **OFF(Opt-in)**이며, 사용자가 앱에서 **직접 선택한 유형(Kind)과 노트북(Notebook)**의 텍스트·메타데이터만 동기화한다(사진·첨부파일 제외).
  - 연동을 끄거나 유형/노트북을 해제하면 서버 미러본만 즉시 삭제되며, iCloud 원본에는 어떤 영향도 주지 않는다.
- **Sign in with Apple + OAuth 2.1 (PKCE S256)**으로 각 사용자의 데이터 격리를 보장한다.
- 무료 포함 **전체 사용자**에게 제공한다(구독 게이트 없음).

---

## 2. 전체 흐름

```
[Pilgrim iOS/macOS 앱]
  │  (사용자가 설정 → "AI(Gemini) 연동"에서 유형/노트북 선택)
  │  PUT /api/v1/mcp/sync  (Bearer: 기존 앱 Sign in with Apple JWT)
  ▼
[Pilgrim Server (Vapor + Postgres)]
  │  mcp_settings / mcp_kind_catalog / mcp_entries (user_id 격리)
  │  mcp_oauth_clients / mcp_oauth_auth_requests / mcp_oauth_codes / mcp_oauth_tokens
  ▲
  │  1) OAuth 2.1 Discovery + Dynamic Client Registration
  │  2) /oauth/authorize → Sign in with Apple Web 로그인 → /oauth/token (PKCE S256)
  │  3) POST /mcp (Streamable HTTP, Authorization: Bearer <mcp_access_token>)
[Gemini 웹 / 모바일 앱]
```

---

## 3. Postgres 스키마 (`0008_CreateMCPTables`)

모든 사용자 소유 테이블은 `users(id) ON DELETE CASCADE`를 가지므로 기존 계정 삭제(`DELETE /api/v1/me`) 시 미러 글과 OAuth 세션이 트랜잭션 안에서 자동 삭제된다.

| 테이블 | 용도 | 주요 컬럼 |
| :--- | :--- | :--- |
| `mcp_settings` | 사용자별 연동 ON/OFF 및 선택 범위 | `user_id (PK)`, `enabled`, `allowed_kinds (jsonb)`, `allowed_notebooks (jsonb)`, `include_unassigned_notebook`, `last_synced_at`, `updated_at` |
| `mcp_kind_catalog` | 커스텀 유형 이름 매핑 | `(user_id, kind_id) PK`, `name`, `updated_at` |
| `mcp_entries` | 선택된 글의 읽기 전용 미러 | `(user_id, entry_id) PK`, `kind_id`, `kind_name`, `notebook_name`, `title`, `body`, `occurred_at`, `original_time_zone`, `tags (jsonb)`, `is_starred`, `is_pinned`, `details (jsonb)`, `entry_updated_at`, `synced_at` |
| `mcp_oauth_clients` | RFC 7591 동적 등록 OAuth 클라이언트 | `client_id (PK)`, `client_name`, `redirect_uris (jsonb)`, `created_at` |
| `mcp_oauth_auth_requests` | 진행 중인 Apple Web 로그인 상태 | `state (PK)`, `client_id`, `redirect_uri`, `code_challenge`, `code_challenge_method`, `client_state`, `scope`, `apple_nonce`, `expires_at` |
| `mcp_oauth_codes` | 일회용 인가 코드 (5분 만료) | `code_hash (PK)`, `user_id`, `client_id`, `redirect_uri`, `code_challenge`, `scope`, `expires_at`, `used_at` |
| `mcp_oauth_tokens` | OAuth 액세스(1시간) / 리프레시(90일) 토큰 해시 | `id (PK)`, `user_id`, `client_id`, `access_token_hash (UNIQUE)`, `refresh_token_hash (UNIQUE)`, `scope`, `access_expires_at`, `refresh_expires_at`, `revoked_at`, `created_at` |

인덱스:
- `mcp_entries_user_occurred_idx ON mcp_entries (user_id, occurred_at DESC, entry_id)`
- `mcp_entries_user_kind_idx ON mcp_entries (user_id, kind_id)`
- `mcp_entries_user_notebook_idx ON mcp_entries (user_id, notebook_name)`
- `mcp_oauth_tokens_user_idx ON mcp_oauth_tokens (user_id)`

---

## 4. 앱 동기화 API (`/api/v1/mcp/*`, 기존 앱 JWT 인증)

1. **`GET /api/v1/mcp/status`**
   - 현재 `enabled`, `allowedKinds`, `allowedNotebooks`, `includeUnassignedNotebook`, `syncedEntryCount`, `lastSyncedAt`, `connectedClientsCount`, `mcpEndpointURL` 반환.
2. **`PUT /api/v1/mcp/sync`**
   - 단방향 미러 동기화 (`mode`: `"full"` | `"incremental"`).
   - `enabled == false`면 사용자의 `mcp_entries`·`mcp_kind_catalog`를 즉시 비우고 `enabled = false` 저장.
   - `mode == "full"`: `upserts`를 반영하고, 요청에 포함되지 않은 기존 `mcp_entries`는 삭제(범위 변경 시 깔끔한 정합성 유지).
   - `mode == "incremental"`: `upserts` 반영 + `deletedEntryIDs` 삭제.
3. **`DELETE /api/v1/mcp/data`**
   - 사용자의 모든 `mcp_entries`, `mcp_kind_catalog` 즉시 삭제, `enabled = false`.
   - `?revokeTokens=true`면 발급된 `mcp_oauth_tokens`도 모두 철회.
4. **`GET /api/v1/mcp/connections`** / **`DELETE /api/v1/mcp/connections/:id`**
   - 연결된 AI 클라이언트(Gemini 등) 목록 조회 및 개별 연결 해제(토큰 철회).

---

## 5. OAuth 2.1 + Sign in with Apple Web Flow

- **Discovery (RFC 9728 & RFC 8414)**
  - `GET /.well-known/oauth-protected-resource` (및 `/.well-known/oauth-protected-resource/mcp`)
  - `GET /.well-known/oauth-authorization-server`
- **Dynamic Client Registration (RFC 7591)**
  - `POST /oauth/register` — HTTPS 또는 localhost `redirect_uris` 검증 후 `client_id` 발급.
- **Authorization + Sign in with Apple Web**
  - `GET /oauth/authorize` — PKCE `S256` 필수 검증 후 Sign in with Apple 웹 인증 화면 제공.
    - Apple Services ID 환경변수: `APPLE_WEB_SERVICE_ID` (기본 `com.dhouse.PilgrimJournal.web`).
    - Callback URL: `<PUBLIC_BASE_URL>/oauth/apple/callback` (`response_mode=form_post`, `response_type=code id_token`).
  - `POST /oauth/apple/callback` — Apple `id_token` 서명·`aud`·`nonce` 검증 후 `users` 조회/생성, 일회용 인가 코드 발급 후 클라이언트의 `redirect_uri`로 `302` 리다이렉트.
  - 개발/테스트 환경(`DEV_LOGIN_ENABLED=true`, 프로덕션에서는 `AppConfig.validate()`가 차단)에서만 `POST /oauth/dev/approve`로 로컬 테스트 지원.
- **Token Exchange & Rotation**
  - `POST /oauth/token` — `authorization_code` (PKCE `S256` 검증 + 일회용 코드 소비) 및 `refresh_token` 회전 지원.

---

## 6. Streamable HTTP MCP (`/mcp`)

- `POST /mcp`
  - `Authorization: Bearer <mcp_access_token>` 필수. 미인증 시 `401 Unauthorized` + `WWW-Authenticate: Bearer resource_metadata="<PUBLIC_BASE_URL>/.well-known/oauth-protected-resource"` 반환.
  - JSON-RPC 2.0 처리: `initialize`, `notifications/initialized` (`202 Accepted`), `ping`, `tools/list`, `tools/call`.
  - 제공 툴 (로컬 `PilgrimMCP`와 동일한 6개 읽기 전용 툴):
    1. `list_catalog`
    2. `list_entries`
    3. `search_entries`
    4. `get_entries`
    5. `list_prayer_topics`
    6. `get_journal_stats`
- `GET /mcp` → `405 Method Not Allowed` (Stateless Streamable HTTP)
- `DELETE /mcp` → `204 No Content`

---

## 7. 운영 설정 (배포 전 체크리스트)

1. Apple Developer Console에서 Sign in with Apple **Services ID** 생성 (예: `com.dhouse.PilgrimJournal.web`), 도메인 `pilgrim.delight-house.org` 및 Return URL `https://pilgrim.delight-house.org/oauth/apple/callback` 등록.
2. Mac Mini `server/.env.prod`에 `APPLE_WEB_SERVICE_ID=com.dhouse.PilgrimJournal.web` 추가.
3. Cloudflare Tunnel에서 `/mcp`, `/oauth/*`, `/.well-known/*` 경로가 기존처럼 `api` 컨테이너(`127.0.0.1:3100`)로 전달되는지 확인.
