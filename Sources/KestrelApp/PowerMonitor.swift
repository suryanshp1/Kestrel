import Foundation
import IOKit.ps

/// Lightweight battery & macOS Low Power Mode detector that tightens idle tab hibernation
/// without background polling timers.
enum PowerMonitor {
    enum PowerState: Equatable, Sendable {
        case acPower
        case onBattery
        case systemLowPower
    }

    nonisolated static let batteryCapMinutes: Int = 5
    nonisolated static let lowPowerCapMinutes: Int = 3

    nonisolated static func effectiveHibernationMinutes(
        baseMinutes: Int,
        state: PowerState,
        userForcedLowPower: Bool
    ) -> Int {
        let clampedBase = max(1, baseMinutes)
        if userForcedLowPower || state == .systemLowPower {
            return min(clampedBase, lowPowerCapMinutes)
        }
        if state == .onBattery {
            return min(clampedBase, batteryCapMinutes)
        }
        return clampedBase
    }

    static func currentState() -> PowerState {
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return .systemLowPower
        }
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return .acPower
        }
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(snapshot, ps)?.takeUnretainedValue() as? [String: Any],
                  let state = desc[kIOPSPowerSourceStateKey as String] as? String else {
                continue
            }
            if state == (kIOPSBatteryPowerValue as String) {
                return .onBattery
            }
        }
        return .acPower
    }
}
