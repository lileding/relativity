import Foundation

/// Sections for the shared sidebar, computed after applying the window's host filter.
public struct MacSidebarSections {
    public let approvals: [ScopedSession]
    public let pinned: [ScopedSession]
    public let recent: [ScopedSession]
    public let projects: WorkspaceGroupingResult

    public init(
        sessions: [ScopedSession], pinnedIDs: [ScopedSessionID], workspaces: [WorkspaceRecord] = [],
        approvalIDs: Set<ScopedSessionID> = [], query: String = "", hosts: [HostProfile] = []
    ) {
        let active = sessions.filter { !$0.summary.closed }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches: [ScopedSession]
        if term.isEmpty {
            matches = active
            projects = WorkspaceGroupingEngine.group(sessions: active, workspaces: workspaces)
        } else {
            let groups = WorkspaceGroupingEngine.group(sessions: active, workspaces: workspaces)
            let matchingHosts = Set(hosts.filter { $0.displayName.localizedCaseInsensitiveContains(term) }.map(\.id))
            let named = groups.groupedWorkspaces.filter {
                matchingHosts.contains($0.workspace.hostId)
                    || $0.workspace.displayName.localizedCaseInsensitiveContains(term)
            }
            let members = Set(named.flatMap(\.sessions).map(\.id))
            matches = active.filter {
                matchingHosts.contains($0.hostId) || members.contains($0.id)
                    || $0.summary.title.localizedCaseInsensitiveContains(term)
                    || $0.summary.projectName?.localizedCaseInsensitiveContains(term) == true
                    || $0.summary.cwd.localizedCaseInsensitiveContains(term)
                    || $0.summary.sourceRepoPath?.localizedCaseInsensitiveContains(term) == true
            }
            let filtered = WorkspaceGroupingEngine.group(sessions: matches, workspaces: workspaces)
            let namedIDs = Set(named.map(\.id))
            projects = WorkspaceGroupingResult(
                attentionSessions: filtered.attentionSessions, chatSessions: filtered.chatSessions,
                groupedWorkspaces: filtered.groupedWorkspaces.filter {
                    !$0.sessions.isEmpty || namedIDs.contains($0.id)
                },
                discoveredProjects: filtered.discoveredProjects)
        }

        let sorted = matches.sorted {
            if $0.summary.updatedAt != $1.summary.updatedAt { return $0.summary.updatedAt > $1.summary.updatedAt }
            if $0.hostId != $1.hostId { return $0.hostId < $1.hostId }
            return $0.summary.sessionId < $1.summary.sessionId
        }
        approvals = sorted.filter {
            $0.summary.runState == .waitingApproval || $0.summary.pendingApprovalCount > 0
                || approvalIDs.contains($0.id)
        }
        let pins = Set(pinnedIDs)
        let byID = Dictionary(
            sorted.filter { pins.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        pinned = pinnedIDs.compactMap { byID[$0] }
        let featured = pins.union(approvals.map(\.id))
        recent = sorted.filter { !featured.contains($0.id) }
    }
}
