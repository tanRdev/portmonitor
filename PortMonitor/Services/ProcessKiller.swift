import Darwin
import Foundation

enum KillError: Error, Equatable, Sendable {
    case stillRunning
    case processNotFound
    case permissionDenied
    /// The PID now belongs to a different process than the one from the scan
    /// (the PID was recycled after the process exited).
    case processIdentityChanged(expected: String, found: String)
    /// A local safety policy refused to signal this process.
    case policyRefused(String)
    case killFailed(String)
}

protocol ProcessKilling: Sendable {
    func kill(port: PortInfo) async throws
    func forceKill(port: PortInfo) async throws
}

/// Snapshot of a live process, used to re-verify identity before signaling.
struct ProcessIdentity: Equatable, Sendable {
    let pid: Int32
    let name: String
    let uid: uid_t
    let startMicros: UInt64
}

/// Result of probing a PID before signaling it.
enum ProcessInspection: Equatable, Sendable {
    /// No process occupies the PID.
    case notFound
    /// The process exists but may not be signaled by this user.
    case notPermitted
    /// The process exists but its identity could not be read.
    case unverifiable
    /// The process exists and its identity was read.
    case identified(ProcessIdentity)
}

protocol ProcessInspecting: Sendable {
    func inspect(_ pid: Int) -> ProcessInspection
}

struct SystemProcessInspector: ProcessInspecting {
    func inspect(_ pid: Int) -> ProcessInspection {
        guard let checkedPID = Int32(exactly: pid), checkedPID > 0 else { return .unverifiable }
        // kill(pid, 0) performs the existence/permission probe without
        // delivering a signal.
        guard Darwin.kill(checkedPID, 0) == 0 else {
            switch errno {
            case ESRCH: return .notFound
            case EPERM: return .notPermitted
            default: return .unverifiable
            }
        }

        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let size = proc_pidinfo(Int32(pid), PROC_PIDTBSDINFO, 0, &info, expectedSize)
        guard size == expectedSize else { return .unverifiable }

        // A zombie has already exited, even if its parent has not reaped the PID.
        guard info.pbi_status != UInt32(SZOMB) else { return .notFound }

        let name = withUnsafePointer(to: info.pbi_comm) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) {
                String(cString: $0)
            }
        }

        guard info.pbi_start_tvsec > 0, info.pbi_start_tvusec < 1_000_000 else { return .unverifiable }
        let start = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
        return .identified(ProcessIdentity(pid: checkedPID, name: name, uid: info.pbi_uid, startMicros: start))
    }
}

/// Result of attempting to deliver a signal, classified from errno rather
/// than from localized stderr text.
enum SignalOutcome: Equatable, Sendable {
    case delivered
    case unverifiable
    case noSuchProcess
    case notPermitted
    case failed(errno: Int32)
}

protocol SignalSending: Sendable {
    func send(_ signal: Int32, to expected: ProcessIdentity) -> SignalOutcome
}

struct DarwinSignalSender: SignalSending {
    func send(_ signal: Int32, to expected: ProcessIdentity) -> SignalOutcome {
        // kill(pid, signal) would reopen a PID-reuse race between verification
        // and delivery. Use a kernel-issued token, never a PID-only fallback.
        var task: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, expected.pid, &task) == KERN_SUCCESS else {
            return .unverifiable
        }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var token = audit_token_t()
        let words = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) {
                task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == mach_msg_type_number_t(words),
              SystemProcessInspector().inspect(Int(expected.pid)) == .identified(expected)
        else { return .unverifiable }

        // libproc returns the error number directly, not -1 with errno.
        switch proc_signal_with_audittoken(&token, signal) {
        case 0: return .delivered
        case ESRCH: return .noSuchProcess
        case EPERM: return .notPermitted
        case let code: return .failed(errno: code)
        }
    }
}

/// Local safety policy for kill targets. All checks fail closed.
enum KillTargetPolicy {
    /// Processes that must never be signaled from the app, even when they are
    /// owned by the current user (e.g. the per-user launchd or cfprefsd).
    static let protectedProcessNames: Set<String> = [
        "launchd", "kernel_task", "windowserver", "loginwindow",
        "logd", "opendirectoryd", "securityd", "cfprefsd", "distnoted",
    ]

    /// PIDs 0 (kernel_task) and 1 (launchd) are never valid targets.
    static func refusal(forPID pid: Int) -> KillError? {
        guard pid > 1, Int32(exactly: pid) != nil else {
            return .policyRefused("Refusing to signal core system process (PID \(pid)).")
        }

        return nil
    }

    /// Re-verifies the live process occupying the PID against the scan result.
    static func refusal(
        for identity: ProcessIdentity,
        expectedName: String,
        currentUID: uid_t
    ) -> KillError? {
        guard identity.uid == currentUID else {
            return .policyRefused(
                "\(identity.name) (PID \(identity.pid)) is owned by another user (UID \(identity.uid)); refusing to signal it."
            )
        }

        let expected = normalized(expectedName)
        let found = normalized(identity.name)
        guard found == expected else {
            return .processIdentityChanged(expected: expectedName, found: identity.name)
        }

        if protectedProcessNames.contains(found) {
            return .policyRefused("\(identity.name) is a critical system process; refusing to signal it.")
        }

        return nil
    }

    /// lsof and proc_pidinfo both report pbi_comm, which the kernel truncates
    /// to MAXCOMLEN (16) characters, so compare on that normalization.
    static func normalized(_ name: String) -> String {
        String(name.prefix(Int(MAXCOMLEN))).lowercased()
    }
}

struct ProcessKiller: ProcessKilling, Sendable {
    private let inspector: any ProcessInspecting
    private let signalSender: any SignalSending
    private let pollDelay: Duration
    private let currentUID: uid_t

    init(
        inspector: any ProcessInspecting = SystemProcessInspector(),
        signalSender: any SignalSending = DarwinSignalSender(),
        currentUID: uid_t = geteuid(),
        pollDelay: Duration = .milliseconds(100)
    ) {
        self.inspector = inspector
        self.signalSender = signalSender
        self.currentUID = currentUID
        self.pollDelay = pollDelay
    }

    /// Sends SIGTERM only. There is deliberately no automatic SIGKILL
    /// escalation; the user chooses Force Kill explicitly.
    func kill(port: PortInfo) async throws {
        try await performKill(port: port, signal: SIGTERM)
    }

    func forceKill(port: PortInfo) async throws {
        try await performKill(port: port, signal: SIGKILL)
    }

    private func performKill(port: PortInfo, signal: Int32) async throws {
        if let refusal = KillTargetPolicy.refusal(forPID: port.pid) {
            throw refusal
        }

        // PIDs are recycled and the scan result may be seconds old: re-verify
        // that the process occupying the PID is still the one from the scan
        // before signaling it. Fail closed when identity cannot be confirmed.
        let identity: ProcessIdentity
        switch inspector.inspect(port.pid) {
        case .notFound:
            throw KillError.processNotFound
        case .notPermitted:
            throw KillError.permissionDenied
        case .unverifiable:
            throw KillError.policyRefused(
                "Could not verify the identity of PID \(port.pid); refusing to signal it."
            )
        case let .identified(confirmed):
            identity = confirmed
        }

        if let refusal = KillTargetPolicy.refusal(
            for: identity,
            expectedName: port.processName,
            currentUID: currentUID
        ) {
            throw refusal
        }

        guard let start = port.startMicros, start == identity.startMicros, Int(identity.pid) == port.pid else {
            throw KillError.policyRefused("The original process instance could not be confirmed. Refresh and try again.")
        }
        try Task.checkCancellation()

        switch signalSender.send(signal, to: identity) {
        case .delivered:
            // A delivered signal is not evidence of exit. Never signal again here.
            for _ in 0..<10 {
                try await Task.sleep(for: pollDelay)
                switch inspector.inspect(port.pid) {
                case .notFound: return
                case let .identified(now):
                    if now.startMicros != start { return } // Original instance exited.
                    guard now == identity else {
                        throw KillError.policyRefused("Process identity changed after signaling. Refresh to verify.")
                    }
                case .notPermitted, .unverifiable:
                    throw KillError.policyRefused("Signal delivered; could not verify process exit.")
                }
            }
            throw KillError.stillRunning
        case .unverifiable:
            throw KillError.policyRefused("The system could not confirm a safe signal target. Refresh and try again.")
        case .noSuchProcess:
            throw KillError.processNotFound
        case .notPermitted:
            throw KillError.permissionDenied
        case let .failed(code):
            throw KillError.killFailed(String(cString: strerror(code)))
        }
    }
}
