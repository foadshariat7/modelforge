import SwiftUI

/// The Train tab (Optional Module A): past runs on the left; the wizard, a run, or an introduction on the right.
struct TrainingView: View {
    @Environment(AppState.self) private var appState
    @State private var selection: UUID?
    @State private var wizard: TrainingWizardViewModel?

    var body: some View {
        Group {
            if !appState.runtime.status(of: .diffusers).isReady {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Training uses the same engine as image generation. Set it up once:")
                            .foregroundStyle(.secondary)
                        EngineSetupView(engine: .diffusers)
                    }
                    .padding(24)
                    .frame(maxWidth: 720)
                }
            } else {
                HStack(spacing: 0) {
                    runList.frame(width: 260)
                    Divider()
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .navigationTitle("Train")
        .toolbar {
            ToolbarItem {
                Button("New Training", systemImage: "plus") { newTraining() }
                    .help("Train a LoRA on your own pictures")
            }
        }
        .onAppear {
            if selection == nil, wizard == nil { selection = appState.training.live?.runID ?? appState.training.runs.first?.id }
        }
    }

    private var runList: some View {
        List(selection: Binding(get: { wizard == nil ? selection : nil }, set: { selection = $0; if $0 != nil { wizard = nil } })) {
            Section("Runs") {
                ForEach(appState.training.runs) { run in
                    RunRow(run: run, live: appState.training.live?.runID == run.id ? appState.training.live : nil)
                        .tag(run.id)
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if appState.training.runs.isEmpty {
                Text("No runs yet").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let wizard {
            TrainingWizardView(viewModel: wizard, onStarted: { run in
                self.wizard = nil
                selection = run.id
            }, onCancel: { self.wizard = nil })
        } else if let id = selection, let run = appState.training.run(id: id) {
            TrainingRunView(run: run, onDuplicated: { selection = $0.id }, onDeleted: { selection = appState.training.runs.first?.id })
                .id(run.id)
        } else {
            introduction
        }
    }

    private var introduction: some View {
        ContentUnavailableView {
            Label("Teach a model something new", systemImage: "graduationcap")
        } description: {
            VStack(spacing: 8) {
                Text("Train a LoRA on 10 to 30 of your own pictures: a style, or a person, pet, object or character. It runs entirely on this Mac.")
                Text("SD 1.5, SDXL and FLUX.1 models can be trained. Training takes minutes to a few hours and keeps the GPU busy, so keep your Mac plugged in.")
                    .foregroundStyle(.tertiary)
            }
        } actions: {
            Button("New Training") { newTraining() }.buttonStyle(.borderedProminent)
        }
    }

    private func newTraining() {
        wizard = TrainingWizardViewModel(appState: appState)
        selection = nil
    }
}

private struct RunRow: View {
    let run: TrainingRun
    let live: TrainingService.Live?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(run.name).lineLimit(1)
            if let live {
                ProgressView(value: Double(live.step), total: Double(max(1, live.total))).controlSize(.small)
                Text("\(live.phaseTitle) \u{00B7} \(live.step)/\(live.total)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            } else {
                Text("\(run.status.title) \u{00B7} \(run.baseModelName)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
