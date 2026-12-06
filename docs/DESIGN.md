# Relativity 详细架构与协议设计

> **状态**：Phase 0 实测基线与 Phase 1（`relativityd`）已完成，准备进入 Phase 2（`RelativityCore`）  
> **定位**：基于 **Tailscale + 对等 Rust ACP Daemon（`relativityd`）+ Apple 三端原生前端（macOS / iPadOS / iOS）** 的多机 AI Coding Agent 远程控制平台

---

## 1. 背景、目标与已确认核心决策

### 1.1 背景与目标
原 RemoteAgy v1 采用「外挂监听官方 Antigravity Desktop App（`hooks.json` + `transcript.jsonl`）」方案，受限于 Desktop 未暴露外部会话控制 RPC，导致已 `Idle` 会话无法远程唤醒、不能远程新建会话或中断任务，且无法接管 SSH 远端主机（网页版在移动网络下易断线白屏）。

Relativity 彻底放弃兼容与外挂官方 Desktop App，在现有仓库上**原地演进**：
- 移除 `agy-plugin/` 与 Desktop transcript watcher（`watcher.rs`、`transcript.rs`）；
- `bridge/` 演进为 `daemon/`（对等 Rust ACP Daemon `relativityd`）；
- `ios/` 演进为 `apple/`（macOS + iPadOS + iOS 统一 Multiplatform SwiftUI 工程）。

### 1.2 已确认核心决策
1. **对等无中心拓扑（Zero Single Point of Failure）**：
   每台执行机（本机 Mac 及任意数量的 Linux SSH 服务器）部署**同一份无差别 Rust 二进制 `relativityd`**。各节点彼此独立，不设中心 Hub 或主从级联；MacBook 合盖休眠完全不影响 iPhone / iPad 直连远端 Linux 主机。
2. **网络假设**：
   所有客户端与执行主机均接入同一个 **Tailscale** 网络。优先使用 Tailscale MagicDNS + `tailscale serve` 自动签发 TLS 证书提供 `wss://` 访问；同时兼容内网 `100.x.y.z` 直连 `ws://`。
3. **端到端 ACP v1 协议**：
   - **下游**：Daemon 通过 `stdio` 托管 `agy acp --process-per-session`（标准 ACP v1 JSON-RPC 2.0 服务端）。
   - **上游**：Daemon 暴露 **ACP over WebSocket**，并通过轻量 `x-relativity/*` 命名空间与 `_meta` 扩展解决多端并发、权限仲裁、两级订阅及移动端断线增量续传。
4. **砍掉多账号 Profile，采用「会话级 Harness + 轮次级动态配置」**：
   - **会话级 Harness**：新建对话时选定 `Harness`（会话生命周期内不可变）。MVP 仅内置 `agy`；未来 Daemon 启动时自动探测 `PATH` 中可用的 `codex-acp`、`claude-agent-acp` 等适配器并动态上报。当某台主机仅有一个可用 Harness 时，前端自动隐藏 Harness 选择器，保持零心智负担。
   - **轮次级动态配置**：对话中途通过标准 ACP `session/set_config_option` 与 `session/set_mode` 实时切换 `model`、`thought_level` 和 `mode`。前端选择器完全由服务端下发的 `configOptions` 数据驱动，不硬编码任何模型列表。
5. **领域模型与三层数据真相源**：
   - 一个 `Workspace`（Project）严格隶属**唯一一台 `Host`**，支持**有序多目录**（`directories: [WorkspaceDirectory]`），不做跨机分布式文件分发；另设脱离项目目录的全局**「纯对话（Chat）」**。
   - 在 Workspace 下创建对话时支持选择 **`local` 模式**（访问该 Workspace 全部目录，透传 ACP `cwd` + `additionalDirectories`）或 **`worktree` 模式**（严格绑定 Workspace 内**单个 Git 仓库**，由 Daemon 创建隔离 `git worktree` 并仅绑定该 worktree 目录）。
   - 数据按写入频率与敏感性分为三层真相源：

| 数据层 | 核心内容 | 真相源 & 存储位置 | 同步与离线特性 |
| :--- | :--- | :--- | :--- |
| **1. 主机凭据** | `HostProfile`（`hostId`、`displayName`、`endpointURL`、Bearer `token`） | **iCloud Keychain**（`kSecAttrSynchronizable = true`） | 端到端加密，配对一次三端自动同步；附离线导出集群配对二维码兜底 |
| **2. 项目拓扑** | `WorkspaceRecord` 列表（`workspaceId`、`hostId`、`directories[]`、`displayName`、`defaultExecutionMode`、`pinned`、`sortOrder`）+ `defaultChatHostId` | **iCloud KVS（`NSUbiquitousKeyValueStore`）** | 零后端免 Schema；Host 离线时项目树依然完整可见（后续可平滑升 CloudKit Private DB） |
| **3. 会话与事件流** | `Conversation`（`sessionId`、`sessionKind`、`harnessId`、`workspaceId`、`executionMode`、`cwd`、`runState`）与流式事件日志 | **各台 Daemon 本地 SQLite WAL** | 唯一权威真相源；Apple 客户端仅保存本地只读离线缓存，**不进 iCloud** |

6. **MCP / Skills / Rules / Plugins 分层治理**：
   - **运行时 100% 复用主机原生 `agy` 资产**：`agy acp` 原生加载对应主机本地的 `~/.gemini/`、`~/.agents/skills/` 与工作区定制配置，不进 iCloud。
   - **配置与运维分层**：Daemon 统一提供 `x-relativity/admin.*` 与 `/api/v2/admin/*` 接口（封装 `agy mcp` / `agy plugin` 及本地文件扫描）；Apple 原生端主机详情页只做高频轻交互（查看清单与一键 Toggle 开关）；重度新增/编辑/日志/Worktree 运维交给 Daemon 内嵌的单文件 Web Admin Console（`GET /admin`）。

### 1.3 总体三层架构图

```mermaid
flowchart TB
    subgraph Apple["Apple Multiplatform Clients (SwiftUI + RelativityCore)"]
        MAC["macOS App (一主机一窗口 + MenuBar)"]
        IPAD["iPadOS App (NavigationSplitView)"]
        IOS["iOS App (Attention置顶 + Chats + Workspaces)"]
        KC["iCloud Keychain (HostProfile + Token)"]
        KVS["iCloud KVS (Workspace拓扑 + 默认Chat Host)"]
        MAC -.-> KC
        IPAD -.-> KC
        IOS -.-> KC
        MAC -.-> KVS
        IPAD -.-> KVS
        IOS -.-> KVS
    end

    subgraph HostA["Host A: macOS (Tailscale)"]
        DA["relativityd (Rust)\nSQLite WAL · WS Mux · 审批仲裁"]
        AGYA["agy acp --process-per-session"]
        DA <-->|"ACP v1 (stdio JSON-RPC)"| AGYA
    end

    subgraph HostB["Host B: Linux SSH / GPU Server (Tailscale)"]
        DB["relativityd (Rust)\n同一份二进制, systemd常驻"]
        AGYB["agy acp --process-per-session\n(未来自动探测 codex / claude ACP)"]
        DB <-->|"ACP v1 (stdio JSON-RPC)"| AGYB
    end

    Apple <-->|"ACP over WSS + seq + x-relativity/*"| DA
    Apple <-->|"ACP over WSS + seq + x-relativity/*"| DB
```

---

## 2. Phase 0 实测基线（`agy acp` v1.5.25 协议验证结论）

Phase 0 已在本机完成 `agy 1.5.25`（`Antigravity ACP Server 1.5.25`）真实子进程探针测试，启动命令为 `agy acp --process-per-session`，以下均为实测验证结论，作为 Phase 1/2 实现的硬基线：

### 2.1 能力握手与会话管理实测
- **`initialize`**：
  - 返回 `protocolVersion: 1`，`agentInfo: { name: "Antigravity ACP Server", version: "1.5.25" }`。
  - `agentCapabilities.sessionCapabilities` 完整支持：`list`、`load`、`resume`、`close`、`fork`、`additionalDirectories`。
  - `agentCapabilities.promptCapabilities` 支持：`image: true`、`embeddedContext: true`、`audio: false`。
  - `authMethods` 返回：`oauth-personal`、`oauth-business`、`gemini-api-key`、`agent-platform`。
- **模型开放情况**：
  - 实测传入自定义 `clientInfo.name = "RemoteAgy"` 后，`session/new` 仍完整返回 **20 个可用模型**（包括 `Gemini 4 Neon / Carbon / Hydrogen`、`Orchestrator` 以及 `Claude Opus 5.5` / `Claude Sonnet 5.5`），未因客户端名受限。
- **`session/list`**：
  - 无需额外参数即可列出本机已有历史 CLI 会话（含 `sessionId`、`cwd`、`title`、`updatedAt` 及分页 `nextCursor`），客户端可直接接管既有终端会话。

### 2.2 `configOptions` 唯一真相源与联动特性
- `session/new`、`session/resume`、`session/load` 均统一返回三组结构化 `configOptions`：
  1. `id: "model"`（`category: "model"`, `type: "select"`）
  2. `id: "thought_level"`（`category: "thought_level"`, `type: "select"`，如 `low` / `medium` / `high` / `xhigh`）
  3. `id: "mode"`（`category: "mode"`, `type: "select"`，含 `default` / `accept-edits` / `auto` / `plan`）
- **实测联动**：调用 `session/set_config_option` 切换 `model`（如从 `gemini-4-neon` 切到 `gemini-4-carbon`）时，响应直接返回更新后的完整 `configOptions` 数组（自动移除新模型不支持的 `xhigh` 思考档位）。客户端只需用响应中的 `configOptions` 原样覆盖本地状态即可，天然适配未来多 Harness。

### 2.3 三个关键工程防坑点（必须严格遵守）

1. **JSON-RPC `RpcId` 必须同时支持 `String | Integer`**：
   实测下游 `agy acp` 主动向客户端发起 `session/request_permission` 时，请求 `id` 为**字符串**（实测样本为 `"jetski-acp-front:3"`），而非整数。Rust 和 Swift 的 `RpcId` 类型必须实现为 `Int(i64) | Str(String)`，绝不可假设 `id` 仅为整数。
2. **权限回复必须严格采用嵌套 `outcome` 结构**：
   实测 `session/request_permission` 下发的 `options` 结构为：
   ```json
   "options": [
     { "optionId": "allow", "name": "Allow", "kind": "allow_once" },
     { "optionId": "deny", "name": "Deny", "kind": "reject_once" }
   ]
   ```
   客户端回复时必须返回严格嵌套的 `outcome` 对象（注意两层 `outcome`）：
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
3. **`session/resume` 与 `session/load` 的语义差异**：
   - `session/resume`：实测返回 **0 条重放通知**，秒级恢复，适合 Daemon 重启后接管已有 SQLite 历史、或客户端本地已有完整缓存时使用。
   - `session/load`：实测会按顺序完整重放历史通知（`user_message_chunk` → `tool_call` → `agent_message_chunk` 等），适合首次导入旧终端 CLI 会话，或客户端触发 `resyncRequired` 时的全量时间线重建。

### 2.4 实测捕获的 `session/update` 事件类型
已验证的 `params.update.sessionUpdate` 枚举：
- `available_commands_update`：可用斜杠命令列表
- `session_info_update`：会话标题自动更新（`title`）
- `usage_update`：上下文窗口占用（`used` / `size`）
- `user_message_chunk`：历史重放时的用户输入片段
- `agent_thought_chunk`：思考过程流式片段
- `agent_message_chunk`：正文 Markdown 流式片段
- `tool_call` / `tool_call_update`：工具调用生命周期（`status`: `pending` → `in_progress` → `completed` / `failed`，携带 `toolCallId`、`name`、`kind`、`title`、`rawInput`、`rawOutput`、`content` 及编辑 diff）
- `plan`：Agent 规划步骤清单

---

## 3. 通信协议规范（ACP over WebSocket + `x-relativity/*` 扩展）

### 3.1 HTTP 与 WebSocket 端点
- 默认绑定 `127.0.0.1:9420`（配合 `tailscale serve --bg http://127.0.0.1:9420` 自动获得 `wss://<host>.<tailnet>.ts.net`），也支持 `--host 0.0.0.0` 直接通过 Tailscale 内网 IP 监听。
- 端点列表：
  - `GET /healthz`：无鉴权存活检查，返回 `200 OK`。
  - `GET /api/v2/info`：Bearer Token 鉴权，配对校验用，返回主机基础信息与在线状态。
  - `GET /ws/v2`：WebSocket 长连接升级；支持 `Authorization: Bearer <token>` 请求头，或在握手后 5 秒内发送首帧 `x-relativity/auth` 完成鉴权。
  - `GET /admin`：Daemon 内嵌单文件 Web Admin Console（通过 `include_str!` 打包，复用 Bearer Token / URL 一次性登录态鉴权），负责重度 MCP/Skill/Rule 编辑与运维操作。
  - `/api/v2/admin/*`：管理面 HTTP REST 接口，与 WS `x-relativity/admin.*` 及 `x-relativity/worktree.*` 共用同一套后端服务逻辑。

### 3.2 零侵入事件序号注入（`_meta`）
所有 WebSocket Text Frame 均为标准 **JSON-RPC 2.0** 消息。Daemon 持久化并广播每条下行 `session/update` 时，在 `params._meta` 中注入单调递增的 per-session 序号与时间戳：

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
标准 ACP 解析器会自动忽略 `_meta`，客户端则依据 `relativitySeq` 做严格幂等去重与断线增量游标记录。

### 3.3 两级订阅模型
1. **连接级轻订阅（建连即默认开启）**：
   客户端连上 `/ws/v2` 后自动接收全主机的轻量控制面通知，流量极低（适合移动端后台挂多台主机）：
   - `x-relativity/session.summaryChanged`：会话标题、状态（`idle` / `running` / `waitingApproval` / `crashed`）、`latestSeq` 变更；
   - `x-relativity/permission.requested`：任意会话产生工具审批请求时立刻强推送；
   - `x-relativity/permission.resolved`：任意一端完成审批后立刻广播关闭弹窗。
2. **会话级全量订阅（按需开启）**：
   仅当用户打开某个会话详情页时，客户端发送 `x-relativity/session.subscribe { sessionId, afterSeq? }`：
   - 若 `afterSeq` 落在 SQLite 保留窗口内，Daemon 先按序补发 `seq > afterSeq` 的历史 `session/update`，再接入实时广播流；
   - 若已超出保留窗口或无有效游标，返回 `{ subscribed: true, resyncRequired: true, latestSeq }`，客户端随即发起 `session/load` 全量重建时间线。
   - 用户退出会话页面时（可做 10 秒防抖），发送 `x-relativity/session.unsubscribe { sessionId }` 释放高频流订阅。

### 3.4 `x-relativity/*` 扩展方法与通知清单

| 方向 | 方法 | 请求 / 载荷关键字段 | 职责 |
| :--- | :--- | :--- | :--- |
| C → D | `x-relativity/auth` | `{ token }` | 首帧鉴权（当无法通过 WS Header 传 Token 时） |
| C → D | `x-relativity/host.info` | `{}` | 返回 `hostId`, `hostName`, `os`, `arch`, `daemonVersion`, `harnesses[]`, `workspaceRoots[]`, `scratchDir` |
| C → D | `x-relativity/workspaces.browse` | `{ path? }` | 安全浏览主机目录树，返回各目录的 `isGitRepo` 与 `currentBranch` 标记（供新建/编辑 Workspace 选目录） |
| C → D | `x-relativity/sessions.list` | `{ includeClosed? }` | 返回本机 SQLite 全部会话摘要（含 `sessionKind`, `harnessId`, `workspaceId`, `executionMode`, `cwd`, `sourceRepoPath`, `worktreeBranch`, `runState`, `latestSeq`, `pendingApprovals`） |
| C → D | `x-relativity/session.subscribe` | `{ sessionId, afterSeq? }` | 订阅单会话全量流并按 `afterSeq` 增量补发 |
| C → D | `x-relativity/session.unsubscribe` | `{ sessionId }` | 退订单会话全量流 |
| C → D | `x-relativity/permission.respond` | `{ approvalId, sessionId, optionId }` | 提交权限审批选择（经原子仲裁器处理） |
| C → D | `x-relativity/workspace.gitDiff` | `{ cwd }` | 返回工作区 `git status --porcelain` 与 unified diff |
| C → D | `x-relativity/workspace.readFile` | `{ cwd, path, startLine?, endLine? }` | 工作区边界内只读读取文件片段（防路径穿越） |
| C → D | `x-relativity/worktree.list` | `{ workspaceId?, sourceRepoPath? }` | 列出受管 `git worktree` 及其关联会话、分支、脏状态与磁盘占用 |
| C → D | `x-relativity/worktree.cleanup` | `{ sessionId, deleteBranch?, force? }` | 清理对应会话的受管 worktree；默认先检查未提交改动，存在脏改动且未传 `force` 时拒绝删除 |
| C → D | `x-relativity/admin.inventory` | `{}` | 返回本机原生 MCP、Plugins 与 Skills（`~/.agents/skills` / `~/.gemini/`）只读及开关状态清单 |
| C → D | `x-relativity/admin.toggle` | `{ kind: "mcp" \| "plugin", name, enabled }` | 一键启用或禁用本机指定 MCP Server 或 Plugin（底层调用 `agy mcp/plugin`） |
| D → C | `x-relativity/session.summaryChanged` | `{ session }` | 全局轻推送：会话摘要与 `runState` 变更 |
| D → C | `x-relativity/permission.requested` | `{ approvalId, sessionId, toolCall, options, createdAt }` | 全局强推送：待审批请求（带工具参数与 diff 摘要） |
| D → C | `x-relativity/permission.resolved` | `{ approvalId, sessionId, optionId, resolvedBy }` | 全局强推送：审批已裁决，关闭各端弹窗 |

### 3.5 标准 ACP v1 透传方法
以下请求经 Daemon 校验与状态追踪后直接路由至对应会话的 Harness 进程：
- `session/new`：支持扩展 `params._meta = { harnessId, sessionKind, workspaceId?, executionMode?, sourceRepoPath?, baseRef? }`，由 Daemon 按以下三条路由路径准备执行环境后再发给下游 ACP：
  1. **`sessionKind == "chat"`（纯对话）**：`cwd = ~/.local/share/relativity/scratch`，`additionalDirectories = []`。
  2. **`sessionKind == "workspace"` + `executionMode == "local"`（全目录直连）**：`cwd = directories[0]`，`additionalDirectories = directories[1..]`（支持访问该 Workspace 下全部目录）。
  3. **`sessionKind == "workspace"` + `executionMode == "worktree"`（单仓库隔离）**：校验 `sourceRepoPath` 为合法 Git 仓库 → Daemon 在 `~/.local/share/relativity/worktrees/<repo_slug>/<short_id>` 执行 `git worktree add -b relativity/<slug> <wt_path> <base_ref>` → `cwd = <wt_path>`，`additionalDirectories = []`（严格绑定该 worktree）。
- `session/list`、`session/load`、`session/resume`、`session/close`、`session/fork`
- `session/prompt`（支持文本、图片 Base64、嵌入文件上下文；支持在 `running` 状态下直接发送实现 Steering 插话）
- `session/cancel`（中止当前 turn 并同步清理未决审批状态）
- `session/set_mode`、`session/set_config_option`

### 3.6 多端并发审批原子仲裁（First-Responder Wins）

```mermaid
sequenceDiagram
    participant Agy as agy acp (stdio)
    participant Daemon as relativityd
    participant Mac as macOS Client
    participant Phone as iOS Client

    Agy->>Daemon: RPC Request (id="jetski-acp-front:3"): session/request_permission
    Daemon->>Daemon: 生成 approvalId=ap_42, 写 SQLite (status=pending)
    par 全局强推送到所有已连接客户端
        Daemon->>Mac: Notify: x-relativity/permission.requested (ap_42)
        Daemon->>Phone: Notify: x-relativity/permission.requested (ap_42)
    end
    Phone->>Daemon: RPC: x-relativity/permission.respond (ap_42, optionId="allow")
    Daemon->>Daemon: 原子 CAS: pending -> resolved (winner=iOS)
    Daemon->>Agy: RPC Response (id="jetski-acp-front:3"): { outcome: { outcome: "selected", optionId: "allow" } }
    par 广播关闭所有端审批卡片
        Daemon->>Mac: Notify: x-relativity/permission.resolved (ap_42, allow)
        Daemon->>Phone: Notify: x-relativity/permission.resolved (ap_42, allow)
    end
    opt 若 Mac 同时慢一步提交了 deny
        Mac->>Daemon: RPC: x-relativity/permission.respond (ap_42, optionId="deny")
        Daemon-->>Mac: Response: { applied: false, reason: "alreadyResolved" }
    end
```

---

## 4. Rust Daemon 详细设计（`daemon/`）

### 4.1 原地目录演进与 Crate 选型
将现有 `bridge/` 原地重构为 `daemon/`（Cargo package 名 `relativityd`），删除 `agy-plugin/` 及旧监听代码：
- **保留复用**：`axum` (`ws`, `macros`)、`tokio`、`serde`、`serde_json`、`clap`、`tracing`、`qrcode`、`uuid`、`chrono`、`tower-http`、`tempfile`、`tower`。
- **核心新增**：
  - `rusqlite`（启用 `bundled` feature，单二进制零系统库依赖，开启 WAL 模式）；
  - `toml`（可选读取 `~/.config/relativity/daemon.toml`，零配置时全走合理默认值）。
- **ACP 编解码策略（宽松反序列化）**：
  自建轻量的 `acp/codec.rs` 配合 JSON-RPC 2.0 透传（或仅引用 schema 的关键枚举并用 `#[serde(flatten)] extra: Map<String, Value>` 保留未知扩展字段），确保 `RpcId::Int(i64) | RpcId::Str(String)` 与 `agy acp` 特有字段（如 `_meta.antigravity`、`usage_update` 等）不会被严格 Schema 拒收。

### 4.2 Daemon 模块结构
```text
daemon/src/
├── main.rs              # CLI 入口: run / pair / service install|uninstall
├── config.rs            # daemon.toml + host_id 持久化 + Token/QR + Tailscale DNSName 探测
├── harness/
│   ├── mod.rs
│   └── registry.rs      # Harness 注册与自动探测 (MVP: agy; 预留 codex / claude)
├── acp/
│   ├── mod.rs
│   ├── codec.rs         # JSON-RPC 2.0 编解码 (RpcId::Int | RpcId::Str) & stdio 行缓冲读写
│   └── supervisor.rs    # 下游 ACP 进程保活池、崩溃重启检测、session/resume 自动接续
├── store/
│   └── sqlite.rs        # SQLite WAL: sessions / session_events / pending_approvals
├── mux/
│   ├── mod.rs
│   ├── hub.rs           # 多客户端路由、两级订阅、上游/下游 RPC ID 映射、慢客户端背压断开
│   └── arbiter.rs       # 权限审批原子 CAS 仲裁器
├── workspace/
│   ├── mod.rs
│   ├── fs.rs            # 目录浏览器(含Git仓库探测)、工作区边界校验、git status/diff、只读文件读取
│   └── worktree.rs      # 受管 git worktree 创建、列表、脏状态检测与安全清理
├── admin/
│   ├── mod.rs
│   ├── agy_cli.rs       # 封装 agy mcp / agy plugin CLI 与 ~/.agents/skills、~/.gemini/ 扫描
│   └── console.rs       # include_str! 内嵌单文件 Web Admin Console (GET /admin)
└── transport/
    └── ws.rs            # Axum HTTP + WS + /api/v2/admin/* + /admin、Bearer 鉴权、15s Ping/Pong 心跳
```

### 4.3 SQLite Schema（`~/.local/share/relativity/state.db`）

```sql
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;

CREATE TABLE IF NOT EXISTS sessions (
    session_id TEXT PRIMARY KEY,
    harness_id TEXT NOT NULL DEFAULT 'agy',
    session_kind TEXT NOT NULL DEFAULT 'workspace', -- 'workspace' | 'chat'
    workspace_id TEXT,                               -- 关联 iCloud WorkspaceRecord.id
    execution_mode TEXT NOT NULL DEFAULT 'local',    -- 'local' | 'worktree'
    cwd TEXT NOT NULL,
    additional_directories_json TEXT,                -- local 模式下绑定的附加目录 JSON 数组
    source_repo_path TEXT,                           -- worktree 模式对应的原始 Git 仓库路径
    worktree_branch TEXT,                            -- worktree 模式创建的分支名
    worktree_base_ref TEXT,                          -- worktree 基线 ref (如 HEAD / main)
    title TEXT NOT NULL DEFAULT 'New Conversation',
    config_options_json TEXT,                        -- 最新 configOptions 快照
    modes_json TEXT,                                 -- 最新 modes 快照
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
    upstream_rpc_id_json TEXT NOT NULL,              -- 保留原始 RpcId 类型 (string 或 integer)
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

**核心运行机制**：
- 每个活跃会话写入 `session_events` 时递增 `sessions.latest_seq`；定期清理超过保留窗口（例如单会话保留最近 5,000 条）的旧事件行，控制磁盘占用。
- 客户端发送 `session/new` 时，Daemon 解析 `params._meta`（`harnessId`、`sessionKind`、`workspaceId`、`executionMode`、`sourceRepoPath`、`baseRef`），按第 3.5 节的三条路由规则准备 `cwd`、`additionalDirectories` 与受管 `git worktree`，并将全部关联字段持久化到 `sessions` 表。
- **防 worktree 孤儿会话与安全清理**：因为 `worktree` 模式下物理 `cwd` 位于 `~/.local/share/relativity/worktrees/...`，保留 `workspace_id` 与 `source_repo_path` 可保证该会话始终稳稳归回原 Workspace，不会变成孤儿会话；清理时 `worktree.cleanup` 先执行 `git status --porcelain` 检查，避免误删未提交代码。
- Daemon 重启后，所有历史会话从 SQLite 恢复为 `idle`（未决旧审批自动标为 `canceled`）；当用户再次向某历史会话发消息时，Supervisor 按 `harness_id` 拉起下游进程并自动先执行 `session/resume` 再转发 `session/prompt`。
- 首次启动或用户打开主机视图时，Daemon 可后台触发一次 `session/list` 同步尚未登记在 SQLite 中的旧 `agy` CLI 历史会话，标记为 `session_kind = 'workspace'`、`execution_mode = 'local'`。

### 4.4 部署与系统级保活
- **macOS**：`relativityd service install` 生成 `~/Library/LaunchAgents/com.relativity.daemon.plist`（设置 `KeepAlive = true`、`RunAtLoad = true`）。
- **Linux SSH 服务器**：生成 `~/.config/systemd/user/relativityd.service`（`Restart=always`），并提示用户执行 `loginctl enable-linger $USER` 确保 SSH 退出后进程常驻。
- **Tailscale 自动 WSS**：启动时调用 `tailscale status --json` 解析本机 `DNSName`，若可用则在终端 Banner 展示 `wss://<DNSName>` 地址并提示执行 `tailscale serve --bg http://127.0.0.1:9420`。

---

## 5. 多机配对、Workspace 拓扑与 iCloud 同步设计

### 5.1 幂等配对协议
每台 Daemon 首次启动生成持久化 `host_id`（UUID v4，保存于 `~/.config/relativity/host_id`），输出标准配对 URI 与终端二维码：
```text
relativity://pair?v=2&id=<host_id>&name=<url_encoded_hostname>&url=<url_encoded_ws_url>&token=<token>
```
- **幂等覆盖**：客户端收到相同 `host_id` 时直接覆盖更新 `endpointURL` 与 `token`（支持 `rotate-token` 后无痛刷新，不产生重复主机）。
- **配对入口**：iPhone/iPad 扫码或剪贴板自动识别；macOS 注册 `relativity://` URL Scheme、支持 `Cmd+V` 粘贴 URI 或手动填写表单。

### 5.2 iCloud 双层同步方案
1. **iCloud Keychain（`HostKeychainStore`）**：
   - 使用同一 Apple Team 共享 Keychain Access Group 并设置 `kSecAttrSynchronizable = true`。
   - 持久化存储：`hosts.manifest`（含 `hostId`、`displayName`、`endpointURL`、`accentColor`、`sortOrder`、`updatedAt`、`deletedAt` tombstone）与独立的 `token.<hostId>`。
   - **冲突解决**：按 `hostId` 合并，`updatedAt` 较新者胜；删除操作保留 30 天 tombstone 标记，防止离线设备重新联网时把已删主机“复活”。
   - **离线兜底**：设置页提供「导出集群配对二维码」，将多台主机配置打包为一次性口令加密二维码，方便新设备无 iCloud 时秒导入。
2. **iCloud KVS（`NSUbiquitousKeyValueStore` → `WorkspaceTopologyStore`）**：
   - 存储 `workspaces.v2` 数组，每条 `WorkspaceRecord` 结构：
     - `id: UUID`
     - `hostId: UUID`（严格归属唯一主机）
     - `directories: [WorkspaceDirectory]`（有序多目录列表，每项含 `path: String`、`alias: String?`，`directories[0]` 为主目录；`isGitRepo` / `currentBranch` 由 Daemon 运行时实时探测，不持久化进 iCloud）
     - `displayName: String`
     - `accentColor: String` / `icon: String`
     - `pinned: Bool` / `sortOrder: Int`
     - `defaultExecutionMode: ExecutionMode?`（`"local" | "worktree"`）
     - `defaultHarnessId: String?`
     - `updatedAt: Date` / `deletedAt: Date?`
   - 存储全局偏好：`defaultChatHostId: UUID?`（新建「纯对话」时优先路由的主机，默认本机 Mac 或最近活跃主机）。

### 5.3 会话归组与「自动发现项目」规则
- **Workspace 会话（`sessionKind == "workspace"`）按四级优先级归组**：
  1. **`workspaceId` 精确匹配**：优先按 `session.workspaceId` 归入对应的 `WorkspaceRecord`（覆盖 `local` 与 `worktree` 两种模式）。
  2. **`sourceRepoPath` 匹配**：若 `workspaceId` 缺失（如重装或跨端导入），且会话为 `worktree` 模式，按 `(hostId, normalized(sourceRepoPath))` 匹配包含该仓库的 `WorkspaceRecord`。
  3. **`cwd` 匹配**：按 `(hostId, normalized(cwd))` 匹配任意 `WorkspaceRecord.directories`（兼容旧终端直接跑出的历史会话）。
  4. **未命中归入「自动发现的项目」**：若以上均未命中，归入对应 Host 下临时折叠的「自动发现的项目」分组，点击「加入我的 Workspaces」即可一键写入 iCloud 持久化。
- **纯对话（`sessionKind == "chat"`）**：
  - 跨所有主机汇聚到全局顶层「纯对话（Chats）」分区（每条仍带细小的所在主机标签）。
  - 新建纯对话时无需选择目录，直接路由至 `defaultChatHostId`；若该主机当前离线，自动提示并回退到当前任一在线主机（也可手动点选指定主机）。

### 5.4 MCP / Skills / Rules / Plugins 分层治理设计
1. **运行时加载（零重复配置）**：
   `agy acp --process-per-session` 启动后自动读取执行机本地的 `~/.gemini/`（MCP、Plugins、Rules、Hooks）、`~/.agents/skills/` 以及工作区内的 `.gemini/`、`.agents/skills/`、`AGENTS.md` / `GEMINI.md`；并通过 ACP `available_commands_update` 将所有可用 Slash Commands 与 Skills 同步给前端，输入框键入 `/` 即可直接补全调用。
2. **为何不放进 iCloud**：
   MCP 配置往往绑定本机二进制路径、环境变量与敏感密钥，且 macOS 与 Linux 机器工具链不同；保持为「主机本地资产」最安全可靠。
3. **前端与 Web Admin Console 分工**：
   - **Apple 原生端（`HostDetailView`）**：仅保留高频轻量视图——展示 MCP Servers（带一键启停 Toggle）、Plugins（带 Toggle）及 Skills 只读清单，并在底部提供「打开高级管理台」入口。
   - **Daemon 内嵌 Web Admin Console（`GET /admin`）**：负责低频重度配置——新增/编辑 MCP（stdio/http/OAuth）、安装/卸载 Plugin、编辑 Skill/Rule Markdown、查看 Daemon 实时日志、管理并清理 `git worktree`；App 内点击按钮即可带 Token 免登打开，同时支持日常直接用聊天框指令让当前主机的 `agy` 代劳配置。

---

## 6. Apple 全平台核心层设计（`apple/RelativityCore`）

现有 `ios/RelativityCore/Package.swift` 迁移为 `apple/RelativityCore/Package.swift`，目标平台保持 `.macOS(.v14)`、`.iOS(.v17)`（同时覆盖 iPadOS 17+），基于 Swift Concurrency 与 `@Observable` 编写，零第三方网络库依赖。

### 6.1 模块结构
```text
apple/RelativityCore/Sources/RelativityCore/
├── Models/
│   ├── HostProfile.swift            # 主机配置、在线状态、RTT、可用 Harness 列表
│   ├── WorkspaceRecord.swift        # iCloud Workspace 多目录拓扑 (WorkspaceDirectory)
│   ├── ScopedID.swift               # ScopedSessionID(hostId, sessionId), ScopedApprovalID
│   ├── ACPTypes.swift               # RpcId(Int|String), ConfigOption, PermissionOption, SessionUpdate
│   └── SessionModels.swift          # SessionSummary, ExecutionMode, WorktreeInfo, HostAdminInventory, TimelineItem, ApprovalItem, DiffFile
├── Storage/
│   ├── HostKeychainStore.swift      # iCloud Keychain 同步读写 + tombstone 合并
│   ├── WorkspaceTopologyStore.swift # NSUbiquitousKeyValueStore 读写 + 变更监听
│   └── LocalCacheStore.swift        # 本机沙盒 JSON/SQLite 离线缓存 (lastAppliedSeq + 近期时间线)
├── Transport/
│   ├── ACPCodec.swift               # JSON-RPC 2.0 编解码与并发请求 Future 匹配
│   └── HostConnection.swift         # Actor: 单机 WS 状态机 + 心跳 + NWPathMonitor + 指数退避重连
├── State/
│   └── MultiHostManager.swift       # @MainActor @Observable: 三端唯一聚合状态容器
└── Rendering/
    ├── MarkdownParser.swift         # 复用演进现有 MarkdownParser（补充代码块与表格）
    └── DiffParser.swift             # Unified Diff 解析模型（文件路径、hunk 行号、增删高亮）
```

### 6.2 `MultiHostManager` 与生命周期策略
- **统一状态暴露**：
  - `hosts: [HostProfile]` & `hostStates: [HostID: HostConnectionState]`
  - `workspaces: [WorkspaceRecord]`（与在线状态联合渲染，Host 离线时依然展示目录树与本地缓存会话）
  - `chatSessions: [SessionItem]`（全局纯对话）
  - `attentionSessions: [SessionItem]`（跨主机汇总 `waitingApproval` 与 `running` 会话）
  - `pendingApprovals: [ApprovalItem]`（全局实时待审批队列）
- **两级订阅与 iOS 前后台**：
  - 前台启动并行连接所有启用主机，默认仅消费连接级轻推送。
  - 打开具体会话时，按本地缓存的 `lastAppliedSeq` 发送 `x-relativity/session.subscribe`；关闭会话延迟 10 秒 `unsubscribe`。
  - iOS 进入后台（`scenePhase == .background`）主动落盘 `lastAppliedSeq` 与时间线缓存并优雅休眠 WS；回到前台（`.active`）立即并发重连并仅对当前可见会话做增量补齐。

---

## 7. Apple 三端 UI 交互架构（macOS / iPadOS / iOS）

采用单个 Xcode Multiplatform App Target（`apple/Relativity/`），底层组件完全共享，仅导航外壳按平台习惯适配。

### 7.1 三端共享核心组件
- `ConversationCanvasView`：统一渲染 Markdown 回复、折叠式 Thinking 块、ToolCall 状态胶囊（`pending` / `in_progress` / `completed` / `failed`）、内联文件编辑 Diff、Plan 步骤清单；会话列表卡片与头部清晰展示 `local` 或 `⎇ worktree · branch` 徽章，关闭/归档 worktree 会话时提供受控清理确认弹窗。
- `ComposerBarView`：自适应多行输入框、`/` 命令与 Skill 自动补全、图片/文件附加、动态配置胶囊条（`Model / Thinking Level / Mode` 直连 `configOptions`）、发送（运行中自动变为 Steering 插话）与中断（`session/cancel`）。
- `GlobalApprovalBanner` & `ApprovalDetailSheet`：任意主机触发审批时顶部滑入非侵入式横幅（显示 `[● 主机名] 工具命令` + 允许/拒绝快捷键）。
- `NewSessionSheet`：区分「在 Workspace 中新建」与「新建纯对话」。在 Workspace 内新建时提供 **`Local（全目录）` / `Worktree（单 Git 仓库隔离）`** 切换：选 `Worktree` 仅列出 `isGitRepo == true` 的目录供单选并可选 `baseRef`（无 Git 仓库时置灰禁用）；多 Harness 可用时展示分段选择器，单 Harness 时自动隐藏。
- `AddWorkspaceSheet` / `EditWorkspaceSheet`：选择在线 Host → 调用 `x-relativity/workspaces.browse` 浏览远端目录 → 支持单 Workspace 内**多目录增删排序**并展示 Git 仓库徽章 → 确认后写入 `WorkspaceTopologyStore` 同步全端。
- `HostDetailView`：原生展示主机连接状态、Worktree 占用列表（支持快捷清理），以及本机 MCP / Plugins（带一键 Toggle 开关）与 Skills 只读列表；底部提供「打开高级管理台」按钮，App 内免登打开 Daemon `GET /admin`。
- `DiffInspectorView`：按需拉取 `x-relativity/workspace.gitDiff` 与 `workspace.readFile` 展示工作区实时代码改动。

### 7.2 三端外壳差异对照

| 维度 | macOS | iPadOS | iOS (iPhone) |
| :--- | :--- | :--- | :--- |
| **窗口与导航** | `WindowGroup(id: "host", for: HostID.self)` **支持一主机一独立窗口** + 可选「全局工作台」窗口 | `NavigationSplitView` 两栏/三栏布局 + 支持 Stage Manager 多窗口 | 双 Tab 极简结构：`工作台` / `主机` |
| **侧边栏结构** | 窗口内按当前 Host 展示：Attention → 纯对话 → Workspaces（全局窗口展示全网聚合） | 左栏顶部 Host 过滤胶囊 + Attention → 纯对话 → Workspaces 项目树 | `工作台` 顶部 **Attention 置顶区** → **纯对话（Chats）** → **Workspaces 树**（Host 离线灰显折叠） |
| **Diff / 工具详情** | 窗口右侧原生 `.inspector` 面板 | 右侧滑出 `.inspector` 面板 | 底部 `.sheet` 弹出查看 |
| **快捷操作** | `MenuBarExtra` 常驻菜单栏（显示在线主机与全局待审批红点）；`Cmd+K` 全局跳会话、`Cmd+.` 中断 | 支持外接键盘 `Cmd+K` / `Cmd+Enter` / `Cmd+.` | 扫码配对、剪贴板自动识别 `relativity://pair`、全局顶部审批浮层 |

---

## 8. 关键边界场景、容错策略与分阶段实施路线

### 8.1 7 大边界容错策略
1. **单机离线隔离**：每个 Host 独立 `HostConnection` Actor，Mac 合盖时仅 `[Mac]` 标灰为只读缓存，其他在线 Linux 主机零抖动。
2. **断网游标续传与自愈**：正常断网按 `afterSeq` 从 Daemon SQLite 增量补齐；若离线过久超出事件保留窗口收到 `resyncRequired: true`，客户端静默调用 `session/load` 重建时间线。
3. **多端并发审批原子 CAS**：Daemon SQLite + 内存状态原子裁决 First-Responder Wins，先响应者生效，后响应者收到 `{ applied: false, reason: "alreadyResolved" }`，同时全网关闭审批卡片。
4. **慢客户端背压保护**：Daemon 为每个 WS 连接设置固定容量发送队列（如 512 帧）；某个极弱网移动端消费阻塞时仅断开该连接并标记需重同步，绝不拖慢下游 `agy acp` 进程或其他在线端。
5. **Daemon 重启自动接续**：重启后会话从 SQLite 恢复为 `idle`（残留 `pending_approvals` 标记 `canceled`）；用户下次发消息时 Supervisor 自动触发 `session/resume` 无感续接上下文。
6. **远端认证过期拦截**：若下游 `agy acp` 返回 JSON-RPC `-32000 (Authentication required)`，Daemon 将错误码与提示清晰透传前端，引导用户在对应主机终端执行 `agy acp --login`。
7. **Worktree 生命周期与防误删保护**：Daemon 清理受管 worktree 前默认执行 `git status --porcelain` 检查；若存在未提交改动或未跟踪文件且未显式确认 `force`，拒绝静默删除并返回脏文件摘要，防止误丢工作成果。

### 8.2 分阶段实施路线

| 阶段 | 目标 | 核心交付物 | 验收标准 |
| :--- | :--- | :--- | :--- |
| **Phase 0（已完成）** | 消除协议盲区 | `agy 1.5.25` 实测报告与协议基线（见第 2 章） | 已完成 `initialize`、`session/*`、权限请求、动态 `configOptions` 真实报文验证 |
| **Phase 1：Rust Daemon** | 单机全能力闭环 | `daemon/` 完整工程（移除 `agy-plugin/`、ACP 进程池含 `additionalDirectories`、受管 `git worktree` 生命周期、SQLite WAL、WS 多路复用、审批仲裁、`x-relativity/*` 含 `admin.inventory`/`toggle`） | `cargo test` 全绿；通过双并发 WS 客户端实测流式对话、断线 `afterSeq` 补发、worktree 创建与安全清理、双端审批 CAS 与重启 `session/resume` |
| **Phase 2：Swift Core** | 多机并发与同步 | `apple/RelativityCore`（`ACPCodec`、`HostConnection`、`MultiHostManager`、iCloud Keychain & 多目录 KVS、四级会话归组、本地缓存、`DiffParser`） | `swift test` 全绿；Mock/本地双 Daemon 实例验证多机隔离、两级订阅、多目录/worktree 归组与增量补发 |
| **Phase 3：Apple 三端 UI** | 日常可用 MVP | `apple/Relativity` Multiplatform Xcode 工程（macOS 多窗口 + MenuBar、iPadOS SplitView、iOS 工作台 + 扫码配对、`Local/Worktree` 切换、`HostDetailView` 开关） | macOS 与 iPhone 实机通过 Tailscale 同时直连 Mac + Linux 主机，流畅完成多目录新建、`local`/`worktree` 对话、切模型、审批与中断 |
| **Phase 4：生产打磨** | 替代主力工作流 | Daemon 内嵌单文件 Web Admin Console（`GET /admin`）、Linux 静态/交叉编译脚本、`systemd --user` / `launchd` 安装命令、Git Diff 查看器、可选审批推送及后续 `codex`/`claude` Harness 接入 | 彻底脱离官方 Desktop SSH 窗口与网页版稳定作为日常主力工具使用 |
