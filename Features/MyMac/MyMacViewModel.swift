import Foundation
import Observation

/// Live readings for the My Mac panel: memory in use and storage space.
/// The static hardware profile comes from `AppState`.
@Observable
final class MyMacViewModel {
    private(set) var memoryUsage: SystemMemoryUsage?
    private(set) var storage: StorageVolumeInfo?
    private(set) var lastUpdated: Date?

    /// How often live readings refresh while the panel is visible.
    @ObservationIgnored var refreshInterval: Duration = .seconds(2)

    /// Refreshes until the calling task is cancelled. Run it from `.task`,
    /// which cancels automatically when the view disappears.
    func monitor(storageDirectory: () -> URL, totalMemory: UInt64) async {
        while !Task.isCancelled {
            refresh(storageDirectory: storageDirectory(), totalMemory: totalMemory)
            try? await Task.sleep(for: refreshInterval)
        }
    }

    func refresh(storageDirectory: URL, totalMemory: UInt64) {
        memoryUsage = HardwareInfoService.systemMemoryUsage(totalBytes: totalMemory)
        storage = HardwareInfoService.storageVolume(for: storageDirectory)
        lastUpdated = .now
    }
}
