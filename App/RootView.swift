import SwiftUI

/// Main window: sidebar navigation plus the selected feature.
struct RootView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openSettings) private var openSettings
    @SceneStorage("sidebarSelection") private var storedSelection: String = SidebarItem.image.rawValue
    @State private var selection: SidebarItem? = .image
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var windowWidth: CGFloat = 0
    /// The sidebar was hidden by `collapseSidebarIfNarrow`, not by the user.
    @State private var autoCollapsed = false
    @State private var showOnboarding = false
    /// ModelForge GPU instances found still running at launch.
    @State private var leftovers: [RunPodAPI.Pod] = []

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            detail(for: selection ?? .image)
                .environment(\.navigate, NavigateAction { go(to: $0) })
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            // Collapse on the first measurement or when the window narrows past the threshold,
            // not on every resize, so a sidebar the user reopened stays open.
            let first = windowWidth == 0, wasWide = windowWidth >= Self.collapseWidth
            windowWidth = width
            if first || (wasWide && width < Self.collapseWidth) { collapseSidebarIfNarrow() }
        }
        .onAppear {
            selection = SidebarItem(rawValue: storedSelection).flatMap(validated) ?? .image
            if !appState.settings.hasCompletedOnboarding { showOnboarding = true }
            appState.crashReporter.checkAtLaunch()
        }
        .sheet(isPresented: $showOnboarding) {
            OnboardingView { selection = $0 }
                .interactiveDismissDisabled()
        }
        .onReceive(NotificationCenter.default.publisher(for: .showWelcomeGuide)) { _ in showOnboarding = true }
        .onReceive(NotificationCenter.default.publisher(for: .openWorkflowFile)) { note in
            guard let url = note.object as? URL else { return }
            let session = appState.workflowSession
            if session.editor?.isDirty == true { session.autosaveNow() } // the unsaved one stays recoverable
            session.open(url)
            selection = .workflows
        }
        .onReceive(NotificationCenter.default.publisher(for: .navigateTo)) { note in
            if let raw = note.object as? String, let item = SidebarItem(rawValue: raw) { go(to: item) }
        }
        .onChange(of: selection) { _, newValue in
            if let newValue { storedSelection = newValue.rawValue }
            collapseSidebarIfNarrow()
        }
        .onChange(of: columnVisibility) { _, newValue in
            if newValue != .detailOnly { autoCollapsed = false } // the user opened it: leave it
        }
        // If a module is turned off while its tab is open, fall back to Settings.
        .onChange(of: appState.settings.trainingEnabled) { _, _ in revalidateSelection() }
        .onChange(of: appState.settings.cloudEnabled) { _, _ in revalidateSelection() }
        .task {
            // Nobody should be billed for a forgotten machine: offer to stop leftovers at launch.
            guard appState.settings.cloudEnabled, appState.cloud.hasKey(.runpod) else { return }
            await appState.cloud.refreshGPUPrices()
            leftovers = (try? await appState.cloud.orphans()) ?? []
        }
        .alert(leftovers.count == 1 ? "A cloud GPU is still running" : "\(leftovers.count) cloud GPUs are still running",
               isPresented: Binding(get: { !leftovers.isEmpty }, set: { if !$0 { leftovers = [] } })) {
            Button("Terminate", role: .destructive) {
                let pods = leftovers
                Task { for pod in pods { try? await appState.cloud.terminate(pod: pod) } }
            }
            Button("Review in Cloud GPUs") { selection = .cloudJobs }
            Button("Keep Running", role: .cancel) {}
        } message: {
            Text("ModelForge started \(leftovers.count == 1 ? "it" : "them") earlier and isn\u{2019}t using \(leftovers.count == 1 ? "it" : "them") now. RunPod bills about \(SpendLimits.usd(leftovers.reduce(0) { $0 + $1.costPerHour }))/h until terminated.")
        }
    }

    private var sidebar: some View {
        List(selection: $selection) {
            ForEach(SidebarSection.allCases) { section in
                let items = section.items(
                    trainingEnabled: appState.settings.trainingEnabled,
                    cloudEnabled: appState.settings.cloudEnabled
                )
                if !items.isEmpty {
                    Section(section.title) {
                        ForEach(items) { item in
                            Label(item.title, systemImage: item.systemImage)
                                .badge(badge(for: item))
                                .tag(item)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 192, ideal: 216, max: 260)
        .safeAreaInset(edge: .bottom) {
            SidebarHardwareFooter(isSelected: selection == .myMac,
                                  showMyMac: { selection = .myMac },
                                  showSettings: { openSettings() })
        }
    }

    /// Below this window width, creation workspaces start with the sidebar hidden (the toggle stays).
    static let collapseWidth: CGFloat = 1100

    private func collapseSidebarIfNarrow() {
        guard windowWidth > 0, windowWidth < Self.collapseWidth else { return }
        if selection?.isCreationWorkspace == true {
            if columnVisibility != .detailOnly {
                columnVisibility = .detailOnly
                autoCollapsed = true
            }
        } else if autoCollapsed {
            // Browsing screens need navigation; give back the sidebar this code took away.
            columnVisibility = .all
            autoCollapsed = false
        }
    }

    /// Sidebar destinations select; Settings opens the Settings window (⌘,).
    private func go(to item: SidebarItem) {
        if item == .settings {
            openSettings()
        } else if let item = validated(item) {
            selection = item
        }
    }

    @ViewBuilder
    private func detail(for item: SidebarItem) -> some View {
        switch item {
        case .discover:
            DiscoverView()
        case .library:
            LibraryView()
        case .image:
            ImageGenerationView()
        case .gallery:
            GalleryView()
        case .video:
            VideoGenerationView()
        case .music:
            MusicGenerationView()
        case .workflows:
            WorkflowStudioView()
        case .myMac:
            MyMacView()
        case .settings:
            SettingsView()
        case .training:
            TrainingView()
        case .cloudJobs:
            CloudJobsView()
        default:
            FeaturePlaceholderView(item: item)
        }
    }

    private func badge(for item: SidebarItem) -> Int {
        switch item {
        case .library: return appState.downloads.activeJobs.count
        case .image: return appState.generationQueue.activeCount(.image)
        case .video: return appState.generationQueue.activeCount(.video)
        case .music: return appState.generationQueue.activeCount(.audio)
        case .workflows: return appState.generationQueue.workflowActiveCount
        default: return 0
        }
    }

    private func validated(_ item: SidebarItem) -> SidebarItem? {
        switch item {
        case .training: return appState.settings.trainingEnabled ? item : nil
        case .cloudJobs: return appState.settings.cloudEnabled ? item : nil
        case .settings: return nil // a window of its own (⌘,)
        default: return item
        }
    }

    private func revalidateSelection() {
        if let current = selection, validated(current) == nil {
            selection = .image
        }
    }
}

#Preview {
    RootView()
        .environment(AppState())
        .frame(width: 1100, height: 700)
}

extension Notification.Name {
    /// Help → Welcome Guide.
    static let showWelcomeGuide = Notification.Name("ModelForge.showWelcomeGuide")
    /// A workflow file to open (Finder, File → Open Workflow): object is its URL.
    static let openWorkflowFile = Notification.Name("ModelForge.openWorkflowFile")
    /// Go menu (⌘1…⌘8): object is a `SidebarItem` raw value.
    static let navigateTo = Notification.Name("ModelForge.navigateTo")
}

/// Destinations reachable with ⌘1…⌘8. Settings is ⌘,. Workflows was added last (⌘8) so the
/// earlier numbers never changed; optional modules don't take numbers at all.
enum GoShortcuts {
    static let items: [SidebarItem] = [.image, .video, .music, .discover, .library, .gallery, .myMac, .workflows]
}
