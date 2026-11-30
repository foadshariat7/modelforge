import SwiftUI

/// First-run guide for people new to local AI: what ModelForge does, what this
/// Mac can run, one-click engine setup, and starter models that fit.
/// Every step can be skipped; it can be reopened from Help → Welcome Guide.
struct OnboardingView: View {
    enum Step: Int, CaseIterable {
        case welcome, mac, engine, models

        var title: String {
            switch self {
            case .welcome: return "Welcome"
            case .mac: return "Your Mac"
            case .engine: return "Engine"
            case .models: return "Starter models"
            }
        }
    }

    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    var onFinish: (SidebarItem) -> Void
    @State private var step: Step = .welcome
    @State private var viewModel: OnboardingViewModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            progress
            Divider()
            ScrollView {
                content
                    .frame(maxWidth: 620, alignment: .leading)
                    .padding(32)
                    .frame(maxWidth: .infinity)
            }
            Divider()
            footer
        }
        .frame(width: 720, height: 600)
        .onAppear { if viewModel == nil { viewModel = OnboardingViewModel(appState: appState) } }
    }

    // MARK: Chrome

    private var progress: some View {
        HStack(spacing: 18) {
            ForEach(Step.allCases, id: \.self) { item in
                HStack(spacing: 6) {
                    Image(systemName: item.rawValue < step.rawValue ? "checkmark.circle.fill" : item == step ? "circle.inset.filled" : "circle")
                        .foregroundStyle(item.rawValue <= step.rawValue ? Color.accentColor : .secondary)
                    Text(item.title).foregroundStyle(item == step ? .primary : .secondary)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(item.title), step \(item.rawValue + 1) of \(Step.allCases.count)\(item == step ? ", current" : item.rawValue < step.rawValue ? ", done" : "")")
            }
        }
        .padding(.vertical, 14)
    }

    private var footer: some View {
        HStack {
            if step == .welcome {
                Button("Skip Setup") { finish(.discover) }
                    .help("Close the guide. You can reopen it from Help \u{2192} Welcome Guide.")
            } else {
                Button("Back") { move(-1) }
            }
            Spacer()
            if step == .models {
                Button("Start Creating") { finish(viewModel?.firstInstalledKind?.workspace ?? .discover) }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(step == .engine && !appState.runtime.status(of: .diffusers).isReady ? "Continue (Set Up Later)" : "Continue") { move(1) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private func move(_ delta: Int) {
        guard let next = Step(rawValue: step.rawValue + delta) else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { step = next }
    }

    private func finish(_ destination: SidebarItem) {
        appState.settings.hasCompletedOnboarding = true
        onFinish(destination)
        dismiss()
    }

    // MARK: Steps

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome: welcome
        case .mac: macSummary
        case .engine: engine
        case .models: models
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 22) {
            Image(systemName: "wand.and.stars").font(.system(size: 52)).foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Welcome to ModelForge").font(.largeTitle.weight(.semibold))
            Text("Make images, video and music with open AI models that run on your Mac.")
                .font(.title3).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 16) {
                feature("checkmark.seal", "Know before you download",
                        "Every model shows how much memory it needs and whether it fits this Mac.")
                feature("lock.shield", "Private by default",
                        "Generation runs on this Mac and works offline. Your prompts and pictures stay here.")
                feature("square.and.arrow.down.on.square", "Models from anywhere",
                        "Hugging Face, Civitai, any download link, or files you already have.")
            }
        }
    }

    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } icon: {
            Image(systemName: symbol).font(.title2).foregroundStyle(.tint).frame(width: 34)
        }
        .accessibilityElement(children: .combine)
    }

    private var macSummary: some View {
        let hardware = appState.hardware
        let budget = appState.memoryBudget
        let free = HardwareInfoService.storageVolume(for: appState.settings.storageDirectory)?.availableBytes
        return VStack(alignment: .leading, spacing: 18) {
            Text("Your Mac").font(.largeTitle.weight(.semibold))
            Text("ModelForge compares every model with these numbers.").foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                row("Chip", hardware.chipName)
                row("Memory", ByteFormatting.string(hardware.totalMemoryBytes))
                row("Model memory budget", ByteFormatting.string(budget.usableBytes))
                if let free { row("Free disk space", ByteFormatting.string(free)) }
            }
            .padding(16)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    CompatibilityBadge(tier: .comfortable)
                    Text("Models up to \(ByteFormatting.estimate(budget.comfortableLimitBytes)) run comfortably.")
                }
                HStack(spacing: 8) {
                    CompatibilityBadge(tier: .tight)
                    Text("Up to \(ByteFormatting.estimate(budget.usableBytes)) may work but run slower.")
                }
                HStack(spacing: 8) {
                    CompatibilityBadge(tier: .insufficient)
                    Text("Larger models need a smaller (for example 4-bit) version.")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if hardware.totalMemoryBytes < 16 * StarterModel.gib {
                Label("With less than 16 GB of memory, stick to small models and close other apps while generating.",
                      systemImage: "info.circle")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).fontWeight(.medium).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var engine: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Set up the engine").font(.largeTitle.weight(.semibold))
            Text("ModelForge uses open-source tools to run models. They\u{2019}re installed once, into ModelForge\u{2019}s own folder. Setup continues in the background if you move on.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            EngineSetupView(engine: .diffusers)
        }
    }

    @ViewBuilder
    private var models: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Pick a starter model").font(.largeTitle.weight(.semibold))
            Text("These fit your Mac. Download one or more; you can find thousands more in Discover.")
                .foregroundStyle(.secondary)
            if let viewModel {
                ForEach(viewModel.recommendations) { StarterModelCard(starter: $0, viewModel: viewModel) }
                ForEach(viewModel.unavailable, id: \.0) { kind, bytes in
                    Label("\(kind.title): the smallest starter model needs about \(ByteFormatting.estimate(bytes)), more than this Mac has for AI models. Smaller community versions may exist in Discover.",
                          systemImage: kind.systemImage)
                        .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .task { await viewModel?.load() }
    }
}

/// One recommended model: what it does, exact size and memory, and a download button.
private struct StarterModelCard: View {
    @Environment(AppState.self) private var appState
    let starter: StarterModel
    let viewModel: OnboardingViewModel

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: starter.media.systemImage).font(.title).foregroundStyle(.tint).frame(width: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(starter.media.title): \(starter.title)").font(.headline)
                Text(starter.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                details
            }
            Spacer(minLength: 8)
            action
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var details: some View {
        switch viewModel.cards[starter.id] {
        case .ready(let descriptor, let variant, _, let estimate)?:
            HStack(spacing: 8) {
                Text("Download \(ByteFormatting.string(variant.diskBytes)) \u{00B7} needs \(ByteFormatting.estimate(estimate.recommendedBytes))")
                    .monospacedDigit()
                CompatibilityBadge(tier: appState.memoryBudget.tier(for: estimate), style: .compact)
            }
            .font(.callout)
            if let license = descriptor.license {
                HStack(spacing: 4) {
                    Text("License:").foregroundStyle(.secondary)
                    if let url = license.url { Link(license.displayName, destination: url) } else { Text(license.displayName) }
                    Text("\u{00B7} downloading means you agree to it").foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        case .failed(let message)?:
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        default:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking size and memory\u{2026}").foregroundStyle(.secondary).font(.callout)
            }
        }
    }

    @ViewBuilder
    private var action: some View {
        if let id = viewModel.installedID(for: starter) {
            if appState.library.model(id: id) != nil {
                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if let job = appState.downloads.job(forInstalledID: id) {
                VStack(alignment: .trailing, spacing: 4) {
                    ProgressView(value: job.fraction).frame(width: 120)
                        .accessibilityLabel("Downloading \(starter.title)")
                        .accessibilityValue("\(Int(job.fraction * 100)) percent")
                    Text(job.secondsRemaining.map(DownloadRowView.formatETA) ?? "Starting\u{2026}")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            } else {
                Button("Download") { viewModel.download(starter) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Download \(starter.title)")
            }
        } else if case .failed? = viewModel.cards[starter.id] {
            Button("Retry") { Task { await viewModel.load() } }
        }
    }
}
