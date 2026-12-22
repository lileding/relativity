import XCTest

@testable import RelativityCore

final class MacSidebarTests: XCTestCase {
    private func session(_ id: String, host: String = "Mac", time: String = "02", kind: SessionKind = .workspace)
        -> ScopedSession
    {
        ScopedSession(
            hostId: host,
            summary: SessionSummary(
                sessionId: id, harnessId: "codex", sessionKind: kind, workspaceId: nil,
                executionMode: .local, cwd: "/src/DragonFlyBSD", additionalDirectories: [],
                sourceRepoPath: nil, worktreeBranch: nil, worktreeBaseRef: nil, title: id,
                configOptions: nil, modes: nil, runState: .idle, latestSeq: 1, closed: false,
                pendingApprovalCount: 0, createdAt: "2026-12-20T00:00:00Z", updatedAt: "2026-12-20T00:00:\(time)Z"))
    }

    func testSearchByHostKeepsScopedApprovalsChatsAndEmptyWorkspaces() {
        let local = session("shared", kind: .chat)
        let remote = session("shared", host: "remote", kind: .chat)
        let host = HostProfile(id: "remote", displayName: "Build host", endpointURL: "wss://preview.invalid")
        let empty = WorkspaceRecord(
            hostId: "remote", displayName: "Ports", directories: [WorkspaceDirectory(path: "/ports")])
        let sections = MacSidebarSections(
            sessions: [local, remote], pinnedIDs: [local.id], workspaces: [empty],
            approvalIDs: [remote.id], query: " BUILD ", hosts: [host])
        XCTAssertEqual(sections.approvals, [remote])
        XCTAssertTrue(sections.pinned.isEmpty)
        XCTAssertTrue(sections.recent.isEmpty)
        XCTAssertEqual(sections.projects.chatSessions, [remote])
        XCTAssertEqual(sections.projects.groupedWorkspaces.map(\.id), [empty.id])
    }

    func testPinnedSessionsAreHostScopedAndRemainInProjects() throws {
        var mac = session("shared")
        mac.summary.projectId = "p"
        mac.summary.projectName = "Kernel"
        var remote = session("shared", host: "remote")
        remote.summary.projectId = "p"
        remote.summary.projectName = "Kernel"
        let chat = session("chat", kind: .chat)
        let pins = [chat.id, session("missing").id, mac.id]
        let decoded = try JSONDecoder().decode([ScopedSessionID].self, from: JSONEncoder().encode(pins))
        let sections = MacSidebarSections(sessions: [mac, remote, chat], pinnedIDs: decoded)
        XCTAssertEqual(sections.pinned.map(\.id), [chat.id, mac.id])
        XCTAssertEqual(sections.recent, [remote])
        XCTAssertEqual(sections.projects.discoveredProjects.count, 2)
        XCTAssertTrue(sections.projects.discoveredProjects.contains { $0.sessions == [mac] })
        let singleHost = MacSidebarSections(sessions: [remote], pinnedIDs: pins)
        XCTAssertTrue(singleHost.pinned.isEmpty)
        XCTAssertEqual(singleHost.recent, [remote])
    }

    func testChatsKeepOlderAndPinnedConversationsAcrossHosts() {
        let older = session("shared", host: "dfly", time: "00", kind: .chat)
        let pinned = session("shared", time: "01", kind: .chat)
        let recent = (10...16).map { session("work-\($0)", time: String($0)) }
        var project = session("project")
        project.summary.projectId = "kernel"
        var closed = session("closed", kind: .chat)
        closed.summary.closed = true
        let rows = [older, pinned, project, closed] + recent
        let sections = MacSidebarSections(sessions: rows, pinnedIDs: [pinned.id])
        XCTAssertEqual(sections.pinned, [pinned])
        XCTAssertFalse(sections.recent.prefix(6).contains(older))
        XCTAssertEqual(sections.projects.chatSessions, Array(recent.reversed()) + [pinned, older])
        let search = MacSidebarSections(sessions: rows, pinnedIDs: [pinned.id], query: "shared")
        XCTAssertEqual(search.projects.chatSessions, [pinned, older])
        let remote = MacSidebarSections(sessions: rows.filter { $0.hostId == "dfly" }, pinnedIDs: [pinned.id])
        XCTAssertEqual(remote.projects.chatSessions, [older])
    }

    func testProjectsAreIndependentOfWorkingDirectories() {
        var first = session("one")
        var second = session("two")
        let unassigned = session("three")
        first.summary.projectId = "1"
        first.summary.projectName = "Kernel"
        second.summary.projectId = "2"
        second.summary.projectName = "IO"
        let rows = [first, second, unassigned]
        let sections = MacSidebarSections(sessions: rows, pinnedIDs: [])
        XCTAssertEqual(sections.projects.discoveredProjects.map(\.displayName).sorted(), ["IO", "Kernel"])
        XCTAssertEqual(sections.projects.chatSessions, [unassigned])
        XCTAssertEqual(sections.recent.count, 3)
        XCTAssertEqual(MacSidebarSections(sessions: rows, pinnedIDs: [], query: "kernel").recent, [first])
    }

    func testCodexActionPageDecodesOptionalKeysAndPagination() throws {
        let data = Data(#"{"rows":[{"title":"First","detail":"A","key":null}],"nextCursor":"after"}"#.utf8)
        let page = try JSONDecoder().decode(CodexActionPage.self, from: data)
        XCTAssertEqual(page.nextCursor, "after")
        XCTAssertEqual(page.rows.first?.title, "First")
        XCTAssertNil(page.rows.first?.key)
    }

    func testCodexToolEditsKeepTheirOriginalTarget() {
        XCTAssertEqual(CodexActionPage.editAction(section: "sections", key: nil), "createSection")
        XCTAssertEqual(CodexActionPage.editAction(section: "sections", key: "s1"), "renameSection")
        XCTAssertEqual(CodexActionPage.editAction(section: "projects", key: "p1"), "renameProject")
        XCTAssertEqual(CodexActionPage.editAction(section: "projects", key: nil), "createProject")
        XCTAssertEqual(CodexActionPage.editAction(section: "queue", key: "q1"), "editQueued")
        XCTAssertNil(CodexActionPage.editAction(section: "models", key: "m1"))
    }

    func testCodexLocalFindReturnsMatchingMessagesWithoutInventingAPage() {
        let items = [
            TimelineItem(role: .user, text: "文件 Report.pdf"),
            TimelineItem(role: .assistant, text: "unrelated"),
            TimelineItem(role: .assistant, text: "中文 report 结果"),
        ]
        let result = CodexActionPage.localMatches(" REPORT ", in: items)
        XCTAssertEqual(result.rows.map(\.detail), ["中文 report 结果", "文件 Report.pdf"])
        XCTAssertNil(result.nextCursor)
        XCTAssertTrue(CodexActionPage.localMatches(" ", in: items).rows.isEmpty)
        XCTAssertEqual(CodexActionPage.editAction(section: "find", key: nil), "find")
        for section in ["fileSearch", "pluginSearch"] {
            XCTAssertEqual(CodexActionPage.editAction(section: section, key: nil), section)
        }
    }

    func testCodexLocalActivityShowsRecentMessagesWithoutEmptyRows() {
        let items = [
            TimelineItem(role: .user, text: "初始问题"),
            TimelineItem(role: .assistant, text: ""),
            TimelineItem(role: .assistant, text: String(repeating: "好", count: 300)),
        ]
        let result = CodexActionPage.localActivity(in: items)
        XCTAssertEqual(result.rows.map(\.title), ["Assistant", "User"])
        XCTAssertEqual(result.rows.first?.detail, String(repeating: "好", count: 200) + "…")
        XCTAssertEqual(result.rows.last?.detail, "初始问题")
        XCTAssertNil(result.nextCursor)
    }

    func testCodexDocumentUploadPreservesOriginalBytes() {
        let file = PromptAttachment(filename: "报告.md", mimeType: "text/markdown", data: Data("内容".utf8), isImage: false)
        let blocks = HostConnection.promptBlocks(text: "", attachments: [file], harnessId: "codex")
        XCTAssertEqual(blocks[0]["resource"]?["uri"]?.stringValue, "file:///报告.md")
        XCTAssertEqual(blocks[0]["resource"]?["blob"]?.stringValue, file.data.base64EncodedString())
        XCTAssertEqual(HostConnection.promptBlocks(text: "", attachments: [file])[0]["type"]?.stringValue, "text")
    }

    func testStructuredPromptAndTranscript() throws {
        let image = PromptAttachment(filename: "paste.png", mimeType: "image/png", data: Data([1]), isImage: true)
        let blocks = HostConnection.promptBlocks(text: "看图", attachments: [image])
        XCTAssertEqual(blocks[0]["text"]?.stringValue, "看图")
        XCTAssertEqual(blocks[1]["data"]?.stringValue, "AQ==")
        XCTAssertEqual(HostConnection.promptBlocks(text: "", attachments: [image]).count, 1)
        let data = Data(#"{"id":"u","role":"user","text":"","images":["image-1.png"]}"#.utf8)
        let item = try JSONDecoder().decode(TimelineItem.self, from: data)
        XCTAssertEqual(TranscriptDelta.Row(.message(item)).images, ["image-1.png"])
    }

    func testApprovalSignalsAndRecentOrder() {
        var running = session("running", time: "05")
        running.summary.runState = .running
        var waiting = session("waiting", time: "04")
        waiting.summary.runState = .waitingApproval
        var pending = session("pending", time: "03")
        pending.summary.pendingApprovalCount = 1
        let chat = session("chat", kind: .chat)
        var closed = session("closed")
        closed.summary.closed = true
        let rows = [pending, closed, chat, waiting, running]
        let sections = MacSidebarSections(
            sessions: rows, pinnedIDs: [closed.id, waiting.id], approvalIDs: [chat.id, pending.id])
        XCTAssertEqual(sections.approvals, [waiting, pending, chat])
        XCTAssertEqual(sections.pinned, [waiting])
        XCTAssertEqual(sections.recent, [running])
        XCTAssertEqual(sections.projects.chatSessions, [running, waiting, pending, chat])
        XCTAssertFalse(sections.projects.discoveredProjects.flatMap(\.sessions).contains(closed))
    }

    func testSearchAndUnpinDoNotLoseOlderSessions() {
        let workspace = WorkspaceRecord(
            hostId: "Mac", displayName: "Kernel", directories: [WorkspaceDirectory(path: "/src/DragonFlyBSD")])
        let rows = (0..<20).map { session("work-\($0)") }
        let sorted = MacSidebarSections(sessions: rows, pinnedIDs: [])
        XCTAssertEqual(sorted.recent.count, 20)
        XCTAssertEqual(sorted.recent, MacSidebarSections(sessions: rows.reversed(), pinnedIDs: []).recent)
        let matches = MacSidebarSections(sessions: rows, pinnedIDs: [], workspaces: [workspace], query: "WORK-19")
        XCTAssertEqual(matches.recent, [rows[19]])
        XCTAssertEqual(matches.projects.groupedWorkspaces.first?.sessions, [rows[19]])
        let project = MacSidebarSections(sessions: rows, pinnedIDs: [], workspaces: [workspace], query: "kernel")
        XCTAssertEqual(project.projects.groupedWorkspaces.first?.sessions.count, rows.count)
        let missing = MacSidebarSections(sessions: rows, pinnedIDs: [], workspaces: [workspace], query: "unknown")
        XCTAssertTrue(missing.projects.groupedWorkspaces.isEmpty)
    }
}
