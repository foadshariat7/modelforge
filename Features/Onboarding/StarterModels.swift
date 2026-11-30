import Foundation

/// Curated first models for onboarding: one per kind of media, sized to the Mac.
///
/// The choice is made offline from typical memory figures (measured in the
/// earlier milestones) so the welcome screen appears instantly; each card then
/// loads the real metadata for an exact estimate before anything downloads.
nonisolated struct StarterModel: Identifiable, Equatable, Sendable {
    /// Hugging Face repo id.
    let id: String
    let media: MediaKind
    let title: String
    let summary: String
    /// Memory to run at default settings (the recommended estimate, checked by LiveStarterModelTests).
    let typicalBytes: UInt64

    static let gib: UInt64 = 1_073_741_824

    /// Best first, per media kind.
    static let catalog: [StarterModel] = [
        StarterModel(id: "stabilityai/sdxl-turbo", media: .image, title: "SDXL Turbo",
                     summary: "Sharp 512 px images in one to four steps.", typicalBytes: gib * 19 / 2),
        StarterModel(id: "stabilityai/sd-turbo", media: .image, title: "SD Turbo",
                     summary: "Fast 512 px images in a single step. The lightest image model.", typicalBytes: gib * 6),
        StarterModel(id: "facebook/musicgen-small", media: .audio, title: "MusicGen Small",
                     summary: "Instrumental music clips up to 30 seconds from a description.", typicalBytes: 7 * gib),
        StarterModel(id: "Lightricks/LTX-Video-0.9.5", media: .video, title: "LTX-Video",
                     summary: "4-second video clips from a description or a picture.", typicalBytes: gib * 75 / 2),
    ]

    /// One per media kind: the best model that runs comfortably, else the
    /// smallest one that fits at all. Kinds with nothing that fits are left out
    /// (see `unavailableKinds`).
    static func recommendations(for budget: MemoryBudget) -> [StarterModel] {
        [MediaKind.image, .audio, .video].compactMap { kind in
            let candidates = catalog.filter { $0.media == kind }
            if let comfortable = candidates.first(where: { budget.tier(forRequiredBytes: $0.typicalBytes) == .comfortable }) {
                return comfortable
            }
            return candidates.filter { budget.tier(forRequiredBytes: $0.typicalBytes) != .insufficient }
                .min { $0.typicalBytes < $1.typicalBytes }
        }
    }

    /// Kinds with no starter model that fits, with the memory the smallest one needs.
    static func unavailableKinds(for budget: MemoryBudget) -> [(MediaKind, UInt64)] {
        let recommended = Set(recommendations(for: budget).map(\.media))
        return [MediaKind.image, .audio, .video].compactMap { kind in
            guard !recommended.contains(kind),
                  let smallest = catalog.filter({ $0.media == kind }).map(\.typicalBytes).min() else { return nil }
            return (kind, smallest)
        }
    }
}

extension MediaKind {
    var title: String {
        switch self {
        case .image: return "Images"
        case .video: return "Video"
        case .audio: return "Music"
        }
    }

    var systemImage: String {
        switch self {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "music.note"
        }
    }

    var workspace: SidebarItem {
        switch self {
        case .image: return .image
        case .video: return .video
        case .audio: return .music
        }
    }
}
