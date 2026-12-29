import Foundation

struct PortInfo: Identifiable, Equatable, Comparable, Hashable, Sendable {
    let port: Int
    let processName: String
    let pid: Int
    let protocolType: String

    // Nil for display-only rows whose process could not be identified.
    var startMicros: UInt64? = nil

    var id: String {
        let base = "\(pid):\(port)"
        // Reset any armed confirmation if a replacement inherits the same port and PID.
        return startMicros.map { "\(base):\($0)" } ?? base
    }

    static func < (lhs: PortInfo, rhs: PortInfo) -> Bool {
        lhs.port < rhs.port
    }
}
