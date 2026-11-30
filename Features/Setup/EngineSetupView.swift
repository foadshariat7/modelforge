import SwiftUI

/// One-click install of a generation engine, with step-by-step progress.
/// Shown in a workspace until its engine is ready.
struct EngineSetupView: View {
    @Environment(AppState.self) private var appState
    let engine: EngineKind
    @State private var showDetails = false

    var body: some View {
        let runtime = appState.runtime
        let status = runtime.status(of: engine)

        VStack(alignment: .leading, spacing: 16) {
            Label {
                Text(status == .outdated ? "Update the generation engine" : "Set up the generation engine")
                    .font(.title2.weight(.semibold))
            } icon: {
                Image(systemName: "shippingbox.and.arrow.backward")
            }

            Text(status == .outdated
                 ? "This version of ModelForge needs updated engine components. Only the changed parts are downloaded."
                 : "ModelForge makes images and music with open-source tools: Python, PyTorch, diffusers and transformers. They\u{2019}re installed once into ModelForge\u{2019}s own folder (\(engine.approximateDownload) download) and don\u{2019}t change anything else on your Mac. After setup, everything runs offline.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)

            switch status {
            case .installing(let current, let detail):
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(PythonRuntime.Step.allCases, id: \.self) { step in
                        stepRow(step, current: current, detail: step == current ? detail : "")
                    }
                }
                ProgressView(value: Double(current.rawValue) + 0.5, total: Double(PythonRuntime.Step.allCases.count))
                Button("Cancel") { runtime.cancelInstall(engine) }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try Again") { runtime.install(engine) }
                    .buttonStyle(.borderedProminent)
            case .ready:
                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .notInstalled, .outdated:
                Button {
                    runtime.install(engine)
                } label: {
                    Text(status == .outdated ? "Update Engine" : "Set Up Engine")
                        .frame(minWidth: 180)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }

            if !runtime.log.isEmpty {
                DisclosureGroup("Details", isExpanded: $showDetails) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            Text(runtime.log.joined(separator: "\n"))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id("bottom")
                        }
                        .frame(height: 160)
                        .onChange(of: runtime.log.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
                .font(.callout)
            }
        }
        .padding(24)
        .frame(maxWidth: 560)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func stepRow(_ step: PythonRuntime.Step, current: PythonRuntime.Step, detail: String) -> some View {
        HStack(spacing: 8) {
            Group {
                if step.rawValue < current.rawValue {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else if step == current {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "circle").foregroundStyle(.tertiary)
                }
            }
            .frame(width: 18)
            Text(step.title).foregroundStyle(step.rawValue > current.rawValue ? .secondary : .primary)
            if !detail.isEmpty { Text(detail).foregroundStyle(.secondary).font(.caption) }
        }
        .accessibilityElement(children: .combine)
    }
}
