import Foundation

/// Static facts about the user's Mac, detected once at launch.
/// Every memory badge in the app is computed against this.
nonisolated struct HardwareProfile: Equatable, Sendable, Codable {
    /// Marketing chip name, e.g. "Apple M3 Pro".
    var chipName: String
    /// Hardware model identifier, e.g. "Mac15,6".
    var modelIdentifier: String
    /// e.g. "macOS 15.1 (Build 24B83)".
    var osVersion: String
    /// CPU core clusters, fastest first, named as the kernel reports them
    /// (e.g. "Performance"/"Efficiency" on M1–M4, "Super"/"Performance" on M5).
    var cpuClusters: [CPUCoreCluster]
    /// GPU core count from the IORegistry; `nil` if it couldn't be read.
    var gpuCoreCount: Int?
    /// Total unified memory (`ProcessInfo.physicalMemory`).
    var totalMemoryBytes: UInt64
    /// `MTLDevice.recommendedMaxWorkingSetSize`: how much memory Metal recommends
    /// a single process use on the GPU before performance suffers. This is the
    /// basis of the "usable GPU memory" budget.
    var gpuWorkingSetBytes: UInt64

    /// Fallback when Metal can't report a working set (should not happen on
    /// Apple silicon): about two-thirds of RAM, which mirrors what Metal
    /// reports on small-memory machines.
    var effectiveGPUWorkingSetBytes: UInt64 {
        gpuWorkingSetBytes > 0 ? gpuWorkingSetBytes : totalMemoryBytes / 3 * 2
    }

    var totalCPUCores: Int { cpuClusters.reduce(0) { $0 + $1.coreCount } }
}

nonisolated struct CPUCoreCluster: Equatable, Sendable, Codable {
    var name: String
    var coreCount: Int
}

/// Space on the volume that holds the model library.
nonisolated struct StorageVolumeInfo: Equatable, Sendable {
    var url: URL
    var volumeName: String
    var availableBytes: UInt64
    var totalBytes: UInt64

    var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(totalBytes - min(availableBytes, totalBytes)) / Double(totalBytes)
    }
}

/// A live reading of system-wide memory use (refreshed every couple of seconds).
nonisolated struct SystemMemoryUsage: Equatable, Sendable {
    enum Pressure: String, Sendable {
        case normal, warning, critical, unknown
    }

    /// Matches Activity Monitor's "Memory Used": app memory + wired + compressed.
    var usedBytes: UInt64
    var totalBytes: UInt64
    var pressure: Pressure
    var appBytes: UInt64? = nil
    var wiredBytes: UInt64? = nil
    var compressedBytes: UInt64? = nil
    var cachedBytes: UInt64? = nil
    var freeBytes: UInt64? = nil

    var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, Double(usedBytes) / Double(totalBytes))
    }
}
