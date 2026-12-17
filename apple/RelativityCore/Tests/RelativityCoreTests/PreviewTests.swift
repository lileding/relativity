#if DEBUG
  import XCTest
  @testable import RelativityCore

  final class PreviewTests: XCTestCase {
    @MainActor
    func testIsolatedWorkspace() async throws {
      let manager = MultiHostManager.preview()
      XCTAssertEqual(manager.allScopedSessions.count, 200)
      XCTAssertEqual(manager.hosts.count, 2)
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
