import XCTest
@testable import RelativityCore

final class StorageAndGroupingTests: XCTestCase {
    func testHostKeychainStoreMergeTombstoneAndClusterBundle() throws {
        let backend = InMemorySecretBackend()
        let store = HostKeychainStore(backend: backend)

        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = Date(timeIntervalSince1970: 2_000)
        let hostA = HostProfile(id: "h-a", displayName: "Mac", endpointURL: "ws://a:9420/ws/v2", updatedAt: t0)
        let hostB = HostProfile(id: "h-b", displayName: "Linux", endpointURL: "ws://b:9420/ws/v2", updatedAt: t0)

        try store.upsertHost(hostA, token: "tok-a")
        try store.upsertHost(hostB, token: "tok-b")
        XCTAssertEqual(store.loadActiveHosts().count, 2)

        // Delete hostB -> tombstone prevents older remote snapshot from resurrecting it
        try store.deleteHost(id: "h-b", now: t1)
        XCTAssertEqual(store.loadActiveHosts(now: t1).map(\.id), ["h-a"])
        let merged = try store.mergeRemoteManifest([hostB], now: t1)
        XCTAssertEqual(merged.map(\.id), ["h-a"])

        // Export & import cluster bundle into a fresh store
        let bundle = try store.exportClusterBundleJSON()
        let store2 = HostKeychainStore(backend: InMemorySecretBackend())
        let imported = try store2.importClusterBundleJSON(bundle)
        XCTAssertEqual(imported.map(\.id), ["h-a"])
        XCTAssertEqual(store2.token(for: "h-a"), "tok-a")
    }

    func testFourTierWorkspaceGroupingIncludingWorktreeAndDiscovered() throws {
        let kv = InMemoryKVBackend()
        let topo = WorkspaceTopologyStore(backend: kv)

        let ws1 = WorkspaceRecord(
            id: "ws-1",
            hostId: "h-mac",
            displayName: "Relativity",
            directories: [
                WorkspaceDirectory(path: "/Users/dev/relativity/"),
                WorkspaceDirectory(path: "/Users/dev/shared-lib")
            ],
            pinned: true
        )
        try topo.upsertWorkspace(ws1)

        func makeSession(
            id: String,
            hostId: String = "h-mac",
            kind: SessionKind = .workspace,
            wsId: String? = nil,
            mode: ExecutionMode = .local,
            cwd: String,
            sourceRepo: String? = nil,
            runState: SessionRunState = .idle
        ) -> ScopedSession {
            ScopedSession(
                hostId: hostId,
                summary: SessionSummary(
                    sessionId: id,
                    harnessId: "agy",
                    sessionKind: kind,
                    workspaceId: wsId,
                    executionMode: mode,
                    cwd: cwd,
                    additionalDirectories: [],
                    sourceRepoPath: sourceRepo,
                    worktreeBranch: mode == .worktree ? "relativity/abc" : nil,
                    worktreeBaseRef: mode == .worktree ? "HEAD" : nil,
                    title: id,
                    configOptions: nil,
                    modes: nil,
                    runState: runState,
                    latestSeq: 1,
                    closed: false,
                    pendingApprovalCount: runState == .waitingApproval ? 1 : 0,
                    createdAt: "2026-12-06T00:00:00Z",
                    updatedAt: "2026-12-06T00:00:00Z"
                )
            )
        }

        let sessions = [
            // Chat -> global Chats
            makeSession(id: "s-chat", hostId: "h-linux", kind: .chat, cwd: "/home/dev/.local/share/relativity/scratch", runState: .running),
            // Tier 1: exact workspaceId
            makeSession(id: "s-exact", wsId: "ws-1", cwd: "/Users/dev/relativity"),
            // Tier 2: worktree without workspaceId but matching sourceRepoPath
            makeSession(id: "s-wt", mode: .worktree, cwd: "/Users/dev/.local/share/relativity/worktrees/relativity/1234", sourceRepo: "/Users/dev/relativity", runState: .waitingApproval),
            // Tier 3: legacy CLI session matching secondary workspace directory
            makeSession(id: "s-legacy", cwd: "/Users/dev/shared-lib"),
            // Tier 4: unmatched -> Discovered Projects
            makeSession(id: "s-unmatched", hostId: "h-linux", cwd: "/srv/other-repo")
        ]

        let result = WorkspaceGroupingEngine.group(
            sessions: sessions,
            workspaces: topo.loadActiveWorkspaces()
        )

        XCTAssertEqual(result.attentionSessions.map(\.summary.sessionId), ["s-wt", "s-chat"])
        XCTAssertEqual(result.chatSessions.map(\.summary.sessionId), ["s-chat"])
        XCTAssertEqual(result.groupedWorkspaces.count, 1)
        let wsSessions = Set(result.groupedWorkspaces[0].sessions.map(\.summary.sessionId))
        XCTAssertEqual(wsSessions, Set(["s-exact", "s-wt", "s-legacy"]))
        XCTAssertEqual(result.discoveredProjects.count, 1)
        XCTAssertEqual(result.discoveredProjects[0].path, "/srv/other-repo")
        XCTAssertEqual(result.discoveredProjects[0].hostId, "h-linux")

        let shared = WorkspaceDirectory(path: "/Users/dev/shared-lib/")
        let second = WorkspaceRecord(id: "ws-2", hostId: "h-mac", displayName: "Second", directories: [shared])
        let remote = WorkspaceRecord(id: "ws-3", hostId: "h-linux", displayName: "Remote", directories: [shared])
        let grouped = WorkspaceGroupingEngine.group(
            sessions: [
                makeSession(id: "first", cwd: " /Users/dev/shared-lib/// "),
                makeSession(id: "explicit", wsId: second.id, cwd: shared.path),
                makeSession(id: "remote", hostId: remote.hostId, cwd: shared.path),
            ],
            workspaces: [remote, ws1, second]
        )
        let firstIDs = grouped.groupedWorkspaces.map { $0.sessions.first?.summary.sessionId }
        XCTAssertEqual(firstIDs, ["remote", "first", "explicit"])
    }

    func testQueuedTimelineWritesAreOrderedWithReadsAndDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = LocalCacheStore(directory: directory)
        let id = ScopedSessionID(hostId: "host", sessionId: "session")
        let first = TimelineItem(role: .user, text: "first")
        let second = TimelineItem(role: .assistant, text: "second")
        cache.enqueueTimeline([first], lastAppliedSeq: 1, for: id)
        cache.enqueueTimeline([first, second], lastAppliedSeq: 2, for: id)
        let payload = await cache.readTimeline(for: id)
        XCTAssertEqual(payload?.items, [first, second])
        XCTAssertEqual(payload?.lastAppliedSeq, 2)
        cache.enqueueTimeline([first], lastAppliedSeq: 3, for: id)
        cache.deleteTimeline(for: id)
        XCTAssertNil(cache.loadTimeline(for: id))
        try FileManager.default.removeItem(at: directory)
    }

    func testLocalCacheStoreRoundTrip() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rel_cache_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cache = LocalCacheStore(directory: tmp)

        let sid = ScopedSessionID(hostId: "h1", sessionId: "s1")
        let item = TimelineItem(role: .assistant, text: "cached", firstSeq: 1, lastSeq: 3)
        cache.saveTimeline([item], lastAppliedSeq: 3, for: sid)

        let loaded = cache.loadTimeline(for: sid)
        XCTAssertEqual(loaded?.lastAppliedSeq, 3)
        XCTAssertEqual(loaded?.items.first?.text, "cached")
    }

    func testAppleUbiquitousKVBackendLocalFallbackPersistence() throws {
        let suiteName = "dev.relativity.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let backend1 = AppleUbiquitousKVBackend(defaults: defaults, useUbiquitousStore: false)
        let store1 = WorkspaceTopologyStore(backend: backend1)
        let workspace = WorkspaceRecord(
            id: "ws-local",
            hostId: "h-mac",
            displayName: "Local Workspace",
            directories: [WorkspaceDirectory(path: "/Users/dev/relativity")],
            pinned: true
        )
        try store1.upsertWorkspace(workspace)
        store1.defaultChatHostId = "h-mac"

        let backend2 = AppleUbiquitousKVBackend(defaults: defaults, useUbiquitousStore: false)
        let store2 = WorkspaceTopologyStore(backend: backend2)
        let loaded = store2.loadActiveWorkspaces()
        XCTAssertEqual(loaded.map(\.id), ["ws-local"])
        XCTAssertEqual(loaded.first?.displayName, "Local Workspace")
        XCTAssertEqual(store2.defaultChatHostId, "h-mac")
    }

    func testUpdateWorkspacePreservesMetadataAndRejectsTombstoned() throws {
        let topo = WorkspaceTopologyStore(backend: InMemoryKVBackend())
        let original = WorkspaceRecord(
            id: "ws-edit",
            hostId: "h-dfly",
            displayName: "Original",
            directories: [WorkspaceDirectory(path: "/home/dev/proj-a")],
            accentColor: .purple,
            icon: "terminal.fill",
            pinned: true,
            sortOrder: 3,
            defaultExecutionMode: .worktree,
            defaultHarnessId: "agy"
        )
        try topo.upsertWorkspace(original)

        let updated = try topo.updateWorkspace(
            id: "ws-edit",
            displayName: "Renamed Kernel",
            directories: [
                WorkspaceDirectory(path: "/home/dev/proj-b"),
                WorkspaceDirectory(path: "/home/dev/proj-a")
            ]
        )
        XCTAssertEqual(updated.id, "ws-edit")
        XCTAssertEqual(updated.hostId, "h-dfly")
        XCTAssertEqual(updated.displayName, "Renamed Kernel")
        XCTAssertEqual(updated.directories.map(\.normalizedPath), ["/home/dev/proj-b", "/home/dev/proj-a"])
        XCTAssertEqual(updated.accentColor, .purple)
        XCTAssertEqual(updated.icon, "terminal.fill")
        XCTAssertTrue(updated.pinned)
        XCTAssertEqual(updated.sortOrder, 3)
        XCTAssertEqual(updated.defaultExecutionMode, .worktree)
        XCTAssertEqual(updated.defaultHarnessId, "agy")

        try topo.deleteWorkspace(id: "ws-edit")
        XCTAssertThrowsError(
            try topo.updateWorkspace(
                id: "ws-edit",
                displayName: "Resurrect Attempt",
                directories: [WorkspaceDirectory(path: "/home/dev/proj-b")]
            )
        ) { err in
            XCTAssertEqual(err as? WorkspaceTopologyError, .notFound)
        }
    }

    func testReplaceWorkspacesIsolatesByHost() throws {
        let topo = WorkspaceTopologyStore(backend: InMemoryKVBackend())
        let hostA = WorkspaceRecord(
            id: "ws-a",
            hostId: "host-a",
            displayName: "Host A Workspace",
            directories: [WorkspaceDirectory(path: "/home/a/one")]
        )
        let hostBOld = WorkspaceRecord(
            id: "ws-b-old",
            hostId: "host-b",
            displayName: "Host B Stale",
            directories: [
                WorkspaceDirectory(path: "/home/b/one"),
                WorkspaceDirectory(path: "/home/b/two")
            ]
        )
        try topo.upsertWorkspace(hostA)
        try topo.upsertWorkspace(hostBOld)

        let hostBSynced = WorkspaceRecord(
            id: "ws-b-synced",
            hostId: "ignored-host",
            displayName: "DragonFly gfx",
            directories: [
                WorkspaceDirectory(path: "/home/dev/dfly-gpu/DragonFlyBSD"),
                WorkspaceDirectory(path: "/home/dev/dfly-gpu"),
                WorkspaceDirectory(path: "/home/dev/dfly-amdgpu/DragonFlyBSD")
            ]
        )
        try topo.replaceWorkspaces(forHost: "host-b", with: [hostBSynced])

        let active = topo.loadActiveWorkspaces()
        XCTAssertEqual(active.count, 2)
        XCTAssertTrue(active.contains(where: { $0.id == "ws-a" && $0.hostId == "host-a" }))
        let dfly = try XCTUnwrap(active.first(where: { $0.id == "ws-b-synced" }))
        XCTAssertEqual(dfly.hostId, "host-b")
        XCTAssertEqual(dfly.directories.count, 3)
        XCTAssertFalse(active.contains(where: { $0.id == "ws-b-old" }))
    }
}
