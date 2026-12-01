import Foundation
import Synchronization
@testable import GlassEQLicensing

@dynamicMemberLookup
final class InMemoryCredentialStore: LicenseCredentialStore {
    struct State: Sendable {
        var identity: InstallationIdentity?
        var activation: ActivationState?
        var loadFailure: LicenseCredentialStoreError?
        var identityLoadFailure: LicenseCredentialStoreError?
        var saveFailure: LicenseCredentialStoreError?
        var nextActivationSaveFailures: [LicenseCredentialStoreError] = []
        var clearFailure: LicenseCredentialStoreError?
        var activationLoadFailure: LicenseCredentialStoreError?
        var saveActivationCount = 0
        var clearCount = 0
    }

    private let state: Mutex<State>

    init(identity: InstallationIdentity? = nil, activation: ActivationState? = nil) {
        state = Mutex(State(identity: identity, activation: activation))
    }

    subscript<T: Sendable>(dynamicMember keyPath: WritableKeyPath<State, T>) -> T {
        get { state.withLock { $0[keyPath: keyPath] } }
        set { state.withLock { $0[keyPath: keyPath] = newValue } }
    }

    func failNextActivationSave(with error: LicenseCredentialStoreError) {
        state.withLock { $0.nextActivationSaveFailures.append(error) }
    }

    func loadInstallationIdentity() throws(LicenseCredentialStoreError) -> InstallationIdentity? {
        try state.withLock { state throws(LicenseCredentialStoreError) in
            if let failure = state.loadFailure ?? state.identityLoadFailure { throw failure }
            return state.identity
        }
    }

    func saveInstallationIdentity(_ identity: InstallationIdentity) throws(LicenseCredentialStoreError) {
        try state.withLock { state throws(LicenseCredentialStoreError) in
            if let failure = state.saveFailure { throw failure }
            state.identity = identity
            state.identityLoadFailure = nil
        }
    }

    func loadActivationState() throws(LicenseCredentialStoreError) -> ActivationState? {
        try state.withLock { state throws(LicenseCredentialStoreError) in
            if let failure = state.loadFailure ?? state.activationLoadFailure { throw failure }
            return state.activation
        }
    }

    func saveActivationState(_ activation: ActivationState) throws(LicenseCredentialStoreError) {
        try state.withLock { state throws(LicenseCredentialStoreError) in
            state.saveActivationCount += 1
            if !state.nextActivationSaveFailures.isEmpty { throw state.nextActivationSaveFailures.removeFirst() }
            if let failure = state.saveFailure { throw failure }
            state.activation = activation
        }
    }

    func clearActivationState() throws(LicenseCredentialStoreError) {
        try state.withLock { state throws(LicenseCredentialStoreError) in
            state.clearCount += 1
            if let failure = state.clearFailure { throw failure }
            state.activation = nil
            state.activationLoadFailure = nil
        }
    }
}

final class ScriptedLicenseService: LicenseServicing {
    enum Call: Equatable, Sendable {
        case activate(licenseKey: String, installationID: UUID, idempotencyKey: UUID)
        case refresh(activationToken: String, installationID: UUID)
        case deactivate(activationToken: String)
    }

    typealias ActivateHandler = @Sendable (String, UUID, UUID) async throws -> ActivationResponse
    typealias RefreshHandler = @Sendable (String, UUID) async throws -> String
    typealias DeactivateHandler = @Sendable (String) async throws -> Void

    private struct State: Sendable {
        var calls: [Call] = []
        var activate: ActivateHandler = { _, _, _ in throw LicenseServiceError.transport(.other) }
        var refresh: RefreshHandler = { _, _ in throw LicenseServiceError.transport(.other) }
        var deactivate: DeactivateHandler = { _ in throw LicenseServiceError.transport(.other) }
    }

    private let state = Mutex(State())

    var calls: [Call] { state.withLock { $0.calls } }
    var refreshCallCount: Int {
        calls.filter { if case .refresh = $0 { true } else { false } }.count
    }

    func onActivate(_ handler: @escaping ActivateHandler) {
        state.withLock { $0.activate = handler }
    }

    func onRefresh(_ handler: @escaping RefreshHandler) {
        state.withLock { $0.refresh = handler }
    }

    func onDeactivate(_ handler: @escaping DeactivateHandler) {
        state.withLock { $0.deactivate = handler }
    }

    private func perform<Value>(
        _ call: Call, _ invoke: (State) async throws -> Value
    ) async throws(LicenseServiceError) -> Value {
        let snapshot = state.withLock {
            $0.calls.append(call)
            return $0
        }
        do {
            return try await invoke(snapshot)
        } catch let error as LicenseServiceError {
            throw error
        } catch {
            throw .transport(.other)
        }
    }

    func activate(licenseKey: String, installationID: UUID, idempotencyKey: UUID) async throws(LicenseServiceError)
        -> ActivationResponse
    {
        try await perform(
            .activate(licenseKey: licenseKey, installationID: installationID, idempotencyKey: idempotencyKey)
        ) {
            try await $0.activate(licenseKey, installationID, idempotencyKey)
        }
    }

    func refresh(activationToken: String, installationID: UUID) async throws(LicenseServiceError) -> String {
        try await perform(.refresh(activationToken: activationToken, installationID: installationID)) {
            try await $0.refresh(activationToken, installationID)
        }
    }

    func deactivateCurrent(activationToken: String) async throws(LicenseServiceError) {
        try await perform(.deactivate(activationToken: activationToken)) {
            try await $0.deactivate(activationToken)
        }
    }
}

/// Suspends callers until opened. Used to hold a scripted request in flight.
final class AsyncGate: Sendable {
    private struct State: Sendable {
        var isOpen = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock {
                if $0.isOpen { return true }
                $0.waiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func open() {
        let waiters = state.withLock { state in
            state.isOpen = true
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters {
            waiter.resume()
        }
    }
}

final class TestWallClock: Sendable {
    private let value: Mutex<Int64>

    init(_ time: Int64) {
        value = Mutex(time)
    }

    var time: Int64 {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }

    var read: @Sendable () -> Int64 {
        { [self] in time }
    }
}

/// A manually advanced monotonic clock whose sleepers resume when their deadline is reached.
final class TestLicensingClock: LicensingClock {
    private enum Registration {
        case waiting
        case due
        case cancelled
    }

    private struct Sleeper: Sendable {
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State: Sendable {
        var current: Duration = .zero
        var sleepers: [UUID: Sleeper] = [:]
        var cancelledBeforeRegistration: Set<UUID> = []
        var requestedDeadlines: [Duration] = []
    }

    private let state = Mutex(State())

    var requestedDeadlines: [Duration] { state.withLock { $0.requestedDeadlines } }
    var pendingDeadlines: [Duration] { state.withLock { $0.sleepers.values.map(\.deadline).sorted() } }

    func now() -> Duration {
        state.withLock { $0.current }
    }

    func sleep(until deadline: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let registration = state.withLock { state in
                    state.requestedDeadlines.append(deadline)
                    if state.cancelledBeforeRegistration.remove(id) != nil {
                        return Registration.cancelled
                    }
                    if state.current >= deadline {
                        return Registration.due
                    }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return Registration.waiting
                }
                switch registration {
                case .waiting:
                    break
                case .due:
                    continuation.resume()
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                if let sleeper = state.sleepers.removeValue(forKey: id) {
                    return sleeper
                }
                state.cancelledBeforeRegistration.insert(id)
                return nil
            }
            if let sleeper {
                sleeper.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func advance(by duration: Duration) {
        advance(to: now() + duration)
    }

    func advance(to deadline: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.current = max(state.current, deadline)
            let due = state.sleepers.filter { $0.value.deadline <= state.current }
            for key in due.keys {
                state.sleepers.removeValue(forKey: key)
            }
            return due.values.sorted(by: { $0.deadline < $1.deadline })
        }
        for sleeper in due {
            sleeper.continuation.resume()
        }
    }

    /// Waits until at least one sleeper is registered. Returns its earliest deadline.
    func waitForSleeper() async -> Duration? {
        await poll { pendingDeadlines.first }
    }

    /// Advances to the next registered deadline and returns it.
    @discardableResult
    func fireNextDeadline() async -> Duration? {
        guard let deadline = await waitForSleeper() else {
            return nil
        }
        advance(to: deadline)
        return deadline
    }
}

final class SnapshotRecorder: Sendable {
    private let storage = Mutex<[LicenseSnapshot]>([])

    var snapshots: [LicenseSnapshot] { storage.withLock { $0 } }

    var handler: @Sendable (LicenseSnapshot) -> Void {
        { [self] snapshot in storage.withLock { $0.append(snapshot) } }
    }

    func waitForSnapshot(
        where predicate: @escaping (LicenseSnapshot) -> Bool
    ) async -> LicenseSnapshot? {
        await poll { snapshots.last(where: predicate) }
    }

    func waitForSnapshot(state: LicenseState) async -> LicenseSnapshot? {
        await waitForSnapshot { $0.content.state == state }
    }
}

private func poll<Value>(_ read: () -> Value?) async -> Value? {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if let value = read() { return value }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return nil
}

func waitUntil(_ condition: @escaping @Sendable () -> Bool) async -> Bool {
    let matched = await poll { condition() ? true : nil }
    return matched ?? condition()
}

/// Everything a controller test needs, wired together with manual clocks.
struct ControllerHarness {
    let fixture: EntitlementFixture
    let store: InMemoryCredentialStore
    let service = ScriptedLicenseService()
    let clock = TestLicensingClock()
    let wall: TestWallClock
    let recorder = SnapshotRecorder()
    let controller: LicensingController

    init(
        fixture: EntitlementFixture,
        activation: ActivationState? = nil,
        identity: Bool = true,
        wallTime: Int64? = nil
    ) {
        self.fixture = fixture
        store = InMemoryCredentialStore(
            identity: identity ? InstallationIdentity(installationID: fixture.installationID) : nil,
            activation: activation
        )
        wall = TestWallClock(wallTime ?? fixture.issuedAt)
        controller = LicensingController(
            store: store,
            service: service,
            verifier: fixture.verifier,
            wallClock: wall.read,
            clock: clock,
            retryJitterMultiplier: 1
        )
    }

    func subscribe() async -> LicenseSnapshot {
        await controller.subscribe(recorder.handler)
    }

    /// Advances the wall clock and the monotonic clock together.
    func advance(seconds: Int64) {
        wall.time += seconds
        clock.advance(by: .seconds(seconds))
    }

    func serveActivation(_ plan: EntitlementPlan, token: String = "gea_new") {
        service.onActivate { [fixture] _, installationID, _ in
            try fixture.activationResponse(plan, installationID: installationID, token: token)
        }
    }

    func serveMonthlyRefresh(revision: Int64, startingAt issuedAt: Int64? = nil) {
        let fixture = fixture
        let issuedAt = issuedAt ?? wall.time
        service.onRefresh { _, installationID in
            try fixture.sign(
                payload: fixture.monthlyPayload(
                    startingAt: issuedAt,
                    revision: revision,
                    installationID: installationID
                ))
        }
    }

    func serveRefreshFailure(_ error: LicenseServiceError) {
        service.onRefresh { _, _ in throw error }
    }
}
