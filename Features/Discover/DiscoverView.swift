import AppKit
import SwiftUI

/// Search models and see, before downloading, whether each one fits this Mac.
/// The view model lives in AppState, so the query, filters and selection survive navigation.
struct DiscoverView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        DiscoverContent(viewModel: appState.discoverWorkspace())
    }
}

private struct DiscoverContent: View {
    @Environment(AppState.self) private var appState
    @Bindable var viewModel: DiscoverViewModel
    @State private var showingLinkSheet = false
    @State private var showingFilters = false

    var body: some View {
        let budget = appState.memoryBudget
        let visible = viewModel.visibleResults(budget: budget)

        VStack(spacing: 0) {
            filterBar
            Divider()
            if let error = viewModel.errorMessage, viewModel.results.isEmpty {
                ContentUnavailableView {
                    Label("Couldn\u{2019}t Search", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { viewModel.scheduleSearch(debounce: false) }
                }
            } else if visible.isEmpty && !viewModel.isSearching {
                if viewModel.sourceKind == .civitai && viewModel.query.task?.mediaKind == .audio {
                    ContentUnavailableView("No Music Models on Civitai", systemImage: "music.note",
                                           description: Text("Civitai hosts image and video models. Search Hugging Face for music models."))
                } else {
                    ContentUnavailableView {
                        Label(viewModel.query.text.isEmpty ? "No Models Match These Filters" : "No Models Match \u{201C}\(viewModel.query.text)\u{201D}",
                              systemImage: "magnifyingglass")
                    } description: {
                        Text(activeFilterCount > 0 ? "Some filters are on. Clear them, or try another source." : "Try other words or another source.")
                    } actions: {
                        if activeFilterCount > 0 { Button("Clear Filters") { clearFilters() } }
                    }
                }
            } else {
                List(selection: $viewModel.selection) {
                    ForEach(visible) { model in
                        ModelRowView(model: model, state: viewModel.reports[model.id], budget: budget) {
                            viewModel.retryReport(for: model)
                        }
                        .tag(model.id)
                        .onAppear { viewModel.ensureReport(for: model) }
                    }
                    if viewModel.nextPage != nil {
                        HStack {
                            Spacer()
                            if viewModel.isLoadingMore {
                                ProgressView().controlSize(.small)
                            } else {
                                Button("Load More") { viewModel.loadMore() }
                            }
                            Spacer()
                        }
                        .onAppear { viewModel.loadMore() }
                    }
                }
                .listStyle(.inset)
                .overlay(alignment: .top) {
                    if viewModel.isSearching { ProgressView().controlSize(.small).padding(8) }
                }
            }
        }
        .navigationTitle("Discover")
        .searchable(text: $viewModel.query.text, placement: .toolbar, prompt: "Search models")
        .inspector(isPresented: inspectorBinding) {
            if let model = viewModel.selectedModel {
                ModelDetailView(model: model, state: viewModel.reports[model.id], budget: budget,
                                trainingEnabled: appState.settings.trainingEnabled,
                                onRetry: { viewModel.retryReport(for: model) },
                                onSelectVersion: { viewModel.switchVersion(of: model, to: $0) })
                .inspectorColumnWidth(min: 340, ideal: 420, max: 560)
            }
        }
        .toolbar {
            ToolbarItem {
                Button { showingLinkSheet = true } label: { Label("Add from Link", systemImage: "link.badge.plus") }
                    .help("Add a model from a Hugging Face or Civitai page, or a direct file link")
            }
        }
        .sheet(isPresented: $showingLinkSheet) {
            AddFromLinkSheet { try await viewModel.addLink($0) }
        }
        .onAppear { viewModel.searchIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: .credentialsDidChange)) { _ in
            viewModel.refreshAfterCredentialsChange()
        }
    }

    /// Search (toolbar), source and task stay visible; everything else is in Filters, with the
    /// active ones shown as removable chips.
    private var filterBar: some View {
        VStack(alignment: .leading, spacing: StudioTokens.Space.xs) {
            HStack(spacing: StudioTokens.Space.s) {
                Picker("Source", selection: $viewModel.sourceKind) {
                    ForEach(DiscoverViewModel.searchableSources, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Where to search. Use Add from Link for other websites, and Library \u{2192} Import for files on this Mac.")

                Picker("Task", selection: $viewModel.query.task) {
                    Text("All Tasks").tag(ModelTask?.none)
                    ForEach(ModelTask.allCases) { Text($0.title).tag(Optional($0)) }
                }
                .fixedSize()

                Spacer(minLength: StudioTokens.Space.xxs)

                Button { showingFilters.toggle() } label: {
                    Label(activeFilterCount == 0 ? "Filters" : "Filters (\(activeFilterCount))",
                          systemImage: activeFilterCount == 0 ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .popover(isPresented: $showingFilters, arrowEdge: .bottom) { filtersPopover }
                .help("Library format, memory and sort order")
            }
            .labelsHidden()
            if activeFilterCount > 0 {
                HStack(spacing: StudioTokens.Space.xs) {
                    if viewModel.query.library != .any {
                        FilterChip(title: viewModel.query.library.title) { viewModel.query.library = .any }
                    }
                    if viewModel.fitsMyMacOnly {
                        FilterChip(title: "Memory likely fits") { viewModel.fitsMyMacOnly = false }
                    }
                    if viewModel.query.sort != ModelSearchQuery().sort {
                        FilterChip(title: viewModel.query.sort.title) { viewModel.query.sort = ModelSearchQuery().sort }
                    }
                    Button("Clear Filters") { clearFilters() }.buttonStyle(.borderless).font(.callout)
                }
            }
        }
        .padding(.horizontal, StudioTokens.Space.m)
        .padding(.vertical, StudioTokens.Space.xs)
    }

    private var filtersPopover: some View {
        Form {
            Picker("Library", selection: $viewModel.query.library) {
                ForEach(ModelSearchQuery.Library.allCases) { Text($0.title).tag($0) }
            }
            Picker("Sort by", selection: $viewModel.query.sort) {
                ForEach(ModelSearchQuery.Sort.allCases) { Text($0.title).tag($0) }
            }
            Toggle(isOn: $viewModel.fitsMyMacOnly) {
                Text("Memory likely fits")
                Text("Hides models whose estimate is above this Mac\u{2019}s model memory budget. It doesn\u{2019}t check whether the engine can run them; each row says that separately.")
            }
            HStack {
                Spacer()
                Button("Clear Filters") { clearFilters() }.disabled(activeFilterCount == 0)
            }
        }
        .formStyle(.grouped)
        .frame(width: 360)
    }

    private var activeFilterCount: Int {
        (viewModel.query.library != .any ? 1 : 0) + (viewModel.fitsMyMacOnly ? 1 : 0)
            + (viewModel.query.sort != ModelSearchQuery().sort ? 1 : 0)
    }

    private func clearFilters() {
        viewModel.query.library = .any
        viewModel.query.sort = ModelSearchQuery().sort
        viewModel.fitsMyMacOnly = false
    }

    private var inspectorBinding: Binding<Bool> {
        Binding(
            get: { viewModel.selection != nil },
            set: { if !$0 { viewModel.selection = nil } }
        )
    }
}

/// An active filter with a remove button.
private struct FilterChip: View {
    let title: String
    let remove: () -> Void
    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Button(action: remove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove filter \(title)")
                .help("Remove this filter")
        }
        .font(.callout)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(.quaternary, in: Capsule())
    }
}

extension Notification.Name {
    /// Posted after a token is saved or removed so cached anonymous results refresh.
    static let credentialsDidChange = Notification.Name("ModelForge.credentialsDidChange")
}

/// Paste a Hugging Face or Civitai page, or a direct link to a model file.
struct AddFromLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onAdd: (String) async throws -> Void
    @State private var text = ""
    @State private var isWorking = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a Model from a Link").font(.title3.weight(.semibold))
            Text("Paste a Hugging Face or Civitai model page, or a direct https:// link to a .safetensors, .gguf or .ckpt file. ModelForge reads its size and memory needs before you download.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("https://", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
                .disabled(isWorking)
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            // Prefill from the clipboard when it holds a link.
            if let clip = NSPasteboard.general.string(forType: .string), ModelLink.parse(clip) != nil, clip.count < 2000 {
                text = clip.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private func add() {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await onAdd(text)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }
}
