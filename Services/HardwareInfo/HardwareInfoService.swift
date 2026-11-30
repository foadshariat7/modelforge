import Foundation
import IOKit
import Metal

/// Detects the hardware characteristics that drive memory badges.
///
/// Everything here is cheap (sysctl / IORegistry / Metal device queries take
/// microseconds), so it is synchronous and stateless. Callers decide where
/// to run it.
nonisolated enum HardwareInfoService {
    // MARK: Static profile

    static func detectProfile() -> HardwareProfile {
        let device = MTLCreateSystemDefaultDevice()
        let processInfo = ProcessInfo.processInfo

        let chip = Sysctl.string("machdep.cpu.brand_string")
            ?? device?.name
            ?? "Apple silicon"


        return HardwareProfile(
            chipName: chip,
            modelIdentifier: Sysctl.string("hw.model") ?? "Mac",
            osVersion: "macOS " + processInfo.operatingSystemVersionString
                .replacingOccurrences(of: "Version ", with: ""),
            cpuClusters: cpuClusters(fallbackCoreCount: processInfo.activeProcessorCount),
            gpuCoreCount: gpuCoreCount(),
            totalMemoryBytes: processInfo.physicalMemory,
            gpuWorkingSetBytes: device?.recommendedMaxWorkingSetSize ?? 0
        )
    }

    /// Reads `hw.perflevelN.*`. Level 0 is the fastest cluster. Names come from
    /// the kernel because Apple's naming changed with M5 ("Super"/"Performance"
    /// instead of "Performance"/"Efficiency").
    static func cpuClusters(fallbackCoreCount: Int) -> [CPUCoreCluster] {
        let levels = Int(Sysctl.int("hw.nperflevels") ?? 0)
        let clusters: [CPUCoreCluster] = (0..<max(levels, 0)).compactMap { level in
            guard let count = Sysctl.int("hw.perflevel\(level).physicalcpu"), count > 0 else { return nil }
            let name = Sysctl.string("hw.perflevel\(level).name") ?? (level == 0 ? "Performance" : "Efficiency")
            return CPUCoreCluster(name: name, coreCount: Int(count))
        }
        return clusters.isEmpty ? [CPUCoreCluster(name: "CPU", coreCount: fallbackCoreCount)] : clusters
    }

    /// Reads `gpu-core-count` from the Apple GPU's IORegistry entry (AGXAccelerator).
    /// There's no public Metal API for this; the IORegistry property has been
    /// stable since the M1 and is what System Information displays.
    static func gpuCoreCount() -> Int? {
        guard let matching = IOServiceMatching("AGXAccelerator") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            if let value = IORegistryEntryCreateCFProperty(
                service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? NSNumber {
                return value.intValue
            }
        }
        return nil
    }

    // MARK: Live readings

    /// System-wide memory in use, computed the same way Activity Monitor does.
    static func systemMemoryUsage(totalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> SystemMemoryUsage? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }

        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS else { return nil }
        let page = UInt64(pageSize)

        let internalPages = UInt64(stats.internal_page_count)
        let purgeablePages = UInt64(stats.purgeable_count)
        let appMemory = (internalPages > purgeablePages ? internalPages - purgeablePages : 0) * page
        let wired = UInt64(stats.wire_count) * page
        let compressed = UInt64(stats.compressor_page_count) * page

        return SystemMemoryUsage(
            usedBytes: appMemory + wired + compressed,
            totalBytes: totalBytes,
            pressure: memoryPressure(),
            appBytes: appMemory,
            wiredBytes: wired,
            compressedBytes: compressed,
            cachedBytes: UInt64(stats.external_page_count) * page,
            freeBytes: UInt64(stats.free_count) * page
        )
    }

    static func memoryPressure() -> SystemMemoryUsage.Pressure {
        switch Sysctl.int("kern.memorystatus_vm_pressure_level") {
        case 1: return .normal
        case 2: return .warning
        case 4: return .critical
        default: return .unknown
        }
    }

    /// Free/total space on the volume containing `url`. The directory doesn't
    /// need to exist yet; the nearest existing ancestor is measured instead.
    static func storageVolume(for url: URL) -> StorageVolumeInfo? {
        var probe = url.standardizedFileURL
        let fileManager = FileManager.default
        while !fileManager.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }

        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey,
            .volumeLocalizedNameKey,
        ]
        guard let values = try? probe.resourceValues(forKeys: keys) else { return nil }

        // "Important usage" includes purgeable space macOS will free on demand,
        // which is the right number for a large user-initiated download.
        let available = values.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) }
            ?? values.volumeAvailableCapacity.map { UInt64(max(0, $0)) }
            ?? 0

        return StorageVolumeInfo(
            url: url,
            volumeName: values.volumeLocalizedName ?? "Disk",
            availableBytes: available,
            totalBytes: UInt64(max(0, values.volumeTotalCapacity ?? 0))
        )
    }
}
