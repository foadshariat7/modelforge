import Foundation

/// Top-level destinations in the main window's sidebar.
nonisolated enum SidebarItem: String, Hashable, CaseIterable, Identifiable, Sendable {
    case discover, library
    case image, video, music, workflows
    case training, cloudJobs
    case gallery
    case myMac, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .discover: return "Discover"
        case .library: return "Library"
        case .image: return "Image"
        case .video: return "Video"
        case .music: return "Audio"
        case .workflows: return "Workflows"
        case .training: return "Train"
        case .cloudJobs: return "Cloud GPUs"
        case .gallery: return "Gallery"
        case .myMac: return "My Mac"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .discover: return "magnifyingglass"
        case .library: return "books.vertical"
        case .image: return "photo"
        case .video: return "film"
        case .music: return "waveform"
        case .workflows: return "point.3.connected.trianglepath.dotted"
        case .training: return "graduationcap"
        case .cloudJobs: return "cloud"
        case .gallery: return "square.grid.2x2"
        case .myMac: return "laptopcomputer"
        case .settings: return "gearshape"
        }
    }

    /// The milestone that implements this screen (used by placeholder views).
    var plannedMilestone: Int? {
        switch self {
        case .discover: return 2
        case .library: return 3
        case .image: return 5
        case .video: return 7
        case .music: return 6
        case .gallery: return 5
        case .training: return 11
        case .cloudJobs: return 12
        case .myMac, .settings, .workflows: return nil
        }
    }

    var summary: String {
        switch self {
        case .discover: return "Search Hugging Face, Civitai, or any URL for models, with memory needs shown for your Mac."
        case .library: return "Your downloaded models and trained LoRAs, with disk usage and memory requirements."
        case .image: return "Text-to-image and image-to-image."
        case .video: return "Text-to-video and image-to-video."
        case .music: return "Music and sound from a description."
        case .workflows: return "Build generation pipelines from connected nodes."
        case .gallery: return "Everything you\u{2019}ve generated, with full settings for each item."
        case .training: return "Teach a model a style, subject, or sound with LoRA fine-tuning."
        case .cloudJobs: return "Run models that are too large for this Mac on rented cloud GPUs."
        case .myMac: return "Your Mac\u{2019}s chip, memory, and storage."
        case .settings: return "Preferences."
        }
    }
}

/// Sidebar groups, in order. Optional modules appear only when enabled. My Mac is reached from
/// the sidebar footer and Settings from the app menu (⌘,), so neither repeats in the list.
nonisolated enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case create, models, results, advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .create: return "Create"
        case .models: return "Models"
        case .results: return "Results"
        case .advanced: return "Advanced"
        }
    }

    func items(trainingEnabled: Bool, cloudEnabled: Bool) -> [SidebarItem] {
        switch self {
        case .create: return [.image, .video, .music, .workflows]
        case .models: return [.discover, .library]
        case .results: return [.gallery]
        case .advanced:
            var items: [SidebarItem] = []
            if trainingEnabled { items.append(.training) }
            if cloudEnabled { items.append(.cloudJobs) }
            return items
        }
    }
}

extension SidebarItem {
    /// Creation workspaces get the most room: the sidebar collapses for them in narrow windows.
    var isCreationWorkspace: Bool { [.image, .video, .music, .workflows].contains(self) }
}
