import SwiftUI

@main
struct ModelForgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState: AppState

    init() {
        let testing = NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if testing {
            let identity = "ModelForge.Tests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: identity)!
            let settings = AppSettings(defaults: defaults)
            settings.hasCompletedOnboarding = true
            settings.storageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(identity)
            _appState = State(initialValue: AppState(settings: settings, credentials: CredentialStore(service: identity), inMemoryStore: true))
        } else {
            _appState = State(initialValue: AppState())
        }
    }
    /// Evaluated once; the AppDelegate shows the alert and quits when unsupported.
    private let architecture = ArchitectureCheck.current()

    var body: some Scene {
        WindowGroup("ModelForge", id: "main") {
            Group {
                if architecture.isSupported {
                    RootView()
                } else {
                    // Shown behind the AppDelegate's alert instead of the real UI.
                    ContentUnavailableView("Apple silicon required",
                                           systemImage: "exclamationmark.triangle",
                                           description: Text(architecture.explanation))
                }
            }
            .environment(appState)
            .frame(minWidth: 860, minHeight: 600)
            .onAppear {
                appDelegate.training = appState.training
                appDelegate.cloud = appState.cloud
                appDelegate.workflowRunsSource = { [weak appState] in appState?.startedWorkflowRuns }
                appState.refreshModelsInBackground()
            }
        }
        .defaultSize(width: 1280, height: 820)
        .commands {
            SidebarCommands()
            CommandGroup(after: .appInfo) {
                Button("Check for Updates\u{2026}") { appState.updates.checkForUpdates() }
                    .disabled(!appState.updates.canCheckForUpdates)
            }
            CommandGroup(after: .newItem) {
                Button("New Workflow") {
                    let session = appState.workflowSession
                    if session.editor?.isDirty == true { session.autosaveNow() } // stays recoverable
                    session.newWorkflow()
                    NotificationCenter.default.post(name: .navigateTo, object: SidebarItem.workflows.rawValue)
                }
                .keyboardShortcut("n", modifiers: [.command, .option])
                Button("Open Workflow\u{2026}") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [WorkflowFileType.type]
                    panel.directoryURL = appState.settings.workflowsDirectory
                    if panel.runModal() == .OK, let url = panel.url {
                        NotificationCenter.default.post(name: .openWorkflowFile, object: url)
                    }
                }
                .keyboardShortcut("o", modifiers: .command)
            }
            CommandMenu("Go") {
                ForEach(Array(GoShortcuts.items.enumerated()), id: \.offset) { index, item in
                    Button(item.title) { NotificationCenter.default.post(name: .navigateTo, object: item.rawValue) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                }
            }
            CommandGroup(replacing: .help) {
                Button("Welcome Guide") { NotificationCenter.default.post(name: .showWelcomeGuide, object: nil) }
                OpenLogsButton()
            }
        }

        Window("Logs", id: LogsView.windowID) {
            LogsView().environment(appState)
        }
        .defaultSize(width: 820, height: 560)

        // The one place for preferences (⌘, or the gear in the sidebar footer).
        Settings {
            SettingsView()
                .environment(appState)
        }
    }
}
