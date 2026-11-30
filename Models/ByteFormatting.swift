import Foundation

/// Formats byte counts for memory and disk labels.
///
/// Uses binary units (1 GB = 1024³ bytes) everywhere, matching how Apple
/// advertises unified memory ("16 GB") so a 16 GB Mac doesn't show as
/// "17.2 GB". Model estimates use the same units so comparisons line up.
nonisolated enum ByteFormatting {
    static let kib: Double = 1024
    static let mib: Double = kib * 1024
    static let gib: Double = mib * 1024
    static let tib: Double = gib * 1024

    /// "16 GB", "10.7 GB", "512 MB", "1.5 TB".
    static func string(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        if value >= tib { return format(value / tib, unit: "TB") }
        if value >= gib { return format(value / gib, unit: "GB") }
        if value >= mib { return format(value / mib, unit: "MB", maxFractionDigits: 0) }
        if value >= kib { return format(value / kib, unit: "KB", maxFractionDigits: 0) }
        return "\(bytes) bytes"
    }

    /// "~12.4 GB": for estimates.
    static func estimate(_ bytes: UInt64) -> String {
        "~" + string(bytes)
    }

    static func gigabytes(_ value: Double) -> UInt64 {
        UInt64((value * gib).rounded())
    }

    private static func format(_ value: Double, unit: String, maxFractionDigits: Int = 1) -> String {
        // Drop ".0" so whole numbers read naturally ("16 GB", not "16.0 GB").
        let rounded = (value * pow(10, Double(maxFractionDigits))).rounded() / pow(10, Double(maxFractionDigits))
        if rounded == rounded.rounded() {
            return "\(Int(rounded)) \(unit)"
        }
        return String(format: "%.\(maxFractionDigits)f %@", rounded, unit)
    }
}
