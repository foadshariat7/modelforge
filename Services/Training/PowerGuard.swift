import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import Observation

/// Keeps the Mac awake while training and watches power and heat.
///
/// - Sleep: an IOPMAssertion (`PreventUserIdleSystemSleep`) held only while a
///   run is active; the display may still sleep. Released on pause, finish or quit.
/// - Power: whether this Mac has a battery and is running on it (laptops
///   throttle and drain quickly under hours of full GPU load).
/// - Heat: `ProcessInfo.thermalState`; "serious" or "critical" means macOS is
///   slowing the chip to cool it.
@MainActor
@Observable
final class PowerGuard {
    private(set) var isPreventingSleep = false
    private(set) var hasBattery = PowerGuard.readHasBattery()
    private(set) var onBattery = PowerGuard.readOnBattery()
    private(set) var thermalState = ProcessInfo.processInfo.thermalState

    @ObservationIgnored private var assertion: IOPMAssertionID = 0
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?
    @ObservationIgnored private var poller: Task<Void, Never>?

    init() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.thermalState = ProcessInfo.processInfo.thermalState }
        }
    }

    var isHot: Bool { thermalState == .serious || thermalState == .critical }

    var thermalTitle: String {
        switch thermalState {
        case .nominal: return "Normal"
        case .fair: return "Warm"
        case .serious: return "Hot: macOS is slowing the chip"
        case .critical: return "Very hot: macOS is slowing the chip a lot"
        @unknown default: return "Unknown"
        }
    }

    /// Holds the no-idle-sleep assertion and polls power while training runs.
    func begin(reason: String) {
        guard !isPreventingSleep else { return }
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &assertion)
        isPreventingSleep = result == kIOReturnSuccess
        poller = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshPower()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func end() {
        poller?.cancel()
        poller = nil
        if isPreventingSleep {
            IOPMAssertionRelease(assertion)
            isPreventingSleep = false
        }
    }

    func refreshPower() {
        hasBattery = Self.readHasBattery()
        onBattery = Self.readOnBattery()
        thermalState = ProcessInfo.processInfo.thermalState
    }

    nonisolated static func readOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPMBatteryPowerKey
    }

    nonisolated static func readHasBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        return list.contains { source in
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else { return false }
            return description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }
}
