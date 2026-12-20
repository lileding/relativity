#if DEBUG
  import XCTest
  @testable import RelativityCore

  final class PreviewTests: XCTestCase {
    @MainActor
    func testDiscoveredProjectsWithEqualTimestampsKeepTheirOrder() {
      let manager = MultiHostManager.preview()
      let sessions = manager.allScopedSessions
      let expected = manager.discoveredProjects.map(\.id).sorted()
      XCTAssertGreaterThan(expected.count, 1)
      let regrouped = WorkspaceGroupingEngine.group(
        sessions: sessions.reversed(), workspaces: manager.workspaces)
      XCTAssertEqual(regrouped.discoveredProjects.map(\.id), expected)
    }

    @MainActor
    func testCancelledOpenDoesNotRestoreStaleCache() async throws {
      let manager = MultiHostManager.preview()
      let id = ScopedSessionID(hostId: "preview-0", sessionId: UUID().uuidString)
      let item = TimelineItem(id: "a", role: .user, text: "preview", position: 1)
      manager.cacheStore.enqueueTimeline([item], lastAppliedSeq: 42, for: id)
      defer { manager.cacheStore.deleteTimeline(for: id) }
      let opening = Task { await manager.openSession(id) }
      opening.cancel()
      await opening.value
      XCTAssertNil(manager.timelines[id])
      await manager.openSession(id)
      XCTAssertEqual(manager.timelines[id], [item])
      XCTAssertEqual(manager.cachedSeq(for: id), 42)
      // A disk snapshot has no generation or server cursor.
      XCTAssertFalse(manager.hasOlder(id))
    }

    @MainActor
    func testMobilePreviewIncludesDistinctOriginsAndScopedApproval() throws {
      let manager = MultiHostManager.preview()
      let sessions = manager.allScopedSessions
      XCTAssertEqual(Set(manager.hosts.map(\.accentColor)).count, 2)
      XCTAssertTrue(sessions.contains { $0.summary.sessionKind == .chat })
      XCTAssertEqual(Set(sessions.map(\.summary.harnessId)), ["codex", "agy", "claude"])
      let approval = try XCTUnwrap(manager.pendingApprovals.first)
      let id = ScopedSessionID(hostId: approval.hostId, sessionId: approval.sessionId)
      XCTAssertEqual(manager.sessionSummary(for: id)?.runState, .waitingApproval)
      XCTAssertNil(manager.connection(for: id.hostId))
    }

    @MainActor
    func testIsolatedWorkspace() async throws {
      let manager = MultiHostManager.preview()
      XCTAssertEqual(manager.allScopedSessions.count, 200)
      XCTAssertEqual(manager.hosts.count, 2)
      let workspace = try XCTUnwrap(manager.workspaces.first)
      XCTAssertEqual(workspace.primaryPath, "/src/DragonFlyBSD")
      XCTAssertEqual(workspace.additionalPaths, ["/src/DeltaPorts"])
      try manager.updateWorkspace(
        id: workspace.id, displayName: "Reordered",
        directories: Array(workspace.directories.reversed()), accentColor: .blue)
      XCTAssertEqual(manager.workspaces.first?.primaryPath, "/src/DeltaPorts")
      XCTAssertEqual(manager.workspaces.first?.hostId, workspace.hostId)
      let session = try XCTUnwrap(manager.allScopedSessions.first)
      await manager.openSession(session.id)
      XCTAssertNil(manager.connection(for: session.hostId))
      XCTAssertTrue(
        manager.timelines[session.id]?.contains { $0.text.contains("vm_fault") } == true)
      XCTAssertTrue(
        manager.timelines.values.contains { $0.filter { $0.role == .tool }.count == 100 })
    }
  }
#endif
