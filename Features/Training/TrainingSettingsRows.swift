import AppKit
import SwiftUI

/// Settings → Optional Modules, when Training is on: the captioning model and the runs' files.
struct TrainingSettingsRows: View {
    @Environment(AppState.self) private var appState
    @State private var runsBytes: Int64?
    @State private var errorMessage: String?

    var body: some View {
        let training = appState.training
        LabeledContent("Captioning model") {
            HStack {
                switch training.captioner.state {
                case .ready:
                    Text("BLIP, \(ByteFormatting.string(CaptionerModel.totalBytes))").foregroundStyle(.secondary)
                    Button("Remove") {
                        do { try training.captioner.remove() } catch { errorMessage = error.localizedDescription }
                    }
                    .disabled(training.captioning != nil)
                case .downloading(let fraction):
                    ProgressView(value: fraction).frame(width: 100)
                    Button("Cancel") { training.captioner.cancel() }
                default:
                    Text("Not downloaded").foregroundStyle(.secondary)
                }
            }
        }
        LabeledContent("Training runs") {
            HStack {
                Text("\(training.runs.count) \(training.runs.count == 1 ? "run" : "runs")\(runsBytes.map { ", \(ByteFormatting.string(UInt64(max(0, $0))))" } ?? "")")
                    .foregroundStyle(.secondary)
                Button("Show in Finder") {
                    try? FileManager.default.createDirectory(at: training.root, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([training.root])
                }
            }
        }
        .task(id: training.runs.count) {
            let root = training.root
            runsBytes = await Task.detached { ModelLibrary.allocatedSize(of: root) }.value
        }
        if let errorMessage { Text(errorMessage).foregroundStyle(.orange).font(.caption) }
    }
}
