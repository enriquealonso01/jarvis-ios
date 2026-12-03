import SwiftUI

/// A Hermes server's Sessions list (#1046): the server, its saved connection, and the Profile the
/// list opens on, searching `query` when a chat's `/resume` opened it (#1053). The home's list
/// (#709) opens on no Profile, which takes the server's pick or the host's `current`.
struct HermesSessionListEntry: Hashable, Identifiable {
    let id = UUID()
    let server: URL
    let connection: BotConnection
    let profile: String?
    var query = ""

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A Hermes server's sessions in one Profile, or in every Profile with each row tagged (#709)
/// (#1046): the webui list's rows, live states and row menu, on a `SessionListViewModel` with a
/// Hermes backend. It is the Sessions side of the Hermes home (#709), where `home` gives it the
/// home's chrome and its Tasks, Kanban, Skills, Memory and Usage rows, or pushed from a chat's
/// `/sessions`; either way it sits on a stack it brings no navigation container to, and a row
/// opens in the main chat on top of it. Its socket listens while it is on screen, rests
/// while a chat covers it, and closes when it leaves or the app goes to the background. Rows
/// rename, pin, archive (with Undo and an Archived screen), delete and export as JSON (#1048), and
/// duplicate (#1051).
/// Its project rows are the host's folder-based project lanes (#1052): a pick filters the list to
/// one lane, and a row's Move to Project changes the session's working folder. Its search (#1053)
/// filters the loaded rows at once and then adds the host's matches, which reach past the loaded
/// pages; a bot's Bot Chat among them opens in that bot. Every page it reads goes to the offline
/// cache (#1054), which it shows, read-only, while it connects, and under the offline banner while
/// the host can't be reached.
/// As the home's list it opens the session a link named (#1176), as that session's row would, and
/// a Shortcut's new session (#1180) and a share (#1181), as New Session would.
struct HermesSessionListView: View {

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.modelContext) private var modelContext
    @AppStorage(SessionRowDisplaySettings.showMessageCountKey) private var showsMessageCount = true
    @AppStorage(SessionRowDisplaySettings.showWorkspaceKey) private var showsWorkspace = true
    @AppStorage(AppHaptics.isEnabledKey) private var isHapticsEnabled = true
    @AppStorage(SessionSidebarDisclosureSettings.projectsAreExpandedKey)
    private var projectsAreExpanded = SessionSidebarDisclosureSettings.defaultProjectsAreExpanded
    @AppStorage(SectionVisibilitySettings.tasksKey) private var showsTasks = true
    @AppStorage(SectionVisibilitySettings.skillsKey) private var showsSkills = true
    @AppStorage(SectionVisibilitySettings.memoryKey) private var showsMemory = true
    @AppStorage(SectionVisibilitySettings.insightsKey) private var showsInsights = true
    @AppStorage(HeaderLogoColor.storageKey) private var headerLogoColorHex = HeaderLogoColor.defaultHex
    private let entry: HermesSessionListEntry
    private let home: HermesHome?
    /// The session a link named, held by `ContentView` until this list looks it up.
    @Binding private var pendingLink: HermesSessionDestination?
    /// The new session a Shortcut asked for, held by `ContentView` until this list can open it.
    @Binding private var pendingNewChat: HermesNewChatDestination?
    /// The share `ContentView` reserved, and how this list tells it the share is moving, let go
    /// (opened, or discarded after it failed), kept queued or cut short.
    private let pendingShare: SharedImportReservation?
    private let claimShare: (SharedImportReservation) -> Bool
    private let didRouteShare: (SharedImportReservation) -> Void
    private let didDeclineShare: (SharedImportReservation) -> Void
    private let didAbandonShare: (SharedImportReservation) -> Void
    /// Moving `pendingShare` into its new session's draft; leaving cancels it.
    @State private var shareTransfer: Task<Void, Never>?
    /// A share whose move failed, still claimed, until the user discards it or the alert closes (#1196).
    @State private var failedShare: HermesShareFailure?
    @State private var viewModel: SessionListViewModel
    /// The chat, pushed screens, sheets and confirmations over the rows.
    @State private var covers = HermesSessionListCovers()
    /// The Approvals count the home's row shows, and the page a tapped approval notification asks for.
    @State private var approvals = JarvisApprovalsStore.shared
    /// New Session's "where?" sheet (JARVIS workspaces) is up.
    @State private var isChoosingWorkspace = false
    @State private var actionToast = ActionToastState()
    /// The project lane the list shows; nil shows every session.
    @State private var selectedProjectID: String?
    /// JARVIS: the origin the list shows (`SessionOrigin`). It opens on the chats started in
    /// the app, every time; calls, Signal threads and the rest are one tap away.
    @State private var origin: SessionOrigin = .app
    @State private var searchText: String
    /// The home's header has grown its search pill into a field (`SessionsHeader`).
    @State private var isSearchExpanded = false
    @FocusState private var isSearchFieldFocused: Bool

    /// The list a chat's `/sessions` pushed.
    init(entry: HermesSessionListEntry) {
        self.init(entry: entry, model: Self.model(for: entry), home: nil)
    }

    /// The Sessions side of the Hermes home, on a `model` the home keeps across its switch, so a
    /// switch back shows the last rows at once (#709), and opening the session `pendingLink` names,
    /// the new session `pendingNewChat` asks for and `pendingShare`.
    init(entry: HermesSessionListEntry, model: SessionListViewModel, home: HermesHome?,
         pendingLink: Binding<HermesSessionDestination?> = .constant(nil),
         pendingNewChat: Binding<HermesNewChatDestination?> = .constant(nil),
         pendingShare: SharedImportReservation? = nil,
         claimShare: @escaping (SharedImportReservation) -> Bool = { _ in false },
         didRouteShare: @escaping (SharedImportReservation) -> Void = { _ in },
         didDeclineShare: @escaping (SharedImportReservation) -> Void = { _ in },
         didAbandonShare: @escaping (SharedImportReservation) -> Void = { _ in }) {
        self.entry = entry
        self.home = home
        _pendingLink = pendingLink
        _pendingNewChat = pendingNewChat
        self.pendingShare = pendingShare
        self.claimShare = claimShare
        self.didRouteShare = didRouteShare
        self.didDeclineShare = didDeclineShare
        self.didAbandonShare = didAbandonShare
        _searchText = State(initialValue: entry.query)
        _viewModel = State(initialValue: model)
    }

    /// The list's view model, reading `entry`'s server through its saved connection.
    static func model(for entry: HermesSessionListEntry) -> SessionListViewModel {
        let server = entry.server
        return SessionListViewModel(server: server, hermes: HermesSessionListSource(
            connection: entry.connection, profile: entry.profile, makeWire: { BotClient(saved: $0, server: server) }
        ))
    }

    var body: some View {
        List {
            if let home {
                SessionsHeader(
                    logoColor: HeaderLogoColor.color(for: headerLogoColorHex), avatar: home.avatar,
                    field: SessionsHeader.Field(isExpanded: isSearchExpanded, text: $searchText,
                                                isFocused: $isSearchFieldFocused, close: closeSearch),
                    openSearch: openSearch
                )
                .sessionsTopChromeListRow()
            }
            if viewModel.showsOfflineCache {
                OfflineCacheBanner()
                    .padding(.top, 16)
                    .sessionsScreenListRow()
            }
            SessionSidebarUtilityRows(
                viewModel: viewModel, topPadding: 10, automatedVisibility: .showAll, sectionVisibility: sectionVisibility,
                profilesAreExpanded: .constant(false), projectsAreExpanded: $projectsAreExpanded,
                selectedProjectID: $selectedProjectID, projectPendingDeletion: $covers.deletingProject,
                projectPendingRename: $covers.renamingProject, openDestination: open, switchActiveProfile: { _ in },
                presentProjectCreation: { covers.creatingProject = HermesProjectCreation(folder: "") }
            )
            // This phone's offline-born chats first, each opening the chat
            // holding its queued messages. A search looks for the host's
            // sessions, not these, and they are the app's own.
            if !isSearching && origin == .app { localPendingChatsSection }
            // The origin filter narrows the rows, in sections; a search reads every origin, flat.
            let rows = filteredRows
            SessionListRowsSection(
                viewModel: viewModel,
                searchText: searchText,
                sessions: rows.shown,
                emptyTitle: emptyTitle,
                emptyDescription: emptyDescription,
                isSearchActive: false,
                showsMessageCount: showsMessageCount,
                showsWorkspace: showsWorkspace,
                selectedSessionID: nil,
                actions: actions,
                originFilter: isSearching ? nil : SessionOriginFilterBar.Model(
                    selection: $origin, summaries: viewModel.originSummaries(rows.listed)),
                groups: isSearching ? nil : viewModel.groups(rows.shown)
            )
            // A search reads the host's whole list, so it pages nothing in.
            if showsLoadMore && !isSearching { loadMoreRow }
            // The cache holds no archived rows to show, and the Archived screen lists one Profile.
            if !viewModel.isViewingCachedData && !viewModel.hermesShowsAllProfiles { archivedRow }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .animation(SessionListMotion.disclosureAnimation(reduceMotion: reduceMotion), value: projectsAreExpanded)
        .overlay(alignment: .bottom) {
            ActionToastView(state: actionToast)
                .frame(maxWidth: 420)
                .padding(.horizontal, 24)
                .padding(.bottom, 22)
        }
        .refreshable { await viewModel.refreshHermes(modelContext: modelContext) }
        // Debounced inside; a new query or Profile cancels the search in flight.
        .task(id: SearchScope(profile: profile, showsAll: viewModel.hermesShowsAllProfiles, text: searchText)) {
            await viewModel.searchSessions(query: searchText)
        }
        .modifier(chrome)
        // Keyed by the chat, so a Profile picked in an empty chat replaces its screen (#1015).
        .navigationDestination(item: $covers.chat) { chat in
            // `/sessions` and `/resume` in the chat come back here, in the chat's Profile, searching
            // what they name. A new session's create answer and its failures reach the list, so
            // the row it stands in for settles or leaves.
            ChatView(hermesSession: chat, onReplace: { replaced in
                self.covers.chat = replaced
                // A `/clear` or `/new` replacement starts another new session, whose row the
                // host has yet to send: the placeholder shows for it too.
                if case .new = replaced.target { self.viewModel.insertHermesPlaceholder(for: replaced) }
            }, onOpenSessions: { opened in
                self.covers.chat = nil
                if let listed = opened.profile, listed != profile || viewModel.hermesShowsAllProfiles {
                    Task { await viewModel.selectHermesProfile(listed) }
                }
                searchText = opened.query
                if !opened.query.isEmpty && home != nil { isSearchExpanded = true }
            }, onHermesNewChatIdentified: { key in
                // Only a new chat's create answer tells the list anything: every attach of a
                // session's own chat reports its root too, and none of that is a create
                // answering, so the records the list keeps for new chats stay theirs alone.
                guard case .new = chat.target else { return }
                viewModel.noteHermesNewChat(id: chat.id, key: key)
            }, onHermesNewChatFailed: {
                guard case .new = chat.target else { return }
                if viewModel.noteHermesNewChatFailed(id: chat.id) { showNewChatNotice() }
            })
            .id(chat.id)
        }
        .navigationDestination(isPresented: $covers.showingCalls) { CallsView() }
        .sheet(isPresented: $isChoosingWorkspace) { workspaceSheet }
        .navigationDestination(isPresented: $covers.showingFiles) {
            // The folder is the host user's, whatever Profile the list shows; before the list
            // has named one (or on a list of every Profile) the default Profile signs downloads.
            JarvisFilesView(server: entry.server, connection: entry.connection, profile: profile ?? "default")
        }
        .navigationDestination(isPresented: $covers.showingDocuments) {
            // Documents are files in the host user's folder too, signed as Files signs them.
            JarvisDocumentsView(place: JarvisDocuments.Place(server: entry.server, connection: entry.connection,
                                                             profile: profile ?? "default"))
        }
        .navigationDestination(isPresented: $covers.showingApprovals) {
            JarvisApprovalsView(server: entry.server)
        }
        .navigationDestination(isPresented: $covers.showingArchived) {
            if let profile {
                ArchivedSessionsView(server: entry.server, hermes: .saved(entry.connection, server: entry.server, profile: profile))
            }
        }
        .navigationDestination(item: $covers.tasks) { entry in
            TasksView(server: entry.server, onAPIError: { _ in }, client: entry.client, newTaskProfile: entry.newTaskProfile)
                .id(entry.id)
        }
        .navigationDestination(item: $covers.skills) { entry in
            SkillsView(client: entry.client, profile: entry.client.profile, onAPIError: { _ in })
                .id(entry.id)
        }
        .navigationDestination(item: $covers.memory) { entry in
            MemoryView(server: entry.server, client: entry.client, profile: entry.client.profile, onAPIError: { _ in })
                .id(entry.id)
        }
        .navigationDestination(item: $covers.insights) { entry in
            InsightsView(client: entry.client, profile: entry.client.profile, onAPIError: { _ in })
                .id(entry.id)
        }
        .sheet(item: $covers.renaming, onDismiss: { viewModel.clearRenameError() }) { session in
            SessionRenameSheet(initialTitle: SessionRowView.displayTitle(for: session), isSaving: viewModel.isRenamingSession,
                               errorMessage: viewModel.renameErrorMessage) {
                covers.renaming = nil
            } onSave: { title in
                Task { if await rename(session, to: title) { covers.renaming = nil } }
            }
            .presentationDetents([.medium])
        }
        .sheet(item: $covers.exported) { item in
            SessionExportShareSheet(fileURL: item.fileURL)
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
                // Each export has its own temp directory (`SessionListViewModel.export`).
                .onDisappear { try? FileManager.default.removeItem(at: item.fileURL.deletingLastPathComponent()) }
        }
        .sheet(item: $covers.creatingProject, onDismiss: {
            viewModel.clearProjectSheetError()
            covers.moving = covers.movingAfterCreation
            covers.movingAfterCreation = nil
        }) { creation in
            ProjectCreationSheet(
                existingProjectCount: viewModel.projects.count, isSaving: viewModel.isCreatingProject,
                folder: ProjectFolderField(initialPath: creation.folder) { await viewModel.completeHermesFolder($0) },
                errorMessage: viewModel.projectSheetErrorMessage
            ) {
                covers.creatingProject = nil
            } onSave: { name, color, folder in
                Task {
                    guard let saved = await viewModel.createHermesProject(named: name, color: color, folder: folder ?? "") else { return }
                    covers.movingAfterCreation = creation.move(intoProjectNamed: name, savedOn: saved, isBusy: creation.session
                        .map { viewModel.attentionState(for: $0) != nil } ?? false)
                    covers.creatingProject = nil
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $covers.renamingProject, onDismiss: { viewModel.clearProjectSheetError() }) { project in
            ProjectRenameSheet(project: project, isSaving: viewModel.isRenamingProject,
                               errorMessage: viewModel.projectSheetErrorMessage) {
                covers.renamingProject = nil
            } onSave: { name, color in
                Task { if await viewModel.rename(project, named: name, color: color) { covers.renamingProject = nil } }
            }
            .presentationDetents([.medium])
        }
        .alert(Text(verbatim: covers.moving?.title ?? ""), isPresented: Binding(get: { covers.moving != nil }, set: { if !$0 { covers.moving = nil } }),
               presenting: covers.moving) { move in
            Button("Cancel", role: .cancel) {}
            Button("Move") { Task { await self.move(move) } }
        } message: { move in
            Text(verbatim: move.message)
        }
        // Discard is the only action: kept, the same files would fail the same way. The share stays
        // claimed meanwhile; the alert closing any other way (a Cancel iOS adds, Escape, leaving)
        // queues it again instead.
        .alert("Couldn’t Add Shared Files",
               isPresented: Binding(get: { failedShare != nil }, set: { if !$0 { queueFailedShareAgain() } }),
               presenting: failedShare) { failure in
            Button("Discard Share", role: .destructive) {
                failedShare = nil
                didRouteShare(failure.share)
            }
        } message: { failure in
            Text(verbatim: failure.reason + "\n\n"
                 + String(localized: "Nothing was added. Discard deletes this saved share from JARVIS."))
        }
        .modifier(SessionActionConfirmations(
            viewModel: viewModel, sessionPendingDeletion: $covers.deleting, projectPendingDeletion: $covers.deletingProject,
            deleteSession: { session in Task { await delete(session) } },
            deleteProject: { project in Task { _ = await viewModel.delete(project) } }
        ))
        .task { await viewModel.openHermes(modelContext: modelContext) }
        // The home keeps the Approvals count fresh while it is on screen, and a tapped approval
        // notification opens the page over whatever covers the rows.
        .task(id: scenePhase == .active && home != nil && covers.chat == nil) {
            guard scenePhase == .active, home != nil, covers.chat == nil else { return }
            await approvals.watch()
        }
        .onChange(of: approvals.wantsOpen, initial: true) {
            guard approvals.wantsOpen, home != nil else { return }
            approvals.wantsOpen = false
            covers.bringForward()
            covers.showingApprovals = true
        }
        // A link arriving while a chat, screen or sheet covers the rows pops and closes them, so
        // what it opens or says shows here.
        .onChange(of: pendingLink, initial: true) { covers.accept(pendingLink, on: entry.server) }
        .task(id: pendingLink) { await openPendingLink() }
        // A Shortcut's new session and a share bring the rows forward at once, and open once the
        // list has read the host live, whichever Profile the request names. A share reserved while
        // another moves into its draft opens once that move ends.
        .onChange(of: NewChatReadiness(request: pendingNewChat, share: pendingShare?.reservationID, profile: profile,
                                       isLive: viewModel.isHermesLive, isTransferringShare: shareTransfer != nil),
                  initial: true) {
            openPendingNewChat()
            openPendingShare()
        }
        .onDisappear {
            shareTransfer?.cancel()
            shareTransfer = nil
            queueFailedShareAgain()
            actionToast.dismiss()
            if covers.chat == nil { viewModel.closeHermes() } else { viewModel.pauseHermes() }
        }
        // A lane the host no longer lists (deleted here or on Desktop, or another Profile's) clears.
        .onChange(of: viewModel.projects) {
            if let selectedProjectID, !viewModel.projects.contains(where: { $0.projectId == selectedProjectID }) {
                self.selectedProjectID = nil
            }
        }
        .onChange(of: covers.chat) { old, new in
            if let old, new?.id != old.id {
                if case .session(_, let key) = old.target { viewModel.noteHermesReturn(from: key) }
                // A new chat's close is its own note: one whose create never answered a key
                // leaves its placeholder (the host holds no row for it), while one that keyed
                // counts as a return from the session it created — its target stays `.new`,
                // so it cannot take the line above.
                if case .new = old.target { viewModel.noteHermesNewChatClosed(id: old.id) }
            }
            if let new, new.id != old?.id { SessionOpenSignpost.begin(sessionID: new.id.uuidString) }
            // A closed chat uncovers the list: `.task` does not run again, so it opens here,
            // listens once more and reads at once — the read mark a reply that finished while
            // the chat was open owes, and everything that changed meanwhile, show without a
            // manual refresh. A new chat that rolled back under the cover says so now.
            if old != nil, new == nil, !covers.isCoveredByScreen {
                showHermesNewChatNoticeIfNeeded()
                Task { await viewModel.openHermes(modelContext: modelContext) }
            }
        }
        // A pushed screen (Tasks, Files, …) closed the list's socket when it covered the rows;
        // uncovered, the list opens again and is live.
        .onChange(of: covers.isCoveredByScreen) { _, covered in
            if !covered, covers.chat == nil {
                showHermesNewChatNoticeIfNeeded()
                if !viewModel.isHermesConnected {
                    Task { await viewModel.openHermes(modelContext: modelContext) }
                }
            }
        }
        .onChange(of: viewModel.sessions.count, initial: true) { LaunchSignpost.end(rows: viewModel.sessions.count) }
        .onChange(of: scenePhase) {
            switch scenePhase {
            case .background: viewModel.closeHermes()
            // Control Center and banners (`.inactive`) keep the socket; only a closed list reopens.
            case .active where covers.chat == nil && !covers.isCoveredByScreen && !viewModel.isHermesConnected:
                Task { await viewModel.openHermes(modelContext: modelContext) }
            default: break
            }
        }
    }

    /// The listed Profile, and the one New Session opens in; nil until a home list without a
    /// pick has asked the host.
    private var profile: String? { viewModel.hermesProfile ?? entry.profile }

    /// The home's Tasks, Kanban, Skills, Memory and Usage rows, as Settings shows them (#709), and
    /// the project lanes of the one listed Profile. A search drops the links but keeps the lanes,
    /// so the lane it searches in stays in view and can change.
    private var sectionVisibility: SidebarSectionVisibility {
        let isHome = home != nil && !isSearchExpanded
        return SidebarSectionVisibility(
            bots: false, tasks: isHome && showsTasks, skills: isHome && showsSkills,
            memory: isHome && showsMemory, insights: isHome && showsInsights, activeProfile: false,
            projects: !viewModel.hermesShowsAllProfiles, calls: isHome, files: isHome, documents: isHome,
            approvals: isHome
        )
    }

    /// Pushes a home row's screen: Tasks, Skills, Memory and Usage on the listed Profile (the one
    /// New Session opens in, on a list of every Profile).
    private func open(_ destination: SessionListUtilityDestination) {
        let server = entry.server, connection = entry.connection
        if destination == .calls { covers.showingCalls = true; return }
        if destination == .files { covers.showingFiles = true; return }
        if destination == .documents { covers.showingDocuments = true; return }
        if destination == .approvals { covers.showingApprovals = true; return }
        guard let profile else { return }
        switch destination {
        case .tasks:
            covers.tasks = HermesTasksEntry(server: server, client: HermesCronClient(saved: connection, server: server), newTaskProfile: profile)
        case .skills:
            covers.skills = HermesSkillsEntry(client: HermesSkillsClient(saved: connection, server: server, profile: profile))
        case .memory:
            covers.memory = HermesMemoryEntry(server: server, client: HermesMemoryClient(saved: connection, server: server, profile: profile))
        case .insights:
            covers.insights = HermesInsightsEntry(client: HermesInsightsClient(saved: connection, server: server, profile: profile))
        default:
            break
        }
    }

    /// The home's chrome, or the pushed list's own title and toolbar.
    private var chrome: some ViewModifier {
        HermesSessionListChrome(home: home, searchText: $searchText, profileMenu: { profileMenu },
                                filter: { profileFilter }, newSession: { newSessionButton })
    }

    private func openSearch() {
        withAnimation(SessionListMotion.searchChromeAnimation(reduceMotion: reduceMotion)) { isSearchExpanded = true }
        isSearchFieldFocused = true
    }

    private func closeSearch() {
        searchText = ""
        isSearchFieldFocused = false
        withAnimation(SessionListMotion.searchChromeAnimation(reduceMotion: reduceMotion)) { isSearchExpanded = false }
    }

    /// New Session (JARVIS workspaces). With no project that names a folder, a tap starts a
    /// session at once, as in Hermex. Otherwise the tap asks where: the project lane on screen
    /// first, then General (the Profile's default folder) and every other workspace. A session's
    /// workspace is its working folder (`cwd`), so the host loads that folder's AGENTS.md /
    /// CLAUDE.md / .hermes.md into the new conversation. The choice is a sheet rather than a
    /// menu: with 15+ projects a list reads better, and a toolbar menu closed itself under the
    /// list's live updates in Maestro run 39626602327.
    private var newSessionButton: some View {
        Button("New Session", systemImage: "square.and.pencil") {
            if workspaces.isEmpty { startNewSession(in: nil) } else { isChoosingWorkspace = true }
        }
        // Offline-first: a new chat opens locally with no network; its first
        // message queues and the first connect drains it.
        .disabled(profile == nil)
    }

    private var workspaceSheet: some View {
        // The user's projects (the Hermes projects JARVIS registered), then the host's automatic
        // per-repository lanes, each in the host's order.
        let userWorkspaces = workspaces.filter { $0.hermes?.isAutomatic != true }
        let repositories = workspaces.filter { $0.hermes?.isAutomatic == true }
        return NavigationStack {
            List {
                Section {
                    if let lane = workspaces.first(where: { $0.projectId == selectedProjectID }) {
                        workspaceRow(String(localized: "In \(lane.name ?? lane.hermes?.folder ?? "")"),
                                     systemImage: "folder.fill", folder: lane.hermes?.folder)
                    }
                    workspaceRow(String(localized: "General"), systemImage: "bubble.left.and.bubble.right", folder: nil)
                }
                if !userWorkspaces.isEmpty {
                    Section("Workspaces") {
                        ForEach(userWorkspaces) { project in
                            workspaceRow(project.name ?? project.hermes?.folder ?? "", systemImage: "folder",
                                         folder: project.hermes?.folder)
                        }
                    }
                }
                if !repositories.isEmpty {
                    Section("Repositories") {
                        ForEach(repositories) { project in
                            workspaceRow(project.name ?? project.hermes?.folder ?? "", systemImage: "folder.badge.gearshape",
                                         folder: project.hermes?.folder)
                        }
                    }
                }
            }
            .navigationTitle("New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { isChoosingWorkspace = false } }
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("workspace.sheet")
    }

    private func workspaceRow(_ title: String, systemImage: String, folder: String?) -> some View {
        Button {
            isChoosingWorkspace = false
            startNewSession(in: folder)
        } label: {
            Label(title, systemImage: systemImage)
        }
    }

    /// The listed Profile's projects that name a host folder, the user's first.
    private var workspaces: [ProjectSummary] {
        viewModel.projects.filter { $0.hermes?.folder?.isEmpty == false }
    }

    private func startNewSession(in folder: String?) {
        guard let profile else { return }
        let chat = HermesSessionChat(server: entry.server, connection: entry.connection,
                                    target: .new(profile: profile, cwd: folder))
        // The row shows before the chat's create has a session for it: the placeholder stands
        // in until the row the create's key names arrives. It is the app's own chat, so the
        // list comes back to that filter.
        origin = .app
        viewModel.insertHermesPlaceholder(for: chat, animation: mutationAnimation)
        covers.chat = chat
    }

    /// This phone's offline-born chats (Feature: offline-first): each shows as a row
    /// above the host's sessions, clock-marked, opening the chat that holds its
    /// queued messages. The rows leave as each chat's messages drain.
    private var localPendingChatsSection: some View {
        // Draft keys for new chats key by server URL + Profile (`ConversationTarget.draftKey`),
        // so at most one offline chat per Profile shows here, as drafts already work.
        let pending = LocalPendingChatRegistry.shared.all().filter {
            $0.chatKey.serverID == entry.server.absoluteString && $0.profile == profile
        }
        return ForEach(pending) { chat in
            Button {
                covers.chat = HermesSessionChat(
                    server: entry.server, connection: entry.connection,
                    target: .new(profile: chat.profile, cwd: chat.cwd))
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "clock")
                        .imageScale(.small)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("New Chat")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text("Waiting to send")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "New chat, waiting to send"))
        }
    }

    private var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The rows the search and the project lane leave, and those of them the origin filter
    /// shows. A search shows them all: it looks for a session wherever it began.
    private var filteredRows: (listed: [SessionSummary], shown: [SessionSummary]) {
        let listed = viewModel.visibleSessions(searchText: searchText, selectedProjectID: selectedProjectID)
        return (listed, isSearching ? listed : listed.filter { viewModel.origin(of: $0) == origin })
    }

    private var emptyTitle: String {
        if isSearching { return String(localized: "No matching sessions") }
        guard selectedProjectID == nil else { return String(localized: "No sessions in this project") }
        // A host with no session at all says so; an empty filter names what it holds.
        return viewModel.sessions.isEmpty ? String(localized: "No sessions yet") : origin.emptyTitle
    }

    private var emptyDescription: String? {
        if isSearching { return String(localized: "Try another search or project filter.") }
        return selectedProjectID == nil && !viewModel.sessions.isEmpty ? origin.emptyDescription : nil
    }

    /// The pushed list's Profile menu, named for what it lists.
    private var profileMenu: some View {
        Menu {
            profilePicker
        } label: {
            // A Profile name is the user's own text, never a catalog key.
            if viewModel.hermesShowsAllProfiles {
                Text("All Profiles").lineLimit(1)
            } else {
                Text(verbatim: profile ?? "").lineLimit(1)
                    .accessibilityLabel(Text("Profile: \(profile ?? "")"))
            }
        }
    }

    /// The home's filter button, which holds the same picker.
    private var profileFilter: some View {
        Menu {
            profilePicker
        } label: {
            Label("Filter", systemImage: "line.3.horizontal.decrease")
        }
        .accessibilityValue(viewModel.hermesShowsAllProfiles ? Text("All Profiles") : Text(verbatim: profile ?? ""))
    }

    /// Every Profile's sessions, each row tagged with its Profile (#709), or one Profile's. Picking
    /// a Profile lists it and makes it the server's pick, which the composer's Profile chip shares
    /// (#1015); All Profiles keeps the pick for New Session.
    private var profilePicker: some View {
        let listed = viewModel.hermesProfiles.isEmpty ? [profile].compactMap(\.self) : viewModel.hermesProfiles
        return Picker("Profile", selection: Binding<String?>(get: { viewModel.hermesShowsAllProfiles ? nil : profile }, set: { picked in
            Task {
                if let picked { await viewModel.selectHermesProfile(picked) } else { await viewModel.showAllHermesProfiles() }
            }
        })) {
            Text("All Profiles").tag(String?.none)
            ForEach(listed, id: \.self) {
                Text(verbatim: $0).tag(Optional($0))
            }
        }
        .disabled(profile == nil)
    }

    /// More pages may hold rows this list shows: any, or the selected lane's that the host
    /// named and the loaded pages lack.
    private var showsLoadMore: Bool {
        guard viewModel.hasMoreSessions else { return false }
        return selectedProjectID.map(viewModel.hermesLaneIsShort) ?? true
    }

    /// The list's end: the next page loads as it comes into view, or in a lane every page
    /// until the lane is whole, and a tap tries again after a failed one. Keyed by the lane,
    /// so picking another lane loads its pages too. A lane picked while another page was
    /// loading starts its own once that page's rows are in; a failed page changes no rows, so
    /// it never retries on its own.
    private var loadMoreRow: some View {
        Button("Load more") { Task { await loadMore() } }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .disabled(viewModel.isLoadingMoreSessions)
            .frame(maxWidth: .infinity, minHeight: 44)
            .sessionsScreenListRow()
            .onAppear { Task { await loadMore() } }
            .onChange(of: viewModel.sessions.count) {
                guard let selectedProjectID else { return }
                Task { await viewModel.fillHermesLane(selectedProjectID) }
            }
            .id(selectedProjectID)
    }

    private func loadMore() async {
        if let selectedProjectID { await viewModel.fillHermesLane(selectedProjectID) }
        else { await viewModel.loadMoreHermesSessions() }
    }

    /// The Profile's archived sessions, hidden Bot Chats included, where they are restored.
    private var archivedRow: some View {
        Button {
            covers.showingArchived = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "archivebox")
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text("Archived Sessions")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 24)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 12)
        .accessibilityHint("Shows archived sessions.")
        .sessionsScreenListRow()
    }

    /// Opening a row, Mark as Read or Unread, and the row actions `SessionRowActionPolicy`
    /// offers a Hermes row; Duplicate opens the copy (#1051). Move to Project asks first,
    /// and its New Project starts on the session's folder, then asks to move it there if it
    /// was saved on another. A bot's Bot Chat, which only a search lists, opens in that bot
    /// through the app's bot route, as a notification's tap does (#1053).
    private var actions: SessionListRowActions {
        SessionListRowActions(
            retryLoad: { Task { await viewModel.openHermes(modelContext: modelContext) } },
            open: { session in
                if let bot = session.hermesBot(on: entry.server, connectionID: entry.connection.id) {
                    AppIntentRouter.shared.requestDeepLink(HermesDeepLink.botURL(for: bot))
                    return
                }
                // A row of every Profile's cache, before the host settled one, opens in its own.
                guard let listed = profile ?? session.profile,
                      let opened = session.hermesChat(on: entry.server, connection: entry.connection, listedIn: listed) else { return }
                viewModel.beginViewing(session)
                covers.chat = opened
            },
            toggleUnread: { viewModel.toggleUnread($0) },
            togglePinned: { session in Task { await togglePinned(session) } },
            archive: { session in Task { await archive(session) } },
            delete: { covers.deleting = $0 },
            rename: { session in
                viewModel.clearRenameError()
                covers.renaming = session
            },
            duplicate: { session in Task { await duplicate(session) } },
            move: { session, projectID in
                guard let project = viewModel.projects.first(where: { $0.projectId == projectID }),
                      let folder = project.hermes?.folder else { return }
                covers.moving = HermesProjectMove(session: session, projectName: project.name ?? folder, folder: folder,
                                           isBusy: viewModel.attentionState(for: session) != nil)
            },
            createProject: { session in covers.creatingProject = HermesProjectCreation(folder: session.workspace ?? "", session: session) },
            refreshProjects: { Task { await viewModel.openHermes(modelContext: modelContext) } },
            export: { session, format in
                let generation = covers.generation
                Task {
                    if let url = await viewModel.export(session, format: format) {
                        covers.present(SessionExportShareItem(fileURL: url), startedAt: generation)
                    }
                }
            }
        )
    }

    /// Opens the session the held link names on this list's server (#1176), the way its row
    /// opens, over the rows it brings forward, or says why nothing opened: gone, or in more than one Profile. A room's session
    /// opens nothing. A moved webui server's link that no Profile has opens on that webui server
    /// instead (`MovedWebuiRoute.fallback`), never one whose lookup failed. A lookup that fails (an unreachable host, a store the host can't read) drops
    /// the link quietly, except a refused sign-in or a list that left mid-lookup: the server's
    /// sign-out or switch routes the held link again.
    private func openPendingLink() async {
        guard let link = pendingLink, link.server == entry.server else { return }
        let wire = BotClient(saved: entry.connection, server: entry.server)
        defer { wire.close() }
        let outcome: HermesSessionLookup.Outcome
        do {
            try await wire.connect()
            outcome = try await HermesSessionLookup.resolve(link, on: wire)
        } catch {
            if !Task.isCancelled, error as? BotFailure != .rejected(401), pendingLink == link { pendingLink = nil }
            return
        }
        guard !Task.isCancelled, pendingLink == link else { return }
        // Anything opened during the lookup closes too.
        covers.accept(link, on: entry.server)
        pendingLink = nil
        switch outcome {
        case .found(let session):
            if let bot = session.hermesBot(on: entry.server, connectionID: entry.connection.id) {
                AppIntentRouter.shared.requestDeepLink(HermesDeepLink.botURL(for: bot))
            } else if let profile = session.profile,
                      let opened = session.hermesChat(on: entry.server, connection: entry.connection, listedIn: profile) {
                viewModel.beginViewing(session)
                covers.chat = opened
            }
        case .gone:
            // A moved webui server's link opens on that server when no Profile here has it (#1217).
            if let fallback = MovedWebuiRoute.fallback(for: link) {
                AppIntentRouter.shared.requestDeepLink(fallback)
                return
            }
            let server = home?.title ?? entry.server.host ?? entry.server.absoluteString
            showLinkNotice(String(localized: "That chat is no longer on \(server)."))
        case .ambiguous:
            showLinkNotice(String(localized: "That chat is in more than one Profile. Open it from Sessions."))
        case .room:
            break
        }
    }

    /// Opens the new session a Shortcut asked for (#1180) over whatever covers the rows.
    private func openPendingNewChat() {
        if covers.open(pendingNewChat, on: entry, listed: profile, isLive: viewModel.isHermesLive) {
            pendingNewChat = nil
            if let chat = covers.chat { viewModel.insertHermesPlaceholder(for: chat) }
        }
    }

    /// Opens a share (#1181) as a new session over whatever covers the rows (#1212), once `transfer`
    /// has moved it into that session's draft and let it go. The share is claimed for the move, so no
    /// home, here or on another server, starts a second one. A transfer that fails stays claimed
    /// and says why, offering Discard (#1196); closing the alert otherwise, or leaving, keeps it
    /// queued. One cut short by leaving hands it back for the next try.
    private func openPendingShare() {
        guard shareTransfer == nil, let share = pendingShare,
              let opening = covers.open(share, on: entry, listed: profile, isLive: viewModel.isHermesLive) else {
            return
        }
        guard case .chat(let chat) = opening else { return didRouteShare(share) }
        guard claimShare(share) else { return }
        shareTransfer = Task {
            do {
                try await share.transfer(into: chat, route: didRouteShare)
                if !Task.isCancelled {
                    covers.bringForward()
                    viewModel.insertHermesPlaceholder(for: chat)
                    covers.chat = chat
                }
            } catch is CancellationError {
                didAbandonShare(share)
            } catch {
                if Task.isCancelled {
                    didDeclineShare(share)
                } else {
                    covers.bringForward()
                    failedShare = HermesShareFailure(share: share, error: error)
                }
            }
            if !Task.isCancelled { shareTransfer = nil }
        }
    }

    /// Hands back a failed share the user didn't discard, so it is offered again next time.
    /// Discard clears `failedShare` first, so the alert's dismissal after it does nothing.
    private func queueFailedShareAgain() {
        guard let failedShare else { return }
        self.failedShare = nil
        didDeclineShare(failedShare.share)
    }

    private func showLinkNotice(_ message: String) {
        actionToast.show(ActionToast(message: message, systemImage: "exclamationmark.triangle", accessibilityLabel: message))
    }

    /// The new chat the list showed a row for never started: its create failed, and the chat
    /// that opens keeps working — offline-first, its first message queues — but the row
    /// standing in for the session leaves.
    private func showNewChatNotice() {
        let message = String(localized: "Could not start a new chat.")
        actionToast.show(ActionToast(message: message, systemImage: "exclamationmark.triangle", accessibilityLabel: message))
    }

    /// A new chat that rolled back while its chat covered the rows — the create never
    /// answered within its grace, or the socket it needed dropped — owes the list's notice,
    /// which waited for this uncover to be seen.
    private func showHermesNewChatNoticeIfNeeded() {
        if viewModel.takeHermesNewChatNotice() { showNewChatNotice() }
    }

    private var mutationAnimation: Animation? { SessionListMotion.sessionMutationAnimation(reduceMotion: reduceMotion) }

    private func togglePinned(_ session: SessionSummary) async {
        if await viewModel.setPinned(session.pinned != true, for: session, animation: mutationAnimation) {
            SessionHaptics.pinStateChanged(isEnabled: isHapticsEnabled)
        }
    }

    /// "Archived · Undo" once the host confirms (#865); Undo restores the row in place.
    private func archive(_ session: SessionSummary) async {
        guard await viewModel.archive(session, animation: mutationAnimation) else { return }
        SessionHaptics.archiveStateChanged(isEnabled: isHapticsEnabled)
        let message = String(localized: "Archived")
        actionToast.show(ActionToast(
            message: message, systemImage: "archivebox",
            accessibilityLabel: String.localizedStringWithFormat(String(localized: "%@, %@"),
                                                                 SessionRowView.displayTitle(for: session), message),
            actionTitle: String(localized: "Undo"),
            action: {
                Task {
                    if await viewModel.unarchive(session, animation: mutationAnimation) {
                        SessionHaptics.archiveStateChanged(isEnabled: isHapticsEnabled)
                    }
                }
            }
        ))
    }

    /// "Moved · Undo" once the host confirms; Undo moves the session back to the folder it left.
    private func move(_ move: HermesProjectMove) async {
        guard let previous = await viewModel.moveHermesSession(move.session, toFolder: move.folder) else { return }
        let message = String(localized: "Moved")
        actionToast.show(ActionToast(
            message: message, systemImage: "folder",
            accessibilityLabel: String.localizedStringWithFormat(String(localized: "%@, %@"),
                                                                 SessionRowView.displayTitle(for: move.session), message),
            actionTitle: String(localized: "Undo"),
            action: { Task { _ = await viewModel.moveHermesSession(move.session, toFolder: previous) } }
        ))
    }

    /// Opens the copy once the host has it (#1051).
    private func duplicate(_ session: SessionSummary) async {
        guard let profile, let copy = await viewModel.duplicate(session),
              let opened = copy.hermesChat(on: entry.server, connection: entry.connection, listedIn: profile) else { return }
        covers.chat = opened
    }

    private func delete(_ session: SessionSummary) async {
        if await viewModel.delete(session, animation: mutationAnimation) {
            SessionHaptics.sessionDeleted(isEnabled: isHapticsEnabled)
        }
    }

    private func rename(_ session: SessionSummary, to title: String) async -> Bool {
        let renamed = await viewModel.rename(session, to: title)
        if renamed, title != session.title { SessionHaptics.sessionRenamed(isEnabled: isHapticsEnabled) }
        return renamed
    }
}

/// How the Hermes home's Sessions list takes a share (#1181).
enum HermesShareOpening: Equatable {
    /// A new session in New Session's Profile, which opens once its draft holds the share.
    case chat(HermesSessionChat)
    /// Nothing in the share survived staging: it is consumed without a chat, as on webui.
    case nothing
}

extension SharedImportReservation {
    /// What `entry`'s Sessions list opens for this share, in `listed`, the Profile its New Session
    /// uses; nil until the list `isLive`, having read the host and showing no offline cache, as a
    /// Shortcut's new session does.
    @MainActor func hermesOpening(on entry: HermesSessionListEntry, listed: String?, isLive: Bool) -> HermesShareOpening? {
        guard let chat = HermesNewChatDestination(server: entry.server, profile: nil)
            .chat(on: entry, listed: listed, isLive: isLive) else { return nil }
        let isEmpty = HermesShareDraft.composerDraft(from: sharedImport.draft).isEmpty && sharedImport.attachments.isEmpty
        return isEmpty ? .nothing : .chat(chat)
    }

    /// Moves the share into `chat`'s draft, then lets it go with `route` (`ContentView` consumes
    /// it), even when the caller was cancelled after the draft took it: the draft owns it from then
    /// on. A failure rethrows and leaves the share reserved, for the caller to discard or queue.
    @MainActor func transfer(into chat: HermesSessionChat, drafts: ChatDraftStore = .shared,
                             route: (Self) -> Void) async throws {
        try await moveIntoDraft(of: chat, drafts: drafts)
        route(self)
    }

    /// Moves the share into `chat`'s new-session draft, which the chat opens on: its text after
    /// any unsent text, its files after any staged ones, each as a Hermes send takes it
    /// (`BotAttachmentUpload.prepare`, Bot Chat's limits). A file Hermes can't take now (its type or
    /// size, an unreadable image, no room left in the draft) throws its reason and moves nothing, so the
    /// whole share stays recoverable. Once it returns the draft owns the share, under its occurrence
    /// id, so a retry or replay adds nothing while the same content shared again later is added;
    /// a throw leaves the draft as it was.
    @MainActor func moveIntoDraft(of chat: HermesSessionChat, drafts: ChatDraftStore = .shared) async throws {
        let key = chat.target.draftKey(server: chat.server, connectionID: chat.connection.id, lineageRoot: chat.lineageRoot)
        let draft = await drafts.draft(for: key)
        var files: [(data: Data, name: String, mime: String, image: Bool)] = []
        if draft?.sharedImportIDs.contains(occurrenceID) != true {
            let staged = draft?.attachments ?? []
            var room = HermexAttachmentPickerPolicy.maximumBotAttachments - staged.count
            var bytes = staged.reduce(0) { $0 + ($1.size ?? BotAttachmentUpload.maximumFileBytes) }
            for attachment in sharedImport.attachments {
                let prepared: (data: Data, name: String, mime: String, image: Bool)
                do {
                    prepared = try await Task.detached {
                        try BotAttachmentUpload.prepare(data: attachment.data, filename: attachment.filename)
                    }.value
                } catch {
                    throw error as? BotAttachmentFailure ?? .unreadable
                }
                guard room > 0, prepared.data.count <= BotAttachmentUpload.maximumFileBytes,
                      bytes + prepared.data.count <= BotAttachmentUpload.maximumTotalBytes else {
                    throw BotAttachmentFailure.limit
                }
                room -= 1
                bytes += prepared.data.count
                files.append(prepared)
            }
            try Task.checkCancellation()
        }
        try await drafts.appendShare(occurrenceID, text: HermesShareDraft.composerDraft(from: sharedImport.draft), files: files,
                                     to: key, maximumFileBytes: BotAttachmentUpload.maximumFileBytes) { attachments in
            // A composer open on this draft may have added files since the check above.
            guard attachments.count <= HermexAttachmentPickerPolicy.maximumBotAttachments,
                  attachments.reduce(0, { $0 + ($1.size ?? BotAttachmentUpload.maximumFileBytes) })
                    <= BotAttachmentUpload.maximumTotalBytes else { throw BotAttachmentFailure.limit }
        }
    }
}

/// A share the Hermes home couldn't move into a new session's draft (#1196), and why, in words for
/// someone who shared from another app. Nothing in a queued share can be changed, so most failures
/// would repeat on every try; the user discards it and shares again.
struct HermesShareFailure {
    let share: SharedImportReservation
    let reason: String

    init(share: SharedImportReservation, error: Error) {
        self.share = share
        switch error {
        case BotAttachmentFailure.limit, ChatDraftStorageError.attachmentLimit:
            // Counts the files already waiting in the new session's draft too.
            reason = String(localized: "You can attach up to 8 files per message, 25 MB each and 50 MB total. Share fewer or smaller files and try again.")
        case BotAttachmentFailure.type:
            reason = String(localized: "One of these file types isn’t supported. Share supported files separately.")
        case BotAttachmentFailure.unreadable:
            reason = String(localized: "One of the files couldn’t be read.")
        default:
            reason = String(localized: "JARVIS couldn’t save the files on this iPhone.")
        }
    }
}

/// What a Shortcut's new session and a share wait on: the request or share, New Session's
/// Profile, the list's live read of the host, and the end of an earlier share's move.
private struct NewChatReadiness: Equatable {
    let request: HermesNewChatDestination?
    let share: String?
    let profile: String?
    let isLive: Bool
    let isTransferringShare: Bool
}

/// What a search runs against: a new query, Profile or All Profiles cancels the one in flight.
private struct SearchScope: Hashable {
    let profile: String?
    let showsAll: Bool
    let text: String
}

/// The Sessions list's title and toolbar. As the Hermes home's Sessions side it takes the home's
/// bar, with the Profile filter and New Session at its ends, and searches from its header; pushed,
/// it is titled "Sessions" with its Profile menu and New Session at the top right and a search
/// field under them.
private struct HermesSessionListChrome<ProfileMenu: View, Filter: View, NewSession: View>: ViewModifier {
    let home: HermesHome?
    @Binding var searchText: String
    let profileMenu: ProfileMenu
    let filter: Filter
    let newSession: NewSession

    init(home: HermesHome?, searchText: Binding<String>, @ViewBuilder profileMenu: () -> ProfileMenu,
         @ViewBuilder filter: () -> Filter, @ViewBuilder newSession: () -> NewSession) {
        self.home = home; _searchText = searchText; self.profileMenu = profileMenu(); self.filter = filter()
        self.newSession = newSession()
    }

    func body(content: Content) -> some View {
        if let home {
            content.modifier(HermesHomeChrome(home: home, filter: { filter }, newChat: { newSession }))
        } else {
            content
                .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search sessions")
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .navigationTitle("Sessions")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) { profileMenu }
                    ToolbarItem(placement: .topBarTrailing) { newSession }
                }
        }
    }
}

/// What covers a Hermes Sessions list's rows: the chat a row opened, the screens it pushed, and
/// its sheets and confirmations. A session link (#1176) for the list's server, a Shortcut's new
/// session (#1180) or a share (#1181) clears them all, so its chat, or why it can't open, shows on
/// the list itself; a closed chat keeps its draft in the draft store.
struct HermesSessionListCovers {
    var chat: HermesSessionChat?
    var renaming: SessionSummary?
    var deleting: SessionSummary?
    var exported: SessionExportShareItem?
    var showingArchived = false
    var showingCalls = false
    var showingFiles = false
    var showingDocuments = false
    var showingApprovals = false
    var creatingProject: HermesProjectCreation?
    var renamingProject: ProjectSummary?
    var deletingProject: ProjectSummary?
    var moving: HermesProjectMove?
    /// The Move to Project a project created from a row's Move menu still needs, asked once the
    /// sheet is gone.
    var movingAfterCreation: HermesProjectMove?
    /// The Tasks, Skills, Memory or Usage screen a home row pushed, and whether Kanban is pushed.
    var tasks: HermesTasksEntry?
    var skills: HermesSkillsEntry?
    var memory: HermesMemoryEntry?
    var insights: HermesInsightsEntry?

    /// A screen this list pushed covers it, so the socket stays closed until it returns.
    var isCoveredByScreen: Bool {
        showingArchived || showingCalls || showingFiles || showingDocuments || showingApprovals || tasks != nil || skills != nil || memory != nil || insights != nil
    }

    /// Counts the links that brought the rows forward, so work started before one (an export)
    /// doesn't cover them again when it finishes.
    private(set) var generation = 0

    /// Brings the rows forward for `link` when it names `server`, the list's own.
    mutating func accept(_ link: HermesSessionDestination?, on server: URL) {
        guard link?.server == server else { return }
        bringForward()
    }

    /// Opens a Shortcut's new session for `entry`'s server (#1180) over everything on the rows,
    /// once `HermesNewChatDestination.chat(on:listed:isLive:)` can. The rows come forward first,
    /// so a chat that paused the list closes and the list, appearing again, reads the host the
    /// request waits on. True once it opened.
    @MainActor mutating func open(_ request: HermesNewChatDestination?, on entry: HermesSessionListEntry, listed: String?,
                                  isLive: Bool) -> Bool {
        guard let request, request.server == entry.server else { return false }
        bringForward()
        guard let chat = request.chat(on: entry, listed: listed, isLive: isLive) else { return false }
        self.chat = chat
        return true
    }

    /// Takes a share for `entry`'s list (#1181) as `open(_:on:listed:isLive:)` takes a Shortcut's
    /// new session: the rows come forward first, so a chat that kept the list closed across the trip
    /// to the sharing app closes, and the list, appearing again, reads the host the share waits on
    /// (#1212). The chat's draft stays in the draft store. What the share opens, once it can.
    @MainActor mutating func open(_ share: SharedImportReservation, on entry: HermesSessionListEntry, listed: String?,
                                  isLive: Bool) -> HermesShareOpening? {
        bringForward()
        return share.hermesOpening(on: entry, listed: listed, isLive: isLive)
    }

    /// Closes everything over the rows, so what opens next shows on the list itself.
    mutating func bringForward() {
        let next = generation + 1
        self = Self()
        generation = next
    }

    /// Shows an export's share sheet unless a link brought the rows forward since it started at
    /// `generation`.
    mutating func present(_ export: SessionExportShareItem, startedAt generation: Int) {
        if generation == self.generation { exported = export }
    }
}

/// The Tasks screen a home row pushed on a Hermes host (#1040, #709), with the client it reads
/// through and the Profile a new Task starts in.
struct HermesTasksEntry: Hashable, Identifiable {
    let id = UUID()
    let server: URL
    let client: HermesCronClient
    let newTaskProfile: String

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The Skills screen a home row pushed on a Hermes host (#1069, #709), with the client for the
/// Profile it lists.
struct HermesSkillsEntry: Hashable, Identifiable {
    let id = UUID()
    let client: HermesSkillsClient

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The Memory screen a home row pushed on a Hermes host (#1073, #709), with the client it reads
/// the Profile's memory through.
struct HermesMemoryEntry: Hashable, Identifiable {
    let id = UUID()
    let server: URL
    let client: HermesMemoryClient

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The Usage screen a home row pushed on a Hermes host (#1074, #709), with the client for the
/// Profile it reads.
struct HermesInsightsEntry: Hashable, Identifiable {
    let id = UUID()
    let client: HermesInsightsClient

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A project sheet opened for a new Hermes project (#1052), on `folder` (the session's own when
/// it came from a row's Move menu).
struct HermesProjectCreation: Identifiable {
    let id = UUID()
    let folder: String
    /// The session whose Move menu opened the sheet; nil from the list's New Project.
    var session: SessionSummary?

    /// The Move to Project that puts `session` in the project just saved on `folder`, which asks
    /// first as any other does. Nil from the list's New Project, or when the session works in
    /// `folder` itself, which makes it the project's. A session under `folder` is asked too: a
    /// project on a deeper folder may still claim it.
    func move(intoProjectNamed name: String, savedOn folder: String, isBusy: Bool) -> HermesProjectMove? {
        guard let session, session.workspace != folder else { return nil }
        return HermesProjectMove(session: session, projectName: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                 folder: folder, isBusy: isBusy)
    }
}

/// A Move to Project waiting on its confirmation (#1052), with copy that says what it does: Hermes
/// works in the project's folder from then on, and no file moves. A busy session moves mid-turn.
struct HermesProjectMove: Identifiable {
    let session: SessionSummary
    let projectName: String
    let folder: String
    /// A reply runs, or waits on an answer, in the session.
    let isBusy: Bool

    var id: String { session.id }
    var title: String { String(localized: "Move to \(projectName)?") }
    var message: String {
        isBusy
            ? String(localized: "Hermes will work in \(folder) from now on, including the reply that's running now. Files aren't moved.")
            : String(localized: "Hermes will work in \(folder) from now on. Files aren't moved.")
    }
}

extension SessionSummary {
    /// The Hermes session this row opens (#1046): its own `id`, which on a legacy compression
    /// chain is the tip, in the row's Profile, else the listed one. Nil for a webui row.
    func hermesTarget(listedIn profile: String) -> ConversationTarget? {
        guard hermes != nil, let key = sessionId, !key.isEmpty else { return nil }
        return .session(profile: self.profile.flatMap { $0.isEmpty ? nil : $0 } ?? profile, key: key)
    }

    /// The chat this Hermes row opens on `connection`, carrying the parent the row names, so a
    /// branch shows its "Forked from" row (#1051), and its lineage root, which the chat caches
    /// under. A Bot Chat row (Archived), or a legacy chain's "Bot Chat (continued)" tip, opens as
    /// the bot's chat, with its pill and rules (#1145), and carries its root, so it shows its bot's
    /// cached transcript offline (#1144). Nil for a webui row.
    func hermesChat(on server: URL, connection: BotConnection, listedIn profile: String) -> HermesSessionChat? {
        hermesTarget(listedIn: profile).map {
            HermesSessionChat(server: server, connection: connection, target: $0, parentKey: parentSessionId,
                              botChatRoot: hermes?.botChatRoot, lineageRoot: hermes?.lineageRoot)
        }
    }

    /// The bot whose Bot Chat this row is (#1053): the Sessions list opens it there, so one chat
    /// never has two screens and two read marks. Nil for any other row.
    func hermesBot(on server: URL, connectionID: UUID) -> BotDestination? {
        guard hermes?.isBotChat == true, let profile, !profile.isEmpty else { return nil }
        return BotDestination(server: server, connectionID: connectionID, profile: profile)
    }
}
