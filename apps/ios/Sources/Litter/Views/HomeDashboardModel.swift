import Foundation
import Observation

@MainActor
@Observable
final class HomeDashboardModel {
    private struct Snapshot {
        let connectedServers: [HomeDashboardServer]
        let recentSessions: [HomeDashboardRecentSession]
        let sessionSummaries: [AppSessionSummary]
    }

    private(set) var connectedServers: [HomeDashboardServer] = []
    /// Home list source: pinned threads first (in pin order). If nothing is
    /// pinned, show the 10 most-recent sessions. Hidden threads are always
    /// excluded.
    private(set) var recentSessions: [HomeDashboardRecentSession] = []
    /// Every session we know about across connected servers, newest first —
    /// used by the search view so the user can pick any thread.
    private(set) var allSessions: [HomeDashboardRecentSession] = []
    private(set) var pinnedKeys: [SavedThreadsStore.PinnedKey] = []
    private(set) var hiddenKeys: [SavedThreadsStore.PinnedKey] = []
    private(set) var projects: [AppProject] = []

    var selectedServerId: String? {
        didSet {
            if oldValue != selectedServerId {
                LLog.info(
                    "home.selection",
                    "selected server changed",
                    fields: [
                        "oldServerId": oldValue ?? "",
                        "serverId": selectedServerId ?? ""
                    ]
                )
                SavedProjectStore.selectedServerId = selectedServerId
                if selectedServerId != nil {
                    userClearedSelection = false
                }
                reconcileSelectedProject()
            }
        }
    }

    /// In-memory selection. May be a project derived from sessions, or a
    /// synthetic `(server, cwd)` pair the user just picked via the directory
    /// picker (which hasn't produced a thread yet, so it's not in `projects`).
    var selectedProject: AppProject? {
        didSet {
            if oldValue?.id != selectedProject?.id {
                LLog.info(
                    "home.selection",
                    "selected project changed",
                    fields: [
                        "oldProjectId": oldValue?.id ?? "",
                        "projectId": selectedProject?.id ?? "",
                        "serverId": selectedProject?.serverId ?? "",
                        "cwd": selectedProject?.cwd ?? ""
                    ]
                )
                SavedProjectStore.selectedProjectId = selectedProject?.id
            }
        }
    }

    @ObservationIgnored private weak var appModel: AppModel?
    @ObservationIgnored private(set) var rebuildCount = 0
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var observationGeneration = 0
    @ObservationIgnored private var lastSessionSummaries: [AppSessionSummary] = []
    /// Debounces rapid snapshot changes (e.g. the flood of store events
    /// during `listThreads` loads) so we don't rebuild the home list
    /// hundreds of times per second.
    @ObservationIgnored private var debouncedRefreshTask: Task<Void, Never>?
    /// Set by the UI when the user intentionally clears the server filter
    /// so the snapshot reconciler doesn't re-select a default server.
    private var userClearedSelection = false
    @ObservationIgnored private var preferencesObserver: NSObjectProtocol?
    @ObservationIgnored private var savedServersObserver: NSObjectProtocol?

    init() {
        selectedServerId = SavedProjectStore.selectedServerId
        pinnedKeys = SavedThreadsStore.pinnedKeys()
        hiddenKeys = SavedThreadsStore.hiddenKeys()
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: .litterThreadPreferencesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reloadThreadPreferences()
                self.refreshState()
            }
        }
        savedServersObserver = NotificationCenter.default.addObserver(
            forName: .litterSavedServersDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshState()
            }
        }
    }

    deinit {
        if let preferencesObserver {
            NotificationCenter.default.removeObserver(preferencesObserver)
        }
        if let savedServersObserver {
            NotificationCenter.default.removeObserver(savedServersObserver)
        }
    }

    /// Add a thread to the home list. No-op if already pinned.
    func pinThread(_ key: ThreadKey) {
        let pin = SavedThreadsStore.PinnedKey(threadKey: key)
        guard !pinnedKeys.contains(pin) else { return }
        SavedThreadsStore.add(pin)
        pinnedKeys = SavedThreadsStore.pinnedKeys()
        // Pinning cancels a prior hide.
        if hiddenKeys.contains(pin) {
            SavedThreadsStore.unhide(pin)
            hiddenKeys = SavedThreadsStore.hiddenKeys()
        }
        refreshState()
    }

    func unpinThread(_ key: ThreadKey) {
        let pin = SavedThreadsStore.PinnedKey(threadKey: key)
        SavedThreadsStore.remove(pin)
        pinnedKeys = SavedThreadsStore.pinnedKeys()
        refreshState()
    }

    func hideThread(_ key: ThreadKey) {
        let pin = SavedThreadsStore.PinnedKey(threadKey: key)
        SavedThreadsStore.hide(pin)
        hiddenKeys = SavedThreadsStore.hiddenKeys()
        // Hide removes from pinned too (Rust enforces this); mirror here.
        pinnedKeys = SavedThreadsStore.pinnedKeys()
        refreshState()
    }

    func unhideThread(_ key: ThreadKey) {
        let pin = SavedThreadsStore.PinnedKey(threadKey: key)
        SavedThreadsStore.unhide(pin)
        hiddenKeys = SavedThreadsStore.hiddenKeys()
        refreshState()
    }

    func isPinned(_ key: ThreadKey) -> Bool {
        pinnedKeys.contains(SavedThreadsStore.PinnedKey(threadKey: key))
    }

    /// Clear the active scope so the tasks list shows sessions from every
    /// connected server.
    func clearScope() {
        LLog.info(
            "home.selection",
            "clearing home server/project scope",
            fields: [
                "serverId": selectedServerId ?? "",
                "projectId": selectedProject?.id ?? ""
            ]
        )
        userClearedSelection = true
        selectedServerId = nil
        selectedProject = nil
    }

    func bind(appModel: AppModel) {
        self.appModel = appModel
        guard isActive else { return }
        refreshState()
    }

    func activate() {
        guard !isActive else { return }
        isActive = true
        refreshState()
    }

    func deactivate() {
        guard isActive else { return }
        isActive = false
        observationGeneration &+= 1
        debouncedRefreshTask?.cancel()
        debouncedRefreshTask = nil
    }

    /// Coalesce rapid observation-triggered refreshes. Direct callers
    /// (activate, bind, pin/unpin/hide) still go straight to `refreshState`
    /// so user actions feel immediate.
    private func scheduleObservedRefresh() {
        debouncedRefreshTask?.cancel()
        debouncedRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled, self.isActive else { return }
            self.refreshState()
        }
    }

    private func refreshState() {
        guard isActive, let appModel else {
            connectedServers = []
            recentSessions = []
            projects = []
            return
        }

        reloadThreadPreferences()
        observationGeneration &+= 1
        let generation = observationGeneration
        let snapshot = withObservationTracking {
            let appSnapshot = appModel.snapshot
            let nextConnectedServers = HomeDashboardSupport.sortedConnectedServers(
                from: appSnapshot?.servers ?? [],
                savedServers: SavedServerStore.rememberedServers(),
                activeServerId: appSnapshot?.activeThread?.serverId
            )
            let nextAllSessions = HomeDashboardSupport.recentConnectedSessions(
                from: appSnapshot?.sessionSummaries ?? [],
                serversById: Dictionary(uniqueKeysWithValues: nextConnectedServers
                    .filter(\.canLaunchSessions)
                    .map { ($0.id, $0) }),
                limit: nil
            )
            return Snapshot(
                connectedServers: nextConnectedServers,
                recentSessions: nextAllSessions,
                sessionSummaries: appSnapshot?.sessionSummaries ?? []
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.observationGeneration == generation else { return }
                self.scheduleObservedRefresh()
            }
        }

        rebuildCount += 1
        connectedServers = snapshot.connectedServers
        allSessions = snapshot.recentSessions
        recentSessions = Self.mergedHomeSessions(
            pinned: pinnedKeys,
            hidden: hiddenKeys,
            connectedServers: snapshot.connectedServers,
            allSessions: snapshot.recentSessions
        )
        lastSessionSummaries = snapshot.sessionSummaries
        projects = deriveProjects(sessions: snapshot.sessionSummaries)

        // Keep selectedServerId valid: if the server it points at isn't in
        // the live/launchable list, clear the scope. Default is no filter —
        // we do not auto-select the first connected server.
        if let current = selectedServerId,
           !connectedServers.contains(where: { $0.id == current && $0.canLaunchSessions }) {
            LLog.warn(
                "home.lifecycle",
                "selected server is no longer launchable; clearing scope",
                fields: [
                    "serverId": current,
                    "connectedServers": connectedServers.map {
                        "\($0.id):health=\($0.health):canStart=\($0.canStartThreads):auth=\($0.requiresOpenaiAuth)"
                    }
                ]
            )
            selectedServerId = nil
        }

        reconcileSelectedProject()
        LLog.trace(
            "home.lifecycle",
            "dashboard state refreshed",
            fields: [
                "serverCount": connectedServers.count,
                "launchableServerIds": connectedServers.filter(\.canLaunchSessions).map(\.id),
                "projectCount": projects.count,
                "recentSessionCount": recentSessions.count,
                "allSessionCount": allSessions.count,
                "selectedServerId": selectedServerId ?? "",
                "selectedProjectId": selectedProject?.id ?? ""
            ]
        )
    }

    private func reloadThreadPreferences() {
        pinnedKeys = SavedThreadsStore.pinnedKeys()
        hiddenKeys = SavedThreadsStore.hiddenKeys()
    }

    private func reconcileSelectedProject() {
        guard let serverId = selectedServerId else {
            if selectedProject != nil {
                LLog.info("home.selection", "clearing selected project because no server is selected")
            }
            selectedProject = nil
            return
        }

        let serverProjects = projects.filter { $0.serverId == serverId }

        // Preserve user's current pick if it matches this server (even if it
        // isn't in the derived list yet, e.g. a freshly-picked directory).
        if let current = selectedProject, current.serverId == serverId {
            if let refreshed = serverProjects.first(where: { $0.id == current.id }) {
                LLog.trace(
                    "home.selection",
                    "refreshing selected project from derived project list",
                    fields: ["projectId": refreshed.id, "serverId": serverId, "cwd": refreshed.cwd]
                )
                selectedProject = refreshed
            } else {
                LLog.trace(
                    "home.selection",
                    "preserving synthetic selected project",
                    fields: ["projectId": current.id, "serverId": serverId, "cwd": current.cwd]
                )
            }
            return
        }

        if let persistedId = SavedProjectStore.selectedProjectId,
           let match = serverProjects.first(where: { $0.id == persistedId }) {
            LLog.info(
                "home.selection",
                "restoring persisted selected project",
                fields: ["projectId": match.id, "serverId": serverId, "cwd": match.cwd]
            )
            selectedProject = match
            return
        }

        if let first = serverProjects.first {
            LLog.info(
                "home.selection",
                "selecting first project for selected server",
                fields: ["projectId": first.id, "serverId": serverId, "cwd": first.cwd]
            )
        } else {
            LLog.info(
                "home.selection",
                "selected server has no derived projects yet",
                fields: ["serverId": serverId]
            )
        }
        selectedProject = serverProjects.first
    }

    /// Merge rule:
    /// - If the user has pinned anything, the home list is just their pins
    ///   (in pin order, most-recent-pinned first). No auto-fill from recent.
    /// - If nothing is pinned, fill the list with up to 10 most-recent
    ///   sessions so the home screen isn't empty.
    /// - Hidden threads are always excluded.
    private static func mergedHomeSessions(
        pinned: [SavedThreadsStore.PinnedKey],
        hidden: [SavedThreadsStore.PinnedKey],
        connectedServers: [HomeDashboardServer],
        allSessions: [HomeDashboardRecentSession]
    ) -> [HomeDashboardRecentSession] {
        let hiddenSet = Set(hidden)
        let candidates = allSessions.filter {
            !hiddenSet.contains(SavedThreadsStore.PinnedKey(threadKey: $0.key))
        }
        if !pinned.isEmpty {
            let byKey = Dictionary(uniqueKeysWithValues: candidates.map {
                (SavedThreadsStore.PinnedKey(threadKey: $0.key), $0)
            })
            let serversById = Dictionary(uniqueKeysWithValues: connectedServers.map { ($0.id, $0) })
            return pinned.compactMap { pin in
                if let existing = byKey[pin] {
                    return existing
                }
                guard !hiddenSet.contains(pin), let server = serversById[pin.serverId] else {
                    return nil
                }
                return placeholderPinnedSession(for: pin.threadKey, server: server)
            }
        }
        return Array(candidates.prefix(10))
    }

    private static func placeholderPinnedSession(
        for key: ThreadKey,
        server: HomeDashboardServer
    ) -> HomeDashboardRecentSession {
        HomeDashboardRecentSession(
            key: key,
            serverId: key.serverId,
            serverDisplayName: server.displayName,
            agentRuntimeKind: server.agentRuntimes.first(where: \.available)?.kind ?? .codex,
            isLocal: server.isLocal,
            sessionTitle: "Loading thread",
            preview: "",
            cwd: "",
            model: "",
            agentLabel: nil,
            updatedAt: Date(timeIntervalSince1970: 0),
            hasTurnActive: false,
            isResumed: false,
            isSubagent: false,
            isFork: false,
            lastResponsePreview: nil,
            lastResponseTurnId: nil,
            lastUserMessage: nil,
            lastToolLabel: nil,
            stats: nil,
            tokenUsage: nil,
            recentToolLog: [],
            lastTurnStart: nil,
            lastTurnEnd: nil
        )
    }

    /// Called when the user picks a fresh directory via the "new project"
    /// flow. The (server, cwd) may have no threads yet, so we synthesize the
    /// project locally and select it. It will appear in `projects` naturally
    /// once the first thread is created.
    func selectFreshProject(serverId: String, cwd: String) {
        LLog.info(
            "home.selection",
            "selecting fresh project from directory picker",
            fields: ["serverId": serverId, "cwd": cwd]
        )
        selectedServerId = serverId
        let id = projectIdFor(serverId: serverId, cwd: cwd)
        if let existing = projects.first(where: { $0.id == id }) {
            selectedProject = existing
        } else {
            selectedProject = AppProject(
                id: id,
                serverId: serverId,
                cwd: cwd,
                lastUsedAtMs: nil
            )
        }
    }
}
