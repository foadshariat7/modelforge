import AppKit
import SwiftUI

/// Preferences, in the standard Settings window (⌘, or the sidebar's gear), one category per tab.
/// Routine preferences, accounts, engine repair and optional modules are kept apart.
struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("settings.selectedTab") private var tab: Tab = .general

    enum Tab: String, CaseIterable, Identifiable {
        case general, models, accounts, engines, privacy, advanced
        var id: String { rawValue }
    }

    var body: some View {
        TabView(selection: $tab) {
            page { general }.tabItem { Label("General", systemImage: "gearshape") }.tag(Tab.general)
            page { modelsAndStorage }.tabItem { Label("Models & Storage", systemImage: "externaldrive") }.tag(Tab.models)
            page { accounts }.tabItem { Label("Accounts", systemImage: "person.crop.circle") }.tag(Tab.accounts)
            page { EngineSettingsSection() }.tabItem { Label("Engines", systemImage: "cpu") }.tag(Tab.engines)
            page { privacy }.tabItem { Label("Privacy", systemImage: "hand.raised") }.tag(Tab.privacy)
            page { advanced }.tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }.tag(Tab.advanced)
        }
        .frame(width: 640, height: 560)
        .navigationTitle("Settings")
    }

    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Form { content() }.formStyle(.grouped)
    }

    // MARK: Pages

    @ViewBuilder private var general: some View {
        @Bindable var settings = appState.settings
        Section {
            Picker("Release loaded model after", selection: $settings.autoUnloadMinutes) {
                Text("Never").tag(0)
                Text("5 minutes idle").tag(5)
                Text("15 minutes idle").tag(15)
                Text("30 minutes idle").tag(30)
                Text("1 hour idle").tag(60)
            }
            Toggle(isOn: $settings.recordMemoryCalibration) {
                Text("Record memory use to improve estimates")
                Text("Keeps a small log of estimated and measured memory on this Mac. Nothing is uploaded.")
            }
        } header: {
            Text("Generation")
        } footer: {
            Text("A loaded model keeps its memory so the next generation starts quickly. Release it sooner if you use other memory-hungry apps; the next run loads it again.")
                .foregroundStyle(.secondary)
        }
        UpdatesSection()
        Section("Help") {
            Button("Show Welcome Guide") { NotificationCenter.default.post(name: .showWelcomeGuide, object: nil) }
        }
    }

    @ViewBuilder private var modelsAndStorage: some View {
        @Bindable var settings = appState.settings
        Section {
            LabeledContent("Models folder") {
                HStack(spacing: 8) {
                    Text((settings.storageDirectory.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .help(settings.storageDirectory.path)
                    Button("Choose\u{2026}") { chooseStorageDirectory() }
                }
            }
            if settings.storageDirectory != AppSettings.defaultStorageDirectory {
                Button("Use Default Location") {
                    settings.storageDirectory = AppSettings.defaultStorageDirectory
                }
            }
            Toggle(isOn: $settings.reuseHuggingFaceCache) {
                Text("Reuse Hugging Face cache")
                Text("Files already in ~/.cache/huggingface are linked instead of downloaded again, without using extra space.")
            }
        } header: {
            Text("Storage")
        } footer: {
            Text("New downloads go to this folder; models you already have stay where they are. You can choose a folder on an external drive.")
                .foregroundStyle(.secondary)
        }
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Memory safety margin")
                    Spacer()
                    Text("\(Int(settings.memorySafetyMarginPercent))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $settings.memorySafetyMarginPercent,
                       in: MemoryBudget.safetyMarginRange,
                       step: 5) {
                    Text("Memory safety margin")
                }
                .labelsHidden()
                .accessibilityValue("\(Int(settings.memorySafetyMarginPercent)) percent")
            }
            LabeledContent("Model memory budget",
                           value: ByteFormatting.string(appState.memoryBudget.usableBytes))
        } header: {
            Text("Memory")
        } footer: {
            Text("A planning limit based on the GPU working set macOS recommends, minus this margin. It isn\u{2019}t the memory free right now. A higher margin makes \u{201C}Memory likely fits\u{201D} more conservative.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var accounts: some View {
        HuggingFaceTokenSection()
        CivitaiKeySection()
        Section {
            Text(appState.settings.cloudEnabled
                 ? "Cloud provider keys are under Advanced \u{2192} Cloud GPUs."
                 : "Cloud provider keys appear under Advanced after you turn on Cloud GPUs.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var privacy: some View {
        @Bindable var settings = appState.settings
        Section {
            LabeledContent("Local generation") {
                Text("Prompts, pictures, audio and video made on this Mac stay on this Mac.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360, alignment: .trailing)
            }
            LabeledContent("Network use") {
                Text("Searches and downloads contact Hugging Face, Civitai or the links you add, and the app checks for updates. No analytics.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360, alignment: .trailing)
            }
            LabeledContent("Cloud GPUs") {
                Text(settings.cloudEnabled
                     ? "When you run a job in the cloud, the prompt and the inputs listed in its confirmation are sent to that provider."
                     : "Off. When turned on, a cloud job sends its prompt and listed inputs to the provider you choose, after you confirm.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360, alignment: .trailing)
            }
        } header: {
            Text("What leaves this Mac")
        }
        Section {
            LabeledContent("Pickle files (.ckpt, .bin, .pt)") {
                Text("You confirm before downloading or importing one. The engine loads them weights-only, which blocks the usual way these files run code, but only use files from sources you trust.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360, alignment: .trailing)
            }
            if appState.crashReporter.isAvailable {
                Toggle(isOn: $settings.crashReportsEnabled) {
                    Text("Send crash reports")
                    Text("Technical details of crashes only. Prompts, images and file names are left out and usernames in paths are replaced.")
                }
            }
        } header: {
            Text("Security")
        }
    }

    @ViewBuilder private var advanced: some View {
        @Bindable var settings = appState.settings
        Section {
            Toggle(isOn: $settings.trainingEnabled) {
                Text("Training (experimental)")
                Text("Fine-tune image models with LoRA on your own pictures. Adds Train to the sidebar. Uses the image engine; the optional captioning model (\(ByteFormatting.string(CaptionerModel.totalBytes))) downloads only if you ask for automatic captions.")
            }
            if settings.trainingEnabled { TrainingSettingsRows() }
            Toggle(isOn: $settings.cloudEnabled) {
                Text("Cloud GPUs")
                Text("Run models that don\u{2019}t fit on this Mac using your own cloud provider account. Adds Cloud GPUs to the sidebar. Nothing is uploaded or billed without your confirmation.")
            }
        } header: {
            Text("Optional modules")
        }
        if settings.cloudEnabled { CloudSettingsSection() }
    }

    private func chooseStorageDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        panel.message = "Choose where ModelForge stores downloaded models."
        panel.directoryURL = appState.settings.storageDirectory.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url {
            // Installed models stay where they are (each records its own path);
            // only new downloads go to the new folder.
            appState.settings.storageDirectory = url
        }
    }
}

#Preview {
    SettingsView()
        .environment(AppState())
}
