import RemoteAgyCore
import SwiftUI

struct ConnectionSettingsView: View {
    @Bindable var store: RemoteAgyStore
    let isOnboarding: Bool
    var onConnected: () -> Void = {}
    var onDisconnect: (() -> Void)? = nil

    @State private var serverURL: String = ""
    @State private var token: String = ""
    @State private var isTesting = false
    @State private var isConnecting = false
    @State private var statusMessage: String?
    @State private var isErrorMessage = false
    @State private var showingScanner = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showingScanner = true
                    } label: {
                        Label("扫描 Mac Bridge 二维码配对", systemImage: "qrcode.viewfinder")
                            .font(.headline)
                    }
                } header: {
                    Text("快速配对")
                } footer: {
                    Text("在 Mac 终端启动 remote-agy-bridge 后会打印配对二维码；也可以手动输入 Tailscale / 局域网地址与 Token。")
                }

                Section("Bridge 服务器") {
                    TextField("例如 http://100.x.y.z:8787", text: $serverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField("API Bearer Token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                if let statusMessage {
                    Section {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(isErrorMessage ? .red : .green)
                    }
                }

                Section {
                    Button {
                        Task { await testConnection() }
                    } label: {
                        HStack {
                            Text("测试连接")
                            Spacer()
                            if isTesting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(serverURL.isEmpty || token.isEmpty || isTesting || isConnecting)

                    Button {
                        Task { await saveAndConnect() }
                    } label: {
                        HStack {
                            Text(isOnboarding ? "连接并进入控制台" : "保存并重新连接")
                                .fontWeight(.semibold)
                            Spacer()
                            if isConnecting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(serverURL.isEmpty || token.isEmpty || isTesting || isConnecting)
                }

                if !isOnboarding {
                    Section {
                        Toggle(
                            "启用手机远程审批 (PreToolUse)",
                            isOn: Binding(
                                get: { store.settings.enabled },
                                set: { newVal in
                                    Task { await store.setRemoteApprovalEnabled(newVal) }
                                }
                            )
                        )

                        LabeledContent("连接主机", value: store.hostName.isEmpty ? "—" : store.hostName)
                        LabeledContent("Bridge 版本", value: store.serverVersion.isEmpty ? "—" : store.serverVersion)
                        LabeledContent("超时自动回退桌面", value: "\(store.settings.autoFallbackSeconds) 秒")
                    } header: {
                        Text("远程控制策略")
                    } footer: {
                        Text("开启后，Antigravity Desktop 执行工具前会先推送到本机等待审批；超时或本 App 离线时会自动交回桌面端弹窗，不会阻塞桌面。")
                    }

                    if let onDisconnect {
                        Section {
                            Button("断开并清除凭据", role: .destructive, action: onDisconnect)
                        }
                    }
                }
            }
            .navigationTitle(isOnboarding ? "连接 Mac Bridge" : "连接与设置")
            .sheet(isPresented: $showingScanner) {
                QRScannerView { rawCode in
                    if let payload = PairingPayload.parse(from: rawCode) {
                        serverURL = payload.serverURL
                        token = payload.token
                        statusMessage = "已解析二维码：\(payload.serverURL)"
                        isErrorMessage = false
                        showingScanner = false
                    } else {
                        statusMessage = "二维码格式无效，请确认扫描的是 RemoteAgy 配对码。"
                        isErrorMessage = true
                        showingScanner = false
                    }
                }
            }
            .onAppear {
                if serverURL.isEmpty, let saved = KeychainStore.loadCredentials() {
                    serverURL = saved.serverURL
                    token = saved.token
                }
            }
        }
    }

    private func testConnection() async {
        isTesting = true
        defer { isTesting = false }
        do {
            let info = try await RemoteAgyStore.testConnection(baseURLString: serverURL, token: token)
            statusMessage = "连接成功：\(info.hostName) (v\(info.serverVersion))"
            isErrorMessage = false
        } catch {
            statusMessage = error.localizedDescription
            isErrorMessage = true
        }
    }

    private func saveAndConnect() async {
        isConnecting = true
        defer { isConnecting = false }
        do {
            let info = try await RemoteAgyStore.testConnection(baseURLString: serverURL, token: token)
            KeychainStore.saveCredentials(serverURL: serverURL, token: token)
            await store.connect(baseURLString: serverURL, token: token)
            statusMessage = "已连接 \(info.hostName)"
            isErrorMessage = false
            onConnected()
        } catch {
            statusMessage = error.localizedDescription
            isErrorMessage = true
        }
    }
}
