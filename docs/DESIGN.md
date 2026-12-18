# Relativity Architecture & Protocol Design

> **Status**: Phases 0–3 (`relativityd`, `RelativityCore`, and `Relativity` Multiplatform App) complete; ready for Phase 4 production hardening  
> **Scope**: Peer-to-peer Rust ACP Daemon (`relativityd`) + Tailscale + Native Apple Multiplatform Clients (`macOS` / `iPadOS` / `iOS`)

---

## 1. Background, Goals, and Core Decisions

### 1.1 Background & Evolution
The earlier v1 prototype relied on hooking the official Antigravity Desktop app (`hooks.json` + `transcript.jsonl`). Because the desktop app exposes no external session-control RPC, `Idle` sessions could not be resumed remotely, new sessions could not be created or canceled from mobile, and remote SSH hosts fell back to an unstable web PWA.

**Relativity** drops desktop app coupling entirely and evolves the repository in place:
- Remove `agy-plugin/` and desktop transcript watchers (`watcher.rs`, `transcript.rs`);
- Evolve `bridge/` into `daemon/` (`relativityd`, peer-to-peer Rust ACP daemon);
- Evolve `ios/` into `apple/` (unified macOS + iPadOS + iOS SwiftUI multiplatform app + `RelativityCore`).

### 1.2 Confirmed Architectural Decisions
1. **Peer-to-Peer, Zero Single Point of Failure**:
   Every execution host (local Mac and any number of Linux SSH servers) runs the **identical `relativityd` binary**. Hosts are fully independent peers with no central hub or cascading relay; closing a MacBook lid never interrupts iPhone/iPad control over remote Linux hosts.
2. **Network Assumptions**:
   All clients and hosts sit on the same **Tailscale** tailnet. Preferred transport is Tailscale MagicDNS + `tailscale serve` (automatic TLS `wss://`), with direct `ws://` over Tailscale `100.64.0.0/10` IPv4 as a seamless fallback.
3. **End-to-End ACP v1**:
   - **Downstream**: `relativityd` supervises `agy acp --process-per-session` over `stdio` (standard ACP v1 JSON-RPC 2.0).
   - **Upstream**: `relativityd` exposes **ACP over WebSocket** plus a minimal `x-relativity/*` namespace and `_meta` fields for multi-client multiplexing, permission arbitration, two-tier subscriptions, and cursor-based reconnects.
4. **Session-Level Harness + Turn-Level Dynamic Config**:
   - **Session-Level Harness**: Selected when creating a conversation (immutable for the session lifetime). The reserved `codex` harness connects to the host's existing Codex App Server and uses its thread IDs. Other harnesses such as `agy` use ACP over stdio. When only one harness is available on a host, the UI hides the picker automatically.
   - **Turn-Level Dynamic Config**: Mid-conversation changes to `model`, `thought_level`, and `mode` use standard ACP `session/set_config_option` and `session/set_mode`. Client pickers are 100% data-driven from server-returned `configOptions`.
5. **Domain Model & Three-Tier Source of Truth**:
   - A **Workspace** (Project) strictly belongs to **one unique Host** and holds an **ordered list of directories** (`directories: [WorkspaceDirectory]`), avoiding distributed file-sync complexity. Workspace-free conversations live in global **Chats**.
   - Creating a conversation inside a Workspace offers **`local` mode** (accesses all workspace directories via ACP `cwd` + `additionalDirectories`) or **`worktree` mode** (strictly bound to a **single Git repository** inside the workspace via a daemon-managed `git worktree`).

| Tier | Contents | Source of Truth & Storage | Sync & Offline Semantics |
| :--- | :--- | :--- | :--- |
| **1. Host Credentials** | `HostProfile` (`hostId`, `displayName`, `endpointURL`, Bearer `token`) | **iCloud Keychain** (`kSecAttrSynchronizable = true`) | E2E encrypted; pair once, sync across Mac/iPad/iPhone; offline QR bundle export fallback |
| **2. Workspace Topology** | `WorkspaceRecord[]` (`id`, `hostId`, `directories[]`, `displayName`, `defaultExecutionMode`, `pinned`, `sortOrder`) + `defaultChatHostId` | **iCloud KVS (`NSUbiquitousKeyValueStore`)** | Zero backend; workspace tree remains visible even when its host is offline (upgradable to CloudKit Private DB) |
| **3. Conversations & Streams** | `Conversation` (`sessionId`, `sessionKind`, `harnessId`, `workspaceId`, `executionMode`, `cwd`, `runState`) and event log | **Native harness** for the transcript and model context | SQLite WAL caches messages and owns local workspace links and approval state. Apple clients keep a local tail outside iCloud. |

6. **Layered MCP / Skills / Rules / Plugins Governance**:
   - **Runtime reuse**: `agy acp` natively loads each host's `~/.gemini/`, `~/.agents/skills/`, and workspace customizations. Nothing is duplicated into iCloud.
   - **Control split**: `relativityd` exposes unified `x-relativity/admin.*` and `/api/v2/admin/*` endpoints wrapping `agy mcp` / `agy plugin` and local skill scanning. Native Apple `HostDetailView` provides lightweight inventory views and enable/disable toggles; heavy CRUD, Markdown editing, logs, and worktree cleanup live in the daemon's embedded single-file Web Admin Console (`GET /admin`).

### 1.3 System Architecture

```mermaid
flowchart TB
    subgraph Apple["Apple Multiplatform Clients (SwiftUI + RelativityCore)"]
        MAC["macOS App (Per-Host Windows + MenuBar)"]
        IPAD["iPadOS App (NavigationSplitView)"]
        IOS["iOS App (Attention + Chats + Workspaces)"]
        KC["iCloud Keychain (HostProfile + Token)"]
        KVS["iCloud KVS (Workspace Topology + Default Chat Host)"]
        MAC -.-> KC
        IPAD -.-> KC
        IOS -.-> KC
        MAC -.-> KVS
        IPAD -.-> KVS
        IOS -.-> KVS
    end

    subgraph HostA["Host A: macOS (Tailscale)"]
        DA["relativityd (Rust)\nSQLite WAL · WS Mux · CAS Arbiter"]
        AGYA["agy acp --process-per-session"]
        DA <-->|"ACP v1 (stdio JSON-RPC)"| AGYA
    end

    subgraph HostB["Host B: Linux SSH / GPU Server (Tailscale)"]
        DB["relativityd (Rust)\nSame Single Binary (systemd --user)"]
        AGYB["agy acp --process-per-session\n(future: auto-probe codex / claude ACP)"]
        DB <-->|"ACP v1 (stdio JSON-RPC)"| AGYB
    end

    Apple <-->|"ACP over WSS + relativitySeq + x-relativity/*"| DA
    Apple <-->|"ACP over WSS + relativitySeq + x-relativity/*"| DB
```

---

## 2. Phase 0 Empirical Baseline (`agy acp` v1.5.25)

Live subprocess probing against `agy 1.5.25` (`Antigravity ACP Server 1.5.25`) with `agy acp --process-per-session` established the following hard protocol baseline:

### 2.1 Capabilities & Session Lifecycle
- **`initialize`**:
  - Returns `protocolVersion: 1`, `agentInfo: { name: "Antigravity ACP Server", version: "1.5.25" }`.
  - `agentCapabilities.sessionCapabilities` supports `list`, `load`, `resume`, `close`, `fork`, and `additionalDirectories`.
  - `agentCapabilities.promptCapabilities` supports `image: true`, `embeddedContext: true`, and `audio: false`.
  - `authMethods` lists `oauth-personal`, `oauth-business`, `gemini-api-key`, and `agent-platform`.
- **Model availability**:
  - Passing custom `clientInfo.name` still returns the full catalog of **20 models** (Gemini 4 Neon / Carbon / Hydrogen, Orchestrator, and Claude Opus 5.5 / Sonnet 5.5).
- **`session/list`**:
  - Lists pre-existing CLI conversations (`sessionId`, `cwd`, `title`, `updatedAt`, `nextCursor`), allowing immediate takeover of legacy terminal sessions.

### 2.2 `configOptions` as Single Source of Truth
- `session/new`, `session/resume`, and `session/load` all return structured `configOptions`:
  1. `id: "model"` (`category: "model"`, `type: "select"`)
  2. `id: "thought_level"` (`category: "thought_level"`, `type: "select"`, e.g. `low` / `medium` / `high` / `xhigh`)
  3. `id: "mode"` (`category: "mode"`, `type: "select"`, `default` / `accept-edits` / `auto` / `plan`)
- **Cross-option linkage**: Calling `session/set_config_option` to switch `model` (e.g. `gemini-4-neon` → `gemini-4-carbon`) immediately returns the updated `configOptions` array (automatically pruning unsupported levels like `xhigh`). Clients simply overwrite local options with the response.

### 2.3 Three Critical Implementation Gotchas

1. **JSON-RPC `RpcId` must support both `String | Integer`**:
   Downstream `session/request_permission` requests use **string** IDs (observed: `"jetski-acp-front:3"`), whereas client-originated calls typically use integers. Both Rust and Swift `RpcId` types must model `Int(i64) | Str(String)`.
2. **Permission response requires nested `outcome`**:
   Downstream sends options such as:
   ```json
   "options": [
     { "optionId": "allow", "name": "Allow", "kind": "allow_once" },
     { "optionId": "deny", "name": "Deny", "kind": "reject_once" }
   ]
   ```
   The response must wrap `outcome` inside `result.outcome`:
   ```json
   {
     "jsonrpc": "2.0",
     "id": "jetski-acp-front:3",
     "result": {
       "outcome": {
         "outcome": "selected",
         "optionId": "allow"
       }
     }
   }
   ```
3. **`session/resume` vs. `session/load`**:
   - `session/resume`: Emits **0 replay notifications**; ideal for daemon restart recovery or when the client already holds cached history.
   - `session/load`: Replays full historical `session/update` notifications (`user_message_chunk`, `tool_call`, `agent_message_chunk`, etc.) before returning; ideal for importing old CLI sessions or rebuilding after `resyncRequired`.

### 2.4 Observed `session/update` Variants
- `available_commands_update` (slash commands and skills)
- `session_info_update` (auto-generated `title`)
- `usage_update` (context window `used` / `size`)
- `user_message_chunk` (during `session/load` replay)
- `agent_thought_chunk`
- `agent_message_chunk`
- `tool_call` / `tool_call_update` (`status`: `pending` → `in_progress` → `completed` / `failed`, with `toolCallId`, `name`, `kind`, `title`, `rawInput`, `rawOutput`, `content`, diffs)
- `plan`

---

## 3. Wire Protocol (ACP over WebSocket + `x-relativity/*`)

### 3.1 HTTP & WebSocket Endpoints
- Default bind: `127.0.0.1:9420` (paired with `tailscale serve --bg http://127.0.0.1:9420` for `wss://<host>.<tailnet>.ts.net`), or `0.0.0.0:9420` for direct Tailscale IPv4 access.
- Endpoints:
  - `GET /healthz`: Unauthenticated liveness check (`200 OK`).
  - `GET /api/v2/info`: Bearer-authenticated host metadata for pairing verification.
  - `GET /ws/v2`: WebSocket upgrade accepting `Authorization: Bearer <token>` or a first-frame `x-relativity/auth` request within 5 seconds.
  - `GET /admin`: Embedded single-file Web Admin Console (`include_str!`), authenticated via Bearer token.
  - `/api/v2/admin/*`: REST mirror of admin inventory, toggles, and worktree management.

### 3.2 Non-Intrusive Sequence Injection (`_meta`)
Every `session/update` persisted and broadcast by `relativityd` injects a monotonic per-session sequence number and timestamp into `params._meta`:

```json
{
  "jsonrpc": "2.0",
  "method": "session/update",
  "params": {
    "sessionId": "c7951314-e69e-479a-87c8-2f6fe98ba499",
    "update": {
      "sessionUpdate": "agent_message_chunk",
      "content": { "type": "text", "text": "PROBE_OK" }
    },
    "_meta": {
      "relativitySeq": 148,
      "ts": "2026-12-06T08:29:15Z"
    }
  }
}
```
Standard ACP parsers ignore `_meta` cleanly, while Relativity clients track `lastAppliedSeq` for idempotent deduplication and delta reconnects.

### 3.3 Two-Tier Subscription Model
1. **Connection-level light subscription (always on)**:
   Connected clients automatically receive lightweight control-plane broadcasts across all sessions on that host:
   - `x-relativity/session.summaryChanged`
   - `x-relativity/permission.requested`
   - `x-relativity/permission.resolved`
2. **Session history on demand**
   - Apple clients subscribe with `paged: true` and `cacheFirst: true` on open, reconnect and Reload Session. They display the local and daemon caches first. When the reply advertises `canRefresh`, they request `x-relativity/session.refresh`. The response includes `history`, pending approvals and the session sequence. A fresh page contains up to 30 messages in ascending order, targeting 256 KiB. Large text and tool payloads have a preview and a separate detail request.
   - Use `before: olderCursor` or `after: newerCursor` to extend the visible range. These reads never advance the live cursor. Positions are signed and scoped to a snapshot generation. A Codex resume can replace that generation. Older Codex items or turns are fetched when the local range runs out.
   - A committed change produces one `session.historyChanged` notification per subscriber until its next sync read. The server rearms the notification before reading the SQLite snapshot. A racing change is included in the response or triggers another notification. A client reads `afterSeq: throughSeq` and merges complete rows by ID and revision when `delta` is true. A newer generation or an oversized gap returns a fresh tail instead.
   - Clients without `paged` retain the event replay protocol and its `resyncRequired` response. Both modes use `session.unsubscribe` on exit.

**Transcript ownership.** The harness owns the conversation and the context used for each turn. Relativity sends the new input to the native session. Cached messages never enter a prompt as reconstructed history. Local sequence numbers only order cache changes.

- Codex resumes the shared thread even if it is already attached. The latest snapshot replaces divergent cached history, and older pages are fetched from the native cursor. A turn ID and item ID identify a message within its thread. The final item supersedes streamed text.
- ACP requires `loadSession`. A load stages the matching notifications in a temporary file and publishes them in one SQLite transaction at the response boundary. Live updates after the response follow the replay. Refreshing a busy session returns an error so an ongoing turn can continue. A rejected prompt triggers a refresh without resending the input.
- A failed refresh leaves the previous cache available with a retry action. A successful empty history clears the transcript. Equivalent snapshots keep existing positions. Clients receive live changes that their harness emits. External changes without notifications become visible on the next successful refresh.

### 3.4 `x-relativity/*` Extension Methods & Notifications

| Direction | Method | Key Fields | Purpose |
| :--- | :--- | :--- | :--- |
| C → D | `x-relativity/auth` | `{ token }` | First-frame WebSocket auth fallback |
| C → D | `x-relativity/host.info` | `{}` | Returns `hostId`, `hostName`, `os`, `arch`, `daemonVersion`, `harnesses[]`, `workspaceRoots[]`, `scratchDir` |
| C → D | `x-relativity/workspaces.browse` | `{ path? }` | Safe directory browser with `isGitRepo` and `currentBranch` probing |
| C → D | `x-relativity/sessions.list` | `{ includeClosed? }` | Lists all persisted sessions and active `pendingApprovals` |
| C → D | `x-relativity/session.subscribe` | `{ sessionId, paged?, afterSeq? }` | Subscribe and return the initial snapshot or delta |
| C → D | `x-relativity/session.history` | `{ sessionId, before?, after?, afterSeq?, limit? }` | Read older, newer or changed messages using one cursor |
| C → D | `x-relativity/session.message` | `{ sessionId, id }` | Fetch the complete message |
| D → C | `x-relativity/session.historyChanged` | `{ sessionId }` | Request an incremental sync |
| C → D | `x-relativity/session.unsubscribe` | `{ sessionId }` | Unsubscribes from full stream |
| C → D | `x-relativity/permission.respond` | `{ approvalId, sessionId, optionId }` | Submits approval decision to atomic CAS arbiter |
| C → D | `x-relativity/workspace.gitDiff` | `{ cwd }` | Returns `git status --porcelain` and unified diff |
| C → D | `x-relativity/workspace.readFile` | `{ cwd, path, startLine?, endLine? }` | Bounded read-only file slice inside workspace root |
| C → D | `x-relativity/worktree.list` | `{ workspaceId?, sourceRepoPath? }` | Lists managed worktrees with dirty status and branch metadata |
| C → D | `x-relativity/worktree.cleanup` | `{ sessionId, deleteBranch?, force? }` | Removes managed worktree; rejects dirty trees unless `force: true` |
| C → D | `x-relativity/admin.inventory` | `{}` | Lists host MCP servers, plugins, and skills |
| C → D | `x-relativity/admin.toggle` | `{ kind: "mcp" \| "plugin", name, enabled }` | Enables/disables an MCP server or plugin via `agy` CLI |
| D → C | `x-relativity/session.summaryChanged` | `{ session }` | Light broadcast on title, `runState`, or config updates |
| D → C | `x-relativity/permission.requested` | `{ approvalId, sessionId, toolCall, options, createdAt }` | Global alert for pending tool approval |
| D → C | `x-relativity/permission.resolved` | `{ approvalId, sessionId, optionId, resolvedBy }` | Global dismissal once any client resolves the approval |

### 3.5 Standard ACP v1 Pass-Through & `session/new` Routing
- `session/new` inspects `params._meta = { harnessId, sessionKind, workspaceId?, executionMode?, sourceRepoPath?, baseRef? }` and routes across three paths:
  1. **`sessionKind == "chat"`**: `cwd = ~/.local/share/relativity/scratch`, `additionalDirectories = []`.
  2. **`sessionKind == "workspace"` + `executionMode == "local"`**: `cwd = directories[0]`, `additionalDirectories = directories[1..]` (full multi-directory workspace access).
  3. **`sessionKind == "workspace"` + `executionMode == "worktree"`**: Validates `sourceRepoPath` is a Git repo → creates `~/.local/share/relativity/worktrees/<repo_slug>/<short_id>` on branch `relativity/<short_id>` from `baseRef` (default `HEAD`) → `cwd = <wt_path>`, `additionalDirectories = []`.
- `session/list`, `session/load`, `session/resume`, `session/close`, `session/fork`
- `session/prompt` (supports text, base64 images, embedded context, and mid-turn steering)
- `session/cancel` (cancels turn and clears pending approvals)
- `session/set_mode`, `session/set_config_option`

### 3.6 Multi-Client Permission Arbitration (First-Responder Wins)

```mermaid
sequenceDiagram
    participant Agy as agy acp (stdio)
    participant Daemon as relativityd
    participant Mac as macOS Client
    participant Phone as iOS Client

    Agy->>Daemon: RPC Request (id="jetski-acp-front:3"): session/request_permission
    Daemon->>Daemon: Create approvalId=ap_42 in SQLite (status=pending)
    par Global push to all connected clients
        Daemon->>Mac: Notify: x-relativity/permission.requested (ap_42)
        Daemon->>Phone: Notify: x-relativity/permission.requested (ap_42)
    end
    Phone->>Daemon: RPC: x-relativity/permission.respond (ap_42, optionId="allow")
    Daemon->>Daemon: Atomic CAS: pending -> resolved (winner=iOS)
    Daemon->>Agy: RPC Response (id="jetski-acp-front:3"): { outcome: { outcome: "selected", optionId: "allow" } }
    par Dismiss prompt on all clients
        Daemon->>Mac: Notify: x-relativity/permission.resolved (ap_42, allow)
        Daemon->>Phone: Notify: x-relativity/permission.resolved (ap_42, allow)
    end
    opt If macOS also submits deny moments later
        Mac->>Daemon: RPC: x-relativity/permission.respond (ap_42, optionId="deny")
        Daemon-->>Mac: Response: { applied: false, reason: "alreadyResolved" }
    end
```

---

## 4. Rust Daemon Design (`daemon/`)

### 4.1 Crate & Dependencies
Package `relativityd` (`daemon/Cargo.toml`):
- Core runtime: `tokio`, `axum` (`ws`, `macros`), `futures-util`, `tower-http`, `serde`, `serde_json`, `clap`, `tracing`, `qrcode`, `percent-encoding`, `uuid`, `chrono`, `thiserror`
- Storage & config: `rusqlite` (`bundled` feature, WAL mode, zero system deps), `toml`
- Loose JSON-RPC codec: Preserves `RpcId::Int(i64) | RpcId::Str(String)` and arbitrary ACP extensions (`_meta.antigravity`, `usage_update`, etc.) without brittle schema rejection.

### 4.2 Module Layout
```text
daemon/src/
├── main.rs              # CLI entry: run / pair / service install|uninstall
├── config.rs            # daemon.toml, persistent host_id & token, QR banner, Tailscale DNSName probe
├── harness/
│   ├── mod.rs
│   └── registry.rs      # Harness registry & PATH probing (MVP: agy; extensible to codex / claude)
├── acp/
│   ├── mod.rs
│   ├── codec.rs         # JSON-RPC 2.0 codec (RpcId::Int | RpcId::Str) & permission outcome builders
│   └── supervisor.rs    # Downstream ACP process pool, auto-initialize, crash recovery & session/resume
├── store/
│   ├── mod.rs
│   └── sqlite.rs        # SQLite WAL store: sessions, session_events, pending_approvals
├── mux/
│   ├── mod.rs
│   ├── hub.rs           # Multi-client router, two-tier subscriptions, replay barrier, backpressure drop
│   └── arbiter.rs       # Atomic CAS permission arbiter
├── workspace/
│   ├── mod.rs
│   ├── fs.rs            # Directory browser (with Git probe), boundary-checked readFile, git diff
│   └── worktree.rs      # Managed git worktree creation, listing, dirty check & safe cleanup
├── admin/
│   ├── mod.rs
│   ├── agy_cli.rs       # Wraps agy mcp / agy plugin CLI & scans ~/.agents/skills + ~/.gemini/
│   ├── console.rs       # include_str! embedded admin web UI
│   └── console.html     # Single-file HTML/JS console served at GET /admin
└── transport/
    ├── mod.rs
    └── ws.rs            # Axum HTTP + WS + /api/v2/admin/* + /admin, Bearer auth, 15s Ping heartbeat
```

### 4.3 SQLite Schema (`~/.local/share/relativity/state.db`)

```sql
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;

CREATE TABLE IF NOT EXISTS sessions (
    session_id TEXT PRIMARY KEY,
    harness_id TEXT NOT NULL DEFAULT 'agy',
    session_kind TEXT NOT NULL DEFAULT 'workspace', -- 'workspace' | 'chat'
    workspace_id TEXT,                               -- Linked iCloud WorkspaceRecord.id
    execution_mode TEXT NOT NULL DEFAULT 'local',    -- 'local' | 'worktree'
    cwd TEXT NOT NULL,
    additional_directories_json TEXT,                -- JSON array for local multi-dir sessions
    source_repo_path TEXT,                           -- Original Git repo path for worktree sessions
    worktree_branch TEXT,                            -- Created branch (relativity/<short_id>)
    worktree_base_ref TEXT,                          -- Base ref (e.g. HEAD / main)
    title TEXT NOT NULL DEFAULT 'New Conversation',
    config_options_json TEXT,                        -- Latest configOptions snapshot
    modes_json TEXT,                                 -- Latest modes snapshot
    run_state TEXT NOT NULL DEFAULT 'idle',          -- 'idle' | 'running' | 'waitingApproval' | 'crashed'
    latest_seq INTEGER NOT NULL DEFAULT 0,
    closed INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(updated_at DESC);

CREATE TABLE IF NOT EXISTS session_events (
    session_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    ts TEXT NOT NULL,
    method TEXT NOT NULL,
    payload_json TEXT NOT NULL,
    PRIMARY KEY (session_id, seq)
);

CREATE TABLE IF NOT EXISTS pending_approvals (
    approval_id TEXT PRIMARY KEY,
    session_id TEXT NOT NULL,
    upstream_rpc_id_json TEXT NOT NULL,              -- Preserves original RpcId (string or integer)
    tool_name TEXT NOT NULL,
    tool_call_json TEXT NOT NULL,
    options_json TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',          -- 'pending' | 'resolved' | 'canceled'
    resolved_option_id TEXT,
    resolved_by TEXT,
    created_at TEXT NOT NULL,
    resolved_at TEXT
);

CREATE INDEX IF NOT EXISTS idx_approvals_pending ON pending_approvals(status, session_id);
```

The daemon records the projected message and raw ACP event in the same transaction. The `messages` table indexes positions, revisions and tool IDs. The `history_state` table stores usage, commands, the native cursor and the last replacement sequence. Upgrades rebuild from retained raw events once. Subsequent event pruning preserves the projection. Deleting the session removes both. ACP refresh can require a full upstream read. The Apple client still reads the projected messages in pages.

**Operational Guarantees**:
- **Pre-upsert event safety**: `upsert_session` and `append_event` reconcile `MAX(seq)` from `session_events` so initial `available_commands_update` events emitted during `session/new` never collide with subsequent turns.
- **Anti-orphan worktree tracking**: Because worktrees reside under `~/.local/share/relativity/worktrees/...`, persisting `workspace_id` and `source_repo_path` keeps worktree sessions anchored to their parent Workspace.
- **Startup recovery**: On daemon restart, stale `running` / `waitingApproval` sessions reset to `idle` and stale `pending` approvals transition to `canceled`. The next prompt automatically issues `session/resume` on a freshly spawned ACP process.

### 4.4 Service Installation & Keep-Alive
- **macOS**: `relativityd service install` writes `~/Library/LaunchAgents/com.relativity.daemon.plist` (`KeepAlive = true`, `RunAtLoad = true`) and loads it via `launchctl`.
- **Linux**: Writes `~/.config/systemd/user/relativityd.service` (`Restart=always`), enables it via `systemctl --user`, and reminds users to run `loginctl enable-linger $USER`.

---

## 5. Multi-Host Pairing, Workspace Topology, and iCloud Sync

### 5.1 Idempotent Pairing URI
Each daemon persists a UUID v4 `host_id` in `~/.config/relativity/host_id` and renders:
```text
relativity://pair?v=2&id=<host_id>&name=<url_encoded_hostname>&url=<url_encoded_ws_url>&token=<token>
```
Re-scanning a host with the same `host_id` updates its `endpointURL` and `token` in place (supporting seamless token rotation without duplicate host cards).

### 5.2 Two-Layer iCloud Sync
1. **iCloud Keychain (`HostKeychainStore`)**:
   - Shared Keychain Access Group with `kSecAttrSynchronizable = true`.
   - Stores `hosts.manifest` and per-host `token.<hostId>`, merging by `updatedAt` with 30-day soft-delete tombstones.
   - Includes an encrypted multi-host QR export fallback for devices without iCloud.
2. **iCloud KVS (`NSUbiquitousKeyValueStore` → `WorkspaceTopologyStore`)**:
   - Stores `workspaces.v2` (`WorkspaceRecord` entries):
     - `id: UUID`
     - `hostId: UUID` (unique owning host)
     - `directories: [WorkspaceDirectory]` (`path: String`, `alias: String?`; `directories[0]` is primary; `isGitRepo` / `currentBranch` probed live by daemon)
     - `displayName: String`, `accentColor: String`, `icon: String`, `pinned: Bool`, `sortOrder: Int`
     - `defaultExecutionMode: ExecutionMode?` (`local` | `worktree`), `defaultHarnessId: String?`
     - `updatedAt: Date`, `deletedAt: Date?`
   - Stores `defaultChatHostId: UUID?` for routing new global Chats (falls back to any online host if offline).

### 5.3 Four-Tier Session Grouping
- **Workspace sessions (`sessionKind == "workspace"`)** match in priority order:
  1. Exact `workspaceId` match
  2. `sourceRepoPath` match against `WorkspaceRecord.directories` (for `worktree` sessions)
  3. `cwd` match against `WorkspaceRecord.directories` (for legacy CLI sessions)
  4. Unmatched sessions fall into a collapsible **Discovered Projects** section under their host with a one-tap **Pin to Workspaces** action.
- **Global Chats (`sessionKind == "chat"`)** aggregate across all hosts into a top-level **Chats** section with subtle host badges.

### 5.4 MCP / Skills / Rules / Plugins Governance
1. **Native runtime loading**: `agy acp` loads `~/.gemini/`, `~/.agents/skills/`, and project-local configs directly on each execution host; `available_commands_update` populates `/` autocomplete in the composer.
2. **Host-local by design**: Credentials, binary paths, and OS toolchains differ per host and never sync via iCloud.
3. **UI vs. Web Admin split**: `HostDetailView` renders MCP/Plugin/Skill lists with quick toggles (`x-relativity/admin.inventory` / `toggle`), while `GET /admin` handles advanced editing, logs, and worktree cleanup.

---

## 6. Apple Core Package (`apple/RelativityCore`)

Evolves `ios/RemoteAgyCore` into `apple/RelativityCore` targeting `.macOS(.v14)` and `.iOS(.v17)` (covering iPadOS 17+) using Swift Concurrency, `@Observable`, `URLSessionWebSocketTask`, and `NWPathMonitor`.

### 6.1 Module Structure
```text
apple/RelativityCore/Sources/RelativityCore/
├── Models/
│   ├── HostProfile.swift            # Host config, connection state, RTT, discovered harnesses
│   ├── WorkspaceRecord.swift        # iCloud multi-directory WorkspaceRecord & WorkspaceDirectory
│   ├── ScopedID.swift               # ScopedSessionID(hostId, sessionId), ScopedApprovalID
│   ├── ACPTypes.swift               # RpcId(Int|String), ConfigOption, PermissionOption, SessionUpdate
│   └── SessionModels.swift          # SessionSummary, ExecutionMode, WorktreeInfo, HostAdminInventory, TimelineItem, ApprovalItem, DiffFile
├── Storage/
│   ├── HostKeychainStore.swift      # iCloud Keychain sync + tombstone merge
│   ├── WorkspaceTopologyStore.swift # NSUbiquitousKeyValueStore sync + change observer
│   └── LocalCacheStore.swift        # Local sandbox cache (lastAppliedSeq + recent timeline)
├── Transport/
│   ├── ACPCodec.swift               # JSON-RPC 2.0 codec & concurrent in-flight request matching
│   └── HostConnection.swift         # Actor: per-host WS state machine, heartbeat, NWPathMonitor, backoff
├── State/
│   └── MultiHostManager.swift       # @MainActor @Observable: unified state across all hosts
└── Rendering/
    ├── MarkdownParser.swift         # Streaming Markdown parser
    └── DiffParser.swift             # Unified diff parser
```

### 6.2 Lifecycle & Power Efficiency
- Launches parallel connections to all enabled hosts using light subscriptions only.
- The active session tracks up to 150 visible rows and a separate recent tail of up to 100 previews. Cache writes are coalesced. Subscriptions expire 10 seconds after exit.
- On iOS `scenePhase == .background`, flushes `lastAppliedSeq` and local caches before suspending sockets; on `.active`, reconnects and catches up only visible sessions.

---

## 7. Apple Multiplatform UI (`apple/Relativity`)

Single Xcode Multiplatform target sharing 80%+ SwiftUI views across macOS, iPadOS, and iOS.

### 7.1 Shared Components
- `ConversationCanvasView`: Streaming Markdown, collapsible thinking blocks, tool-call status pills, inline edit diffs, plan checklists, `local` / `⎇ worktree · branch` badges, and dirty-checked cleanup confirmation on archive/close.
- `ComposerBarView`: Multi-line composer, `/` command & skill autocomplete, image/file attachments, dynamic `configOptions` pills (`Model` / `Thought` / `Mode`), mid-turn steering, and `session/cancel`.
- `GlobalApprovalBanner` & `ApprovalDetailSheet`: Non-intrusive top banner across any screen (`[● Host] command`) with quick Allow/Deny actions.
- `NewSessionSheet`: Supports **Workspace** (`Local` all-directory vs `Worktree` single Git repo + `baseRef`) and **Global Chat**; auto-hides Harness picker when only one harness exists.
- `AddWorkspaceSheet` / `EditWorkspaceSheet`: Remote directory browser (`x-relativity/workspaces.browse`) with multi-directory ordering and Git repo indicators.
- `HostDetailView`: Host status, managed worktrees, MCP/Plugin toggles, Skills inventory, and one-tap **Open Admin Console** (`GET /admin`).
- `DiffInspectorView`: On-demand `x-relativity/workspace.gitDiff` and `readFile` inspector.

### 7.2 Platform Shell Differences

| Aspect | macOS | iPadOS | iOS (iPhone) |
| :--- | :--- | :--- | :--- |
| **Windows & Nav** | `WindowGroup(id: "host", for: HostID.self)` per-host windows + optional All-Hosts window | `NavigationSplitView` (2/3-column) + Stage Manager multi-window | Dual-tab layout: `Workspace` / `Hosts` |
| **Sidebar** | Per-host Attention → Chats → Workspaces (or aggregated in All-Hosts window) | Host filter pills + Attention → Chats → Workspaces | Pinned **Attention** → **Chats** → **Workspaces** (offline hosts dimmed & collapsed) |
| **Diff / Details** | Trailing `.inspector` panel | Trailing `.inspector` panel | Bottom `.sheet` presentation |
| **Shortcuts** | `MenuBarExtra` status & pending count badge; `Cmd+K` quick switcher; `Cmd+.` cancel | Hardware keyboard `Cmd+K` / `Cmd+Enter` / `Cmd+.` | QR scanner, clipboard `relativity://` detection, global approval overlay |

---

## 8. Fault Tolerance & Implementation Roadmap

### 8.1 Seven Core Resilience Guarantees
1. **Per-host failure isolation**: Each host runs an independent `HostConnection` actor; an offline Mac never affects live Linux hosts.
2. **Reconnect** uses the last applied `throughSeq` to fetch changed messages or a fresh tail. Earlier history stays accessible by position.
3. **Atomic CAS permission arbitration**: SQLite atomic update ensures only the first responding device commits; late responders receive `{ applied: false, reason: "alreadyResolved" }`.
4. **Slow-client backpressure protection**: Bounded 512-frame per-client send queues drop stalled mobile sockets cleanly without blocking downstream `agy acp` or other clients.
5. **Daemon restart auto-resume**: Sessions recover as `idle` from SQLite and transparently execute `session/resume` on the next prompt.
6. **Remote auth expiration surfacing**: JSON-RPC `-32000` (`Authentication required`) surfaces directly to the UI, guiding the user to run `agy acp --login` on that host.
7. **Worktree dirty-state guard**: `x-relativity/worktree.cleanup` checks `git status --porcelain` first and refuses silent deletion when uncommitted changes exist unless `force: true` is explicitly confirmed.

### 8.2 Phased Roadmap

| Phase | Goal | Deliverables | Exit Criteria |
| :--- | :--- | :--- | :--- |
| **Phase 0 (Done)** | Protocol baseline | Live `agy 1.5.25` ACP probe findings (Section 2) | Verified `initialize`, `session/*`, permission flow, and dynamic `configOptions` |
| **Phase 1 (Done)** | Peer Rust daemon | `daemon/` (`relativityd` crate, ACP supervisor, SQLite WAL, WS mux, CAS arbiter, Git worktrees, admin APIs & `/admin`) | `cargo test` green (7 unit + 3 E2E) + `live_agy_acp_e2e` passing against `agy 1.5.25` |
| **Phase 2 (Done)** | Shared Swift core | `apple/RelativityCore` (`ACPCodec`, `HostConnection`, `MultiHostManager`, iCloud Keychain & KVS, 4-tier grouping, `DiffParser`) | `swift test` green against dual local `relativityd` instances |
| **Phase 3 (Done)** | Apple 3-platform UI | `apple/Relativity` Multiplatform Xcode target (macOS multi-window + MenuBar, iPadOS SplitView, iOS Workspace + QR pairing) | macOS & iOS Simulator multiplatform builds green; full UI for Workspaces (`local`/`worktree`), Chats, Approvals, and Admin |
| **Phase 4** | Production polish | Static Linux cross-builds, full `/admin` editor & log viewer, Git Diff UI, optional push alerts, `codex` / `claude` harnesses | Daily-driver replacement for desktop SSH windows and web PWA |
