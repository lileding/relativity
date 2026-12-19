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
