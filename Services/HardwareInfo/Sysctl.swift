import Darwin

/// Thin, typed wrapper around `sysctlbyname(3)`.
///
/// Integer sysctls are either 32- or 64-bit depending on the key, so `int(_:)`
/// asks the kernel for the value size first and decodes accordingly.
nonisolated enum Sysctl {
    /// Reads a string sysctl such as `machdep.cpu.brand_string` or `hw.model`.
    static func string(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }
        let value = String(decoding: bytes, as: UTF8.self)
        return value.isEmpty ? nil : value
    }

    /// Reads an integer sysctl such as `hw.memsize` or `sysctl.proc_translated`.
    /// Returns `nil` when the key does not exist on this machine.
    static func int(_ name: String) -> Int64? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return nil }
        switch size {
        case MemoryLayout<Int32>.size:
            var value: Int32 = 0
            guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
            return Int64(value)
        case MemoryLayout<Int64>.size:
            var value: Int64 = 0
            guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
            return value
        default:
            return nil
        }
    }
}
