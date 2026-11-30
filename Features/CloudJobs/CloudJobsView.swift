import SwiftUI

/// The Cloud Jobs tab: spending this month, running GPUs (with Terminate), leftovers, and history.
struct CloudJobsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.navigate) private var navigate
    @State private var orphans: [RunPodAPI.Pod]?
    @State private var checking = false
    @State private var message: String?

    var body: some View {
        let cloud = appState.cloud
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                spending(cloud)
                instances(cloud)
                history(cloud)
            }
            .padding(24)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Cloud Jobs")
        .task { await checkLeftovers(silent: true) }
    }

    // MARK: Spending

    private func spending(_ cloud: CloudService) -> some View {
        let spent = cloud.spentThisMonth
        let limit = appState.settings.cloudMonthlyLimitUSD
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("This month").font(.headline)
                Spacer()
                Text("\(SpendLimits.usd(spent)) of \(SpendLimits.usd(limit))").monospacedDigit().font(.title3.weight(.semibold))
            }
            ProgressView(value: min(spent, limit), total: max(limit, 0.01))
                .tint(spent >= limit ? .red : spent > limit * 0.8 ? .orange : .accentColor)
                .accessibilityLabel("Cloud spending this month")
                .accessibilityValue("\(SpendLimits.usd(spent)) of \(SpendLimits.usd(limit))")
            HStack {
                Text("Hosted jobs at their quoted price plus GPU time. Your provider\u{2019}s bill is the final word.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Limits\u{2026}") { navigate(.settings) }.controlSize(.small)
                Menu("Billing pages") {
                    ForEach(CloudProviderKind.allCases) { provider in
                        Link(provider.title, destination: provider.billingURL)
                    }
                }
                .controlSize(.small).fixedSize()
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: Instances

    @ViewBuilder
    private func instances(_ cloud: CloudService) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Rented GPUs").font(.headline)
                Spacer()
                if checking { ProgressView().controlSize(.small) }
                Button("Check for Leftovers") { Task { await checkLeftovers(silent: false) } }
                    .disabled(!cloud.hasKey(.runpod) || checking)
                    .help("Lists ModelForge instances still running on your RunPod account")
            }
            if let status = cloud.instanceStatus {
                Label(status, systemImage: "hourglass").foregroundStyle(.secondary)
            }
            let running = cloud.runningInstances
            if running.isEmpty && (orphans ?? []).isEmpty {
                Text(cloud.hasKey(.runpod) ? "No GPUs running. Nothing is being billed by the hour." : "Add a RunPod key in Settings \u{2192} Cloud to rent GPUs.")
                    .foregroundStyle(.secondary)
            }
            ForEach(running) { instance in
                TimelineView(.periodic(from: .now, by: 5)) { _ in
                    HStack {
                        Image(systemName: "cpu").foregroundStyle(.tint).accessibilityHidden(true)
                        VStack(alignment: .leading) {
                            Text("\(instance.gpuName) \u{00B7} \(instance.id)")
                            Text("Running for \(TrainingRunView.duration(Date().timeIntervalSince(instance.startedAt))) \u{00B7} \(SpendLimits.usd(instance.cost())) so far at \(SpendLimits.usd(instance.costPerHour))/h\(cloud.active?.record.id == instance.id && (cloud.active?.busy ?? 0) == 0 ? " \u{00B7} idle, shuts down after \(appState.settings.cloudIdleMinutes) min" : "")")
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            if let error = instance.lastError { Text(error).font(.caption).foregroundStyle(.orange) }
                        }
                        Spacer()
                        terminationControls(cloud, instance)
                    }
                    .padding(10)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            ForEach(orphans ?? [], id: \.id) { pod in
                HStack {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
                    VStack(alignment: .leading) {
                        Text("Left running: \(pod.name) (\(pod.gpuID ?? "GPU"))")
                        Text("\(pod.status.capitalized) \u{00B7} \(SpendLimits.usd(pod.costPerHour))/h \u{00B7} not used by ModelForge now").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Terminate", role: .destructive) {
                        Task {
                            do { try await cloud.terminate(pod: pod); orphans?.removeAll { $0.id == pod.id } }
                            catch { message = error.localizedDescription }
                        }
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }
            if let message { Text(message).font(.caption).foregroundStyle(.orange) }
        }
    }

    /// Terminate, or where a termination stands. An instance only disappears from this
    /// list once RunPod accepted its termination.
    @ViewBuilder
    private func terminationControls(_ cloud: CloudService, _ instance: CloudInstance) -> some View {
        switch cloud.termination[instance.id] {
        case .terminating:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Terminating\u{2026}").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .failed:
            VStack(alignment: .trailing, spacing: 6) {
                Label("Termination failed", systemImage: "exclamationmark.octagon.fill")
                    .foregroundStyle(.red)
                    .help("RunPod didn\u{2019}t confirm the termination. The GPU may still be billing.")
                HStack {
                    Button("Retry termination", role: .destructive) { Task { await cloud.terminate(instance) } }
                    Link("Open RunPod console", destination: RunPodAPI.consoleURL)
                }
                .controlSize(.small)
            }
        case nil:
            Button("Terminate", role: .destructive) { Task { await cloud.terminate(instance) } }
        }
    }

    private func checkLeftovers(silent: Bool) async {
        guard appState.cloud.hasKey(.runpod) else { return }
        checking = true
        defer { checking = false }
        do {
            orphans = try await appState.cloud.orphans()
            if !silent, orphans?.isEmpty == true { message = nil }
        } catch {
            if !silent { message = error.localizedDescription }
        }
    }

    // MARK: History

    @ViewBuilder
    private func history(_ cloud: CloudService) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Jobs").font(.headline)
            if cloud.jobs.isEmpty {
                Text("No cloud jobs yet. Choose Run On \u{2192} Cloud in Image, Video or Music, or a cloud GPU when training.")
                    .foregroundStyle(.secondary)
            } else {
                Table(cloud.jobs) {
                    TableColumn("Started") { job in Text(job.createdAt.formatted(date: .abbreviated, time: .shortened)) }
                        .width(min: 120, ideal: 140)
                    TableColumn("Job") { job in
                        VStack(alignment: .leading) {
                            Text("\(job.kind.title): \(job.modelName)")
                            Text(job.remoteModel).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    TableColumn("Provider") { job in Text(job.provider.title) }.width(min: 70, ideal: 80)
                    TableColumn("Status") { job in
                        VStack(alignment: .leading) {
                            Text(job.status.title).foregroundStyle(job.status == .failed ? .orange : .primary)
                            if let error = job.errorMessage { Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(error) }
                        }
                    }
                    .width(min: 120, ideal: 180)
                    TableColumn("Cost") { job in
                        if let cost = job.costUSD {
                            Text(SpendLimits.usd(cost)).monospacedDigit()
                        } else if job.provider.style == .rentedGPU {
                            Text("GPU time").foregroundStyle(.secondary).help("Billed as the instance\u{2019}s running time, shown above.")
                        } else {
                            Text("est. \(SpendLimits.usd(job.estimatedUSD))").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .width(min: 70, ideal: 80)
                }
                .frame(minHeight: 240)
            }
        }
    }
}
