import Foundation
import SystemConfiguration

/// Names of this Mac, read from the system configuration. `Host.current()` and `ProcessInfo.hostName` can wait for a
/// DNS lookup for seconds, which froze the window whenever a view or a notification asked for the host name.
enum LocalHost {
    /// The name shown in Sharing settings, e.g. "Dominik's MacBook Pro".
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? bonjourName
    }

    /// The Bonjour name other devices on the network reach this Mac by, e.g. "Dominiks-MacBook-Pro.local".
    static var bonjourName: String {
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty else { return "localhost" }
        return "\(name).local"
    }
}
