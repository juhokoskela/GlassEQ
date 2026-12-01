import Foundation

public enum LicensingError: Error, Equatable, LocalizedError, Sendable {
    case operationInProgress
    case activationAlreadyExists
    /// `shutdown()` has run. Nothing may mutate the store afterwards.
    case shutDown
    case storage(LicenseCredentialStoreError)
    case service(LicenseServiceError)
    case entitlement(EntitlementVerificationError)

    public var errorDescription: String? {
        switch self {
        case .operationInProgress:
            "Another licensing operation is already in progress."
        case .activationAlreadyExists:
            "Deactivate the current license before activating another one."
        case .shutDown:
            "Licensing has shut down."
        case .storage:
            "The license could not be read from or saved to Keychain."
        case .service:
            "The licensing service could not complete the request."
        case .entitlement(.issuedInFuture):
            "Check this Mac's date and time, then try activating again."
        case .entitlement:
            "The licensing service returned an invalid entitlement."
        }
    }
}

/// The single owner of licensing state in the main app. It loads and persists the Keychain
/// records, verifies the cached entitlement, tracks trusted time, refreshes on the signed
/// schedule, and publishes immutable snapshots. It never touches audio.
public actor LicensingController {
    private static let retryBackoff: [Duration] = [
        .seconds(60), .seconds(5 * 60), .seconds(15 * 60), .seconds(60 * 60),
    ]

    private enum LoadedActivation: Equatable {
        case notLoaded
        case none
        case corrupt
        case unsupportedSchemaVersion(Int)
        case state(ActivationState)
    }

    private struct Evaluation {
        let content: LicenseSnapshotContent
        let effectiveTime: Int64

        func deadline(for protocolTime: Int64, now: Duration) -> Duration? {
            guard protocolTime > effectiveTime else { return nil }
            let delta = protocolTime.subtractingReportingOverflow(effectiveTime)
            return delta.overflow ? nil : now + .seconds(delta.partialValue)
        }
    }

    /// Bounded exponential backoff for one failure domain. Storage and network failures keep
    /// separate instances so one cannot escalate or suppress the other's schedule.
    private struct RetryState: Equatable {
        var failures = 0
        var deadline: Duration?

        mutating func recordFailure(
            now: Duration,
            jitterMultiplier: Double,
            atLeast minimum: Duration? = nil
        ) {
            failures = min(failures + 1, LicensingController.retryBackoff.count)
            let base = LicensingController.retryBackoff[failures - 1]
            let seconds = max(Int64((Double(base.components.seconds) * jitterMultiplier).rounded()), 1)
            deadline = now + max(.seconds(seconds), minimum ?? .zero)
        }

        mutating func holdAtCap(now: Duration, jitterMultiplier: Double) {
            failures = LicensingController.retryBackoff.count
            recordFailure(now: now, jitterMultiplier: jitterMultiplier)
        }

        func isDue(now: Duration) -> Bool {
            guard let deadline else { return true }
            return now >= deadline
        }
    }

    private let store: any LicenseCredentialStore
    private let service: any LicenseServicing
    private let verifier: EntitlementVerifier
    private let wallClock: @Sendable () -> Int64
    private let clock: any LicensingClock
    private let retryJitterMultiplier: Double

    private var identity: InstallationIdentity?
    private var activation = LoadedActivation.notLoaded
    private var trustedTime: TrustedTimeState
    private var storageFailure: LicenseCredentialStoreError?
    private enum PendingWrite {
        case save, clear
    }

    private var pendingWrite: PendingWrite?
    private var storageRetry = RetryState()
    private var lastRefreshFailure: LicenseRefreshFailure?
    private var refreshRetry = RetryState()
    private var verifiedEntitlement: VerifiedEntitlement?

    private var operationGeneration: UInt64 = 0
    private var exclusiveOperationInProgress = false
    private var inFlightRefresh: Task<Void, Never>?
    private var scheduler: Task<Void, Never>?
    private var schedulerGeneration: UInt64 = 0
    private var isShutdown = false
    private var handler: (@Sendable (LicenseSnapshot) -> Void)?
    private var lastPublished: LicenseSnapshot?

    public init(
        store: any LicenseCredentialStore,
        service: any LicenseServicing,
        verifier: EntitlementVerifier,
        wallClock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) },
        clock: any LicensingClock = ContinuousLicensingClock()
    ) {
        self.init(
            store: store,
            service: service,
            verifier: verifier,
            wallClock: wallClock,
            clock: clock,
            retryJitterMultiplier: Double.random(in: 0.8...1.2)
        )
    }

    init(
        store: any LicenseCredentialStore,
        service: any LicenseServicing,
        verifier: EntitlementVerifier,
        wallClock: @escaping @Sendable () -> Int64,
        clock: any LicensingClock,
        retryJitterMultiplier: Double
    ) {
        precondition((0.8...1.2).contains(retryJitterMultiplier))
        self.store = store
        self.service = service
        self.verifier = verifier
        self.wallClock = { max(wallClock(), 0) }
        self.clock = clock
        self.retryJitterMultiplier = retryJitterMultiplier
        trustedTime = TrustedTimeState(persistedTrustedTime: nil, wallClock: self.wallClock(), now: clock.now())
    }

    deinit {
        scheduler?.cancel()
    }

    // MARK: Public surface

    /// Returns the current snapshot and delivers every later change through `handler`. The
    /// handler runs on the actor; callers hop to their own isolation.
    public func subscribe(
        _ handler: @escaping @Sendable (LicenseSnapshot) -> Void
    ) -> LicenseSnapshot {
        let snapshot = currentSnapshot()
        self.handler = handler
        return snapshot
    }

    public func currentSnapshot() -> LicenseSnapshot {
        loadIfNeeded()
        return publishAndReschedule()
    }

    /// Returns the snapshot published after the activation, so a caller can apply it without a
    /// second actor round trip racing the subscription handler.
    @discardableResult
    public func activate(licenseKey: String) async throws(LicensingError) -> LicenseSnapshot {
        try await mutateActivation { () async throws(LicensingError) in
            if case .state = activation {
                throw .activationAlreadyExists
            }
            try await activateNewLicense(licenseKey: licenseKey)
        }
    }

    private func activateNewLicense(licenseKey: String) async throws(LicensingError) {
        guard !isShutdown else { throw .shutDown }
        let identity = try ensureIdentity()
        let response: ActivationResponse
        do {
            response = try await activateWithRetry(
                licenseKey: licenseKey,
                installationID: identity.installationID
            )
        } catch let error {
            throw LicensingError.service(error)
        }

        guard !isShutdown else { throw .shutDown }

        // A replacement license starts its own trusted-time floor. The server's authenticated
        // issuance time anchors it; a previous activation's floor must not expire the new one.
        let now = clock.now()
        var fresh = TrustedTimeState(persistedTrustedTime: nil, wallClock: wallClock(), now: now)
        let verified: VerifiedEntitlement
        do {
            verified = try verifier.verify(
                response.entitlement,
                installationID: identity.installationID,
                highestAcceptedRevision: nil,
                effectiveTime: fresh.effectiveTime(wallClock: wallClock(), now: now)
            )
        } catch let error {
            await retireUnusableActivation(response.activationToken)
            throw LicensingError.entitlement(error)
        }
        fresh.anchor(issuedAt: verified.claims.issuedAt, at: now)

        let state = ActivationState(
            activationToken: response.activationToken,
            entitlement: response.entitlement,
            highestAcceptedRevision: verified.claims.revision,
            highestTrustedTime: fresh.highestTrustedTime,
            wallClockAtLastVerification: wallClock()
        )
        do {
            try store.saveActivationState(state)
        } catch let error {
            await retireUnusableActivation(response.activationToken)
            throw LicensingError.storage(error)
        }
        fresh.markPersisted()
        trustedTime = fresh
        activation = .state(state)
        verifiedEntitlement = verified
        didPersist()
        resetRefreshFailures()
    }

    private func retireUnusableActivation(_ token: String) async {
        guard !isShutdown else { return }
        let requestedAt = wallClock()
        let state = ActivationState.pendingDeactivation(
            activationToken: token,
            requestedAt: requestedAt
        )
        persist(state)
        try? await completeDeactivation(state)
    }

    /// Releases this installation's server registration and its local authority. The record is
    /// tombstoned before the request, so the installation is unlicensed from here on even if the
    /// request or the Keychain deletion fails; both are retried.
    @discardableResult
    public func deactivateCurrent() async throws(LicensingError) -> LicenseSnapshot {
        try await mutateActivation { () async throws(LicensingError) in
            guard !isShutdown else { throw .shutDown }
            guard case var .state(state) = activation else { return }
            if state.deactivationRequestedAt == nil {
                state.deactivationRequestedAt = wallClock()
                do throws(LicenseCredentialStoreError) {
                    try store.saveActivationState(state)
                } catch let error {
                    throw .storage(error)
                }
                activation = .state(state)
                inFlightRefresh?.cancel()
                resetRefreshFailures()
                publishAndReschedule()
            }
            try await completeDeactivation(state)
        }
    }

    /// Performs one refresh, coalescing onto an in-flight one.
    public func refreshNow() async {
        guard !isShutdown else { return }
        loadIfNeeded()
        if let inFlightRefresh {
            await inFlightRefresh.value
            return
        }
        let task = Task { await self.performRefresh() }
        inFlightRefresh = task
        publishAndReschedule()
        await task.value
    }

    /// Persists the trusted-time floor if it advanced since the last write.
    public func checkpoint() {
        guard !isShutdown else { return }
        _ = observeTime()
        persistTrustedTime(force: true)
    }

    public func shutdown() {
        isShutdown = true
        schedulerGeneration &+= 1
        scheduler?.cancel()
        scheduler = nil
        inFlightRefresh?.cancel()
    }

    // MARK: Loading and persistence

    @discardableResult
    private func loadIfNeeded() -> LicenseCredentialStoreError? {
        guard activation == .notLoaded else {
            return nil
        }
        do {
            identity = try store.loadInstallationIdentity()
        } catch LicenseCredentialStoreError.corruptRecord {
            // A malformed identity is rewritten by the next activation. It must not take the
            // activation record with it: that record's token is what releases the server slot, so
            // the record is reported as needing removal instead of being replaced outright.
            identity = nil
        } catch let error {
            recordStorageFailure(error)
            return error
        }
        storageFailure = nil
        do {
            if let state = try store.loadActivationState() {
                activation = .state(state)
                trustedTime = TrustedTimeState(
                    persistedTrustedTime: state.highestTrustedTime,
                    wallClock: wallClock(),
                    now: clock.now()
                )
            } else {
                activation = .none
            }
        } catch LicenseCredentialStoreError.corruptRecord {
            activation = .corrupt
        } catch LicenseCredentialStoreError.unsupportedSchemaVersion(let version) {
            activation = .unsupportedSchemaVersion(version)
            storageFailure = .unsupportedSchemaVersion(version)
        } catch let error {
            recordStorageFailure(error)
            return error
        }
        storageRetry = RetryState()
        return nil
    }

    private func ensureIdentity() throws(LicensingError) -> InstallationIdentity {
        if let identity {
            return identity
        }
        let identity = InstallationIdentity(installationID: UUID())
        do {
            try store.saveInstallationIdentity(identity)
        } catch let error {
            throw LicensingError.storage(error)
        }
        self.identity = identity
        return identity
    }

    /// Applies `state` in memory and writes it. A failed write keeps the in-memory state, reports
    /// the failure, and retries on the storage schedule; it does not change processing authority.
    private func persist(_ state: ActivationState) {
        activation = .state(state)
        do {
            try store.saveActivationState(state)
            trustedTime.markPersisted()
            didPersist()
        } catch let error {
            pendingWrite = .save
            recordStorageFailure(error)
        }
    }

    /// Retires the activation in memory and removes the record. A failed deletion is retried and
    /// never brings the authority back.
    private func clearActivation() {
        retireLocalAuthority()
        _ = deleteStoredActivation()
    }

    private func retireLocalAuthority() {
        activation = .none
        verifiedEntitlement = nil
        trustedTime = TrustedTimeState(persistedTrustedTime: nil, wallClock: wallClock(), now: clock.now())
        resetRefreshFailures()
    }

    private func deleteStoredActivation() -> LicenseCredentialStoreError? {
        do {
            try store.clearActivationState()
            didPersist()
            return nil
        } catch let error {
            pendingWrite = .clear
            recordStorageFailure(error)
            return error
        }
    }

    private func didPersist() {
        storageFailure = nil
        pendingWrite = nil
        storageRetry = RetryState()
    }

    private func recordStorageFailure(_ error: LicenseCredentialStoreError) {
        storageFailure = error
        storageRetry.recordFailure(
            now: clock.now(),
            jitterMultiplier: retryJitterMultiplier
        )
    }

    private func persistTrustedTime(force: Bool) {
        guard case var .state(state) = activation,
            state.deactivationRequestedAt == nil
        else {
            return
        }
        let due = force ? trustedTime.hasUnpersistedAdvance : trustedTime.needsPersistence
        guard due || pendingWrite == .save else {
            return
        }
        state.highestTrustedTime = trustedTime.highestTrustedTime
        persist(state)
    }

    // MARK: Time

    /// Advances the floor from the wall clock and the monotonic anchor, detecting a rollback
    /// larger than the tolerance. A rollback requests a refresh; it never expires anything.
    private func observeTime() -> Int64 {
        let wall = wallClock()
        let effective = trustedTime.effectiveTime(wallClock: wall, now: clock.now())
        trustedTime.advance(to: effective)
        if !isShutdown, case var .state(state) = activation,
            state.deactivationRequestedAt == nil,
            state.clockAnomalyDetectedAt == nil,
            trustedTime.detectsRollback(wallClock: wall, since: state.wallClockAtLastVerification)
        {
            state.clockAnomalyDetectedAt = trustedTime.highestTrustedTime
            state.highestTrustedTime = trustedTime.highestTrustedTime
            refreshRetry = RetryState()
            persist(state)
        }
        return effective
    }

    // MARK: Evaluation

    private func evaluate() -> Evaluation {
        let effectiveTime = observeTime()
        return Evaluation(content: snapshotContent(at: effectiveTime), effectiveTime: effectiveTime)
    }

    private func snapshotContent(at effectiveTime: Int64) -> LicenseSnapshotContent {
        func simple(_ state: LicenseState, _ availability: ActivationAvailability) -> LicenseSnapshotContent {
            LicenseSnapshotContent(state: state, storageFailure: storageFailure, activation: availability)
        }
        let state: ActivationState
        switch activation {
        case .notLoaded:
            return simple(.storageUnavailable, .storageUnavailable)
        case .none:
            return simple(.unlicensed, .available)
        case .corrupt:
            return simple(.invalidEntitlement, .available)
        case .unsupportedSchemaVersion:
            return simple(.invalidEntitlement, .needsAppUpdate)
        case let .state(state) where state.deactivationRequestedAt != nil:
            return simple(.unlicensed, .releasingPreviousActivation)
        case let .state(active):
            state = active
        }

        guard let identity else { return simple(.invalidEntitlement, .needsRemoval) }
        let verified: VerifiedEntitlement
        if let cached = verifiedEntitlement,
            cached.compactJWS == state.entitlement,
            cached.claims.revision == state.highestAcceptedRevision
        {
            verified = cached
        } else {
            do {
                let fresh = try verifier.verify(
                    state.entitlement,
                    installationID: identity.installationID,
                    highestAcceptedRevision: state.highestAcceptedRevision,
                    effectiveTime: effectiveTime
                )
                verifiedEntitlement = fresh
                verified = fresh
            } catch let error {
                return simple(.invalidEntitlement, Self.availability(after: error))
            }
        }
        let claims = verified.claims
        let refreshFailure =
            state.serviceRevokedAt != nil
            ? LicenseRefreshFailure.rejected(.activationRevoked)
            : lastRefreshFailure

        let licenseState: LicenseState
        switch claims.terms {
        case .perpetualV1:
            licenseState = .perpetual
        case let .monthly(terms):
            if state.serverDeniedAt != nil || effectiveTime >= terms.expiresAt {
                licenseState = .monthlyExpired
            } else if effectiveTime >= terms.recoveryUntil {
                licenseState = .monthlyGrace
            } else if state.clockAnomalyDetectedAt != nil
                || (refreshFailure != nil && effectiveTime >= terms.refreshAfter)
            {
                licenseState = .verificationNeeded
            } else {
                licenseState = effectiveTime < terms.billingPeriodEnd ? .monthlyActive : .monthlyRecovery
            }
        }

        return LicenseSnapshotContent(
            state: licenseState,
            terms: claims.monthlyTerms,
            lastRefreshFailure: refreshFailure,
            storageFailure: storageFailure,
            activation: state.serviceRevokedAt == nil ? .activated : .revoked
        )
    }

    /// Unknown keys, headers, and claims are what a newer server emits for a newer app, so the
    /// record is kept. Everything else means the record cannot be used on this Mac.
    private static func availability(after error: EntitlementVerificationError) -> ActivationAvailability {
        switch error {
        case .unknownKeyID, .unsupportedHeader, .unsupportedClaims:
            .needsAppUpdate
        case .tokenTooLarge, .malformedCompactSerialization, .invalidBase64URL, .malformedHeader,
            .invalidHeader, .invalidSignature, .malformedClaims, .invalidClaims,
            .installationMismatch, .staleRevision, .issuedInFuture, .invalidTimeline:
            .needsRemoval
        }
    }

    // MARK: Publishing

    @discardableResult
    private func publish(_ content: LicenseSnapshotContent) -> LicenseSnapshot {
        if let lastPublished, lastPublished.content == content {
            return lastPublished
        }
        let snapshot = LicenseSnapshot(
            sequence: (lastPublished?.sequence ?? 0) + 1,
            content: content
        )
        lastPublished = snapshot
        handler?(snapshot)
        return snapshot
    }

    @discardableResult
    private func publishAndReschedule() -> LicenseSnapshot {
        let evaluation = evaluate()
        let snapshot = publish(evaluation.content)
        reschedule(evaluation)
        return snapshot
    }

    // MARK: Activation and refresh requests

    /// One idempotency key per logical activation. A timed-out request is retried once with the
    /// same key so a server that completed the first attempt replays its response.
    private func activateWithRetry(
        licenseKey: String,
        installationID: UUID
    ) async throws(LicenseServiceError) -> ActivationResponse {
        let idempotencyKey = UUID()
        func activate() async throws(LicenseServiceError) -> ActivationResponse {
            guard !isShutdown else { throw .cancelled }
            return try await service.activate(
                licenseKey: licenseKey,
                installationID: installationID,
                idempotencyKey: idempotencyKey
            )
        }
        do {
            return try await activate()
        } catch LicenseServiceError.transport(.timedOut) {
            return try await activate()
        }
    }

    /// Sends the idempotent deactivation for a tombstoned record and clears it once the server
    /// has no registration left for the token.
    private func completeDeactivation(_ state: ActivationState) async throws(LicensingError) {
        guard !isShutdown else { throw .shutDown }
        let generation = operationGeneration
        let token = state.activationToken
        do {
            try await service.deactivateCurrent(activationToken: token)
        } catch let error {
            guard !isShutdown else { throw .shutDown }
            switch error {
            case .service(.invalidCredentials, _), .service(.activationRevoked, _):
                break
            case .cancelled:
                throw LicensingError.service(error)
            default:
                if generation == operationGeneration {
                    let retryAfterSeconds: Int? =
                        switch error {
                        case let .service(_, retryAfterSeconds): retryAfterSeconds
                        default: nil
                        }
                    refreshRetry.recordFailure(
                        now: clock.now(),
                        jitterMultiplier: retryJitterMultiplier,
                        atLeast: retryAfterSeconds.map { .seconds($0) }
                    )
                    publishAndReschedule()
                }
                throw LicensingError.service(error)
            }
        }
        guard !isShutdown else { throw .shutDown }
        guard generation == operationGeneration,
            case let .state(current) = activation,
            current.activationToken == token
        else {
            return
        }
        clearActivation()
        if let storageFailure {
            throw LicensingError.storage(storageFailure)
        }
    }

    private func performRefresh() async {
        // Cleared here rather than in `refreshNow` so the marker drops in the same actor turn
        // that publishes the result; a caller can never join a refresh that already finished.
        defer {
            inFlightRefresh = nil
            if !isShutdown {
                publishAndReschedule()
            }
        }
        // Perpetual entitlements never refresh; there is no schedule to keep and nothing a
        // refresh could grant that the signed entitlement does not already carry.
        guard !isShutdown, case let .state(state) = activation,
            state.deactivationRequestedAt == nil,
            state.serviceRevokedAt == nil,
            evaluate().content.terms != nil,
            let identity
        else {
            return
        }
        let generation = operationGeneration
        let token = state.activationToken
        let result: Result<String, LicenseServiceError>
        do {
            result = .success(
                try await service.refresh(
                    activationToken: token,
                    installationID: identity.installationID
                ))
        } catch let error {
            result = .failure(error)
        }
        // Anything that changed the activation while the request was in flight wins. The schedule
        // is still rebuilt so a failed exclusive operation cannot leave the controller idle.
        guard !isShutdown, generation == operationGeneration else {
            return
        }
        let now = clock.now()
        let effectiveTime = observeTime()
        guard case var .state(current) = activation,
            current.activationToken == token,
            current.deactivationRequestedAt == nil
        else {
            return
        }

        switch result {
        case let .success(jws):
            do {
                let verified = try verifier.verify(
                    jws,
                    installationID: identity.installationID,
                    highestAcceptedRevision: current.highestAcceptedRevision,
                    effectiveTime: effectiveTime
                )
                let verifiedWallClock = wallClock()
                trustedTime.rebase(
                    issuedAt: verified.claims.issuedAt,
                    wallClock: verifiedWallClock,
                    at: now
                )
                current.entitlement = jws
                current.highestAcceptedRevision = verified.claims.revision
                current.highestTrustedTime = trustedTime.highestTrustedTime
                current.wallClockAtLastVerification = verifiedWallClock
                current.clockAnomalyDetectedAt = nil
                current.serverDeniedAt = nil
                verifiedEntitlement = verified
                resetRefreshFailures()
                if let terms = verified.claims.monthlyTerms, terms.refreshAfter <= trustedTime.highestTrustedTime {
                    // The server handed back a schedule that is already due. Retry at the cap
                    // rather than immediately.
                    refreshRetry.holdAtCap(
                        now: now,
                        jitterMultiplier: retryJitterMultiplier
                    )
                }
                persist(current)
            } catch {
                recordRefreshFailure(.invalidEntitlementReceived(error), retryAfterSeconds: nil)
            }
        case .failure(.cancelled):
            return
        case .failure(.service(.licenseNotEligible, _)):
            current.serverDeniedAt = effectiveTime
            current.highestTrustedTime = trustedTime.highestTrustedTime
            lastRefreshFailure = nil
            refreshRetry.holdAtCap(
                now: now,
                jitterMultiplier: retryJitterMultiplier
            )
            persist(current)
        case .failure(.service(.activationRevoked, _)),
            .failure(.service(.invalidCredentials, _)):
            // Service access is gone, but the signed entitlement keeps its offline authority
            // until `exp`. No further refresh is possible with this token.
            current.serviceRevokedAt = effectiveTime
            current.highestTrustedTime = trustedTime.highestTrustedTime
            current.clockAnomalyDetectedAt = nil
            resetRefreshFailures()
            persist(current)
        case .failure(.service(.rateLimited, let retryAfterSeconds)):
            recordRefreshFailure(.rateLimited, retryAfterSeconds: retryAfterSeconds)
        case .failure(.service(.temporarilyUnavailable, let retryAfterSeconds)):
            recordRefreshFailure(.serviceUnavailable, retryAfterSeconds: retryAfterSeconds)
        case .failure(.service(let code, let retryAfterSeconds)):
            recordRefreshFailure(.rejected(code), retryAfterSeconds: retryAfterSeconds)
        case .failure(.transport(.offline)):
            recordRefreshFailure(.offline, retryAfterSeconds: nil)
        case .failure(.transport(.timedOut)):
            recordRefreshFailure(.timedOut, retryAfterSeconds: nil)
        case .failure(.transport(.other)), .failure(.malformedResponse),
            .failure(.unexpectedStatus), .failure(.redirected), .failure(.invalidLicenseKey):
            recordRefreshFailure(.serviceUnavailable, retryAfterSeconds: nil)
        }
    }

    private func recordRefreshFailure(_ failure: LicenseRefreshFailure, retryAfterSeconds: Int?) {
        lastRefreshFailure = failure
        refreshRetry.recordFailure(
            now: clock.now(),
            jitterMultiplier: retryJitterMultiplier,
            atLeast: retryAfterSeconds.map { .seconds($0) }
        )
    }

    private func resetRefreshFailures() {
        lastRefreshFailure = nil
        refreshRetry = RetryState()
    }

    /// Rebuild the schedule even when an exclusive operation fails. A future record is left
    /// intact, while an explicit mutation may discard a malformed record.
    private func mutateActivation(
        _ operation: () async throws(LicensingError) -> Void
    ) async throws(LicensingError) -> LicenseSnapshot {
        guard !isShutdown else { throw .shutDown }
        guard !exclusiveOperationInProgress else { throw .operationInProgress }
        exclusiveOperationInProgress = true
        operationGeneration &+= 1
        do throws(LicensingError) {
            if let error = loadIfNeeded() { throw .storage(error) }
            if case let .unsupportedSchemaVersion(version) = activation {
                throw .storage(.unsupportedSchemaVersion(version))
            }
            if activation == .corrupt {
                if let error = deleteStoredActivation() { throw .storage(error) }
                retireLocalAuthority()
            }
            try await operation()
        } catch {
            exclusiveOperationInProgress = false
            guard !isShutdown else { throw .shutDown }
            publishAndReschedule()
            throw error
        }
        exclusiveOperationInProgress = false
        guard !isShutdown else { throw .shutDown }
        return publishAndReschedule()
    }

    // MARK: Scheduling

    private func refreshDeadline(_ evaluation: Evaluation, now: Duration) -> Duration? {
        guard case let .state(state) = activation,
            state.deactivationRequestedAt == nil, state.serviceRevokedAt == nil,
            let terms = evaluation.content.terms
        else { return nil }
        if let retry = refreshRetry.deadline, retry > now { return retry }
        if !exclusiveOperationInProgress, inFlightRefresh == nil,
            state.clockAnomalyDetectedAt != nil || evaluation.effectiveTime >= terms.refreshAfter
        {
            return now
        }
        return evaluation.deadline(for: terms.refreshAfter, now: now)
    }

    /// The earliest deadline that still needs work. Boundaries already in the past are never
    /// candidates, so an expired boundary or a rejected refresh cannot loop; work that is already
    /// overdue (a refresh, a checkpoint, a pending deactivation) is scheduled immediately.
    private func nextDeadline(_ evaluation: Evaluation) -> Duration? {
        let now = clock.now()
        let storage = activation == .notLoaded || pendingWrite != nil ? storageRetry.deadline ?? now : nil
        guard case let .state(state) = activation else { return storage }
        if state.deactivationRequestedAt != nil {
            let release = exclusiveOperationInProgress ? nil : (refreshRetry.deadline ?? now)
            return [storage, release].compactMap { $0 }.min()
        }
        guard let terms = evaluation.content.terms else { return storage }
        let refresh = refreshDeadline(evaluation, now: now)
        if refresh == now || (trustedTime.needsPersistence && pendingWrite != .save) { return now }

        var boundaries = [terms.billingPeriodEnd, terms.recoveryUntil, terms.expiresAt]
        let checkpoint = trustedTime.lastPersistedTrustedTime.addingReportingOverflow(
            TrustedTimeState.persistenceIntervalSeconds
        )
        if !checkpoint.overflow { boundaries.append(checkpoint.partialValue) }
        let nextBoundary = boundaries.compactMap { evaluation.deadline(for: $0, now: now) }.min()
        return [storage, refresh, nextBoundary].compactMap { $0 }.min()
    }

    private func reschedule(_ evaluation: Evaluation) {
        schedulerGeneration &+= 1
        scheduler?.cancel()
        scheduler = nil
        guard !isShutdown, let deadline = nextDeadline(evaluation) else {
            return
        }
        let clock = clock
        let generation = schedulerGeneration
        scheduler = Task { [weak self] in
            do {
                try await clock.sleep(until: deadline)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else {
                return
            }
            await self.schedulerDidFire(generation: generation)
        }
    }

    private func schedulerDidFire(generation: UInt64) async {
        guard generation == schedulerGeneration else {
            return
        }
        scheduler = nil
        loadIfNeeded()
        if pendingWrite == .clear, storageRetry.isDue(now: clock.now()) {
            clearActivation()
        }
        if pendingWrite == .save,
            storageRetry.isDue(now: clock.now()),
            case let .state(state) = activation,
            state.deactivationRequestedAt != nil
        {
            persist(state)
        }
        if case let .state(state) = activation, state.deactivationRequestedAt != nil {
            if refreshRetry.isDue(now: clock.now()), !exclusiveOperationInProgress {
                try? await completeDeactivation(state)
            }
            if !isShutdown {
                publishAndReschedule()
            }
            return
        }
        let evaluation = evaluate()
        publish(evaluation.content)
        if storageRetry.isDue(now: clock.now()) {
            persistTrustedTime(force: false)
        }
        let now = clock.now()
        if refreshDeadline(evaluation, now: now) == now {
            let refresh = Task { await self.performRefresh() }
            inFlightRefresh = refresh
            reschedule(evaluation)
            await refresh.value
        } else {
            reschedule(evaluation)
        }
    }
}
