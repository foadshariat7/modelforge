import AppKit

/// Handles launch-time checks that must run before any window appears.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        let support = ArchitectureCheck.current()
        guard !support.isSupported else { return }

        // Show the explanation before SwiftUI builds the main window, then quit.
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "ModelForge requires a Mac with Apple silicon"
        alert.informativeText = support.explanation
        alert.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        // `terminate` is ignored this early in launch, so exit directly.
        // Nothing has been written yet, so there's no state to lose.
        exit(EXIT_SUCCESS)
    }

    /// Workflow files opened from Finder (double-click, Open With, drag onto the Dock icon).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.pathExtension == WorkflowFormat.fileExtension {
            NotificationCenter.default.post(name: .openWorkflowFile, object: url)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Set by the app once its state exists, so quitting can pause training first
    /// and doesn't leave rented GPUs running without asking.
    weak var training: TrainingService?
    /// The workflow runner, once Workflow Studio has used it.
    var workflowRuns: WorkflowRunController? { workflowRunsSource() }
    var workflowRunsSource: @MainActor () -> WorkflowRunController? = { nil }
    weak var cloud: CloudService?

    /// Quitting while training: offer to pause (save a checkpoint) first, so no work is lost.
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let runs = workflowRuns, runs.isRunning {
            let alert = NSAlert()
            alert.messageText = "A workflow is running"
            alert.informativeText = "Quitting stops it now. Results it already saved stay in the Gallery; the step in progress is lost."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
            runs.stop()
        }
        let gpus = cloud?.runningInstances.count ?? 0
        // Replies to the pending quit itself: only once RunPod accepted every termination,
        // or the user explicitly chose to quit anyway.
        let shutDownGPUs: @MainActor () async -> Void = { [weak self] in
            guard let self else { sender.reply(toApplicationShouldTerminate: true); return }
            await self.terminateGPUsThenReply(sender)
        }
        if let training, let live = training.live {
            let alert = NSAlert()
            alert.messageText = "Training is running"
            alert.informativeText = "Pausing saves a checkpoint at step \(live.step) of \(live.total), and you can resume after reopening ModelForge. Quitting without pausing keeps only the last saved checkpoint."
                + (gpus > 0 ? " Running cloud GPUs are terminated when you quit." : "")
            alert.addButton(withTitle: "Pause and Quit")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Quit Without Pausing")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                training.pause()
                Task { @MainActor in
                    // Saving takes seconds; give up after two minutes rather than never quitting.
                    let deadline = Date().addingTimeInterval(120)
                    while training.live != nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(200)) }
                    await shutDownGPUs()
                }
                return .terminateLater
            case .alertThirdButtonReturn:
                guard gpus > 0 else { return .terminateNow }
                Task { @MainActor in
                    await shutDownGPUs()
                }
                return .terminateLater
            default:
                return .terminateCancel
            }
        }
        guard gpus > 0, let cloud else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = gpus == 1 ? "A cloud GPU is running" : "\(gpus) cloud GPUs are running"
        let rate = cloud.runningInstances.reduce(0) { $0 + $1.costPerHour }
        alert.informativeText = "It\u{2019}s billed at about \(SpendLimits.usd(rate))/h. Terminate it now, or leave it running: it then asks RunPod to shut it down about \(cloud.idleMinutes + 5) minutes after its last job, but that isn\u{2019}t guaranteed, and it bills until RunPod stops it. ModelForge offers to terminate it next time it opens."
        alert.addButton(withTitle: "Terminate and Quit")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Leave Running and Quit")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Task { @MainActor in await shutDownGPUs() }
            return .terminateLater
        case .alertThirdButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }

    /// Terminates every running GPU, then replies to the pending quit. If RunPod didn't
    /// accept a termination, asks instead of quitting silently: the GPU may still be billing.
    @MainActor
    private func terminateGPUsThenReply(_ sender: NSApplication) async {
        guard let cloud else { sender.reply(toApplicationShouldTerminate: true); return }
        var failed = await cloud.terminateAll()
        while !failed.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = failed.count == 1 ? "A cloud GPU couldn\u{2019}t be terminated" : "\(failed.count) cloud GPUs couldn\u{2019}t be terminated"
            alert.informativeText = "RunPod didn\u{2019}t confirm the termination of \(failed.map(\.id).joined(separator: ", ")), so it may still be billing. "
                + "Try again, or stop it in RunPod\u{2019}s console."
                + (failed.compactMap(\.lastError).first.map { "\n\n\($0)" } ?? "")
            alert.addButton(withTitle: "Try Again")
            alert.addButton(withTitle: "Open RunPod Console")
            alert.addButton(withTitle: "Quit Anyway")
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                failed = await cloud.terminateAll()
            case .alertSecondButtonReturn:
                NSWorkspace.shared.open(RunPodAPI.consoleURL) // then ask again
            default:
                sender.reply(toApplicationShouldTerminate: true) // the user chose to leave it
                return
            }
        }
        sender.reply(toApplicationShouldTerminate: true)
    }
}
