# Relativity

<p align="center">
  <img src="docs/assets/icon.png" width="128" height="128" alt="Relativity Gargantua Icon" />
</p>

**Peer-to-peer ACP control plane and native Apple clients for AI coding agents.**

Relativity replaces fragile browser PWAs and desktop-coupled hooks with a clean three-tier architecture: a lightweight Rust daemon (**`relativityd`**) running on each workstation or SSH server, **Tailscale** for zero-config encrypted connectivity, and a shared native SwiftUI client (**macOS / iPadOS / iOS**) using ACP v1 and Relativity extensions to communicate with the daemon.

> For the full protocol specification, SQLite schema, and Phase 0–4 roadmap, see [docs/DESIGN.md](docs/DESIGN.md).

---

## Architecture

```mermaid
flowchart TB
    classDef apple fill:#1e293b,stroke:#38bdf8,stroke-width:1.5px,color:#f8fafc
    classDef icloud fill:#0f172a,stroke:#818cf8,stroke-width:1.2px,stroke-dasharray:4 3,color:#e2e8f0
    classDef mesh fill:#172554,stroke:#60a5fa,stroke-width:1.5px,color:#eff6ff
    classDef daemon fill:#14532d,stroke:#4ade80,stroke-width:1.5px,color:#f0fdf4
    classDef agent fill:#3b0764,stroke:#c084fc,stroke-width:1.5px,color:#faf5ff

    subgraph Clients["Apple Multiplatform Clients (SwiftUI + RelativityCore)"]
        direction LR
        MAC["macOS App\nPer-Host Windows + MenuBar"]:::apple
        IPAD["iPadOS App\nNavigationSplitView"]:::apple
        IOS["iOS App\nAttention + Chats + Workspaces"]:::apple
    end

    subgraph Sync["Apple Ecosystem Sync"]
        direction LR
        KC["iCloud Keychain\nHost Profiles & Bearer Tokens"]:::icloud
        KVS["iCloud KVS\nWorkspace Topology & Default Chat Host"]:::icloud
    end

    MAC -.-> KC
    IPAD -.-> KC
    IOS -.-> KC
    MAC -.-> KVS
    IPAD -.-> KVS
    IOS -.-> KVS

    MESH{{"Tailscale Mesh\nACP v1 over WSS · relativitySeq · x-relativity/*"}}:::mesh

    Clients <--> MESH

    subgraph HostA["Host A — macOS Workstation"]
        direction TB
        DA["relativityd (Rust)\nSQLite WAL · WS Mux · CAS Arbiter\nWorktree Manager · /admin Console"]:::daemon
        AGYA["agy acp --process-per-session\n(ACP v1 over stdio)"]:::agent
        DA <-->|"JSON-RPC 2.0 (stdio)"| AGYA
        DA <-->|"WebSocket over Unix socket"| CODEX["Shared Codex App Server"]:::agent
    end

    subgraph HostB["Host B — Linux SSH / GPU Server"]
        direction TB
        DB["relativityd (Rust)\nSame Single Binary (systemd --user)"]:::daemon
        AGYB["agy acp --process-per-session\n(extensible to codex / claude ACP)"]:::agent
        DB <-->|"JSON-RPC 2.0 (stdio)"| AGYB
    end

    MESH <--> DA
    MESH <--> DB
```

---

## Key Features

- **Peer-to-Peer, Zero Single Point of Failure**: Every machine runs the same `relativityd` binary. Closing your MacBook lid never interrupts your iPhone or iPad from driving sessions on remote Linux SSH hosts.
- **Workspaces + Global Chats**:
  - Each **Workspace** belongs to a single host and supports ordered multi-directory layouts.
  - Create conversations in **`local` mode** (access all workspace directories via ACP `cwd` + `additionalDirectories`) or **`worktree` mode** (isolated `git worktree` bound to a single Git repository, with dirty-check protection on cleanup).
  - Workspace-free **Chats** run in each host's scratch directory and aggregate into a unified global view.
- **Session-Level Harness + Turn-Level Dynamic Config**: Choose the harness when starting a conversation (native Codex App Server or an ACP harness such as `agy`) and dynamically switch `model`, `thought_level`, and `mode` mid-conversation driven by ACP `configOptions`.
- **Two-Tier Subscriptions & Lossless Replay**: Lightweight connection-wide summaries and permission alerts stay active across all hosts, while full token streams subscribe on demand with per-session `relativitySeq` cursor replay backed by SQLite WAL.
- **First-Responder-Wins Permission Arbitration**: Tool approvals broadcast simultaneously to macOS, iPadOS, and iOS; the first client response atomically resolves the request via SQLite CAS and dismisses prompts everywhere else.
- **Layered MCP / Skills Governance**: Hosts use native `~/.gemini/` and `~/.agents/skills/` configurations directly. Native clients offer quick toggles via `x-relativity/admin.*`, while `relativityd` embeds a single-file web console at `GET /admin` for deeper administration.

---

## Quickstart (`relativityd`)

### 1. Build and Run

```bash
cd daemon
cargo run --release
```

On startup, `relativityd` prints:
- Detected Tailscale MagicDNS / IPv4 address (recommended: `tailscale serve --bg http://127.0.0.1:9420` for automatic `wss://` TLS)
- Persistent `host_id` and `0600` Bearer token under `~/.config/relativity/`
- `relativity://pair?v=2&...` URI and terminal QR code

### 2. Install as a Background User Service

```bash
# macOS (LaunchAgent) or Linux (systemd --user)
cargo run --release -- service install

# Uninstall
cargo run --release -- service uninstall
```

On Linux SSH servers, run `loginctl enable-linger $USER` so `relativityd` stays alive after disconnecting SSH.

### 3. Run Tests

```bash
cd daemon
cargo test
```

---

## Shared Codex sessions

Run `relativityd` as the user who owns the running Codex App Server. Select **Codex App Server** when creating a conversation, or open an existing conversation under its workspace or discovered project. Refresh the host session list to discover conversations created elsewhere.

The reserved harness ID `codex` uses the existing WebSocket at `$CODEX_HOME/app-server-control/app-server-control.sock`. The daemon defaults to `~/.codex` and accepts a harness-specific `CODEX_HOME` environment override. It never starts or stops Codex. If the socket is unavailable, cached summaries remain visible and other harnesses continue using ACP.

For live sharing, the CLI and App must connect to that same server. Relativity uses the original thread ID, synchronizes names, and reloads history on subscription. Update the Apple client alongside the daemon for the `history_replace` event. Closing or deleting a conversation in Relativity does not archive the original Codex thread.

From `daemon/`, run `cargo test --test codex live_shared_codex -- --ignored` to check interoperability with `codex app-server proxy`. This opt-in test creates and archives two temporary threads and runs local printf commands without requesting model inference.

## Claude Code

Install the [ACP adapter](https://github.com/agentclientprotocol/claude-agent-acp) on the host running `relativityd`. Use the standalone release or the npm package. With an existing Claude Code installation, the tested versions are Claude Code 2.1.355 and ACP 0.119.2.

```sh
npm install --prefix "$HOME/.local/share/relativity/claude-acp" --omit=optional --ignore-scripts @agentclientprotocol/claude-agent-acp@0.119.2
export CLAUDE_CODE_EXECUTABLE="$(command -v claude)"
export PATH="$HOME/.local/share/relativity/claude-acp/node_modules/.bin:$PATH"
relativityd
```

For a service, make the executable paths available in its environment or set the `claude` entry in `harnesses.toml`. Authenticate Claude on the host. Keep credentials out of harness configuration, which clients can inspect.

Choose **Claude Code** for a new conversation. New conversations and forks request Claude's `default` permission mode. Change the mode, model and effort in the composer. Tool approvals and form responses are shared across connected clients. Common image formats, PDF and text resources are supported.

Host refresh discovers Claude transcripts under configured workspace roots. Externally created conversations are read-only. While open, the client checks for new recorded messages every three seconds. **Fork** continues in a separate Claude conversation in the same working directory. The source terminal retains control of its tools and approvals. Use an adapter with `_session/read` support for history.

From `daemon/`, run `cargo test --test claude` for the offline protocol tests.

## Repository Layout

- `daemon/` — Peer-to-peer Rust ACP daemon (`relativityd`)
- `apple/RelativityCore/` — Shared Swift Package (`macOS 14+` / `iOS 17+` / `iPadOS 17+`)
- `apple/Relativity/` — Multiplatform SwiftUI Xcode app (`macOS`, `iPadOS`, `iOS`)
- `docs/DESIGN.md` — Full architecture, protocol specification, and implementation roadmap

## Roadmap

- [x] **Phase 0**: `agy acp` (`v1.5.25`) live protocol verification baseline
- [x] **Phase 1**: Rust `relativityd` daemon (ACP supervisor, SQLite WAL, WS mux, CAS arbiter, Git worktrees, admin inventory/console, E2E & live `agy` tests)
- [x] **Phase 2**: `apple/RelativityCore` Swift Package (multi-host `HostConnection`, `MultiHostManager`, iCloud Keychain & KVS sync)
- [x] **Phase 3**: `apple/Relativity` Multiplatform SwiftUI App (macOS, iPadOS, iOS)
- [ ] **Phase 4**: Production hardening (static Linux builds, full `/admin` editor)

## License

[MIT](LICENSE)
