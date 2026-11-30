import SwiftUI

/// "Run On" in a workspace: This Mac or Cloud, the cloud choice, and its live estimate.
struct CloudTargetSection: View {
    @Environment(\.navigate) private var navigate
    @Bindable var model: CloudRunModel
    let inputs: CloudRunInputs?
    let hosted: HostedRequest?

    var body: some View {
        Section {
            Picker("Run on", selection: $model.target) {
                Text(RunTarget.local.title).tag(RunTarget.local)
                Text(RunTarget.cloud.title).tag(RunTarget.cloud)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if model.target == .cloud {
                if model.choices.isEmpty {
                    Text("No cloud option runs this model. Hosted providers cover FLUX, SDXL, SD 3.5, LTX-Video, Wan, HunyuanVideo, CogVideoX and Stable Audio; a rented GPU runs any Hugging Face model in your Library.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Picker("Where", selection: $model.choiceID) {
                        ForEach(model.choices) { choice in
                            Text(choice.title).tag(Optional(choice.id))
                        }
                    }
                    if let choice = model.selectedChoice {
                        Text(choice.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    estimateRow
                }
            }
        } header: {
            Text("Run On")
        }
        .task(id: TaskKey(inputs: inputs, target: model.target, choice: model.choiceID)) {
            guard let inputs, let hosted else { return }
            try? await Task.sleep(for: .milliseconds(300)) // settle while typing or dragging sliders
            await model.refresh(inputs, hosted: hosted)
        }
    }

    private struct TaskKey: Hashable {
        var inputs: CloudRunInputs?
        var target: RunTarget
        var choice: String?
    }

    @ViewBuilder
    private var estimateRow: some View {
        if model.isEstimating {
            HStack { ProgressView().controlSize(.small); Text("Checking the price\u{2026}").foregroundStyle(.secondary) }
        } else if let estimate = model.estimate {
            HStack {
                Text("Estimated cost").foregroundStyle(.secondary)
                Spacer()
                Text(SpendLimits.usd(estimate.usd)).monospacedDigit().fontWeight(.medium)
            }
            if estimate.idleUSD > 0 {
                Text("Plus up to \(SpendLimits.usd(estimate.idleUSD)) if the GPU idles until it shuts itself down.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if let error = model.estimateError {
            Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            if error.contains("Settings") {
                Button("Open Cloud Settings") { navigate(.settings) }.controlSize(.small)
            }
        }
    }
}

/// Shown before every cloud job: provider, GPU, time, cost, what's uploaded, the month's spending.
struct CloudConfirmSheet: View {
    @Environment(\.dismiss) private var dismiss
    let confirmation: CloudRunModel.Confirmation
    let onConfirm: (CloudRunOptions) -> Void

    var body: some View {
        let estimate = confirmation.options.estimate
        let provider = confirmation.options.provider
        let blocked = SpendLimits.message(confirmation.decision, estimate: estimate.usd + estimate.idleUSD)
        VStack(alignment: .leading, spacing: 16) {
            Label("Run in the cloud?", systemImage: "cloud").font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                row("Provider", provider.title)
                if let gpu = estimate.gpu {
                    row("GPU", "\(gpu.name), \(gpu.memoryGB) GB")
                } else {
                    row("Model", estimate.model)
                }
                row("Time", "about \(TrainingRunView.duration(estimate.seconds))")
                GridRow {
                    Text("Cost").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("about \(SpendLimits.usd(estimate.usd))").fontWeight(.semibold)
                        ForEach(estimate.breakdown, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                        if estimate.idleUSD > 0 {
                            Text("If you don\u{2019}t run anything else, the GPU shuts down after \(confirmation.idleMinutes) minutes idle (up to \(SpendLimits.usd(estimate.idleUSD)) more).")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                row("This month", "\(SpendLimits.usd(confirmation.spentThisMonth)) of your \(SpendLimits.usd(confirmation.monthlyLimit)) limit used")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Sent to \(provider.title)").font(.headline)
                ForEach(confirmation.uploads, id: \.self) { Label($0, systemImage: "arrow.up.circle").font(.callout) }
                HStack(spacing: 4) {
                    Text("\(provider.title) processes it under its own terms.").font(.caption).foregroundStyle(.secondary)
                    Link("Privacy policy", destination: provider.privacyURL).font(.caption)
                }
            }
            if let blocked {
                Label(blocked, systemImage: "hand.raised").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("Billed by \(provider.title) to your account. Estimates can differ from the final bill.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Run for about \(SpendLimits.usd(estimate.usd))") {
                    onConfirm(confirmation.options)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(blocked != nil)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }
}
