import AppKit
import SwiftUI

/// A failed generation: what happened, what to do next, and buttons that do it.
struct GenerationFailureView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow
    let job: GenerationQueue.Job

    /// Trying an unsupported model again can't help.
    private var isUnsupported: Bool {
        if case .unsupportedModel? = job.failure { return true }
        return false
    }

    @ViewBuilder private var actionButtons: some View {
        let queue = appState.generationQueue
        if let unsaved = job.unsavedRecord {
            // Made but not saved: never generate again, just save again or show the files.
            Button("Save to Gallery Again") { queue.saveAgain(job) }
                .buttonStyle(.borderedProminent)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(unsaved.files) }
        } else if job.failure?.isMemoryRelated == true {
            Button("Release Model and Retry") { Task { await queue.freeMemoryAndRetry(job) } }
                .buttonStyle(.borderedProminent)
        } else if !isUnsupported {
            Button("Try Again") { queue.retry(job) }
                .buttonStyle(.borderedProminent)
        }
        Button("Show Engine Log") { openWindow(id: LogsView.windowID) }
        Button("Dismiss") { queue.clearFinished() }
    }

    var body: some View {
        let failure = job.failure
        ContentUnavailableView {
            Label(failure?.isMemoryRelated == true ? "Not Enough Memory" : "Generation Failed",
                  systemImage: failure?.isMemoryRelated == true ? "memorychip" : "exclamationmark.triangle")
        } description: {
            VStack(spacing: 6) {
                if case .failed(let message) = job.state { Text(message) }
                if let next = failure?.recoverySuggestion { Text(next).foregroundStyle(.secondary) }
            }
        } actions: {
            // Wraps to a column in a narrow canvas rather than truncating an action.
            ViewThatFits(in: .horizontal) {
                HStack { actionButtons }
                VStack { actionButtons }
            }
        }
    }
}
