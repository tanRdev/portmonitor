import Darwin
import Foundation
import Testing
@testable import PortMonitor

struct ProcessKillerPolicyTests {
    private let port = PortInfo(port: 3000, processName: "node", pid: 4242, protocolType: "TCP", startMicros: 123)

    private func makeKiller(
        identity: ProcessIdentity,
        outcome: SignalOutcome = .delivered,
        currentUID: uid_t = 501
    ) -> (ProcessKiller, RecordingInspector, RecordingSignalSender) {
        makeKiller(inspection: .identified(identity), outcome: outcome, currentUID: currentUID)
    }

    private func makeKiller(
        inspection: ProcessInspection,
        outcome: SignalOutcome = .delivered,
        currentUID: uid_t = 501
    ) -> (ProcessKiller, RecordingInspector, RecordingSignalSender) {
        let inspector = RecordingInspector(inspection: inspection)
        let sender = RecordingSignalSender(outcome: outcome)
        let killer = ProcessKiller(inspector: inspector, signalSender: sender, currentUID: currentUID, pollDelay: .zero)
        return (killer, inspector, sender)
    }

    // MARK: - PID guard

    @Test(arguments: [0, 1, -5])
    func refusesCoreSystemPIDsWithoutInspectingOrSignaling(pid: Int) async {
        let (killer, inspector, sender) = makeKiller(inspection: .notFound)
        let target = PortInfo(port: 80, processName: "launchd", pid: pid, protocolType: "TCP", startMicros: 123)

        await #expect(throws: KillError.policyRefused("Refusing to signal core system process (PID \(pid)).")) {
            try await killer.kill(port: target)
        }

        #expect(inspector.callCount == 0)
        #expect(sender.sent.isEmpty)
    }

    // MARK: - Existence

    @Test
    func reportsMissingProcessWithoutSignaling() async {
        let (killer, _, sender) = makeKiller(inspection: .notFound)

        await #expect(throws: KillError.processNotFound) {
            try await killer.kill(port: port)
        }

        #expect(sender.sent.isEmpty)
    }

    @Test
    func reportsUnsignalableProcessAsPermissionDenied() async {
        let (killer, _, sender) = makeKiller(inspection: .notPermitted)

        await #expect(throws: KillError.permissionDenied) {
            try await killer.kill(port: port)
        }

        #expect(sender.sent.isEmpty)
    }

    @Test
    func failsClosedWhenIdentityCannotBeVerified() async {
        let (killer, _, sender) = makeKiller(inspection: .unverifiable)

        await #expect(throws: KillError.policyRefused(
            "Could not verify the identity of PID 4242; refusing to signal it."
        )) {
            try await killer.kill(port: port)
        }

        #expect(sender.sent.isEmpty)
    }

    // MARK: - Ownership policy

    @Test
    func refusesProcessOwnedByAnotherUser() async {
        let identity = ProcessIdentity(pid: 4242, name: "node", uid: 0, startMicros: 123)
        let (killer, _, sender) = makeKiller(identity: identity, currentUID: 501)

        await #expect(throws: KillError.policyRefused(
            "node (PID 4242) is owned by another user (UID 0); refusing to signal it."
        )) {
            try await killer.kill(port: port)
        }

        #expect(sender.sent.isEmpty)
    }

    @Test
    func refusesProtectedSystemProcessEvenWhenOwnedByCurrentUser() async {
        let identity = ProcessIdentity(pid: 4242, name: "cfprefsd", uid: 501, startMicros: 123)
        let (killer, _, sender) = makeKiller(identity: identity)
        let target = PortInfo(port: 3000, processName: "cfprefsd", pid: 4242, protocolType: "TCP", startMicros: 123)

        await #expect(throws: KillError.policyRefused(
            "cfprefsd is a critical system process; refusing to signal it."
        )) {
            try await killer.kill(port: target)
        }

        #expect(sender.sent.isEmpty)
    }

    // MARK: - PID reuse guard

    @Test
    func refusesWhenPIDWasRecycledByDifferentProcess() async {
        let identity = ProcessIdentity(pid: 4242, name: "Code", uid: 501, startMicros: 123)
        let (killer, _, sender) = makeKiller(identity: identity)

        await #expect(throws: KillError.processIdentityChanged(expected: "node", found: "Code")) {
            try await killer.kill(port: port)
        }

        #expect(sender.sent.isEmpty)
    }

    @Test
    func matchesNamesTruncatedToKernelCommLength() async throws {
        // pbi_comm is truncated to 16 chars; lsof may report the full name.
        let identity = ProcessIdentity(pid: 4242, name: "VeryLongProcessN", uid: 501, startMicros: 123)
        let (killer, _, sender) = makeKiller(identity: identity)
        let target = PortInfo(port: 3000, processName: "VeryLongProcessName", pid: 4242, protocolType: "TCP", startMicros: 123)

        try await killer.kill(port: target)

        #expect(sender.sent == [SentSignal(signal: SIGTERM, pid: 4242)])
    }

    // MARK: - Signal delivery

    @Test
    func sendsSIGTERMToVerifiedProcess() async throws {
        let identity = ProcessIdentity(pid: 4242, name: "node", uid: 501, startMicros: 123)
        let (killer, inspector, sender) = makeKiller(identity: identity)

        try await killer.kill(port: port)

        #expect(inspector.callCount == 2)
        #expect(sender.sent == [SentSignal(signal: SIGTERM, pid: 4242)])
    }

    @Test
    func doesNotAutoEscalateToSIGKILLAfterGenericSIGTERMFailure() async {
        let identity = ProcessIdentity(pid: 4242, name: "node", uid: 501, startMicros: 123)
        let (killer, _, sender) = makeKiller(identity: identity, outcome: .failed(errno: EIO))

        await #expect(throws: KillError.killFailed("Input/output error")) {
            try await killer.kill(port: port)
        }

        // Exactly one signal was sent; escalation is the user's explicit choice.
        #expect(sender.sent == [SentSignal(signal: SIGTERM, pid: 4242)])
    }

    @Test
    func mapsEPERMToPermissionDenied() async {
        let identity = ProcessIdentity(pid: 4242, name: "node", uid: 501, startMicros: 123)
        let (killer, _, _) = makeKiller(identity: identity, outcome: .notPermitted)

        await #expect(throws: KillError.permissionDenied) {
            try await killer.kill(port: port)
        }
    }

    @Test
    func mapsESRCHToProcessNotFound() async {
        let identity = ProcessIdentity(pid: 4242, name: "node", uid: 501, startMicros: 123)
        let (killer, _, _) = makeKiller(identity: identity, outcome: .noSuchProcess)

        await #expect(throws: KillError.processNotFound) {
            try await killer.kill(port: port)
        }
    }

    @Test
    func forceKillSendsSIGKILLAfterVerification() async throws {
        let identity = ProcessIdentity(pid: 4242, name: "node", uid: 501, startMicros: 123)
        let (killer, _, sender) = makeKiller(identity: identity)

        try await killer.forceKill(port: port)

        #expect(sender.sent == [SentSignal(signal: SIGKILL, pid: 4242)])
    }

    @Test
    func forceKillStillAppliesPolicyGuards() async {
        let identity = ProcessIdentity(pid: 4242, name: "node", uid: 0, startMicros: 123)
        let (killer, _, sender) = makeKiller(identity: identity, currentUID: 501)

        await #expect(throws: KillError.policyRefused(
            "node (PID 4242) is owned by another user (UID 0); refusing to signal it."
        )) {
            try await killer.forceKill(port: port)
        }

        #expect(sender.sent.isEmpty)
    }

    @Test
    func refusesSameNameSameOwnerReplacementOnForce() async {
        let replacement = ProcessIdentity(pid: 4242, name: "node", uid: 501, startMicros: 124)
        let (killer, _, sender) = makeKiller(identity: replacement)
        await #expect(throws: KillError.self) { try await killer.forceKill(port: port) }
        #expect(sender.sent.isEmpty)
    }

    @Test
    func refusesMixedCaseProtectedProcess() async {
        let identity = ProcessIdentity(pid: 4242, name: "WindowServer", uid: 501, startMicros: 123)
        let (killer, _, sender) = makeKiller(identity: identity)
        let target = PortInfo(port: 3000, processName: "WINDOWSERVER", pid: 4242, protocolType: "TCP", startMicros: 123)
        await #expect(throws: KillError.self) { try await killer.kill(port: target) }
        #expect(sender.sent.isEmpty)
    }

    @Test
    func deliveredSignalToSurvivorNeverTriggersAutomaticForce() async {
        let identity = ProcessIdentity(pid: 4242, name: "node", uid: 501, startMicros: 123)
        let probe = RecordingInspector(inspection: .identified(identity), subsequent: .identified(identity))
        let sender = RecordingSignalSender(outcome: .delivered)
        let killer = ProcessKiller(inspector: probe, signalSender: sender, currentUID: 501, pollDelay: .zero)
        await #expect(throws: KillError.stillRunning) { try await killer.kill(port: port) }
        #expect(sender.sent == [SentSignal(signal: SIGTERM, pid: 4242)])
    }

    @Test
    func refusesDisplayOnlyRows() async {
        let identity = ProcessIdentity(pid: 4242, name: "node", uid: 501, startMicros: 123)
        let (killer, _, sender) = makeKiller(identity: identity)
        var displayOnly = port
        displayOnly.startMicros = nil
        let target = displayOnly
        await #expect(throws: KillError.self) { try await killer.kill(port: target) }
        #expect(sender.sent.isEmpty)
    }

    // Real Darwin adapter: only signal a newly spawned, bounded-lifetime fixture.
    @Test
    func exitsOnlyOwnedSleepFixtureUsingInstanceBoundSignal() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["4"]
        try child.run()
        defer { child.waitUntilExit() }
        let identity = try #require(SystemProcessInspector().inspect(Int(child.processIdentifier)).identified)
        let row = PortInfo(port: 0, processName: identity.name, pid: Int(identity.pid),
                           protocolType: "TEST", startMicros: identity.startMicros)
        try await ProcessKiller().kill(port: row)
        child.waitUntilExit()
        #expect(child.terminationReason == .uncaughtSignal)
        #expect(child.terminationStatus == SIGTERM)
    }

    // MARK: - Live SystemProcessInspector

    @Test
    func systemInspectorReadsIdentityOfCurrentProcess() throws {
        let inspection = SystemProcessInspector().inspect(Int(ProcessInfo.processInfo.processIdentifier))

        let identity = try #require(inspection.identified)
        #expect(identity.pid == ProcessInfo.processInfo.processIdentifier)
        #expect(identity.uid == geteuid())
        #expect(identity.name.isEmpty == false)
    }

    @Test
    func systemInspectorReportsLaunchdAsNotPermittedForNonRootCallers() throws {
        try #require(geteuid() != 0)

        #expect(SystemProcessInspector().inspect(1) == .notPermitted)
    }

    @Test
    func systemInspectorReportsExhaustedPIDSpaceAsNotFound() {
        #expect(SystemProcessInspector().inspect(99_999_999) == .notFound)
    }
}

private extension ProcessInspection {
    var identified: ProcessIdentity? {
        guard case let .identified(identity) = self else { return nil }
        return identity
    }
}

struct SentSignal: Equatable, Sendable {
    let signal: Int32
    let pid: Int32
}

final class RecordingInspector: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private let inspection: ProcessInspection
    private(set) var callCount = 0

    private let subsequent: ProcessInspection

    init(inspection: ProcessInspection, subsequent: ProcessInspection = .notFound) {
        self.subsequent = subsequent
        self.inspection = inspection
    }

    func inspect(_ pid: Int) -> ProcessInspection {
        lock.lock()
        callCount += 1
        defer { lock.unlock() }
        return callCount == 1 ? inspection : subsequent
    }
}

final class RecordingSignalSender: SignalSending, @unchecked Sendable {
    private let lock = NSLock()
    private let outcome: SignalOutcome
    private var recorded: [SentSignal] = []

    var sent: [SentSignal] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    init(outcome: SignalOutcome) {
        self.outcome = outcome
    }

    func send(_ signal: Int32, to expected: ProcessIdentity) -> SignalOutcome {
        lock.lock()
        recorded.append(SentSignal(signal: signal, pid: expected.pid))
        lock.unlock()
        return outcome
    }
}
