import AppKit
import SwiftUI

/// Python engine status with repair and removal (spec §13: "Python environment repair/reset").
struct EngineSettingsSection: View {
    @Environment(AppState.self) private var appState
    @State private var confirmRemoveAll = false
    @State private var error: String?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let runtime = appState.runtime
        Section {
            LabeledContent("Runs models with") {
                Text("PyTorch on the Apple GPU (MPS)").foregroundStyle(.secondary)
            }
            .help("MLX and Core ML engines are planned; models will use the fastest engine that supports them.")
            ForEach(EngineKind.allCases) { engine in
                LabeledContent(engine.title) {
                    HStack {
                        statusLabel(runtime.status(of: engine))
                        switch runtime.status(of: engine) {
                        case .ready, .failed, .outdated:
                            Button("Reinstall") {
                                appState.imageBackend.shutdown()
                                runtime.install(engine)
                            }
                        case .notInstalled:
                            Button("Install") { runtime.install(engine) }
                        case .installing:
                            Button("Cancel") { runtime.cancelInstall(engine) }
                        }
                    }
                }
            }
            HStack {
                Button("View Logs") { openWindow(id: LogsView.windowID) }
                Spacer()
                Button("Remove All Engines\u{2026}", role: .destructive) { confirmRemoveAll = true }
            }
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
        } header: {
            Text("Engines")
        } footer: {
            Text("Engines are installed in ModelForge\u{2019}s own folder and never use or change other Python installations on your Mac. Reinstalling fixes most engine problems.")
                .foregroundStyle(.secondary)
        }
        .confirmationDialog("Remove all engines?", isPresented: $confirmRemoveAll) {
            Button("Remove", role: .destructive) {
                appState.imageBackend.shutdown()
                do { try runtime.removeAll() } catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("This deletes Python, PyTorch and the other engine components (several GB). Your models and images are kept. You can set the engines up again at any time.")
        }
    }

    @ViewBuilder
    private func statusLabel(_ status: PythonRuntime.Status) -> some View {
        switch status {
        case .ready: Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .notInstalled: Text("Not installed").foregroundStyle(.secondary)
        case .outdated: Label("Update needed", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
        case .installing(let step, _): Label(step.title, systemImage: "hourglass").foregroundStyle(.secondary)
        case .failed: Label("Failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}
