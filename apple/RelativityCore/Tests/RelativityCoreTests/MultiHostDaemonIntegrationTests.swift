#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import RelativityCore

private let mockAgyScript = """
#!/usr/bin/env python3
import json, os, sys

if "--version" in sys.argv:
    print("1.5.25-mock")
    sys.exit(0)

if "acp" not in sys.argv:
    sys.exit(0)

sessions = {}
counter = 0
req_counter = 0

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\\n")
    sys.stdout.flush()

while True:
    line = sys.stdin.readline()
    if not line:
        break
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    if "id" not in msg or "method" not in msg:
        continue
    mid = msg["id"]
    method = msg["method"]
    params = msg.get("params") or {}

    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "protocolVersion": 1,
                "agentInfo": {"name": "MockAgy", "version": "1.5.25-mock"},
                "agentCapabilities": {"loadSession": True}
            }
        })
    elif method == "session/new":
        counter += 1
        sid = f"swift_e2e_{os.getpid()}_{counter}"
        sessions[sid] = {
            "cwd": params.get("cwd"),
            "additionalDirectories": params.get("additionalDirectories", []),
        }
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "available_commands_update", "availableCommands": [{"name": "plan", "description": "Plan"}]}
            }
        })
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "sessionId": sid,
                "configOptions": [
                    {
                        "id": "model",
                        "name": "Model",
                        "category": "model",
                        "type": "select",
                        "currentValue": "gemini-4-neon",
                        "options": [
                            {"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
                            {"value": "gemini-4-carbon", "name": "Gemini 4 Carbon"}
                        ]
                    }
                ],
                "modes": {
                    "currentModeId": "default",
                    "availableModes": [{"id": "default", "name": "Default"}]
                }
            }
        })
    elif method == "session/load":
        sid = params["sessionId"]
        if sid not in sessions:
            send({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,
                  "update":{"sessionUpdate":"agent_message_chunk","content":{"text":"changed while offline"}}}})
            send({"jsonrpc":"2.0","id":mid,"result":{"sessionId":sid}})
            continue
        if sessions[sid].pop("fail", False):
            send({"jsonrpc":"2.0","id":mid,"error":{"code":-32000,"message":"upstream unavailable"}})
            continue
        if sessions[sid].get("prompted"):
            sessions[sid]["fail"] = True
            send({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,
                  "update":{"sessionUpdate":"agent_message_chunk","content":{"text":"official edit"}}}})
        send({"jsonrpc":"2.0","id":mid,"result":{"sessionId":sid}})
    elif method == "session/prompt":
        sid = params["sessionId"]
        sessions[sid]["prompted"] = True
        prompt = params.get("prompt") or []
        text = prompt[0].get("text", "") if prompt else ""
        if "PERM" in text:
            req_counter += 1
            perm_id = f"swift-front:{req_counter}"
            send({
                "jsonrpc": "2.0",
                "id": perm_id,
                "method": "session/request_permission",
                "params": {
                    "sessionId": sid,
                    "toolCall": {"sessionUpdate": "tool_call", "toolCallId": "tc1", "name": "run_command", "status": "pending", "title": "echo ok"},
                    "options": [
                        {"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                        {"optionId": "deny", "name": "Deny", "kind": "reject_once"}
                    ]
                }
            })
            chosen = "none"
            while True:
                rline = sys.stdin.readline()
                if not rline:
                    break
                rline = rline.strip()
                if not rline:
                    continue
                rmsg = json.loads(rline)
                if rmsg.get("id") == perm_id:
                    chosen = ((rmsg.get("result") or {}).get("outcome") or {}).get("optionId", "none")
                    break
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"APPROVED:{chosen}"}}
                }
            })
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        else:
            info = sessions.get(sid, {})
            reply = f"REPLY:{text}:add={len(info.get('additionalDirectories', []))}"
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": reply}}
                }
            })
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
    elif method == "session/close":
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
    else:
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
"""

final class MultiHostDaemonIntegrationTests: XCTestCase {
    private static func allocateFreePort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        XCTAssertEqual(nameRes, 0)
        return UInt16(bigEndian: addr.sin_port)
    }

    private static func relativitydBinaryURL() throws -> URL {
        // apple/RelativityCore/Tests/RelativityCoreTests/MultiHostDaemonIntegrationTests.swift -> repo root
        let fileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = fileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let bin = repoRoot.appendingPathComponent("daemon/target/debug/relativityd")
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            throw XCTSkip("relativityd debug binary not built at \(bin.path); run `cargo build` in daemon/")
        }
        return bin
    }

    private func spawnDaemon(
        binary: URL,
        shimBinDir: URL,
        rootDir: URL,
        port: UInt16,
        token: String
    ) throws -> Process {
        let proc = Process()
        proc.executableURL = binary
        let cfgDir = rootDir.appendingPathComponent("cfg")
        let dataDir = rootDir.appendingPathComponent("data")
        proc.arguments = [
            "run",
            "--host", "127.0.0.1",
            "--port", "\(port)",
            "--config-dir", cfgDir.path,
            "--data-dir", dataDir.path,
            "--token", token
        ]
        var env = ProcessInfo.processInfo.environment
        let origPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = "\(shimBinDir.path):\(origPath)"
        proc.environment = env
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try proc.run()
        return proc
    }

    private func waitHealthy(port: UInt16) async throws {
        let url = URL(string: "http://127.0.0.1:\(port)/healthz")!
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let (_, resp) = try? await URLSession.shared.data(from: url),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200 {
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("Daemon on port \(port) failed to become healthy")
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 8,
        condition: @escaping @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @MainActor
    func testDualRealDaemonMultiHostLifecycleAndIsolation() async throws {
        let bin = try Self.relativitydBinaryURL()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rel_e2e_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let shimDir = tmp.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: shimDir, withIntermediateDirectories: true)
        let shimAgy = shimDir.appendingPathComponent("agy")
        try mockAgyScript.write(to: shimAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shimAgy.path)

        let dirA = tmp.appendingPathComponent("hostA")
        let dirB = tmp.appendingPathComponent("hostB")
        let wsDir1 = tmp.appendingPathComponent("repo1")
        let wsDir2 = tmp.appendingPathComponent("lib2")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wsDir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wsDir2, withIntermediateDirectories: true)

        let portA = try Self.allocateFreePort()
        let portB = try Self.allocateFreePort()
        let procA = try spawnDaemon(binary: bin, shimBinDir: shimDir, rootDir: dirA, port: portA, token: "tok-a")
        let procB = try spawnDaemon(binary: bin, shimBinDir: shimDir, rootDir: dirB, port: portB, token: "tok-b")
        defer {
            if procA.isRunning { procA.terminate() }
            if procB.isRunning { procB.terminate() }
        }

        try await waitHealthy(port: portA)
        try await waitHealthy(port: portB)

        let manager = MultiHostManager(
            keychainStore: HostKeychainStore(backend: InMemorySecretBackend()),
            topologyStore: WorkspaceTopologyStore(backend: InMemoryKVBackend()),
            cacheStore: LocalCacheStore(directory: tmp.appendingPathComponent("cache")),
            clientLabel: "SwiftTest",
            unsubscribeDelaySeconds: 0.1
        )

        try await manager.pair(uriString: "relativity://pair?v=2&id=host-a&name=MacHost&url=ws%3A%2F%2F127.0.0.1%3A\(portA)%2Fws%2Fv2&token=tok-a")
        try await manager.pair(uriString: "relativity://pair?v=2&id=host-b&name=LinuxHost&url=ws%3A%2F%2F127.0.0.1%3A\(portB)%2Fws%2Fv2&token=tok-b")
        await manager.startAll()

        await waitUntil {
            manager.hostStates["host-a"] == .connected
                && manager.hostStates["host-b"] == .connected
                && manager.hostInfos["host-a"] != nil
                && manager.hostInfos["host-b"] != nil
        }
        XCTAssertEqual(manager.hostStates["host-a"], .connected)
        XCTAssertEqual(manager.hostStates["host-b"], .connected)
        XCTAssertEqual(manager.hostInfos["host-a"]?.harnesses.first?.id, "agy")

        // Create multi-dir Workspace on Host A & local session
        let ws = WorkspaceRecord(
            id: "ws-multi",
            hostId: "host-a",
            displayName: "MultiDir",
            directories: [
                WorkspaceDirectory(path: wsDir1.path),
                WorkspaceDirectory(path: wsDir2.path)
            ]
        )
        try manager.upsertWorkspace(ws)

        let sidA = try await manager.createLocalWorkspaceSession(workspace: ws)
        try await manager.sendPrompt(to: sidA, text: "helloA")

        await waitUntil {
            (manager.timelines[sidA] ?? []).contains(where: { $0.text.contains("REPLY:helloA:add=1") })
        }
        let timelineA = manager.timelines[sidA] ?? []
        XCTAssertTrue(timelineA.contains(where: { $0.text.contains("REPLY:helloA:add=1") }))
        XCTAssertGreaterThan(manager.lastSeqBySession[sidA] ?? 0, 0)

        // Create global Chat session on Host B and verify 4-tier grouping
        let sidB = try await manager.createChatSession(hostId: "host-b")
        XCTAssertEqual(manager.groupedWorkspaces.first?.sessions.map(\.summary.sessionId), [sidA.sessionId])
        XCTAssertEqual(manager.chatSessions.map(\.summary.sessionId), [sidB.sessionId])

        // Switch back to sidA while triggering PERM prompt on sidB -> cross-host approval surfaces
        await manager.openSession(sidA)
        await waitUntil { manager.timelines[sidA]?.map(\.text) == ["official edit"] }
        XCTAssertEqual(manager.timelines[sidA]?.map(\.text), ["official edit"])
        await manager.openSession(sidA)
        XCTAssertNotNil(manager.historyErrors[sidA])
        XCTAssertEqual(manager.timelines[sidA]?.map(\.text), ["official edit"])
        await manager.openSession(sidA)
        XCTAssertNil(manager.historyErrors[sidA])
        let permTask = Task {
            try await manager.sendPrompt(to: sidB, text: "PERM check")
        }

        await waitUntil {
            manager.pendingApprovals.contains(where: { $0.hostId == "host-b" && $0.sessionId == sidB.sessionId })
        }
        let approval = try XCTUnwrap(manager.pendingApprovals.first(where: { $0.hostId == "host-b" }))
        let respondRes = try await manager.respondToApproval(approval, optionId: "allow")
        XCTAssertTrue(respondRes.applied)
        try await permTask.value

        // Kill Host A daemon -> Host A disconnects while cached sessions stay, Host B stays online & works
        procA.terminate()
        procA.waitUntilExit()

        await waitUntil {
            manager.hostStates["host-a"] != .connected
        }
        XCTAssertNotEqual(manager.hostStates["host-a"], .connected)
        XCTAssertEqual(manager.hostStates["host-b"], .connected)
        XCTAssertFalse((manager.sessionsByHost["host-a"] ?? []).isEmpty)

        let restarted = try spawnDaemon(binary: bin, shimBinDir: shimDir, rootDir: dirA, port: portA, token: "tok-a")
        defer { if restarted.isRunning { restarted.terminate() } }
        try await waitHealthy(port: portA)
        await waitUntil { manager.timelines[sidA]?.map(\.text) == ["changed while offline"] }
        XCTAssertEqual(manager.timelines[sidA]?.map(\.text), ["changed while offline"])

        await manager.openSession(sidB)
        try await manager.sendPrompt(to: sidB, text: "stillAlive")
        await waitUntil {
            (manager.timelines[sidB] ?? []).contains(where: { $0.text.contains("REPLY:stillAlive:add=0") })
        }
        XCTAssertTrue((manager.timelines[sidB] ?? []).contains(where: { $0.text.contains("REPLY:stillAlive:add=0") }))

        await manager.stopAll()
    }
}
#endif
