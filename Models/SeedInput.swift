import Foundation

/// The seed field shared by the image, video and music workspaces. A locked seed must be a
/// whole number from 0 to 4,294,967,295; anything else is an error the user sees, never a
/// silent switch to a random seed.
nonisolated enum SeedInput {
    enum Parsed: Equatable {
        case random
        case locked(UInt32)
        case invalid(String)
    }

    static func parse(_ text: String, random: Bool) -> Parsed {
        if random { return .random }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .invalid("Enter a seed, or turn on Random seed.") }
        if let seed = UInt32(trimmed) { return .locked(seed) }
        return .invalid("The seed must be a whole number from 0 to 4,294,967,295.")
    }

    /// The error to show under the field, or nil when the input is usable.
    static func error(_ text: String, random: Bool) -> String? {
        if case .invalid(let message) = parse(text, random: random) { return message }
        return nil
    }

    /// The seed to send with a job (nil means random). Only call after `error` returned nil.
    static func value(_ text: String, random: Bool) -> UInt32? {
        if case .locked(let seed) = parse(text, random: random) { return seed }
        return nil
    }
}
