# Relativity

**Relativity** 是一套面向 AI Coding Agent 的端到端 **ACP（Agent Client Protocol）** 跨设备控制系统：在每台开发机/SSH 服务器上运行对等的 Rust 守护进程 **`relativityd`**，通过 **Tailscale** 与原生 **macOS / iPadOS / iOS** 客户端直连，实现稳定、零单点故障的多机多会话协同、权限审批与 Worktree 隔离开发。

> 完整架构与协议设计见 [docs/DESIGN.md](docs/DESIGN.md)。

---

## 核心架构

```text
[Apple Multiplatform App: macOS / iPadOS / iOS (Relativity)]
  · SwiftUI + RelativityCore
  · iCloud Keychain 同步主机凭据，iCloud KVS 同步 Workspace 拓扑
        ▲                                      ▲
        │ ACP over WSS + relativitySeq         │ ACP over WSS + relativitySeq
        │ + x-relativity/*                     │ + x-relativity/*
        ▼                                      ▼
[relativityd (Mac 本机)]               [relativityd (Linux SSH 主机)]
  · Rust / Tokio / Axum / SQLite WAL     · 同一份无差别二进制 (systemd 常驻)
        ▲                                      ▲
        │ ACP v1 (stdio JSON-RPC)              │ ACP v1 (stdio JSON-RPC)
        ▼                                      ▼
[agy acp --process-per-session]        [agy acp --process-per-session]
```

- **对等无中心**：每台主机跑同一份 `relativityd`，MacBook 合盖不影响 iPhone/iPad 直连远端 Linux 主机。
- **Workspace + 纯对话（Chats）**：每个 Workspace 锚定唯一 Host（支持有序多目录，`local` 全目录访问 / `worktree` 单 Git 仓库隔离）；脱离项目目录的自由对话全局汇聚为 `Chats`。
- **会话级 Harness + 轮次级动态配置**：MVP 内置 `agy`（预留 `codex` / `claude` 自动探测），会话中途直接通过 ACP 动态切换模型、思考深度与权限模式。
- **多端并发审批原子仲裁**：`Mac` / `iPad` / `iPhone` 同时在线时同步弹出工具审批，先响应者生效并即时关闭其余设备弹窗。

---

## 快速开始（`relativityd`）

### 1. 编译与运行

```bash
cd daemon
cargo run --release
```

启动后终端将打印：
- 自动探测到的 Tailscale MagicDNS / IPv4 地址（推荐配合 `tailscale serve --bg http://127.0.0.1:9420` 开启 `wss://`）
- 持久化 `host_id` 与 Bearer Token（保存在 `~/.config/relativity/`，权限 `0600`）
- `relativity://pair?v=2&...` 配对链接与终端二维码

### 2. 注册后台常驻服务

```bash
# macOS (LaunchAgent) 或 Linux (systemd --user)
cargo run --release -- service install

# 如需卸载
cargo run --release -- service uninstall
```

Linux SSH 服务器建议额外执行一次 `loginctl enable-linger $USER`，确保退出 SSH 后服务保持常驻。

### 3. 运行测试

```bash
cd daemon
cargo test
```

---

## 仓库结构

- `daemon/` — Rust 对等 ACP 守护进程 `relativityd`（Phase 1 已完成）
- `docs/DESIGN.md` — 详细架构、协议规范与分阶段路线图
- `ios/` — v1 遗留 iOS 工程（将在 Phase 2/3 演进为 `apple/` 三端统一工程）
