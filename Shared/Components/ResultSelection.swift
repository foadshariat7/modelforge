import AppKit
import SwiftUI

/// Multi-selection of results, the same in the Gallery grid and the workspaces' result strips:
/// click selects one, ⌘-click adds or removes, ⇧-click selects the range from the last click,
/// and Select All (⌘A) takes everything visible. Pure, so it's easy to test.
nonisolated struct ResultSelection: Equatable, Sendable {
    private(set) var ids: Set<UUID> = []
    /// Where a ⇧-click range starts.
    private(set) var anchor: UUID?

    enum Modifier { case none, toggle, extend }

    var isEmpty: Bool { ids.isEmpty }
    var count: Int { ids.count }
    func contains(_ id: UUID) -> Bool { ids.contains(id) }

    mutating func click(_ id: UUID, modifier: Modifier, in order: [UUID]) {
        switch modifier {
        case .toggle:
            if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
            anchor = id
        case .extend:
            guard let anchor, let from = order.firstIndex(of: anchor), let to = order.firstIndex(of: id) else {
                ids = [id]
                self.anchor = id
                return
            }
            ids.formUnion(order[min(from, to)...max(from, to)])
        case .none:
            ids = [id]
            anchor = id
        }
    }

    mutating func selectAll(_ order: [UUID]) {
        ids = Set(order)
        anchor = order.first
    }

    mutating func clear() {
        ids = []
        anchor = nil
    }

    /// Drops ids that are no longer shown (deleted, or filtered out).
    mutating func keepOnly(_ visible: [UUID]) {
        ids.formIntersection(visible)
        if let anchor, !ids.contains(anchor) { self.anchor = nil }
    }

    /// The selected items, in display order.
    func selected<T: Identifiable>(from items: [T]) -> [T] where T.ID == UUID {
        items.filter { ids.contains($0.id) }
    }

    /// Reads ⌘ and ⇧ from the click that is being handled.
    @MainActor static var currentModifier: Modifier {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) { return .toggle }
        if flags.contains(.shift) { return .extend }
        return .none
    }
}

/// Bulk actions for one or more selected results, shown whenever something is selected.
/// The context menu offers the same actions as a shortcut.
struct ResultSelectionBar: View {
    let selected: [GenerationRecord]
    let totalCount: Int
    let selectAll: () -> Void
    let clear: () -> Void
    let delete: ([GenerationRecord]) -> Void
    /// Single-item extras (e.g. Reuse Settings), shown before the bulk actions.
    var singleItemActions: AnyView? = nil

    var body: some View {
        // The full bar where there's room; a compact Actions menu in a narrow canvas.
        ViewThatFits(in: .horizontal) {
            bar(compact: false)
            bar(compact: true)
        }
        .padding(.horizontal, StudioTokens.Space.m)
        .padding(.vertical, StudioTokens.Space.xs)
        .background(StudioTheme.panel)
    }

    private func bar(compact: Bool) -> some View {
        let missingAll = selected.allSatisfy(\.isMissing)
        return HStack(spacing: StudioTokens.Space.s) {
            Text(selected.count == 1 ? "1 selected" : "\(selected.count) selected").font(.callout).monospacedDigit()
                .fixedSize()
            if selected.count < totalCount {
                Button("Select All", action: selectAll).buttonStyle(.borderless).help("Select all (\u{2318}A)").fixedSize()
            }
            Button("Deselect", action: clear).buttonStyle(.borderless).help("Deselect (Esc)").fixedSize()
            Spacer(minLength: StudioTokens.Space.xs)
            if compact {
                Menu("Actions") {
                    Button(GalleryCommands.copyTitle(selected)) { GalleryCommands.copyFiles(selected) }.disabled(missingAll)
                    Button(selected.count == 1 ? "Copy Prompt" : "Copy \(selected.count) Prompts") { GalleryCommands.copyPrompts(selected) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(selected.flatMap(\.existingFiles)) }
                        .disabled(missingAll)
                    Button(selected.count == 1 ? "Export\u{2026}" : "Export \(selected.count)\u{2026}") { GalleryCommands.export(selected) }
                        .disabled(missingAll)
                }
                .fixedSize()
            } else {
                if selected.count == 1, let singleItemActions { singleItemActions }
                Button(GalleryCommands.copyTitle(selected)) { GalleryCommands.copyFiles(selected) }
                    .disabled(missingAll)
                    .help("Copy the files, to paste in Finder, Mail or another app")
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(selected.flatMap(\.existingFiles)) }
                    .disabled(missingAll)
                Button(selected.count == 1 ? "Export\u{2026}" : "Export \(selected.count)\u{2026}") { GalleryCommands.export(selected) }
                    .disabled(missingAll)
                Divider().frame(height: 18)
            }
            Button(compact ? "Trash\u{2026}" : (selected.count == 1 ? "Move to Trash\u{2026}" : "Move \(selected.count) to Trash\u{2026}"),
                   role: .destructive) { delete(selected) }
                .fixedSize()
                .help("Move the selected items to the Trash")
        }
    }
}

/// A workspace's recent results with multi-selection: a header with Select All, and the bulk
/// action bar once two or more are selected. Clicking one still shows it on the canvas.
struct ResultStrip<Content: View>: View {
    let records: [GenerationRecord]
    @Binding var selection: ResultSelection
    @Binding var pendingDelete: [GenerationRecord]
    @ViewBuilder var content: Content
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if selection.count > 1 {
                ResultSelectionBar(selected: selection.selected(from: records), totalCount: records.count,
                                   selectAll: { selection.selectAll(records.map(\.id)) },
                                   clear: { selection.clear() },
                                   delete: { pendingDelete = $0 })
            } else {
                HStack {
                    Text("Recent").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Select All") { selection.selectAll(records.map(\.id)) }
                        .buttonStyle(.borderless).font(.caption)
                        .help("Select all recent results (\u{2318}A) to copy, export or delete them together. \u{2318}-click or \u{21E7}-click to pick several.")
                }
                .padding(.horizontal, StudioTokens.Space.m)
                .padding(.top, StudioTokens.Space.xs)
            }
            content
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                // Clicking a result moves keyboard focus here, so ⌘A and Esc act on the strip.
                .simultaneousGesture(TapGesture().onEnded { focused = true })
                .resultSelectionCommands(selectAll: { selection.selectAll(records.map(\.id)) }, clear: { selection.clear() })
        }
        .onChange(of: records.map(\.id)) { _, ids in selection.keepOnly(ids) }
    }

    /// Which records a right-click acts on: the whole selection if the item is part of it.
    static func targets(for record: GenerationRecord, selection: ResultSelection, in records: [GenerationRecord]) -> [GenerationRecord] {
        selection.count > 1 && selection.contains(record.id) ? selection.selected(from: records) : [record]
    }
}

/// The one confirmation every "Move to Trash" goes through, wherever it starts.
struct TrashConfirmation: ViewModifier {
    @Environment(AppState.self) private var appState
    @Binding var pending: [GenerationRecord]
    var onDeleted: ([UUID]) -> Void = { _ in }
    @State private var errorMessage: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(pending.count == 1 ? "Move this item to the Trash?" : "Move \(pending.count) items to the Trash?",
                                isPresented: Binding(get: { !pending.isEmpty }, set: { if !$0 { pending = [] } }),
                                titleVisibility: .visible) {
                Button(pending.count == 1 ? "Move to Trash" : "Move \(pending.count) Items to Trash", role: .destructive) {
                    let records = pending
                    pending = []
                    do {
                        records.flatMap(\.files).forEach(ThumbnailCache.shared.remove)
                        try appState.gallery.delete(records)
                        onDeleted(records.map(\.id))
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            } message: {
                Text("Their files move to the Trash, where you can restore them until you empty it. Their entries leave the Gallery.")
            }
            .alert("Couldn\u{2019}t Move to Trash", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK") {}
            } message: {
                Text(errorMessage ?? "")
            }
    }
}

extension View {
    func trashConfirmation(_ pending: Binding<[GenerationRecord]>, onDeleted: @escaping ([UUID]) -> Void = { _ in }) -> some View {
        modifier(TrashConfirmation(pending: pending, onDeleted: onDeleted))
    }

    /// ⌘A (Edit → Select All) and Esc while this view has focus.
    func resultSelectionCommands(selectAll: @escaping () -> Void, clear: @escaping () -> Void) -> some View {
        self
            .onCommand(#selector(NSText.selectAll(_:)), perform: selectAll)
            .onExitCommand(perform: clear)
    }
}

/// A checkmark badge on a selected thumbnail during multi-selection (selection isn't shown by
/// the outline color alone).
struct SelectionCheck: View {
    let isOn: Bool
    var body: some View {
        if isOn {
            Image(systemName: "checkmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color.accentColor)
                .font(.body)
                .padding(4)
                .accessibilityHidden(true)
        }
    }
}
