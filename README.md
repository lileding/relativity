# RemoteAgy — Antigravity Desktop 原生 iOS 远程控制端

通过 **Rust Mac Bridge 守护进程 + 官方 Antigravity Desktop 插件（`hooks.json`）+ 原生 SwiftUI iOS App**，在 **Tailscale / WireGuard / 局域网** 上实现对 Antigravity Desktop 的稳定实时监控与远程工具审批，替代容易断线白屏的网页 PWA。

## 架构与官方接口能力边界

```text
[iPhone 原生 App (SwiftUI)]
   ▲  WebSocket (/ws/v1?afterSeq=...) + REST API (Bearer Token)
   │  NWPathMonitor 切网自动重连 + 断线游标补发
   ▼
[Mac Bridge: remote-agy-bridge (Rust / Tokio / Axum)]
   ├── 增量监听 ~/.gemini/antigravity/brain/<id>/.system_generated/logs/transcript.jsonl
   └── 接收本机回环 Hook (/internal/hooks/*)
   ▲
   │  stdin/stdout JSON (官方 hooks.json 生命周期)
   ▼
[Antigravity Desktop + remote-agy-desktop 插件]
```

- **已实现（基于官方公开机制）**：
  - 桌面端所有会话实时同步（用户输入、Markdown 回复、思考过程折叠、工具调用参数与返回）。
  - **远程工具权限审批 (`PreToolUse`)**：桌面端准备执行工具时，实时弹窗推送至 iPhone，支持「允许 / 拒绝 / 交回桌面」，超时（默认 50 秒）或 iPhone 离线时自动秒退回桌面端，绝不阻塞桌面。
  - **运行期接力追问 (`Stop` Hook)**：会话仍在运行期间可从 iPhone 排队一条追问，本轮结束时自动继续。
- **官方接口边界说明**：
  - Antigravity 官方 `ConversationService` 暂未公开向已 `Idle` 的桌面会话追加新消息或强制中断的外部 RPC；因此已 `Idle` 会话在 App 内为只读监控状态，需在 Mac 桌面端唤醒。

---

## 快速上手

### 1. 启动 Rust Bridge（Mac 端）

```bash
cd bridge
cargo run --release
```

启动后终端会打印：
- 自动检测到的 Tailscale IP (`100.64.x.x`) 或局域网 IP
- API Bearer Token（持久化在 `~/.config/remote-agy/token`，权限 `0600`）
- `remoteagy://pair?url=...&token=...` 配对二维码

### 2. 安装官方 Antigravity Desktop 插件

```bash
./agy-plugin/remote-agy-desktop/install.sh
```

该脚本会将插件软链接到 `~/.gemini/config/plugins/remote-agy-desktop`。安装后重启 Antigravity Desktop（或在设置中确认插件已启用）。
如需卸载：

```bash
./agy-plugin/remote-agy-desktop/install.sh --uninstall
```

### 3. 编译并安装原生 iOS App

1. 用 Xcode 打开 `ios/RemoteAgy/RemoteAgy.xcodeproj`。
2. 在 Signing & Capabilities 中选择你的 Apple Developer Team。
3. 连接 iPhone 并运行（或运行 iOS Simulator）。
4. 打开 App，扫描终端里打印的二维码（或在模拟器中手动填入 URL 与 Token）。
