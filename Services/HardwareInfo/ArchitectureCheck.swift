import Foundation

/// Whether this process is running natively on Apple silicon.
///
/// The app is built for arm64 only, so macOS itself refuses to launch it on an
/// Intel Mac and cannot translate it with Rosetta. This check is the
/// belt-and-braces layer the spec asks for: if a future build setting ever
/// produced an x86_64 slice, users would still get a clear message instead of
/// a crash deep inside Metal or MLX.
nonisolated enum ArchitectureSupport: String, Equatable, Sendable {
    case appleSilicon
    case rosettaTranslated
    case intel

    var isSupported: Bool { self == .appleSilicon }

    var explanation: String {
        switch self {
        case .appleSilicon:
            return "This Mac has Apple silicon."
        case .rosettaTranslated:
            return "ModelForge is running under Rosetta translation. It needs to run natively on Apple silicon (M1 or later) to use the GPU for AI models. Turn off \u{201C}Open using Rosetta\u{201D} in the app\u{2019}s Get Info window, then open it again."
        case .intel:
            return "ModelForge needs a Mac with Apple silicon (M1 or later). Intel-based Macs don\u{2019}t have the unified memory and GPU features the AI models rely on."
        }
    }
}

nonisolated enum ArchitectureCheck {
    /// Inspects the running process and hardware.
    static func current() -> ArchitectureSupport {
        #if DEBUG
        // Lets developers exercise the unsupported path on an Apple silicon Mac:
        // run with the launch argument `-simulateArchitecture intel` (or `rosettaTranslated`).
        if let simulated = UserDefaults.standard.string(forKey: "simulateArchitecture"),
           let value = ArchitectureSupport(rawValue: simulated) {
            return value
        }
        #endif

        #if arch(arm64)
        let isArm64Build = true
        #else
        let isArm64Build = false
        #endif

        return evaluate(
            isArm64Build: isArm64Build,
            processIsTranslated: Sysctl.int("sysctl.proc_translated") == 1,
            hardwareSupportsArm64: Sysctl.int("hw.optional.arm64") == 1
        )
    }

    /// Pure decision logic, separated for unit testing.
    static func evaluate(
        isArm64Build: Bool,
        processIsTranslated: Bool,
        hardwareSupportsArm64: Bool
    ) -> ArchitectureSupport {
        if processIsTranslated { return .rosettaTranslated }
        guard hardwareSupportsArm64 else { return .intel }
        // An x86_64 slice running on Apple silicon hardware is, by definition, translated.
        return isArm64Build ? .appleSilicon : .rosettaTranslated
    }
}
