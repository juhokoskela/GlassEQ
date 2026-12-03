import AppKit
import CoreAudio
import GlassEQAudio
import GlassEQCore
import GlassEQLicensing
import GlassEQSettingsIPC
import GlassEQSettingsUI
import SwiftUI
import Synchronization

private enum GlassEQWindowID {
    static let inProcessSettings = "in-process-settings"
    static let about = "about"
    static let onboarding = "onboarding"
}

@main
struct GlassEQApp: App {
    // SwiftUI creates and retains the delegate through this property wrapper.
    // swiftlint:disable:next unused_declaration
    @NSApplicationDelegateAdaptor(GlassEQAppDelegate.self) private var appDelegate
    // A first launch waits for the onboarding permission step before touching Core Audio, so the
    // system audio capture prompt appears after GlassEQ has explained it.
    @State private var model = GlassEQAppModel(
        bypassDefaults: .standard,
        autoStart: OnboardingState.isComplete,
        licensing: LicensingBootstrap.makeSource()
    )

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: model)
                .frame(width: 340)
        } label: {
            Image(
                systemName: model.needsMenuRecovery
                    ? "exclamationmark.triangle"
                    : (model.isRunning ? "slider.horizontal.3" : "slider.horizontal.2.gobackward")
            )
            .accessibilityLabel(Text(model.menuBarAccessibilityLabel))
            .accessibilityValue(Text(model.statusMessage))
            .accessibilityHint(Text(localized("Opens GlassEQ controls")))
            // The menu bar label is the only view that exists for the whole process lifetime,
            // so it hosts the side-effect views that turn model requests into window openings.
            .background {
                WindowPresenter(
                    generation: model.inProcessSettingsPresentationGeneration,
                    windowID: GlassEQWindowID.inProcessSettings
                )
                WindowPresenter(generation: model.aboutPresentationGeneration, windowID: GlassEQWindowID.about)
                WindowPresenter(
                    generation: model.onboardingPresentationGeneration,
                    windowID: GlassEQWindowID.onboarding
                )
            }
        }
        .menuBarExtraStyle(.window)

        Window(localized("About GlassEQ"), id: GlassEQWindowID.about) {
            AboutView(model: model)
                .foregroundWindow(model: model)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(localized("About GlassEQ")) { model.requestAboutPresentation() }
            }
        }

        Window(localized("Welcome to GlassEQ"), id: GlassEQWindowID.onboarding) {
            OnboardingView(model: model)
                .foregroundWindow(model: model, onDisappear: { model.finishOnboarding() })
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(OnboardingState.isComplete ? .suppressed : .presented)
        .restorationBehavior(.disabled)

        Window(localized("Configure GlassEQ"), id: GlassEQWindowID.inProcessSettings) {
            ZStack {
                if let settingsModel = model.fallbackEditor {
                    SettingsView(model: settingsModel)
                }
            }
            .frame(minWidth: 760, minHeight: 500)
            .foregroundWindow(
                model: model,
                onAppear: { model.inProcessSettingsDidAppear() },
                onDisappear: { model.inProcessSettingsDidDisappear() }
            )
        }
        .defaultSize(width: 1180, height: 720)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

private extension View {
    func foregroundWindow(
        model: GlassEQAppModel,
        onAppear: (() -> Void)? = nil,
        onDisappear: (() -> Void)? = nil
    ) -> some View {
        self.onAppear {
            model.foregroundWindowDidAppear()
            onAppear?()
        }
        .onDisappear {
            onDisappear?()
            model.foregroundWindowDidDisappear()
        }
    }
}

private struct WindowPresenter: View {
    let generation: Int
    let windowID: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .onChange(of: generation) {
                openWindow(id: windowID)
            }
    }
}

final class GlassEQAppDelegate: NSObject, NSApplicationDelegate {
    @MainActor weak static var model: GlassEQAppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            guard let model = Self.model else {
                sender.reply(toApplicationShouldTerminate: true)
                return
            }
            await model.stopAcceptingSettingsCommandsAndWait()
            let shouldTerminate = await model.flushStoreBeforeQuit()
            if shouldTerminate {
                await model.cleanupForTerminationAndWait()
            } else {
                model.resumeSettingsCommandsAfterCancelledQuit()
            }
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
        return .terminateLater
    }

}

typealias ImportFormat = SettingsImportFormat
typealias SettingsSnapshot = SettingsSnapshotDTO

private enum WakeReconnectPolicy {
    static let maximumAttempts = 12
    static let retryDelay: Duration = .seconds(1)
}

private enum OutputChangeReconnectPolicy {
    static let routeSwitchDelay: Duration = .milliseconds(50)
    static let formatChangeDelay: Duration = .milliseconds(650)
    static let fallbackDelay: Duration = .milliseconds(350)
}

private enum PendingOutputTransitionAction {
    case none
    case muted
    case stopped
}

private let appResourcesBundle = SettingsUIResources.resourceBundle(named: "GlassEQ_GlassEQApp.bundle")

func localized(_ value: String.LocalizationValue) -> String {
    String(localized: value, bundle: appResourcesBundle)
}

private var noOutputName: String {
    localized("No output")
}

enum GlassEQAppLifecycleState: Equatable {
    case stopped
    case running
    case sleeping
    case waking
    case terminating

    var acceptsAudioWork: Bool { self != .sleeping && self != .terminating }
}

protocol AudioEngineControlling: AnyObject, Sendable {
    var state: AudioEngineState { get }

    var holdsProcessingMute: Bool { get }
    func start(output: AudioOutputDevice, profile: EQProfile) throws
    func suspendRenderer() throws
    func aggregateRouteFingerprint(
        for output: AudioOutputDevice
    ) throws -> AggregateAudioRouteFingerprint?
    func setPreferredAggregateBufferFrameSize(_ frameSize: UInt32)
    func update(profile: EQProfile) throws
    @discardableResult func updateDSP(profile: EQProfile) -> DSPTransitionProgress.Target?
    @discardableResult func beginProgrammeComparison(profile: EQProfile) -> Bool
    func setProgrammeComparisonSelection(_ selection: EQProgrammeComparisonSelection)
    func snapshotProgrammeComparison() -> EQProgrammeComparisonSnapshot
    func dspTransitionProgress() -> DSPTransitionProgress
    func muteOutputForTransition()
    func resumeOutputAfterCancelledTransition()
    func stop()
    func snapshotMetrics() -> AudioEngineMetrics
    func snapshotLatencyMetadata() -> AudioEngineLatencyMetadata?
    func resetDiagnostics()
    #if DEBUG
        func setRejectProtectedStartupForTesting(_ reject: Bool)
        func simulateRenderStallForTesting()
    #endif
}

extension AudioEngineControlling {

    #if DEBUG
        func setRejectProtectedStartupForTesting(_: Bool) {}
        func simulateRenderStallForTesting() {}
    #endif
}

extension SystemTapAudioEngine: AudioEngineControlling {}

/// The licensing owner as the app model sees it: snapshot delivery plus the user-driven
/// operations onboarding requests. Both operations return the snapshot they published.
protocol LicensingProviding: Sendable {
    func subscribe(_ handler: @escaping @Sendable (LicenseSnapshot) -> Void) async -> LicenseSnapshot
    func activate(licenseKey: String) async throws(LicensingError) -> LicenseSnapshot
    func deactivateCurrent() async throws(LicensingError) -> LicenseSnapshot
    func checkpoint() async
    func shutdown() async
}

extension LicensingController: LicensingProviding {}

/// Licensing is enforced only in builds that embed entitlement public keys. A build without the
/// key dictionary is a source build and runs unrestricted; a dictionary that is present but unusable
/// is a packaging mistake and fails closed.
enum LicensingSource {
    case disabled
    case provider(any LicensingProviding)
    case invalidConfiguration
}

private enum LicensingBootstrap {
    static let publicKeysInfoKey = "GlassEQEntitlementPublicKeys"

    static func makeSource(bundle: Bundle = .main) -> LicensingSource {
        guard let raw = bundle.object(forInfoDictionaryKey: publicKeysInfoKey) else {
            return .disabled
        }
        guard let encodedKeys = raw as? [String: String], !encodedKeys.isEmpty else {
            return .invalidConfiguration
        }
        var publicKeys: [String: Data] = [:]
        for (keyID, encoded) in encodedKeys {
            guard let key = Data(base64Encoded: encoded), key.count == 32 else {
                return .invalidConfiguration
            }
            publicKeys[keyID] = key
        }
        guard let verifier = try? EntitlementVerifier(publicKeys: publicKeys) else {
            return .invalidConfiguration
        }
        return .provider(
            LicensingController(
                store: KeychainCredentialStore(),
                service: LicenseServiceClient(),
                verifier: verifier
            ))
    }
}

protocol DefaultOutputLookingUp: Sendable {
    func defaultOutputDevice() throws -> AudioOutputDevice
    @concurrent func readDefaultOutput() async -> AudioOutputDevice?
}

extension DefaultOutputLookingUp {
    @concurrent
    func readDefaultOutput() async -> AudioOutputDevice? { try? defaultOutputDevice() }
}

struct CoreAudioDefaultOutputLookup: DefaultOutputLookingUp {

    func defaultOutputDevice() throws -> AudioOutputDevice {
        try CoreAudioDeviceQuery.defaultOutputDevice()
    }
}

typealias DefaultOutputObserverHandler = DefaultOutputDeviceChangeHandler

protocol DefaultOutputObserving: AnyObject, Sendable {
    func startAsync(sendInitialValue: Bool) async throws
    func stopAsync() async
}

extension DefaultOutputDeviceObserver: DefaultOutputObserving {}

private actor ProfileStoreWriter {
    private let url: URL
    private var savedGeneration: Int?

    init(url: URL) {
        self.url = url
    }

    func save(_ store: ProfileStore, prepared: ProfilePersistence.PreparedSave?, generation: Int) throws {
        if let savedGeneration,
            generation < savedGeneration
                || (generation == savedGeneration && FileManager.default.fileExists(atPath: url.path))
        {
            return
        }
        if let prepared {
            try prepared.write(to: url)
        } else {
            try ProfilePersistence.save(store, to: url)
        }
        savedGeneration = generation
    }

    func recordLibraryCommit(generation: Int) {
        savedGeneration = max(savedGeneration ?? generation, generation)
    }

    func saveAndSynchronize(_ store: ProfileStore, prepared: ProfilePersistence.PreparedSave?, generation: Int) throws {
        try save(store, prepared: prepared, generation: generation)
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            try? handle.close()
        }
        try handle.synchronize()
    }

    func resetUnsupportedStore(timestamp: Date = Date()) throws -> (store: ProfileStore, backupURL: URL) {
        try ProfilePersistence.resetUnsupportedStore(at: url, timestamp: timestamp)
    }
}

@MainActor
private final class EngineWorkExecutor {
    private var tail: Task<Void, Never>?

    @discardableResult
    func enqueue<T: Sendable>(_ operation: @escaping @Sendable () -> T) -> Task<T, Never> {
        let task = Task.detached(priority: .userInitiated) { [tail] in
            await tail?.value
            return operation()
        }
        tail = Task.detached(priority: .userInitiated) { _ = await task.value }
        return task
    }
}

@MainActor
@Observable
final class GlassEQAppModel {
    var currentOutputName = noOutputName
    var currentOutputUID = ""
    var currentOutputSampleRate = 0.0
    var currentOutputChannelCount = 0
    var currentOutputBufferFrameSize: UInt32 = 0
    let lifecycleLog = LifecycleLog()
    var statusMessage = localized("Stopped") {
        didSet {
            if oldValue != statusMessage { lifecycleLog.record(statusMessage) }
        }
    }
    private(set) var aboutPresentationGeneration = 0
    var isRunning: Bool { lifecycleState == .running }
    var activeProfile: EQProfile
    var activeProfileName: String { displayedActiveProfile.name }

    private var displayedActiveProfile: EQProfile {
        guard isRunning, engineStartTask != nil, let confirmed = confirmedEngineProfileState.profile() else {
            return activeProfile
        }
        return confirmed
    }
    struct TimingPolicy {
        var saveDebounceDelay: Duration = .milliseconds(250)
        var outputChangeSettlingDelayOverride: Duration?
        var outputChangeSleep: @MainActor @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
        var wakeReconnectDelayOverride: Duration?
        var aggregateStabilitySettlingDelay: Duration = .seconds(2)
        var aggregateCleanSessionDuration: Duration = .seconds(5 * 60)
        var renderWatchdogStallThreshold: Duration = AudioRenderWatchdog.defaultStallThreshold
        var renderWatchdogRepeatedFailureWindow: Duration = AudioRenderWatchdog.defaultRepeatedFailureWindow
        var renderWatchdogPollInterval: Duration = .milliseconds(500)
        var licenseStopTransitionTimeout: Duration = .milliseconds(500)
        var licenseOperationCancellationGrace: Duration = .seconds(3)

        static let production = Self()
    }

    private(set) var isGloballyBypassed: Bool
    private let bypassDefaults: UserDefaults?
    private static let bypassKey = "equalizer.isBypassed"
    var activeProfileID: UUID {
        get { displayedActiveProfile.id }
        set { activateProfile(newValue) }
    }
    private(set) var profileStore: ProfileStore {
        didSet {
            if oldValue.fixedBuffers != profileStore.fixedBuffers {
                aggregateBufferPolicyStore.libraryChoices = profileStore.fixedBuffers
            }
        }
    }
    var selectedProfileID: UUID
    var draftProfile: EQProfile
    var engineMetrics = AudioEngineMetrics()
    var programmeComparison = EQProgrammeComparisonSnapshot()
    private(set) var lifecycleState: GlassEQAppLifecycleState = .stopped

    private let engine: any AudioEngineControlling
    private let defaultOutputLookup: any DefaultOutputLookingUp
    private let makeObserver: (@escaping DefaultOutputObserverHandler) -> any DefaultOutputObserving
    private let openURL: @MainActor (URL) -> Bool
    private let profileImportOperation: @Sendable (ImportFormat, String, String) async -> Result<EQProfile, any Error>
    private let timing: TimingPolicy
    private var observer: (any DefaultOutputObserving)?
    private var metricsTask: Task<Void, Never>?
    private var programmeComparisonTask: Task<Void, Never>?
    private var renderWatchdogTask: Task<Void, Never>?
    private var renderWatchdog: AudioRenderWatchdog
    private var aggregateStabilityTask: Task<Void, Never>?
    private var outputChangeTask: Task<Void, Never>?
    private var pendingOutputTransitionAction = PendingOutputTransitionAction.none
    private var engineStartTask: Task<Void, Never>?
    // The renderer task and its caller own the confirmation through delivery. A later accepted change
    // releases the earlier waiter even if the worker is still inside Core Audio.
    @ObservationIgnored private(set) weak var latestProfileActivation: PendingProfileActivation? {
        willSet { latestProfileActivation?.result.continuation.finish() }
    }
    private var activeSettingsCommandCount = 0
    private var acceptsSettingsCommands = true
    private var settingsCommandDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingSaveTask: Task<Void, Never>?
    @ObservationIgnored private var saveGeneration = 0
    @ObservationIgnored private var pendingPreparedSave: ProfilePersistence.PreparedSave?
    private var lifecycleObserverTokens: [NSObjectProtocol] = []
    private var outputIdentityRevision = 0
    private var observedDefaultOutput: AudioOutputDevice?
    private var lastHandledDefaultOutput: AudioOutputDevice?
    private var retryProfileOutputUID: String?
    private var wakeReconnectAttempts = 0
    private var observerCallbackGeneration = 0
    @ObservationIgnored private(set) var defaultOutputListenerIsRegistered = false
    private var assignmentGeneration = 0
    private var outputChangeGeneration = 0
    private var engineStartGeneration = 0
    private var pendingEngineStartOutput: AudioOutputDevice?
    private var activeAggregateRoute: AggregateAudioRouteFingerprint?
    private let aggregateBufferPolicyStore: AggregateBufferPolicyStore
    private let aggregateBufferNotifier: (any AggregateBufferChangeNotifying)?
    private var pendingAggregateBufferIncrease: PendingAggregateBufferIncrease?
    private var fixedBufferRecovery: FixedBufferRecovery?
    private struct ObservationStart {
        let date = Date()
        let instant = ContinuousClock.now

        var elapsedSeconds: Double { Double(max(instant.duration(to: .now).components.seconds, 0)) }
    }

    private var diagnosticsReset = ObservationStart()
    private var diagnosticsRuntimeStart: ObservationStart?
    private var diagnosticsHasStartedRuntime = false
    private var diagnosticsRecovery = SettingsAudioRecoveryDTO()
    private var diagnosticsTransportType: UInt32?
    private var diagnosticsLatencyMetadata: AudioEngineLatencyMetadata?
    private let storeURL: URL
    private var lastLibraryImportGeneration = 0
    private(set) var pendingLibraryImport: PendingLibraryImport?
    private let storeWriter: ProfileStoreWriter
    private struct StoreProtection {
        var editFailure: String?
        var detail: String?
        var resetButtonTitle: String?
        var allowsReadOnlyExport = false

        var settings: SettingsProfileStoreProtectionDTO {
            .init(
                isProtected: editFailure != nil, message: detail ?? editFailure ?? "",
                resetButtonTitle: resetButtonTitle ?? "", canExportLibrary: allowsReadOnlyExport)
        }
    }

    private var storeProtection: StoreProtection
    @ObservationIgnored private let engineWorkExecutor = EngineWorkExecutor()
    @ObservationIgnored private let confirmedEngineProfileState = ConfirmedEngineProfileState()
    @ObservationIgnored lazy var settingsCoordinator = SettingsCoordinator(model: self)
    var fallbackEditor: GlassEQSettingsViewModel?
    @ObservationIgnored var inProcessSettingsIsPresented = false
    @ObservationIgnored var inProcessSettingsPresentationIsPending = false
    var inProcessSettingsPresentationGeneration = 0
    var onboardingPresentationGeneration = 0
    @ObservationIgnored private var visibleForegroundWindowCount = 0
    private var hasStartedAudio = false
    private var pendingRendererSuspensions = 0
    private struct PendingMismatchMute {
        var output: AudioOutputDevice?
        var synchronization: (rollback: ProfileRollback?, rebuildBuffer: Bool)?

        func owns(_ device: AudioOutputDevice) -> Bool {
            output?.id == device.id && output?.uid == device.uid
        }
    }
    private var pendingMismatchMute: PendingMismatchMute?
    enum RetryPlayback { case muted, handedBack }

    private struct RetryFailure: Equatable {
        let message: String
        let captureState: OnboardingAudioCaptureState
    }

    private enum ProcessingIntent: Equatable {
        case stopped
        case requested
        case awaitingRetry(RetryFailure, RetryPlayback)

        var needsProtection: Bool {
            switch self {
            case .requested, .awaitingRetry(_, .muted): true
            case .stopped, .awaitingRetry(_, .handedBack): false
            }
        }

        var awaitsRetry: Bool {
            if case .awaitingRetry = self { return true }
            return false
        }
    }
    private var processingIntent = ProcessingIntent.stopped
    private(set) var onboardingAudioCaptureState = OnboardingAudioCaptureState.idle
    private let licensing: LicensingSource
    private(set) var licenseSnapshot: LicenseSnapshot?
    @ObservationIgnored private var licenseStopTask: Task<Void, Never>?
    private var licenseOperation = LicenseOperation.idle

    /// The one user-driven licensing request that may be in flight, or how the last one ended.
    private enum LicenseOperation {
        case idle
        case running(Task<Void, Never>, progress: String)
        case failed(String)

        var isRunning: Bool {
            if case .running = self {
                return true
            }
            return false
        }
    }

    private struct ProfileRollback: Sendable {
        var profileStore: ProfileStore
        var activeProfile: EQProfile
        var selectedProfileID: UUID
        var draftProfile: EQProfile
    }

    private struct PendingAggregateBufferIncrease: Sendable {
        enum Kind: Sendable {
            case automatic
            case fixedRebuild
            case fixedTemporaryIncrease
        }

        var route: AggregateAudioRouteFingerprint
        var outputName: String
        var previousFrameSize: UInt32
        var newFrameSize: UInt32
        var kind: Kind = .automatic
    }

    private struct FixedBufferRecovery: Sendable {
        var route: AggregateAudioRouteFingerprint
        var preferredFrameSize: UInt32
        var session: FixedBufferRecoverySession

        func matches(route: AggregateAudioRouteFingerprint, selection: AggregateBufferSelection) -> Bool {
            self.route == route && selection.mode != .automatic && selection.frameSize == preferredFrameSize
        }
    }

    /// Revert a failed edit only while the stored item still matches what that edit wrote.
    private struct LibraryItemChange<Item: Equatable & Sendable, ID: Equatable & Sendable>: Sendable {
        let id: ID
        let attempted: Item?
        let previous: Item?
        let index: Int?

        init?(id: ID, key: KeyPath<Item, ID>, previous: [Item], attempted: [Item]) {
            self.id = id
            index = previous.firstIndex { $0[keyPath: key] == id }
            self.previous = index.map { previous[$0] }
            self.attempted = attempted.first { $0[keyPath: key] == id }
            if self.previous == self.attempted { return nil }
        }

        func revert(in items: inout [Item], key: KeyPath<Item, ID>) {
            guard items.first(where: { $0[keyPath: key] == id }) == attempted else { return }
            items.removeAll { $0[keyPath: key] == id }
            if let previous, let index {
                items.insert(previous, at: min(index, items.endIndex))
            }
        }
    }

    private struct FailedEngineProfileAttempt: Sendable {
        let id = UUID()
        let generation: Int
        let profile: LibraryItemChange<EQProfile, UUID>?
        let mappings: [LibraryItemChange<OutputDeviceProfileMapping, String>]
        let previousSelectedProfileID: UUID
        let attemptedSelectedProfileID: UUID
        let previousDraftProfile: EQProfile
        let attemptedDraftProfile: EQProfile

        init(previous: ProfileRollback, attempted: ProfileRollback, generation: Int) {
            self.generation = generation
            previousSelectedProfileID = previous.selectedProfileID
            previousDraftProfile = previous.draftProfile
            attemptedSelectedProfileID = attempted.selectedProfileID
            attemptedDraftProfile = attempted.draftProfile
            profile = LibraryItemChange(
                id: attempted.activeProfile.id, key: \.id,
                previous: previous.profileStore.profiles, attempted: attempted.profileStore.profiles)
            let old = previous.profileStore.outputMappings
            let new = attempted.profileStore.outputMappings
            mappings = Set(old.map(\.outputDeviceUID)).union(new.map(\.outputDeviceUID)).compactMap {
                LibraryItemChange(id: $0, key: \.outputDeviceUID, previous: old, attempted: new)
            }
        }
    }

    private struct EngineProfileReconciliation: Sendable {
        var confirmation: EQProfile
        var failedAttempts: [FailedEngineProfileAttempt]
    }

    private final class ConfirmedEngineProfileState: Sendable {
        private struct State: Sendable {
            var confirmation: EQProfile?
            var failedAttempts: [FailedEngineProfileAttempt] = []
        }

        private let state = Mutex(State())

        func reconciliation(
            after failedAttempt: FailedEngineProfileAttempt?, fallback: EQProfile?
        ) -> EngineProfileReconciliation? {
            state.withLock { state in
                if let failedAttempt { state.failedAttempts.append(failedAttempt) }
                guard let confirmation = state.confirmation ?? fallback else { return nil }
                return EngineProfileReconciliation(confirmation: confirmation, failedAttempts: state.failedAttempts)
            }
        }

        func recordCancelledAttempt(_ failedAttempt: FailedEngineProfileAttempt?) {
            if let failedAttempt { state.withLock { $0.failedAttempts.append(failedAttempt) } }
        }

        func profile() -> EQProfile? {
            state.withLock { $0.confirmation }
        }

        func confirm(_ confirmation: EQProfile?) {
            state.withLock { state in
                state.confirmation = confirmation
                state.failedAttempts = []
            }
        }

        func acknowledge(_ reconciliation: EngineProfileReconciliation) {
            guard let lastAppliedID = reconciliation.failedAttempts.last?.id else {
                return
            }
            state.withLock { state in
                guard let lastAppliedIndex = state.failedAttempts.firstIndex(where: { $0.id == lastAppliedID }) else {
                    return
                }
                state.failedAttempts.removeFirst(lastAppliedIndex + 1)
            }
        }
    }

    private enum EngineWork: Sendable {
        case start(output: AudioOutputDevice, frameSize: UInt32)
        case restart
        case recoverRenderStall(output: AudioOutputDevice, frameSize: UInt32)

        var output: AudioOutputDevice? {
            switch self {
            case .start(let output, _), .recoverRenderStall(let output, _): output
            case .restart: nil
            }
        }
    }

    private enum EngineWorkResult: Sendable {
        enum RunningProfile: Sendable {
            case applied(AudioEngineLatencyMetadata?)
            case retained(EngineProfileReconciliation?)
        }

        case running(AudioOutputDevice, RunningProfile)
        case routeChanged(AudioOutputDevice)
        case failure(any Error, AudioOutputDevice?)
        case cancelled
    }

    init(
        profileStore providedStore: ProfileStore? = nil,
        storeURL: URL = ProfilePersistence.defaultStoreURL(),
        engine: any AudioEngineControlling = SystemTapAudioEngine(),
        defaultOutputLookup: any DefaultOutputLookingUp = CoreAudioDefaultOutputLookup(),
        makeObserver: @escaping (@escaping DefaultOutputObserverHandler) -> any DefaultOutputObserving = {
            DefaultOutputDeviceObserver(onEvent: $0)
        },
        bypassDefaults: UserDefaults? = nil,
        autoStart: Bool = true,
        installLifecycleObservers shouldInstallLifecycleObservers: Bool = true,
        registerAppDelegate: Bool = true,
        openURL: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        profileImportOperation: (@Sendable (ImportFormat, String, String) async -> Result<EQProfile, any Error>)? = nil,
        timing: TimingPolicy = .production,
        aggregateBufferPolicyURL: URL? = nil,
        aggregateBufferNotifier: (any AggregateBufferChangeNotifying)? = nil,
        licensing: LicensingSource = .disabled
    ) {
        let loadResult: ProfileStoreLoadResult?
        var loadedStore: ProfileStore
        if let providedStore {
            loadResult = nil
            loadedStore = providedStore
        } else {
            let result = ProfilePersistence.load(from: storeURL)
            loadResult = result
            loadedStore = result.store
        }
        self.bypassDefaults = bypassDefaults
        self.isGloballyBypassed = bypassDefaults?.bool(forKey: Self.bypassKey) ?? false
        loadedStore.clearLegacyBypass()
        let initialProfile = loadedStore.profile(forOutputUID: nil)
        self.profileStore = loadedStore
        self.activeProfile = initialProfile
        self.selectedProfileID = initialProfile.id
        self.draftProfile = initialProfile
        self.engine = engine
        self.defaultOutputLookup = defaultOutputLookup
        self.makeObserver = makeObserver
        self.openURL = openURL
        self.profileImportOperation =
            profileImportOperation ?? { format, name, text in
                await Task.detached(priority: .userInitiated) {
                    Result { try format.importProfile(text, name: name) }
                }.value
            }
        self.timing = timing
        self.storeURL = storeURL
        self.storeWriter = ProfileStoreWriter(url: storeURL)
        self.aggregateBufferPolicyStore = AggregateBufferPolicyStore(
            url: aggregateBufferPolicyURL ?? AggregateBufferPolicyStore.defaultURL()
        )
        self.aggregateBufferPolicyStore.libraryChoices = loadedStore.fixedBuffers
        self.renderWatchdog = AudioRenderWatchdog(
            stallThreshold: timing.renderWatchdogStallThreshold,
            repeatedFailureWindow: timing.renderWatchdogRepeatedFailureWindow
        )
        self.licensing = licensing
        self.aggregateBufferNotifier =
            aggregateBufferNotifier
            ?? (registerAppDelegate ? AggregateBufferNotifier.shared : nil)
        self.storeProtection = Self.storeProtection(for: loadResult?.status ?? .loaded)
        if registerAppDelegate {
            lifecycleLog.record("GlassEQ launched. " + statusMessage)
            GlassEQAppDelegate.model = self
            if OnboardingState.isComplete {
                AggregateBufferNotifier.shared.start()
            }
            observe(.glassEQOpenOutputSettingsRequest) { $0.openSettings(section: .output) }
        }
        if shouldInstallLifecycleObservers {
            installLifecycleObservers()
        }
        if isGloballyBypassed { statusMessage = localized("Equalizer is off") }
        if let loadResult {
            if let loadStatusMessage = Self.profileStoreLoadStatusMessage(loadResult.status) {
                statusMessage = loadStatusMessage
            }
        } else {
            let repairSummary = profileStore.repairReferences()
            if repairSummary.didRepair {
                statusMessage = Self.profileStoreRepairStatus(repairSummary)
                saveStore()
            }
        }

        // The first license snapshot arrives before any tap start so a launch in a non-permitting
        // state never touches Core Audio. `hasStartedAudio` covers onboarding asking to start while
        // that snapshot was still loading.
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            if case let .provider(provider) = licensing {
                let initial = await provider.subscribe { [weak self] snapshot in
                    Task { @MainActor in
                        self?.applyLicenseSnapshot(snapshot)
                    }
                }
                // The returned snapshot goes through the same sequence guard as callbacks: a
                // change published while this actor was still resuming must not be rewound.
                applyLicenseSnapshot(initial)
                if autoStart, !hasStartedAudio {
                    start()
                }
            } else if autoStart {
                start()
            }
        }
    }

    var menuBarAccessibilityLabel: String {
        if retryPlayback == .muted { return localized("GlassEQ, output is muted") }
        if isGloballyBypassed {
            return localized("GlassEQ disabled")
        }
        return isRunning ? localized("GlassEQ active") : localized("GlassEQ stopped")
    }

    var canControlMenuProcessing: Bool { (hasStartedAudio || isRunning) && processingIsLicensed }

    var menuProcessingEnabled: Bool {
        get { processingIntent != .stopped && !isGloballyBypassed }
        set {
            guard newValue != menuProcessingEnabled else { return }
            setBypass(menuProcessingEnabled)
        }
    }

    private var settingsEqualizerState: SettingsEqualizerState {
        guard canControlMenuProcessing else { return .unavailable }
        if needsMenuRecovery {
            if case .permissionDenied = onboardingAudioCaptureState { return .permissionDenied }
            return .needsRecovery
        }
        return menuProcessingEnabled ? .on : .off
    }

    var needsMenuRecovery: Bool {
        guard !isGloballyBypassed, lifecycleState == .stopped, processingIsLicensed, licenseStopTask == nil else {
            return false
        }
        if retryPlayback != nil { return true }
        guard processingIntent == .requested else { return false }
        return onboardingAudioCaptureState.isFailure
    }

    var menuStatusDetail: String? {
        if isRunning
            && statusMessage == processingStatus(outputName: currentOutputName)
        {
            return nil
        }
        return statusMessage
    }

    fileprivate var confirmedDefaultOutput: AudioOutputDevice? {
        guard followsSystemOutput else { return nil }
        if let observedDefaultOutput {
            guard observedDefaultOutput.uid == currentOutputUID,
                lastHandledDefaultOutput?.matchesRenderRoute(observedDefaultOutput) == true
            else { return nil }
            return observedDefaultOutput
        }
        // Retry can start a renderer before an output observer has been installed.
        guard !defaultOutputListenerIsRegistered, isRunning, case .running(let output) = engine.state,
            output.uid == currentOutputUID
        else { return nil }
        return output
    }

    var currentOutputMappedProfileID: UUID? {
        profileStore.outputMappings.first(where: { $0.outputDeviceUID == currentOutputUID })?.profileID
    }

    var supportPlaybackDescription: String {
        if pendingOutputTransitionAction == .muted { return "Switching outputs" }
        if isRunning { return "Processing" }
        return engineIsHoldingMute ? "Output muted by GlassEQ" : "Playback with macOS"
    }

    func supportSnapshot() -> SettingsSnapshot {
        if isRunning { engineMetrics = engine.snapshotMetrics() }
        var snapshot = settingsSnapshot()
        snapshot.currentOutputUID = currentOutputUID
        return snapshot
    }

    func settingsSnapshot() -> SettingsSnapshot {
        let profile = displayedActiveProfile
        let outputUID = confirmedDefaultOutput?.uid
        let assignmentUID = outputUID.flatMap(SettingsLibraryImportPreviewDTO.outputIdentifier)
        return SettingsSnapshot(
            profiles: profileStore.profiles,
            draftProfile: draftProfile,
            runtime: SettingsRuntimeStateDTO(
                selectedProfileID: selectedProfileID,
                activeProfileID: profile.id,
                activeProfileMatchesLibrary: profileStore.profiles.contains(profile),
                activatingProfileID: engineStartTask == nil ? nil : activeProfile.id,
                activeProfileName: profile.name,
                currentOutputName: currentOutputName,
                currentOutputUID: assignmentUID ?? "",
                unassignableOutputRevision: outputUID != nil && assignmentUID == nil ? outputIdentityRevision : nil,
                currentOutputSampleRate: currentOutputSampleRate,
                currentProcessingSampleRate: processingSampleRateForSettings(),
                currentOutputChannelCount: currentOutputChannelCount,
                currentOutputBufferFrameSize: currentOutputBufferFrameSize,
                currentOutputMappedProfileID: currentOutputMappedProfileID,
                aggregateBuffer: aggregateBufferSnapshot(),
                fallbackProfileID: profileStore.fallbackProfileID,
                statusMessage: statusMessage,
                isRunning: isRunning,
                offersPlaybackHandback: retryPlayback == .muted,
                equalizer: settingsEqualizerState,
                programmeComparison: programmeComparison,
                profileStoreProtection: storeProtection.settings
            ),
            metrics: settingsMetricsSnapshot()
        )
    }

    private var followsSystemOutput: Bool {
        processingIsLicensed && processingIntent != .stopped && lifecycleState.acceptsAudioWork
            && (defaultOutputListenerIsRegistered || isRunning || engineStartTask != nil)
    }

    private func processingSampleRateForSettings() -> Double {
        guard !currentOutputUID.isEmpty, currentOutputSampleRate.isFinite, currentOutputSampleRate > 0 else { return 0 }
        if case .running(let output) = engine.state,
            output.uid == currentOutputUID, output.nominalSampleRate == currentOutputSampleRate
        {
            return currentOutputSampleRate
        }
        guard let configuration = lastHandledDefaultOutput,
            configuration.uid == currentOutputUID, configuration.nominalSampleRate == currentOutputSampleRate
        else { return 0 }
        return currentOutputSampleRate
    }

    private var editableBufferOutput: (route: AggregateAudioRouteFingerprint, output: AudioOutputDevice)? {
        guard outputChangeTask == nil, let route = activeAggregateRoute, let confirmedDefaultOutput,
            let output = runningOutput(for: route), output.matchesRenderRoute(confirmedDefaultOutput)
        else { return nil }
        return (route, output)
    }

    private func aggregateBufferSnapshot() -> SettingsAggregateBufferDTO {
        guard let activeAggregateRoute, activeAggregateRoute.isValid else {
            return SettingsAggregateBufferDTO()
        }
        let selection = aggregateBufferSelection(for: activeAggregateRoute)
        return SettingsAggregateBufferDTO(
            mode: selection.mode,
            automaticFrameSize: selection.automaticFrameSize,
            defaultFrameSize: AggregateBufferPolicyStore.defaultFrameSize(isBluetooth: currentOutputIsBluetooth),
            route: editableBufferOutput?.route
        )
    }

    func settingsMetricsSnapshot() -> SettingsAudioMetricsDTO {
        SettingsAudioMetricsDTO(
            engineMetrics,
            diagnostics: settingsAudioDiagnosticsSnapshot()
        )
    }

    private func settingsAudioDiagnosticsSnapshot() -> SettingsAudioDiagnosticsDTO {
        let buffer = aggregateBufferSnapshot()
        let preferredFrameSize = buffer.mode.fixedFrameSize ?? buffer.defaultFrameSize
        let isUsingSaferBuffer =
            buffer.route.map { route in
                currentOutputBufferFrameSize > preferredFrameSize
                    && aggregateBufferFrameSize(for: route, isBluetooth: currentOutputIsBluetooth) > preferredFrameSize
            } ?? false
        let health: SettingsAudioHealth
        if engineStartTask != nil || lifecycleState == .waking {
            health = .recovering
        } else if isRunning {
            health = .stable
        } else {
            health =
                lifecycleState == .stopped && (retryPlayback != nil || onboardingAudioCaptureState.isFailure)
                ? .needsAttention : .stopped
        }
        let latency = diagnosticsLatencyMetadata
        let processingSampleRate = processingSampleRateForSettings()
        return SettingsAudioDiagnosticsDTO(
            status: SettingsAudioStatusDTO(
                health: health,
                isUsingSaferBuffer: isUsingSaferBuffer
            ),
            route: SettingsAudioRouteDTO(
                transport: Self.transportDescription(diagnosticsTransportType),
                isBluetoothTransport: currentOutputIsBluetooth,
                observedDeviceSampleRate: observedDefaultOutput?.nominalSampleRate ?? 0,
                activeDeviceSampleRate: currentOutputSampleRate,
                processingSampleRate: processingSampleRate,
                nativeOutputStreamIndex: activeAggregateRoute?.nativeOutputStreamIndex,
                physicalDeviceBufferFrameSize: latency?.physicalDevice.bufferFrameSize,
                aggregateBufferFrameSize: latency?.aggregateDevice.bufferFrameSize,
                physicalOutputStreamChannelCounts:
                    latency?.physicalDevice.outputStreamChannelCounts ?? [],
                aggregateInputStreamChannelCounts:
                    latency?.aggregateDevice.inputStreamChannelCounts ?? [],
                aggregateOutputStreamChannelCounts:
                    latency?.aggregateDevice.outputStreamChannelCounts ?? [],
                physicalInputSafetyOffsetFrames:
                    latency?.physicalDevice.inputSafetyOffsetFrames,
                physicalOutputSafetyOffsetFrames:
                    latency?.physicalDevice.outputSafetyOffsetFrames,
                aggregateInputSafetyOffsetFrames:
                    latency?.aggregateDevice.inputSafetyOffsetFrames,
                aggregateOutputSafetyOffsetFrames:
                    latency?.aggregateDevice.outputSafetyOffsetFrames
            ),
            observation: SettingsAudioObservationDTO(
                resetAt: diagnosticsReset.date,
                observationDurationSeconds: diagnosticsReset.elapsedSeconds,
                runtimeStartedAt: diagnosticsRuntimeStart?.date,
                runtimeDurationSeconds: diagnosticsRuntimeStart?.elapsedSeconds ?? 0
            ),
            recovery: diagnosticsRecovery
        )
    }

    private static func transportDescription(_ transportType: UInt32?) -> String {
        guard let transportType else {
            return localized("Unknown")
        }
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn:
            return localized("Built-in")
        case kAudioDeviceTransportTypeBluetooth:
            return localized("Bluetooth")
        case kAudioDeviceTransportTypeBluetoothLE:
            return localized("Bluetooth LE")
        case kAudioDeviceTransportTypeUSB:
            return localized("USB")
        case kAudioDeviceTransportTypeHDMI:
            return localized("HDMI")
        case kAudioDeviceTransportTypeDisplayPort:
            return localized("DisplayPort")
        case kAudioDeviceTransportTypeAirPlay:
            return localized("AirPlay")
        case kAudioDeviceTransportTypeAggregate:
            return localized("Aggregate")
        case kAudioDeviceTransportTypeVirtual:
            return localized("Virtual")
        default:
            return formatOSStatusFourCC(Int32(bitPattern: transportType))
                ?? String(format: "0x%08X", transportType)
        }
    }

    private var engineIsRunning: Bool {
        if case .running = engine.state {
            return true
        }
        return false
    }

    private static func storeProtection(for status: ProfileStoreLoadStatus) -> StoreProtection {
        switch status {
        case .loaded, .missingStore, .repairedReferences, .repairedInvalidStore, .recoveredDefaults:
            return .init()
        case .readFailed:
            return .init(editFailure: profileReadFailureMessage)
        case .migrationBackupFailed:
            return .init(editFailure: migrationFailureMessage, allowsReadOnlyExport: true)
        case .backupFailed:
            return .init(
                editFailure: profileRecoveryFailureMessage, resetButtonTitle: localized("Back up and reset profiles"))
        case let .unsupportedSchemaVersion(version, maximumSupported):
            return .init(
                editFailure: localized("Profile store is protected; reset profiles before editing it."),
                detail: localized(
                    "Profiles are read-only because this store was written by a newer GlassEQ schema \(version). This build supports schema \(maximumSupported)."
                ),
                resetButtonTitle: localized("Reset profiles for this version"))
        case let .oversizedStore(byteCount, maximum):
            return .init(
                editFailure: localized("Profile store is protected; reset profiles before editing it."),
                detail: localized(
                    "Profiles are read-only because this store is at least \(byteCount) bytes, above this build's \(maximum)-byte limit."
                ),
                resetButtonTitle: localized("Reset profiles for this version"))
        }
    }

    func ensureProfileStoreWritable() throws {
        if let message = storeProtection.editFailure { throw SettingsCommandFailure(message: message) }
    }

    private var profileStoreIsProtected: Bool { storeProtection.editFailure != nil }

    func start(preservingProfileFor outputUID: String? = nil) {
        guard lifecycleState.acceptsAudioWork, pendingMismatchMute == nil else { return }
        retryProfileOutputUID = outputUID
        hasStartedAudio = true
        processingIntent = .requested
        guard processingIsLicensed else {
            blockProcessingForLicense()
            return
        }
        onboardingAudioCaptureState = .pending
        startObserver(sendInitialValue: true)
    }

    // MARK: Licensing

    /// True when no licensing applies to this build or the current snapshot permits processing.
    /// With a provider and no snapshot yet, processing is not licensed.
    private var processingIsLicensed: Bool {
        switch licensing {
        case .disabled:
            return true
        case .invalidConfiguration:
            return false
        case .provider:
            return licenseSnapshot?.content.permitsProcessing == true
        }
    }

    /// Leaves the model in a coherent stopped state with the licensing reason visible. Callers
    /// check `processingIsLicensed` first; this only performs the transition.
    private func blockProcessingForLicense() {
        if lifecycleState.acceptsAudioWork {
            lifecycleState = .stopped
        }
        statusMessage = licenseBlockedStatusMessage()
        // The capture step only reports a failure for a start it asked for. A non-permitting
        // snapshot that arrives before any start, as on a fresh launch, leaves the step untouched
        // so activation on the preceding step is followed by the ordinary permission prompt.
        if !hasStartedAudio {
            onboardingAudioCaptureState = .idle
        } else if case .provider = licensing, licenseSnapshot == nil {
            onboardingAudioCaptureState = .pending
        } else {
            onboardingAudioCaptureState = .failed(message: statusMessage)
        }
        notifyModelDidChange()
    }

    /// The one ingestion point for snapshots, whether returned by `subscribe` or delivered
    /// through its callback. Sequences only move forward.
    private func applyLicenseSnapshot(_ snapshot: LicenseSnapshot) {
        guard snapshot.sequence > (licenseSnapshot?.sequence ?? 0) else {
            return
        }
        let wasLicensed = processingIsLicensed
        if !snapshot.content.permitsProcessing { preserveFailedStartForRetry() }
        licenseSnapshot = snapshot
        if snapshot.content.permitsProcessing {
            if !wasLicensed, licenseStopTask == nil {
                resumeProcessingIfLicenseAllows()
            }
            notifyModelDidChange()
        } else if processingIntent.awaitsRetry, lifecycleState != .terminating {
            stopObserver()
            scheduleEngineStop(updateMetrics: true)
            blockProcessingForLicense()
        } else if lifecycleState == .sleeping {
            if engine.holdsProcessingMute || pendingRendererSuspensions > 0 {
                scheduleEngineStop(updateMetrics: false)
            }
            notifyModelDidChange()
        } else if licenseStopTask != nil {
            notifyModelDidChange()
        } else if isRunning
            || pendingRendererSuspensions > 0
            || engineStartTask != nil
            || lifecycleState == .waking
            || engineStateNeedsStop
        {
            licenseStopTask = Task { @MainActor [weak self] in
                await self?.stopProcessingForLicense()
                self?.licenseStopTask = nil
                self?.resumeProcessingIfLicenseAllows()
            }
        } else {
            blockProcessingForLicense()
        }
    }

    private func resumeProcessingIfLicenseAllows() {
        guard processingIsLicensed,
            lifecycleState == .stopped,
            engineStartTask == nil
        else {
            return
        }
        switch processingIntent {
        case .requested:
            start()
        case .awaitingRetry(let reason, let playback):
            restoreRetryAfterInterruption(reason, playback: playback)
        case .stopped:
            break
        }
    }

    private func stopAudioCoordination(resetWatchdog: Bool = true) {
        stopObserver()
        invalidatePendingOutputChange()
        invalidatePendingEngineStart()
        stopMetricsPolling()
        if resetWatchdog { renderWatchdog.reset() }
        clearProgrammeComparisonSession()
    }

    /// Expiry while processing. The active bank fades to identity filters and unity preamp through
    /// the normal click-free transition, and the tap is torn down only after that transition has
    /// completed. `stop()` does not fade, so stopping earlier would cut the blend. Dry playback
    /// restoration still outranks the fade: a transition that never completes is stopped anyway.
    private func stopProcessingForLicense() async {
        guard lifecycleState.acceptsAudioWork else { return }
        stopAudioCoordination()
        // Marks a stop in flight so profile changes and a cancelled start's cleanup do not stop or
        // restart the engine before the fade has finished.
        pendingOutputTransitionAction = .stopped
        lifecycleState = .stopped
        wakeReconnectAttempts = 0
        statusMessage = localized("Subscription ended. Restoring unprocessed playback...")
        notifyModelDidChange()

        if processingIntent == .requested {
            var identityProfile = activeProfile
            identityProfile.isBypassed = true
            let identity = identityProfile
            let engine = engine
            let fadeTask = engineWorkExecutor.enqueue { () -> DSPTransitionProgress.Target? in
                engine.updateDSP(profile: identity)
            }
            if let target = await fadeTask.value {
                await waitForDSPTransition(reaching: target)
            }
        }

        guard lifecycleState.acceptsAudioWork else { return }
        pendingOutputTransitionAction = .none
        scheduleEngineStop(updateMetrics: true)
        statusMessage = licenseBlockedStatusMessage()
        onboardingAudioCaptureState = .idle
        notifyModelDidChange()
    }

    private func waitForDSPTransition(reaching target: DSPTransitionProgress.Target) async {
        let deadline = ContinuousClock.now + timing.licenseStopTransitionTimeout
        while !engine.dspTransitionProgress().hasCompleted(target),
            ContinuousClock.now < deadline
        {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func licenseBlockedStatusMessage() -> String {
        switch licensing {
        case .disabled:
            return statusMessage
        case .invalidConfiguration:
            return localized("This build's license configuration is invalid")
        case .provider:
            break
        }
        guard let content = licenseSnapshot?.content else {
            return localized("Checking license...")
        }
        // A permitting snapshot leaves the existing status in place.
        return LicenseRecovery(content: content)?.statusMessage ?? statusMessage
    }

    /// One line describing any license state, whether or not it permits processing.
    private func licenseSummary(for content: LicenseSnapshotContent) -> String {
        switch content.state {
        case .perpetual:
            localized("Perpetual license. Every v1 update is included.")
        case .monthlyActive:
            localized("Monthly subscription, active.")
        case .monthlyRecovery:
            recoveryStatusMessage(terms: content.terms)
        case .monthlyGrace:
            graceStatusMessage(terms: content.terms)
        case .verificationNeeded:
            localized("License could not be verified. Processing continues under the cached license.")
        case .monthlyExpired:
            localized("Subscription ended. GlassEQ has returned to unprocessed playback.")
        case .unlicensed:
            localized("Activate a license to start processing")
        case .invalidEntitlement:
            localized("The stored license is invalid.")
        case .storageUnavailable:
            localized("The license could not be read from Keychain.")
        }
    }

    /// A secondary line for states that still process but need the user's attention. Stopped
    /// states already carry their reason in `statusMessage`.
    var licenseStatusMessage: String? {
        guard case .provider = licensing, let content = licenseSnapshot?.content else {
            return nil
        }
        switch content.state {
        case .monthlyRecovery, .monthlyGrace, .verificationNeeded:
            return licenseSummary(for: content)
        case .perpetual, .monthlyActive, .unlicensed, .monthlyExpired, .invalidEntitlement,
            .storageUnavailable:
            return nil
        }
    }

    private func recoveryStatusMessage(terms: MonthlyTerms?) -> String {
        // Only an authenticated recovering state may say a payment failed.
        if terms?.billingState == .recovering {
            return localized("Payment needs attention. Update your payment details to keep processing.")
        }
        return localized("Subscription renewal could not be verified yet")
    }

    private func graceStatusMessage(terms: MonthlyTerms?) -> String {
        guard let terms else {
            return localized("Subscription ended. Processing stops soon.")
        }
        let deadline = Date(timeIntervalSince1970: TimeInterval(terms.expiresAt))
            .formatted(date: .abbreviated, time: .shortened)
        return localized("Subscription ended. Processing stops on \(deadline).")
    }

    /// Nil in source builds, which have no licensing and no activation step. Otherwise the step's
    /// state, derived from the build's configuration, the snapshot's recovery, and the user-driven
    /// operation in flight.
    var onboardingLicenseState: OnboardingLicenseState? {
        switch licensing {
        case .disabled:
            return nil
        case .invalidConfiguration:
            return .unavailable(
                message: localized("This build's license configuration is invalid, so it can't be activated."),
                failure: nil
            )
        case .provider:
            break
        }
        var failure: String?
        switch licenseOperation {
        case let .running(_, progress):
            return .working(progress)
        case let .failed(message):
            failure = message
        case .idle:
            break
        }
        guard let content = licenseSnapshot?.content else {
            return .checking
        }
        switch LicenseRecovery(content: content) {
        case let .activate(notice)?:
            return .awaitingKey(notice: notice, failure: failure)
        case let .remove(notice)?:
            return .replaceable(notice: notice, failure: failure)
        case let .wait(message)?:
            return .unavailable(message: message, failure: failure)
        case .renew?:
            return .expired(
                detail: localized(
                    "Renew the subscription, then relaunch GlassEQ. To use a different license instead, remove this one first. Your profiles are kept either way."
                ),
                failure: failure
            )
        case nil:
            return .activated(detail: licenseSummary(for: content))
        }
    }

    /// Onboarding's activation step. The controller owns the request and the Keychain write; the
    /// model only tracks the operation in flight and the last failure for display.
    func activateLicense(key: String) {
        let licenseKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !licenseKey.isEmpty else {
            guard case .provider = licensing, !licenseOperation.isRunning else {
                return
            }
            licenseOperation = .failed(
                LicenseOperationFailureMessage.text(
                    for: LicensingError.service(.invalidLicenseKey)
                ))
            return
        }
        runLicenseOperation(progress: localized("Activating…")) { (provider) async throws(LicensingError) in
            try await provider.activate(licenseKey: licenseKey)
        }
    }

    /// Releases a stored record the controller cannot verify, so a key can be activated again.
    func removeStoredLicense() {
        runLicenseOperation(progress: localized("Removing the stored license…")) {
            (provider) async throws(LicensingError) in
            try await provider.deactivateCurrent()
        }
    }

    /// Nothing starts once termination has begun: the drain in `cleanupForTerminationAndWait` runs
    /// once, and the controller refuses work after `shutdown()` anyway.
    private func runLicenseOperation(
        progress: String,
        _ operation: @escaping @Sendable (any LicensingProviding) async throws(LicensingError) -> LicenseSnapshot
    ) {
        guard case let .provider(provider) = licensing,
            !licenseOperation.isRunning,
            lifecycleState != .terminating
        else {
            return
        }
        let task = Task { @MainActor [weak self] in
            do throws(LicensingError) {
                let snapshot = try await operation(provider)
                self?.licenseOperation = .idle
                self?.applyLicenseSnapshot(snapshot)
            } catch {
                self?.licenseOperation = .failed(LicenseOperationFailureMessage.text(for: error))
            }
            self?.notifyModelDidChange()
        }
        licenseOperation = .running(task, progress: progress)
    }

    /// A request still in flight at quit gets a grace period to finish, so a server-side
    /// activation is persisted locally before the process exits. After it the request is
    /// cancelled and the wait continues until the controller observes the cancellation, which is
    /// cooperative; the controller then persists nothing, and re-activating the same installation
    /// later does not consume another slot.
    private func finishLicenseOperationBeforeTermination() async {
        guard case let .running(task, _) = licenseOperation else {
            return
        }
        let graceDuration = timing.licenseOperationCancellationGrace
        let grace = Task {
            try await Task.sleep(for: graceDuration)
            task.cancel()
        }
        await task.value
        grace.cancel()
    }

    func requestAboutPresentation() {
        NSApplication.shared.activate()
        aboutPresentationGeneration &+= 1
    }

    func requestOnboardingPresentation() {
        onboardingPresentationGeneration &+= 1
    }

    // GlassEQ runs as an accessory and only shows a Dock icon while a regular window is open.
    // Windows count themselves in and out here so closing one while another is still open
    // keeps the icon.
    func foregroundWindowDidAppear() {
        visibleForegroundWindowCount += 1
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func foregroundWindowDidDisappear() {
        visibleForegroundWindowCount -= 1
        if visibleForegroundWindowCount == 0 {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }

    // Onboarding's permission step. The first call starts audio for the first time, which is
    // what triggers the macOS capture prompt; later calls retry after a denial or failure.
    func startAudioForOnboarding() {
        if hasStartedAudio && !isGloballyBypassed {
            retryAudioEngine()
        } else {
            start()
        }
    }

    var onboardingCaptureLicenseMessage: String? {
        processingIsLicensed ? nil : licenseBlockedStatusMessage()
    }

    var onboardingCompletionMessage: String {
        if let onboardingCaptureLicenseMessage { return onboardingCaptureLicenseMessage }
        let state = (isGloballyBypassed || processingWasStopped) ? .bypassed : onboardingAudioCaptureState
        switch state {
        case .idle where !hasStartedAudio:
            return localized(
                "When you finish setup, GlassEQ will try to start the equalizer. macOS may ask you to allow system audio capture."
            )
        case .idle:
            return localized("Open GlassEQ in the menu bar to check the status of the equalizer.")
        case .pending:
            return localized("GlassEQ is waiting to start audio processing. You can check its status in the menu bar.")
        case .running(let outputName):
            return localized(
                "GlassEQ is processing \(outputName) with \(activeProfileName). It lives in the menu bar from here on.")
        case .permissionDenied:
            return localized("Allow GlassEQ under System Audio Recording in Privacy & Security.")
        case .failed(let message), .incompatibleProfile(let message):
            return message
        case .bypassed:
            return localized("The equalizer is off. You can turn it on from the menu bar or Settings.")
        }
    }

    // Called when the onboarding window closes, finished or not. Audio must never stay parked
    // because someone dismissed the guide early.
    func finishOnboarding() {
        let wasComplete = OnboardingState.isComplete
        OnboardingState.markComplete()
        if !hasStartedAudio {
            start()
        }
        if !wasComplete, GlassEQAppDelegate.model === self {
            AggregateBufferNotifier.shared.start()
        }
        notifyBluetoothBufferDefaultIfNeeded()
    }

    private func startObserver(sendInitialValue: Bool) {
        guard lifecycleState.acceptsAudioWork else { return }

        if let observer {
            startObserverAsync(observer, generation: observerCallbackGeneration, sendInitialValue: sendInitialValue)
            return
        }

        observerCallbackGeneration += 1
        let generation = observerCallbackGeneration
        let observer = makeObserver { [weak self] result, reason in
            Task { @MainActor in
                self?.scheduleDefaultOutputChange(
                    result,
                    reason: reason,
                    observerGeneration: generation
                )
            }
        }
        self.observer = observer

        startObserverAsync(observer, generation: generation, sendInitialValue: sendInitialValue)
    }

    private func startObserverAsync(
        _ observer: any DefaultOutputObserving,
        generation: Int,
        sendInitialValue: Bool
    ) {
        Task { @MainActor [weak self, weak observer] in
            guard let self,
                let observer
            else {
                return
            }
            do {
                try await observer.startAsync(sendInitialValue: sendInitialValue)
            } catch {
                guard self.observer === observer, self.observerCallbackGeneration == generation else { return }
                defaultOutputListenerIsRegistered = false
                statusMessage = localized("Default output observer failed: \(error.localizedDescription)")
                if lifecycleState == .waking {
                    scheduleWakeReconnectRetry(status: statusMessage)
                } else {
                    lifecycleState = .stopped
                    onboardingAudioCaptureState = .failed(message: statusMessage)
                }
                notifyModelDidChange()
                return
            }
            if self.observer === observer, self.observerCallbackGeneration == generation {
                defaultOutputListenerIsRegistered = true
                notifyModelDidChange()
            }
        }
    }

    func stop() {
        guard lifecycleState != .terminating else {
            return
        }
        processingIntent = .stopped
        stopAudioCoordination()
        scheduleEngineStop(updateMetrics: true)
        lifecycleState = .stopped
        onboardingAudioCaptureState = .idle
        statusMessage = localized("Stopped")
        notifyModelDidChange()
    }

    func selectProfile(_ id: UUID) {
        guard let profile = profileStore.profiles.first(where: { $0.id == id }) else {
            return
        }

        selectedProfileID = id
        draftProfile = profile
        notifyModelDidChange()
    }

    func activateProfile(_ id: UUID) {
        guard let profile = profileStore.profiles.first(where: { $0.id == id }),
            profile.id != activeProfile.id
        else {
            return
        }
        do {
            try apply(profile: profile)
        } catch {
            reportProfileActionFailure(error)
        }
    }

    func apply(profile: EQProfile) throws {
        var profile = profile
        profile.isBypassed = false
        try ensureProfileStoreWritable()
        if !isGloballyBypassed { try ensureCompatibleWithCurrentOutput(profile) }
        let rollback = profileRollback()
        if profileStore.profiles.first(where: { $0.id == profile.id }) != profile {
            var store = profileStore
            upsertProfile(profile, in: &store)
            try commitProfileStore(store)
        }
        latestProfileActivation = nil
        activeProfile = profile
        assignmentGeneration &+= 1
        selectedProfileID = activeProfile.id
        draftProfile = activeProfile
        synchronizeActiveProfileProcessing(rollback: rollback)
        notifyModelDidChange()
    }

    func savedProfile(_ id: UUID) throws -> EQProfile {
        guard let profile = profileStore.profiles.first(where: { $0.id == id }) else {
            throw SettingsCommandFailure(message: localized("This profile is no longer in the library."))
        }
        return profile
    }

    private func withCurrentOutput(_ outputUID: String, assign: () throws -> Void) async throws
        -> PendingProfileActivation?
    {
        assignmentGeneration &+= 1
        let generation = assignmentGeneration
        let output = await defaultOutputLookup.readDefaultOutput()
        try Task.checkCancellation()
        guard acceptsSettingsCommands else {
            throw SettingsCommandFailure(message: localized("GlassEQ is shutting down."))
        }
        guard generation == assignmentGeneration else {
            throw SettingsCommandFailure(message: localized("A newer profile change replaced this assignment."))
        }
        guard lifecycleState.acceptsAudioWork, !outputUID.isEmpty,
            let confirmedDefaultOutput, outputUID == confirmedDefaultOutput.uid,
            let output, output.matchesRenderRoute(confirmedDefaultOutput)
        else {
            throw SettingsCommandFailure(
                message: localized("The output changed. Choose a profile for the current output."))
        }
        try assign()
        return latestProfileActivation
    }

    func assignEditedProfile(_ profile: EQProfile, to outputUID: String) async throws -> PendingProfileActivation? {
        let original = try savedProfile(profile.id)
        return try await withCurrentOutput(outputUID) {
            guard try savedProfile(profile.id) == original else {
                throw SettingsCommandFailure(
                    message: localized("The saved profile changed. Review it before assigning it."))
            }
            try useForCurrentOutput(profile: profile)
        }
    }

    func setOutputAssignment(outputUID: String, profileID: UUID?) async throws -> PendingProfileActivation? {
        return try await withCurrentOutput(outputUID) {
            let profile = try savedProfile(profileID ?? profileStore.fallbackProfileID)
            try useForCurrentOutput(profile: profile, useFallback: profileID == nil)
        }
    }

    func useForCurrentOutput(profile: EQProfile, useFallback: Bool = false) throws {
        var profile = profile
        profile.isBypassed = false
        try ensureProfileStoreWritable()
        if !isGloballyBypassed { try ensureCompatibleWithCurrentOutput(profile) }
        var store = profileStore
        upsertProfile(profile, in: &store)
        let needsProcessingUpdate =
            activeProfile != profile || !isRunning || engineStartTask != nil || programmeComparison.isActive
        let rollback = profileRollback()
        store.outputMappings.removeAll { $0.outputDeviceUID == currentOutputUID }
        if !useFallback {
            store.outputMappings.append(
                OutputDeviceProfileMapping(outputDeviceUID: currentOutputUID, profileID: profile.id)
            )
        }
        try commitProfileStore(store)
        latestProfileActivation = nil
        activeProfile = profile
        selectedProfileID = profile.id
        draftProfile = profile
        if needsProcessingUpdate { synchronizeActiveProfileProcessing(rollback: rollback) }
        notifyModelDidChange()
    }

    func setBypass(_ bypass: Bool) {
        guard lifecycleState != .terminating, processingIsLicensed, licenseStopTask == nil else { return }
        let needsInitialOutput = !hasStartedAudio || !defaultOutputListenerIsRegistered
        let waitingForOutput = outputChangeTask != nil && confirmedDefaultOutput == nil
        if !bypass && !needsInitialOutput && !waitingForOutput {
            do {
                try ensureCompatibleWithCurrentOutput(activeProfile)
            } catch {
                reportProfileActionFailure(error)
                return
            }
        }
        recordGlobalBypass(bypass)
        if bypass {
            retryProfileOutputUID = nil
            processingIntent = .requested
            let wasWaking = lifecycleState == .waking
            if wasWaking { invalidatePendingOutputChange() }
            if outputChangeTask != nil {
                // Complete the pending route lookup, but hand playback back immediately.
                pendingOutputTransitionAction = .stopped
                clearProgrammeComparisonSession()
                invalidatePendingEngineStart()
                scheduleEngineStop(updateMetrics: true)
                lifecycleState = .stopped
                onboardingAudioCaptureState = .bypassed
                statusMessage = localized("Equalizer is off")
            } else {
                disableActiveProfileProcessing(updateMetrics: true, onboardingState: .bypassed)
            }
            if wasWaking || !defaultOutputListenerIsRegistered { startObserver(sendInitialValue: true) }
        } else if needsInitialOutput || waitingForOutput {
            onboardingAudioCaptureState = .pending
            statusMessage = localized("Reconnecting audio output...")
            if needsInitialOutput { start() }
        } else {
            synchronizeActiveProfileProcessing()
        }
        notifyModelDidChange()
    }

    private func recordGlobalBypass(_ bypass: Bool) {
        isGloballyBypassed = bypass
        bypassDefaults?.set(bypass, forKey: Self.bypassKey)
    }

    func playWithoutEQ() {
        if processingIsLicensed, licenseStopTask == nil {
            setBypass(true)
        } else {
            recordGlobalBypass(true)
            stop()
        }
    }

    func importProfile(format: ImportFormat, name: String, text: String) async throws -> Bool {
        try ensureProfileStoreWritable()
        statusMessage = localized("Importing \(format.rawValue)...")
        notifyModelDidChange()

        let result = await profileImportOperation(format, name, text)
        try Task.checkCancellation()
        guard lifecycleState != .terminating else {
            throw CancellationError()
        }

        do {
            let imported = try result.get()
            try addProfile(imported, name: imported.name, status: localized("Imported \(imported.name)"))
            return true
        } catch {
            statusMessage = localized("Import failed: \(error.localizedDescription)")
            notifyModelDidChange()
            throw error
        }
    }

    func importParsedProfile(_ profile: EQProfile) throws -> Bool {
        try ensureProfileStoreWritable()
        try addProfile(
            profile,
            name: profile.name,
            status: localized("Imported \(profile.name)")
        )
        return true
    }

    func setFallbackProfile(_ id: UUID) throws {
        try ensureProfileStoreWritable()
        _ = try savedProfile(id)
        guard profileStore.fallbackProfileID != id else { return }
        var store = profileStore
        store.fallbackProfileID = id
        try commitProfileStore(store)
        notifyModelDidChange()
    }

    func startProgrammeComparison(profile: EQProfile) throws {
        guard !programmeComparison.isActive else {
            return
        }
        try ensureCompatibleWithCurrentOutput(profile)
        guard isRunning,
            engineStartTask == nil,
            engineIsRunning
        else {
            throw SettingsCommandFailure(
                message: localized("Start GlassEQ before comparing the profile.")
            )
        }
        guard !profile.isBypassed else {
            throw SettingsCommandFailure(
                message: localized("Enable the profile before comparing it.")
            )
        }

        engine.setProgrammeComparisonSelection(.equalized)
        guard engine.beginProgrammeComparison(profile: profile) else {
            throw SettingsCommandFailure(
                message: localized("The audio engine could not start A/B comparison.")
            )
        }

        programmeComparison = EQProgrammeComparisonSnapshot(
            isActive: true,
            selection: .equalized
        )
        statusMessage = localized("Comparing filters off and filters on")
        startProgrammeComparisonPolling()
        notifyModelDidChange()
    }

    func selectProgrammeComparison(_ selection: EQProgrammeComparisonSelection) {
        guard programmeComparison.isActive else {
            return
        }
        programmeComparison.selection = selection
        engine.setProgrammeComparisonSelection(selection)
        notifyModelDidChange()
    }

    func stopProgrammeComparison() {
        guard programmeComparison.isActive else {
            return
        }
        engine.setProgrammeComparisonSelection(.equalized)
        clearProgrammeComparisonSession()
        if isRunning,
            engineStartTask == nil
        {
            if engine.updateDSP(profile: activeProfile) != nil {
                statusMessage = processingStatus(outputName: currentOutputName)
            } else {
                restartEngineWithActiveProfile()
            }
        }
        notifyModelDidChange()
    }

    private func startProgrammeComparisonPolling() {
        programmeComparisonTask?.cancel()
        programmeComparisonTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self,
                    self.programmeComparison.isActive
                else {
                    return
                }
                var next = self.engine.snapshotProgrammeComparison()
                next.isActive = true
                guard next != self.programmeComparison else {
                    continue
                }
                self.programmeComparison = next
                self.notifyModelDidChange()
            }
        }
    }

    private func clearProgrammeComparisonSession(
        restoringEqualizedRendererIfRunning: Bool = false
    ) {
        if restoringEqualizedRendererIfRunning,
            programmeComparison.isActive,
            case .running = engine.state
        {
            engine.setProgrammeComparisonSelection(.equalized)
        }
        programmeComparisonTask?.cancel()
        programmeComparisonTask = nil
        programmeComparison = EQProgrammeComparisonSnapshot()
    }

    func resetDiagnostics() {
        engine.resetDiagnostics()
        diagnosticsReset = ObservationStart()
        diagnosticsRecovery = SettingsAudioRecoveryDTO()
        diagnosticsHasStartedRuntime = isRunning
        diagnosticsRuntimeStart = isRunning ? diagnosticsReset : nil
        engineMetrics = engine.snapshotMetrics()
        notifyModelDidChange()
    }

    private func recordDiagnosticsRuntimeStart(
        latencyMetadata: AudioEngineLatencyMetadata?
    ) {
        if diagnosticsHasStartedRuntime {
            diagnosticsRecovery.runtimeRebuilds &+= 1
        }
        diagnosticsHasStartedRuntime = true
        diagnosticsRuntimeStart = ObservationStart()
        diagnosticsLatencyMetadata = latencyMetadata
    }

    private func recordDiagnosticsRuntimeStop() {
        diagnosticsRuntimeStart = nil
        diagnosticsLatencyMetadata = nil
    }

    private func recordAutomaticRecovery(_ reason: SettingsAudioRecoveryReason) {
        diagnosticsRecovery.automaticRecoveries &+= 1
        diagnosticsRecovery.lastReason = reason
        diagnosticsRecovery.lastRecoveryAt = Date()
    }

    #if DEBUG
        var rejectStartupForTesting = false {
            didSet { engine.setRejectProtectedStartupForTesting(rejectStartupForTesting) }
        }

        func simulateRenderStallForTesting() {
            guard isRunning,
                engineStartTask == nil
            else {
                return
            }
            engine.simulateRenderStallForTesting()
            statusMessage = localized("Debug: render heartbeat frozen for watchdog test")
            notifyModelDidChange()
        }
    #endif

    @discardableResult
    private func addProfile(
        _ profile: EQProfile, name: String, isCopy: Bool = false, status: String? = nil
    ) throws -> EQProfile {
        try ensureProfileStoreWritable()
        var profile = profile
        profile.id = UUID()
        profile.isBypassed = false
        profile.name = uniqueProfileName(name, isCopy: isCopy)
        var store = profileStore
        store.profiles.append(profile)
        try commitProfileStore(store)
        selectedProfileID = profile.id
        draftProfile = profile
        if let status {
            statusMessage = status
        }
        notifyModelDidChange()
        return profile
    }

    func createProfile(kind: SettingsProfileKind) throws {
        switch kind {
        case .graphic10:
            try addProfile(.flatGraphic10, name: localized("New 10-Band"), status: localized("Created New 10-Band"))
        case .graphic31:
            try addProfile(.flatGraphic31, name: localized("New 31-Band"), status: localized("Created New 31-Band"))
        case .parametric:
            var profile = EQProfile.flatParametric
            profile.filters = [
                EQFilter(kind: .peak, frequency: 1_000, gainDB: 0, q: 1)
            ]
            try addProfile(profile, name: localized("New Parametric"), status: localized("Created New Parametric"))
        case .convolution:
            try addProfile(
                .flatConvolution,
                name: localized("New Convolution"),
                status: localized("Created New Convolution")
            )
        }
    }

    func duplicateProfile(id: UUID) throws {
        try ensureProfileStoreWritable()
        guard let source = profileStore.profiles.first(where: { $0.id == id }) else {
            throw SettingsCommandFailure(
                message: localized("The selected profile no longer exists. Refresh settings and try again."))
        }
        try addProfile(source, name: source.name, isCopy: true, status: localized("Duplicated \(source.name)"))
    }

    func deleteProfile(id: UUID) throws {
        try ensureProfileStoreWritable()
        guard let deletedIndex = profileStore.profiles.firstIndex(where: { $0.id == id }) else {
            throw SettingsCommandFailure(
                message: localized("The selected profile no longer exists. Refresh settings and try again."))
        }
        guard profileStore.profiles.count > 1 else {
            throw SettingsCommandFailure(message: localized("At least one profile is required."))
        }
        guard id != activeProfile.id,
            id != confirmedEngineProfileState.profile()?.id
        else {
            throw SettingsCommandFailure(
                message: localized("Switch to another profile before deleting the active profile"))
        }

        var store = profileStore
        store.profiles.removeAll { $0.id == id }
        store.outputMappings.removeAll { $0.profileID == id }
        if store.fallbackProfileID == id {
            store.fallbackProfileID = activeProfile.id
        }

        try commitProfileStore(store)
        if selectedProfileID == id {
            draftProfile = store.profiles[min(deletedIndex, store.profiles.count - 1)]
            selectedProfileID = draftProfile.id
        }
        statusMessage = localized("Deleted profile")
        notifyModelDidChange()
    }

    private func uniqueProfileName(_ name: String, isCopy: Bool) -> String {
        // Preserve the supplied spelling for validation even if a shorter, canonically equivalent name exists.
        guard name.utf8.count <= ProfilePersistence.maxProfileNameUTF8Bytes else { return name }
        let existing = Set(profileStore.profiles.map(\.name))
        var index = 1
        while true {
            let candidate = ProfilePersistence.boundedProfileName(name) { base in
                let label = isCopy ? localized("\(base) Copy") : base
                let numbered = index == 1 ? label : localized("\(label) \(index)")
                return base.isEmpty ? numbered.trimmingCharacters(in: .whitespacesAndNewlines) : numbered
            }
            if !existing.contains(candidate) { return candidate }
            index += 1
        }
    }

    func upsertProfile(_ profile: EQProfile, in store: inout ProfileStore) {
        if let index = store.profiles.firstIndex(where: { $0.id == profile.id }) {
            store.profiles[index] = profile
        } else {
            store.profiles.append(profile)
        }
    }

    private func reportProfileActionFailure(_ error: Error) {
        statusMessage = localized("Profile action failed: \(error.localizedDescription)")
        notifyModelDidChange()
    }

    private func ensureCompatibleWithCurrentOutput(_ profile: EQProfile) throws {
        if let message = impulseResponseCompatibilityFailureMessage(profile) {
            throw SettingsCommandFailure(message: message)
        }
    }

    private func impulseResponseCompatibilityFailureMessage(_ profile: EQProfile) -> String? {
        let processingSampleRate = processingSampleRateForSettings()
        guard
            let mismatch = profile.incompatibleImpulseResponse(
                at: processingSampleRate, outputChannelCount: currentOutputChannelCount
            )
        else { return nil }
        guard processingSampleRate.isFinite,
            processingSampleRate > 0
        else {
            return localized(
                "\(profile.name) uses an imported impulse response, but GlassEQ has not measured the current DSP sample rate yet. Select a non-impulse-response profile to start this output first."
            )
        }

        let sourceRate = ImpulseResponseSource.sampleRateLabel(mismatch.sourceRate)
        let outputRate = ImpulseResponseSource.sampleRateLabel(processingSampleRate)
        return localized(
            "\(profile.name) uses a \(sourceRate) impulse response, but the current DSP runs at \(outputRate). Choose a matching output or import an impulse response at this sample rate."
        )
    }

    private func profileRollback() -> ProfileRollback {
        ProfileRollback(
            profileStore: profileStore,
            activeProfile: activeProfile,
            selectedProfileID: selectedProfileID,
            draftProfile: draftProfile
        )
    }

    private func restartEngineWithActiveProfile(rollback: ProfileRollback? = nil) {
        guard lifecycleState.acceptsAudioWork,
            lifecycleState != .waking,
            pendingOutputTransitionAction != .stopped
        else {
            return
        }

        if let message = impulseResponseCompatibilityFailureMessage(activeProfile) {
            disableActiveProfileProcessing(
                updateMetrics: true,
                onboardingState: .incompatibleProfile(message: message)
            )
            statusMessage = message
            notifyModelDidChange()
            return
        }

        statusMessage = localized("Reconnecting audio output...")
        scheduleEngineWork(.restart, rollback: rollback)
        notifyModelDidChange()
    }

    private var observesOutputUntilRetry: Bool {
        if case .permissionDenied = onboardingAudioCaptureState, needsMenuRecovery { return true }
        return processingIntent.awaitsRetry
    }

    private func followOutputWhileAwaitingRetry(_ result: Result<AudioOutputDevice, Error>) -> Bool {
        guard observesOutputUntilRetry else { return false }
        switch result {
        case .success(let output): followDefaultOutput(output)
        case .failure: observedDefaultOutput = nil
        }
        notifyModelDidChange()
        return true
    }

    private func scheduleDefaultOutputChange(
        _ result: Result<AudioOutputDevice, Error>,
        reason: DefaultOutputDeviceChangeReason,
        observerGeneration: Int
    ) {
        // Observer callbacks can arrive after stop/sleep/restart; the generation gates them to
        // the observer instance that is currently allowed to drive engine state.
        guard observerGeneration == observerCallbackGeneration,
            lifecycleState.acceptsAudioWork
        else {
            return
        }
        let previousConfirmedUID = confirmedDefaultOutput?.uid
        observedDefaultOutput = try? result.get()
        if isGloballyBypassed, lifecycleState == .waking, case .failure = result {
            // A fresh device lookup cannot confirm that the observer attached its device listeners.
            handleDefaultOutputChange(result)
            return
        }
        if followOutputWhileAwaitingRetry(result) { return }
        if case .success(let output) = result, refreshOutputDuringMismatchMute(output) { return }
        var shouldNotify = previousConfirmedUID != confirmedDefaultOutput?.uid
        defer { if shouldNotify { notifyModelDidChange() } }
        if !reason.requiresFreshAudioGraph,
            case .success(let output) = result,
            let lastHandledDefaultOutput,
            lastHandledDefaultOutput.matchesRenderRoute(output),
            lastHandledDefaultOutput.bufferFrameSize == output.bufferFrameSize,
            lastHandledDefaultOutput.transportType == output.transportType,
            isRunning || engineStartTask != nil
        {
            guard outputChangeTask != nil else {
                return
            }
            if pendingOutputTransitionAction != .stopped {
                let shouldResumeOutput = pendingOutputTransitionAction == .muted
                invalidatePendingOutputChange()
                if isRunning {
                    if shouldResumeOutput {
                        engineWorkExecutor.enqueue { [engine] in engine.resumeOutputAfterCancelledTransition() }
                    }
                    statusMessage = processingStatus(outputName: output.name)
                    onboardingAudioCaptureState = .running(outputName: output.name)
                    startAggregateStabilityMonitoring()
                    shouldNotify = true
                }
                return
            }
        }

        outputChangeGeneration += 1
        outputChangeTask?.cancel()
        let transition = requiredTransition(for: result, reason: reason)
        switch transition {
        case .stopped where pendingOutputTransitionAction != .stopped:
            suspendForOutputSettlement()
        case .muted where pendingOutputTransitionAction == .none:
            pendingOutputTransitionAction = .muted
            onboardingAudioCaptureState = .pending
            engineWorkExecutor.enqueue { [engine] in engine.muteOutputForTransition() }
        default:
            break
        }
        let settlingDelay = outputChangeSettlingDelay(
            for: result,
            transitionAction: pendingOutputTransitionAction
        )
        if transition != .none {
            statusMessage = outputChangeStatusMessage(for: result)
            shouldNotify = true
        }
        let sleep = timing.outputChangeSleep
        outputChangeTask = Task { @MainActor [weak self] in
            try? await sleep(settlingDelay)
            guard !Task.isCancelled,
                let self, self.observerCallbackGeneration == observerGeneration,
                self.lifecycleState.acceptsAudioWork
            else {
                return
            }

            self.outputChangeTask = nil
            self.pendingOutputTransitionAction = .none
            let settledResult = Result { try self.defaultOutputLookup.defaultOutputDevice() }
            self.handleDefaultOutputChange(settledResult)
        }
    }

    private func suspendForOutputSettlement() {
        pendingOutputTransitionAction = .stopped
        lifecycleState = .stopped
        onboardingAudioCaptureState = .pending
        invalidatePendingEngineStart()
        scheduleRendererSuspension()
    }

    private func requiredTransition(
        for result: Result<AudioOutputDevice, Error>, reason: DefaultOutputDeviceChangeReason
    ) -> PendingOutputTransitionAction {
        guard pendingMismatchMute == nil, !isGloballyBypassed,
            isRunning || engineStartTask != nil || engineStateNeedsStop
        else { return .none }
        if reason.requiresFreshAudioGraph { return .stopped }
        guard case .success(let output) = result else { return engineStartTask == nil ? .none : .stopped }
        if engineStartTask != nil {
            let uid = pendingEngineStartOutput?.uid ?? currentOutputUID
            let rate = pendingEngineStartOutput?.nominalSampleRate ?? currentOutputSampleRate
            if output.uid != uid || output.nominalSampleRate != rate { return .stopped }
        }
        guard !currentOutputUID.isEmpty else { return .none }
        if output.uid != currentOutputUID { return .muted }
        if output.nominalSampleRate != currentOutputSampleRate || output.outputChannelCount != currentOutputChannelCount
        {
            return .stopped
        }
        return .none
    }

    private func outputChangeStatusMessage(for result: Result<AudioOutputDevice, Error>) -> String {
        guard case .success(let output) = result else {
            return localized("Audio output changed; rebuilding...")
        }
        if output.uid == currentOutputUID {
            return localized("Audio output format changed; rebuilding...")
        }
        return localized("Audio output changed; rebuilding...")
    }

    private func outputChangeSettlingDelay(
        for result: Result<AudioOutputDevice, Error>,
        transitionAction: PendingOutputTransitionAction
    ) -> Duration {
        if let override = timing.outputChangeSettlingDelayOverride {
            return override
        }

        if transitionAction == .stopped {
            return OutputChangeReconnectPolicy.formatChangeDelay
        }
        guard case .success = result else {
            return OutputChangeReconnectPolicy.fallbackDelay
        }
        return OutputChangeReconnectPolicy.routeSwitchDelay
    }

    private func refreshCurrentOutputMetadata(from output: AudioOutputDevice) {
        diagnosticsTransportType = output.transportType
        currentOutputName = output.name
        if currentOutputUID != output.uid { outputIdentityRevision += 1 }
        currentOutputUID = output.uid
        currentOutputSampleRate = output.nominalSampleRate
        currentOutputChannelCount = output.outputChannelCount
        currentOutputBufferFrameSize = output.bufferFrameSize
    }

    private func followDefaultOutput(_ output: AudioOutputDevice) {
        let preservedOutputUID = observesOutputUntilRetry ? currentOutputUID : retryProfileOutputUID
        if output.uid != preservedOutputUID {
            retryProfileOutputUID = nil
            activeProfile = profileStore.profile(forOutputUID: output.uid)
            selectedProfileID = activeProfile.id
            draftProfile = activeProfile
        }
        recordDefaultOutput(output)
    }

    private func refreshOutputDuringMismatchMute(_ output: AudioOutputDevice) -> Bool {
        guard let acquisition = pendingMismatchMute, acquisition.owns(output) else { return false }

        // The outstanding suspension already owns this device's graph. Keep the latest format
        // and selection for its completion, including a format that now fits the selected impulse.
        invalidatePendingOutputChange()
        recordDefaultOutput(output)
        pendingMismatchMute?.output = output
        if acquisition.output?.matchesRenderRoute(output) != true, acquisition.synchronization == nil {
            pendingMismatchMute?.synchronization = (nil, false)
        }
        notifyModelDidChange()
        return true
    }

    private func recordDefaultOutput(_ output: AudioOutputDevice) {
        observedDefaultOutput = output
        lastHandledDefaultOutput = output
        refreshCurrentOutputMetadata(from: output)
    }

    private func handleDefaultOutputChange(_ result: Result<AudioOutputDevice, Error>) {
        guard lifecycleState.acceptsAudioWork else { return }
        if followOutputWhileAwaitingRetry(result) { return }

        clearProgrammeComparisonSession(restoringEqualizedRendererIfRunning: true)
        let rollback = profileRollback()
        switch result {
        case .success(let output):
            if refreshOutputDuringMismatchMute(output) { return }
            pendingMismatchMute = nil
            followDefaultOutput(output)

            if isGloballyBypassed {
                disableActiveProfileProcessing(
                    updateMetrics: false,
                    onboardingState: .bypassed
                )
            } else if let message = impulseResponseCompatibilityFailureMessage(activeProfile) {
                disableActiveProfileProcessing(
                    updateMetrics: false,
                    onboardingState: .incompatibleProfile(message: message)
                )
                statusMessage = message
            } else {
                scheduleEngineStart(output: output, rollback: rollback)
            }
        case .failure(let error):
            if lifecycleState != .waking {
                invalidatePendingEngineStart()
                if !isGloballyBypassed { scheduleRendererSuspension() }
            }
            reportUnavailableDefaultOutput(error)
        }
        notifyModelDidChange()
    }

    private func reportUnavailableDefaultOutput(_ error: Error) {
        observedDefaultOutput = nil
        diagnosticsTransportType = nil
        diagnosticsLatencyMetadata = nil
        lastHandledDefaultOutput = nil
        if lifecycleState == .waking {
            scheduleWakeReconnectRetry(
                status: localized("Waiting for audio output after wake: \(error.localizedDescription)"))
            return
        }
        lifecycleState = .stopped
        statusMessage = localized("Default output unavailable: \(error.localizedDescription)")
        onboardingAudioCaptureState = .failed(message: statusMessage)
    }

    private func scheduleEngineWork(_ work: EngineWork, rollback: ProfileRollback? = nil) {
        guard lifecycleState.acceptsAudioWork else { return }
        // Every tap start passes through here, so this alone guarantees a non-permitting license
        // never starts the tap. The earlier gates exist to leave coherent status behind.
        guard !isGloballyBypassed else { return }
        guard processingIsLicensed else {
            blockProcessingForLicense()
            return
        }

        guard !processingIntent.awaitsRetry, licenseStopTask == nil else { return }
        guard !deferProfileSynchronizationDuringMismatchMute(rollback: rollback) else { return }
        if programmeComparison.isActive {
            clearProgrammeComparisonSession(restoringEqualizedRendererIfRunning: true)
        }
        processingIntent = .requested
        engineStartGeneration += 1
        let generation = engineStartGeneration
        onboardingAudioCaptureState = .pending
        pauseEngineMonitoring()
        engineStartTask?.cancel()
        pendingEngineStartOutput = work.output

        let engine = engine
        let defaultOutputLookup = defaultOutputLookup
        let profile = activeProfile
        let previousProfile = rollback?.activeProfile
        let failedAttempt = rollback.map {
            FailedEngineProfileAttempt(previous: $0, attempted: profileRollback(), generation: saveGeneration)
        }
        let confirmedEngineProfileState = confirmedEngineProfileState
        let expectedOutput = lastHandledDefaultOutput
        let bufferSelections = aggregateBufferPolicyStore.selectionSnapshot()
        let workTask = engineWorkExecutor.enqueue {
            Self.performEngineWork(
                work,
                profile: profile,
                previousProfile: previousProfile,
                failedAttempt: failedAttempt,
                confirmedState: confirmedEngineProfileState,
                engine: engine,
                defaultOutputLookup: defaultOutputLookup,
                expectedOutput: expectedOutput,
                bufferSelections: bufferSelections
            )
        }

        let activation = isRunning && rollback != nil ? PendingProfileActivation() : nil
        latestProfileActivation = activation
        engineStartTask = Task { @MainActor [weak self] in
            defer { activation?.result.continuation.finish() }
            let result = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            guard !Task.isCancelled else {
                self?.cleanupCancelledEngineWork(result, generation: generation)
                return
            }
            self?.completeEngineWork(result, generation: generation)
            if let activation, let self {
                switch result {
                case .running(_, .retained), .failure:
                    activation.result.continuation.yield(.failure(SettingsCommandFailure(message: self.statusMessage)))
                case .running(_, .applied):
                    activation.result.continuation.yield(.success(()))
                case .routeChanged, .cancelled:
                    break
                }
            }
        }
    }

    final class PendingProfileActivation: Sendable {
        fileprivate let result = AsyncStream<Result<Void, SettingsCommandFailure>>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
    }

    @discardableResult
    func confirmProfileActivation(_ activation: PendingProfileActivation) async throws
        -> SettingsProfileActivationOutcome
    {
        // Closing Settings cancels only the wait for the outcome. The engine owns its work.
        var outcomes = activation.result.stream.makeAsyncIterator()
        let result = await outcomes.next()
        try Task.checkCancellation()
        guard activation === latestProfileActivation, let result else { return .superseded }
        try result.get()
        return .applied
    }

    private func scheduleEngineStart(
        output: AudioOutputDevice,
        rollback: ProfileRollback? = nil,
        aggregateBufferFrameSize requestedFrameSize: UInt32? = nil
    ) {
        let frameSize =
            requestedFrameSize
            ?? (try? engine.aggregateRouteFingerprint(for: output)).map {
                aggregateBufferFrameSize(for: $0, isBluetooth: output.isBluetoothTransport)
            }
            ?? AggregateBufferPolicyStore.defaultFrameSize(isBluetooth: output.isBluetoothTransport)
        scheduleEngineWork(.start(output: output, frameSize: frameSize), rollback: rollback)
    }

    private var currentOutputIsBluetooth: Bool {
        diagnosticsTransportType == kAudioDeviceTransportTypeBluetooth
            || diagnosticsTransportType == kAudioDeviceTransportTypeBluetoothLE
    }

    private func aggregateBufferSelection(
        for route: AggregateAudioRouteFingerprint,
        isBluetooth: Bool? = nil
    ) -> AggregateBufferSelection {
        aggregateBufferPolicyStore.selection(
            for: route,
            isBluetooth: isBluetooth ?? currentOutputIsBluetooth
        )
    }

    private func aggregateBufferFrameSize(
        for route: AggregateAudioRouteFingerprint,
        isBluetooth: Bool
    ) -> UInt32 {
        let selection = aggregateBufferSelection(for: route, isBluetooth: isBluetooth)
        guard let fixedBufferRecovery, fixedBufferRecovery.matches(route: route, selection: selection) else {
            return selection.frameSize
        }
        return fixedBufferRecovery.session.runtimeFrameSize
    }

    private func clearFixedBufferRecoveryAndRestorePreference() {
        guard let fixedBufferRecovery else {
            return
        }
        let preferredFrameSize = fixedBufferRecovery.preferredFrameSize
        self.fixedBufferRecovery = nil
        let engine = engine
        engineWorkExecutor.enqueue {
            engine.setPreferredAggregateBufferFrameSize(preferredFrameSize)
        }
    }

    private var outputForBufferRebuild: AudioOutputDevice? {
        if let pendingEngineStartOutput { return pendingEngineStartOutput }
        if case .running(let output) = engine.state { return output }
        return lastHandledDefaultOutput
    }

    private func synchronizeActiveProfileProcessing(rollback: ProfileRollback? = nil, rebuildBuffer: Bool = false) {
        // A new active profile replaces whatever the comparison was returning to.
        clearProgrammeComparisonSession(restoringEqualizedRendererIfRunning: true)
        guard lifecycleState.acceptsAudioWork else { return }

        guard !processingWasStopped, !isGloballyBypassed, !processingIntent.awaitsRetry else { return }

        guard pendingOutputTransitionAction != .stopped else {
            return
        }

        guard processingIsLicensed else {
            blockProcessingForLicense()
            return
        }

        guard !deferProfileSynchronizationDuringMismatchMute(rollback: rollback, rebuildBuffer: rebuildBuffer)
        else { return }

        if let message = impulseResponseCompatibilityFailureMessage(activeProfile) {
            disableActiveProfileProcessing(
                updateMetrics: true,
                onboardingState: .incompatibleProfile(message: message)
            )
            statusMessage = message
            return
        }

        if rebuildBuffer, let output = outputForBufferRebuild {
            fixedBufferRecovery = nil
            pendingAggregateBufferIncrease = nil
            scheduleEngineStart(output: output, rollback: rollback)
            return
        }
        if engineStartTask != nil {
            if let output = pendingEngineStartOutput {
                scheduleEngineStart(output: output, rollback: rollback)
            } else {
                scheduleEngineWork(.restart, rollback: rollback)
            }
            return
        }
        guard lifecycleState != .waking else { return }

        startObserver(sendInitialValue: false)
        if isRunning, engine.updateDSP(profile: activeProfile) != nil {
            confirmedEngineProfileState.confirm(activeProfile)
            statusMessage = processingStatus(outputName: currentOutputName)
            onboardingAudioCaptureState = .running(outputName: currentOutputName)
        } else {
            restartEngineWithActiveProfile(rollback: rollback)
        }
    }

    private func disableActiveProfileProcessing(
        updateMetrics: Bool,
        onboardingState: OnboardingAudioCaptureState
    ) {
        clearProgrammeComparisonSession()
        if pendingOutputTransitionAction == .muted {
            suspendForOutputSettlement()
            return
        }
        let shouldStop = isRunning || engineStartTask != nil || pendingRendererSuspensions > 0 || engineStateNeedsStop
        invalidatePendingOutputChange()
        invalidatePendingEngineStart()
        renderWatchdog.reset()
        if case .incompatibleProfile = onboardingState {
            scheduleRendererSuspension(forProfileMismatch: true)
        } else if shouldStop {
            scheduleEngineStop(updateMetrics: updateMetrics)
        }
        lifecycleState = .stopped
        onboardingAudioCaptureState = onboardingState
        wakeReconnectAttempts = 0
        statusMessage = localized("Equalizer is off")
    }

    private(set) var engineIsHoldingMute = false
    var retryPlayback: RetryPlayback? {
        guard lifecycleState == .stopped, processingIsLicensed, licenseStopTask == nil else { return nil }
        if case .awaitingRetry(_, .handedBack) = processingIntent { return .handedBack }
        return engineIsHoldingMute && onboardingAudioCaptureState.isFailure ? .muted : nil
    }
    var processingWasStopped: Bool { hasStartedAudio && processingIntent == .stopped }

    private var engineStateNeedsStop: Bool {
        switch engine.state {
        case .running, .failed:
            return true
        case .stopped:
            return engine.holdsProcessingMute
        }
    }

    private func deferProfileSynchronizationDuringMismatchMute(
        rollback: ProfileRollback?, rebuildBuffer: Bool = false
    ) -> Bool {
        guard pendingMismatchMute != nil else { return false }
        pendingMismatchMute?.synchronization = (rollback, rebuildBuffer)
        return true
    }

    private func scheduleRendererSuspension(forProfileMismatch: Bool = false) {
        guard processingIsLicensed else { return }
        if forProfileMismatch { pendingMismatchMute = .init(output: observedDefaultOutput ?? outputForBufferRebuild) }
        pendingRendererSuspensions += 1
        recordDiagnosticsRuntimeStop()
        let engine = engine
        let generation = engineStartGeneration
        let confirmedState = confirmedEngineProfileState
        let task = engineWorkExecutor.enqueue {
            confirmedState.confirm(nil)
            return Result { try engine.suspendRenderer() }
        }
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self else { return }
            self.pendingRendererSuspensions -= 1
            guard self.engineStartGeneration == generation else { return }
            switch result {
            case .failure(let error):
                if forProfileMismatch { self.pendingMismatchMute = nil }
                self.statusMessage = self.audioEngineStatusMessage(error)
                if case .incompatibleProfile = self.onboardingAudioCaptureState {
                    self.onboardingAudioCaptureState = self.onboardingAudioFailureState(
                        for: error, message: self.statusMessage)
                    if forProfileMismatch { self.recordRetryFailure(playback: .handedBack) }
                }
            case .success where forProfileMismatch:
                await self.finishProfileMismatchMute(generation: generation)
            case .success:
                break
            }
            self.notifyModelDidChange()
        }
    }

    private func finishProfileMismatchMute(generation: Int) async {
        guard pendingMismatchMute?.synchronization != nil else {
            pendingMismatchMute = nil
            return
        }
        let current = await defaultOutputLookup.readDefaultOutput()
        guard generation == engineStartGeneration else { return }
        let request = pendingMismatchMute
        pendingMismatchMute = nil
        guard let request, let synchronization = request.synchronization,
            outputChangeTask == nil, processingIntent == .requested, processingIsLicensed,
            case .incompatibleProfile = onboardingAudioCaptureState
        else { return }
        guard let current else {
            reportUnavailableDefaultOutput(AudioDeviceAvailabilityError.noDefaultOutput)
            return
        }
        guard request.owns(current), confirmedDefaultOutput?.uid == current.uid else {
            scheduleDefaultOutputChange(
                .success(current), reason: .defaultOutputDevice, observerGeneration: observerCallbackGeneration)
            return
        }
        recordDefaultOutput(current)
        if let message = impulseResponseCompatibilityFailureMessage(activeProfile) {
            onboardingAudioCaptureState = .incompatibleProfile(message: message)
            statusMessage = message
            return
        }
        synchronizeActiveProfileProcessing(
            rollback: synchronization.rollback, rebuildBuffer: synchronization.rebuildBuffer)
    }

    private func scheduleEngineStop(updateMetrics: Bool) {
        // Once queued, handback runs even if the license renews before HAL finishes stopping.
        switch processingIntent {
        case .awaitingRetry(let reason, .muted):
            processingIntent = .awaitingRetry(reason, .handedBack)
            guard pendingRendererSuspensions > 0 || engineStateNeedsStop else { return }
        case .awaitingRetry(_, .handedBack):
            return
        default:
            break
        }
        recordDiagnosticsRuntimeStop()
        let stopTask = enqueueEngineStop()
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let metrics = await stopTask.value
            engineIsHoldingMute = engine.holdsProcessingMute
            if updateMetrics {
                engineMetrics = metrics
                notifyModelDidChange()
            }
        }
    }

    private func pauseEngineMonitoring() {
        renderWatchdogTask?.cancel()
        renderWatchdogTask = nil
        renderWatchdog.pause()
        aggregateStabilityTask?.cancel()
        aggregateStabilityTask = nil
    }

    private func enqueueEngineStop() -> Task<AudioEngineMetrics, Never> {
        let engine = engine
        let confirmedEngineProfileState = confirmedEngineProfileState
        return engineWorkExecutor.enqueue {
            engine.stop()
            confirmedEngineProfileState.confirm(nil)
            return engine.snapshotMetrics()
        }
    }

    nonisolated private static func performEngineWork(
        _ work: EngineWork,
        profile: EQProfile,
        previousProfile: EQProfile?,
        failedAttempt: FailedEngineProfileAttempt?,
        confirmedState: ConfirmedEngineProfileState,
        engine: any AudioEngineControlling,
        defaultOutputLookup: any DefaultOutputLookingUp,
        expectedOutput: AudioOutputDevice?,
        bufferSelections: [AggregateAudioRouteFingerprint: AggregateBufferSelection]
    ) -> EngineWorkResult {
        var attemptedOutput: AudioOutputDevice?
        do {
            let output: AudioOutputDevice
            let frameSize: UInt32?
            switch work {
            case .start(let requested, let size):
                output = requested
                frameSize = size
            case .recoverRenderStall(let requested, let size):
                attemptedOutput = requested
                try engine.suspendRenderer()
                confirmedState.confirm(nil)
                output = requested
                frameSize = size
            case .restart:
                if case .running(let current) = engine.state {
                    output = current
                    frameSize = nil
                } else {
                    output = try defaultOutputLookup.defaultOutputDevice()
                    guard expectedOutput?.matchesRenderRoute(output) == true else {
                        return .routeChanged(output)
                    }
                    guard !Task.isCancelled else {
                        confirmedState.recordCancelledAttempt(failedAttempt)
                        return .cancelled
                    }
                    let route = try? engine.aggregateRouteFingerprint(for: output)
                    let selection = route.flatMap { bufferSelections[$0] }
                    let minimum = AggregateBufferPolicyStore.defaultFrameSize(isBluetooth: output.isBluetoothTransport)
                    frameSize = selection?.mode.fixedFrameSize ?? max(selection?.automaticFrameSize ?? minimum, minimum)
                }
            }

            guard !Task.isCancelled else {
                confirmedState.recordCancelledAttempt(failedAttempt)
                return .cancelled
            }
            attemptedOutput = output
            do {
                if let frameSize {
                    engine.setPreferredAggregateBufferFrameSize(frameSize)
                    try engine.start(output: output, profile: profile)
                } else {
                    try engine.update(profile: profile)
                }
            } catch {
                guard case .running(let activeOutput) = engine.state else { throw error }
                switch work {
                case .start:
                    guard activeOutput.matchesRenderRoute(output) else {
                        try engine.suspendRenderer()
                        confirmedState.confirm(nil)
                        throw error
                    }
                case .restart where frameSize == nil:
                    break
                case .restart, .recoverRenderStall:
                    throw error
                }
                let retainedProfile = confirmedState.reconciliation(after: failedAttempt, fallback: previousProfile)
                return .running(activeOutput, .retained(retainedProfile))
            }
            let activeOutput: AudioOutputDevice
            if case .running(let current) = engine.state {
                activeOutput = current
            } else if frameSize != nil {
                activeOutput = output
            } else {
                let unavailable = SettingsCommandFailure(message: localized("Default output unavailable"))
                return .failure(unavailable, attemptedOutput)
            }
            confirmedState.confirm(profile)
            return .running(activeOutput, .applied(engine.snapshotLatencyMetadata()))
        } catch AudioDeviceAvailabilityError.defaultOutputChanged(let current) {
            confirmedState.confirm(nil)
            return .routeChanged(current)
        } catch {
            switch engine.state {
            case .running:
                break
            case .stopped, .failed:
                confirmedState.confirm(nil)
            }
            return .failure(error, attemptedOutput)
        }
    }

    private func cleanupCancelledEngineWork(_ result: EngineWorkResult, generation: Int) {
        // Cancellation is cooperative: the detached worker may finish `engine.start` after this
        // model has already moved on. Never let a stale worker stop the shared engine while a
        // newer generation is pending or running; only clean up if the app's current intent is no
        // running engine at all.
        guard generation != engineStartGeneration,
            engineStartTask == nil,
            pendingOutputTransitionAction != .stopped
        else {
            return
        }
        guard case .running(_, .applied) = result else {
            return
        }
        guard
            lifecycleState == .stopped
                || lifecycleState == .terminating
        else {
            return
        }
        if lifecycleState == .stopped, processingIntent.needsProtection, !isGloballyBypassed, processingIsLicensed {
            scheduleRendererSuspension()
        } else {
            scheduleEngineStop(updateMetrics: lifecycleState == .stopped)
        }
    }

    private func notifyBluetoothBufferDefaultIfNeeded() {
        guard OnboardingState.isComplete,
            lifecycleState == .running,
            currentOutputIsBluetooth
        else {
            return
        }
        aggregateBufferNotifier?.notifyBluetoothBufferDefault()
    }

    private func completeEngineWork(_ result: EngineWorkResult, generation: Int) {
        guard generation == engineStartGeneration,
            lifecycleState.acceptsAudioWork
        else {
            return
        }

        engineStartTask = nil
        pendingEngineStartOutput = nil

        switch result {
        case .running(let output, let profile):
            retryProfileOutputUID = nil
            refreshCurrentOutputMetadata(from: output)
            activeAggregateRoute = try? engine.aggregateRouteFingerprint(for: output)
            clearFixedBufferRecoveryIfRouteChanged()
            lifecycleState = .running
            onboardingAudioCaptureState = .running(outputName: output.name)
            wakeReconnectAttempts = 0
            switch profile {
            case .applied(let latencyMetadata):
                recordDiagnosticsRuntimeStart(latencyMetadata: latencyMetadata)
                statusMessage = processingStatus(outputName: output.name)
                completePendingAggregateBufferIncreaseIfNeeded(output: output)
            case .retained(let reconciliation):
                if let reconciliation {
                    restoreEngineProfileReconciliation(reconciliation)
                    confirmedEngineProfileState.acknowledge(reconciliation)
                }
                statusMessage = localized(
                    "Profile change was not applied; audio is still running with \(activeProfile.name).")
                pendingAggregateBufferIncrease = nil
            }
            notifyBluetoothBufferDefaultIfNeeded()
            startAggregateStabilityMonitoring()
            startRenderWatchdog()
        case .routeChanged(let output):
            if currentOutputUID.isEmpty {
                handleDefaultOutputChange(.success(output))
            } else {
                scheduleDefaultOutputChange(
                    .success(output),
                    reason: currentOutputUID == output.uid ? .streamConfiguration : .defaultOutputDevice,
                    observerGeneration: observerCallbackGeneration)
            }
            return
        case .failure(let error, let attemptedOutput):
            if let attemptedOutput {
                refreshCurrentOutputMetadata(from: attemptedOutput)
            }
            if lifecycleState == .waking {
                scheduleWakeReconnectRetry(status: audioEngineStatusMessage(error))
                return
            }
            lifecycleState = .stopped
            recordDiagnosticsRuntimeStop()
            activeAggregateRoute = nil
            pendingAggregateBufferIncrease = nil
            statusMessage = audioEngineStatusMessage(error)
            onboardingAudioCaptureState = onboardingAudioFailureState(
                for: error,
                message: statusMessage
            )
            renderWatchdog.pause()
        case .cancelled:
            return
        }
        notifyModelDidChange()
    }

    private func clearFixedBufferRecoveryIfRouteChanged() {
        guard let fixedBufferRecovery else { return }
        let selection = aggregateBufferSelection(for: fixedBufferRecovery.route)
        if activeAggregateRoute != fixedBufferRecovery.route
            || !fixedBufferRecovery.matches(route: fixedBufferRecovery.route, selection: selection)
        {
            self.fixedBufferRecovery = nil
        }
    }

    private func startAggregateStabilityMonitoring() {
        aggregateStabilityTask?.cancel()
        aggregateStabilityTask = nil
        guard let route = activeAggregateRoute, case .running(let output) = engine.state else { return }
        let protectedHeadset = output.requiresHeadsetClockQualification
        let selection = aggregateBufferSelection(for: route)
        let engineGeneration = engineStartGeneration
        let outputGeneration = outputChangeGeneration
        let settlingDelay = timing.aggregateStabilitySettlingDelay
        let cleanSessionDuration = timing.aggregateCleanSessionDuration
        aggregateStabilityTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: settlingDelay)
            guard let self,
                !Task.isCancelled,
                self.aggregateRouteIsSettled(
                    route,
                    engineGeneration: engineGeneration,
                    outputGeneration: outputGeneration
                )
            else {
                return
            }
            let initialMetrics = self.engine.snapshotMetrics()
            var qualifyingBaseline = protectedHeadset ? 0 : initialMetrics.qualifyingPairedTimestampDiscontinuities
            var deadlineBaseline = initialMetrics.renderDeadlineMisses
            var deadlineBurstDetector = AudioRenderDeadlineBurstDetector()
            var cleanSessionDeadline: ContinuousClock.Instant? = .now + cleanSessionDuration
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled,
                    self.aggregateRouteIsSettled(
                        route,
                        engineGeneration: engineGeneration,
                        outputGeneration: outputGeneration
                    )
                else {
                    return
                }
                let metrics = self.engine.snapshotMetrics()
                let nextCount = metrics.qualifyingPairedTimestampDiscontinuities
                let previousCount = qualifyingBaseline
                qualifyingBaseline = nextCount
                if nextCount > previousCount {
                    let occurrenceCount = nextCount - previousCount
                    cleanSessionDeadline = nil
                    if protectedHeadset {
                        self.suspendUntilRetry(
                            localized("Headset timing changed. Retry when the call route has settled."))
                        return
                    }
                    if selection.mode == .automatic,
                        self.handleQualifyingAggregateInterruption(on: route, occurrences: occurrenceCount)
                    {
                        return
                    }
                }

                let nextDeadlineCount = metrics.renderDeadlineMisses
                if selection.mode != .automatic {
                    if nextDeadlineCount > deadlineBaseline {
                        let newMisses = nextDeadlineCount - deadlineBaseline
                        deadlineBaseline = nextDeadlineCount
                        if deadlineBurstDetector.observe(newMisses: newMisses),
                            self.handleFixedAggregateDeadlineBurst(on: route)
                        {
                            return
                        }
                    } else if nextDeadlineCount < deadlineBaseline {
                        deadlineBaseline = nextDeadlineCount
                        deadlineBurstDetector.reset()
                    }
                    continue
                }

                if let deadline = cleanSessionDeadline, ContinuousClock.now >= deadline {
                    cleanSessionDeadline = nil
                    if self.handleCleanAggregateSession(on: route) {
                        return
                    }
                }
            }
        }
    }

    private func aggregateRouteIsSettled(
        _ route: AggregateAudioRouteFingerprint,
        engineGeneration: Int,
        outputGeneration: Int
    ) -> Bool {
        isRunning
            && engineStartTask == nil
            && engineStartGeneration == engineGeneration
            && outputChangeGeneration == outputGeneration
            && activeAggregateRoute == route
            && currentOutputUID == route.outputDeviceUID
            && Int64(currentOutputSampleRate.rounded()) == route.nominalSampleRate
    }

    private func runningOutput(for route: AggregateAudioRouteFingerprint) -> AudioOutputDevice? {
        guard activeAggregateRoute == route, isRunning, engineStartTask == nil,
            case .running(let output) = engine.state
        else { return nil }
        return output
    }

    private func handleFixedAggregateDeadlineBurst(
        on route: AggregateAudioRouteFingerprint
    ) -> Bool {
        guard let output = runningOutput(for: route) else { return false }
        let selection = aggregateBufferSelection(for: route)
        guard selection.mode != .automatic else {
            return false
        }

        var recovery: FixedBufferRecovery
        if let fixedBufferRecovery, fixedBufferRecovery.matches(route: route, selection: selection) {
            recovery = fixedBufferRecovery
        } else {
            recovery = FixedBufferRecovery(
                route: route,
                preferredFrameSize: selection.frameSize,
                session: FixedBufferRecoverySession(
                    runtimeFrameSize: selection.frameSize
                )
            )
        }
        let previousFrameSize = recovery.session.runtimeFrameSize
        let action = recovery.session.observeFailure()
        fixedBufferRecovery = recovery

        let nextFrameSize = recovery.session.runtimeFrameSize
        let kind: PendingAggregateBufferIncrease.Kind
        switch action {
        case .rebuild:
            kind = .fixedRebuild
            statusMessage = localized(
                "Audio deadlines were missed; rebuilding \(output.name) with \(nextFrameSize)-frame buffers..."
            )
        case .temporarilyIncrease:
            kind = .fixedTemporaryIncrease
            statusMessage = localized(
                "\(selection.frameSize)-frame processing became unstable; temporarily switching \(output.name) to \(nextFrameSize)-frame buffers..."
            )
        case .stop:
            suspendUntilRetry(
                localized(
                    "\(nextFrameSize)-frame processing missed audio deadlines again, so GlassEQ stopped processing. Retry the audio engine when ready."
                ))
            return true
        }
        recordAutomaticRecovery(.deadlineMisses)
        pendingAggregateBufferIncrease = PendingAggregateBufferIncrease(
            route: route, outputName: output.name, previousFrameSize: previousFrameSize,
            newFrameSize: nextFrameSize, kind: kind)
        scheduleEngineStart(output: output, aggregateBufferFrameSize: nextFrameSize)
        notifyModelDidChange()
        return true
    }

    private func handleQualifyingAggregateInterruption(
        on route: AggregateAudioRouteFingerprint,
        occurrences: UInt64
    ) -> Bool {
        guard let output = runningOutput(for: route) else { return false }
        let previousFrameSize = aggregateBufferSelection(for: route).frameSize
        do {
            guard
                let nextFrameSize =
                    try aggregateBufferPolicyStore
                    .recordAutomaticFailure(
                        for: route,
                        isBluetooth: output.isBluetoothTransport,
                        occurrences: occurrences
                    )
            else {
                return false
            }
            recordAutomaticRecovery(.timestampDiscontinuity)
            pendingAggregateBufferIncrease = PendingAggregateBufferIncrease(
                route: route,
                outputName: output.name,
                previousFrameSize: previousFrameSize,
                newFrameSize: nextFrameSize
            )
            statusMessage = localized(
                "Timing interruption detected; switching \(output.name) to \(nextFrameSize)-frame buffers..."
            )
            scheduleEngineStart(output: output, aggregateBufferFrameSize: nextFrameSize)
            notifyModelDidChange()
            return true
        } catch {
            statusMessage = localized(
                "Could not save the safer audio buffer setting: \(error.localizedDescription)"
            )
            notifyModelDidChange()
            return false
        }
    }

    private func handleCleanAggregateSession(
        on route: AggregateAudioRouteFingerprint
    ) -> Bool {
        guard let output = runningOutput(for: route) else { return false }
        do {
            guard
                let nextFrameSize =
                    try aggregateBufferPolicyStore
                    .recordCleanAutomaticSession(for: route, isBluetooth: output.isBluetoothTransport)
            else {
                return false
            }
            pendingAggregateBufferIncrease = nil
            statusMessage = localized(
                "Revalidating \(output.name) with \(nextFrameSize)-frame buffers..."
            )
            scheduleEngineStart(output: output, aggregateBufferFrameSize: nextFrameSize)
            notifyModelDidChange()
            return true
        } catch {
            statusMessage = localized(
                "Could not save the lower audio buffer setting: \(error.localizedDescription)"
            )
            notifyModelDidChange()
            return false
        }
    }

    private func completePendingAggregateBufferIncreaseIfNeeded(
        output: AudioOutputDevice
    ) {
        guard let pendingAggregateBufferIncrease,
            activeAggregateRoute == pendingAggregateBufferIncrease.route,
            output.bufferFrameSize == pendingAggregateBufferIncrease.newFrameSize
        else {
            return
        }
        self.pendingAggregateBufferIncrease = nil
        if pendingAggregateBufferIncrease.newFrameSize
            > pendingAggregateBufferIncrease.previousFrameSize
        {
            diagnosticsRecovery.bufferEscalations &+= 1
        }
        switch pendingAggregateBufferIncrease.kind {
        case .automatic:
            aggregateBufferNotifier?.notifyBufferIncrease(
                outputName: pendingAggregateBufferIncrease.outputName,
                previousFrameSize: pendingAggregateBufferIncrease.previousFrameSize,
                newFrameSize: pendingAggregateBufferIncrease.newFrameSize
            )
        case .fixedRebuild:
            aggregateBufferNotifier?.notifyFixedBufferRebuild(
                outputName: pendingAggregateBufferIncrease.outputName,
                frameSize: pendingAggregateBufferIncrease.newFrameSize
            )
        case .fixedTemporaryIncrease:
            let preferredFrameSize = aggregateBufferSelection(
                for: pendingAggregateBufferIncrease.route
            ).frameSize
            aggregateBufferNotifier?.notifyTemporaryBufferIncrease(
                outputName: pendingAggregateBufferIncrease.outputName,
                preferredFrameSize: preferredFrameSize,
                runtimeFrameSize: pendingAggregateBufferIncrease.newFrameSize
            )
        }
    }

    private func restoreEngineProfileReconciliation(
        _ reconciliation: EngineProfileReconciliation
    ) {
        for failedAttempt in reconciliation.failedAttempts.reversed()
        where failedAttempt.generation >= lastLibraryImportGeneration {
            failedAttempt.profile?.revert(in: &profileStore.profiles, key: \.id)
            for mapping in failedAttempt.mappings.reversed() {
                mapping.revert(in: &profileStore.outputMappings, key: \.outputDeviceUID)
            }
            if selectedProfileID == failedAttempt.attemptedSelectedProfileID {
                selectedProfileID = failedAttempt.previousSelectedProfileID
            }
            if draftProfile == failedAttempt.attemptedDraftProfile {
                draftProfile = failedAttempt.previousDraftProfile
            }
        }
        let confirmation = reconciliation.confirmation
        let profileIDs = Set(profileStore.profiles.map(\.id))
        let storedConfirmation =
            profileStore.profiles.first {
                $0.id == confirmation.id
            } ?? profileStore.profiles[0]
        profileStore.outputMappings.removeAll { !profileIDs.contains($0.profileID) }
        if !profileIDs.contains(profileStore.fallbackProfileID) {
            profileStore.fallbackProfileID = storedConfirmation.id
        }
        activeProfile = confirmation
        if !profileIDs.contains(selectedProfileID) {
            selectedProfileID = storedConfirmation.id
        }
        if !profileIDs.contains(draftProfile.id) {
            draftProfile =
                profileStore.profiles.first(where: { $0.id == selectedProfileID })
                ?? storedConfirmation
        }
        saveStore()
    }

    private func scheduleWakeReconnectRetry(status: String) {
        guard lifecycleState == .waking else {
            return
        }
        guard wakeReconnectAttempts < WakeReconnectPolicy.maximumAttempts else {
            if isGloballyBypassed {
                invalidatePendingOutputChange()
                lifecycleState = .stopped
                onboardingAudioCaptureState = .failed(message: status)
                statusMessage = status
                notifyModelDidChange()
            } else {
                suspendUntilRetry(status)
            }
            return
        }

        statusMessage = status
        notifyModelDidChange()
        invalidatePendingOutputChange()
        scheduleWakeAttempt()
    }

    func makeLibraryBackup() throws -> ProfileLibraryBackup {
        if !storeProtection.allowsReadOnlyExport { try ensureProfileStoreWritable() }
        var store = profileStore
        store.fixedBuffers = aggregateBufferPolicyStore.fixedChoices
        return ProfileLibraryBackup(
            createdAt: Date(),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            profileStore: store)
    }

    func stageLibraryImport(_ backup: ProfileLibraryBackup, filename: String) async throws
        -> SettingsLibraryImportPreviewDTO
    {
        try ensureProfileStoreWritable()
        var backup = backup
        backup.profileStore.clearLegacyBypass()
        var pending = try await PendingLibraryImport.prepare(
            backup, filename: filename, current: makeLibraryBackup().profileStore, generation: saveGeneration)
        try Task.checkCancellation()
        guard pending.generation == saveGeneration else { throw Self.libraryPreviewChanged }
        let route = settingsSnapshot().runtime
        pending.describeAssignments(for: route, current: profileStore, rendererUpdatePending: engineStartTask != nil)
        pendingLibraryImport = pending
        return pending.preview
    }

    private static var libraryPreviewChanged: SettingsCommandFailure {
        SettingsCommandFailure(message: localized("The library changed after the preview. Open the file again."))
    }

    private static var libraryOutputChanged: SettingsCommandFailure {
        SettingsCommandFailure(message: localized("The output changed. Reopen this backup to review its assignments."))
    }

    func cancelLibraryImport() { pendingLibraryImport = nil }

    private var canUpdatePlaybackForLibraryRestore: Bool {
        guard processingIntent == .requested else { return false }
        if case .incompatibleProfile = onboardingAudioCaptureState { return true }
        return !needsMenuRecovery
    }

    private var backupsDirectory: URL { LibraryBackupFile.automaticBackupsDirectory(besideStoreAt: storeURL) }

    func showLibraryBackups() throws {
        try FileManager.default.createDirectory(at: backupsDirectory, withIntermediateDirectories: true)
        guard openURL(backupsDirectory) else {
            throw SettingsCommandFailure(message: localized("Finder could not open the backups folder."))
        }
    }

    func applyLibraryImport(mode: SettingsLibraryImportMode) async throws -> String {
        guard let pending = pendingLibraryImport else {
            throw SettingsCommandFailure(message: localized("Choose a library file first."))
        }
        pendingLibraryImport = nil
        let previous = try makeLibraryBackup()
        guard pending.generation == saveGeneration else { throw Self.libraryPreviewChanged }
        guard pending.preview.matchesOutput(settingsSnapshot().runtime) else { throw Self.libraryOutputChanged }
        guard let chosen = mode == .replace ? pending.replacement : pending.addition else {
            throw SettingsCommandFailure(
                message: (mode == .replace ? pending.preview.replaceFailure : pending.preview.mergeFailure)
                    ?? localized("This library cannot be imported."))
        }
        let candidate = chosen.store
        guard chosen.requiresCommit(for: mode, rendererUpdatePending: engineStartTask != nil) else {
            return localized("The library is already up to date.")
        }

        let staged = try await LibraryBackupIO.stage(chosen.prepared, beside: storeURL)
        defer { try? FileManager.default.removeItem(at: staged) }
        var uncommittedBackup: URL?
        defer { if let uncommittedBackup { try? FileManager.default.removeItem(at: uncommittedBackup) } }
        if mode == .replace {
            try FileManager.default.createDirectory(at: backupsDirectory, withIntermediateDirectories: true)
            let file = backupsDirectory.appending(
                path: LibraryBackupFile.suggestedFilename(createdAt: previous.createdAt, identifier: UUID()))
            try await LibraryBackupIO.saveBackup(previous, to: file)
            uncommittedBackup = file
        }
        // Let every earlier disk write finish before the one final rename. No suspension between
        // the revision check, atomic replacement and publication to other Settings commands.
        await pendingSaveTask?.value
        let output = followsSystemOutput ? await defaultOutputLookup.readDefaultOutput() : nil
        try Task.checkCancellation()
        guard pending.generation == saveGeneration else { throw Self.libraryPreviewChanged }
        let preview = pending.preview
        guard preview.matchesOutput(settingsSnapshot().runtime),
            confirmedDefaultOutput?.uid == output?.uid,
            preview.processingSampleRate == nil
                || (preview.processingSampleRate == output?.nominalSampleRate
                    && preview.outputChannelCount == output?.outputChannelCount)
        else { throw Self.libraryOutputChanged }
        if !chosen.changesLibrary {
            guard engineStartTask != nil else { return localized("The library is already up to date.") }
            let effect = pending.assignments(
                for: chosen, mode: mode, current: previous.profileStore, rendererUpdatePending: true)
            guard effect == preview.replaceAssignments else { throw Self.libraryPreviewChanged }
        }
        guard rename(staged.path, storeURL.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        uncommittedBackup = nil
        let choicesChanged = previous.profileStore.fixedBuffers != candidate.fixedBuffers
        let targetOutput = choicesChanged ? outputForBufferRebuild : nil
        let targetRoute =
            targetOutput.flatMap { try? engine.aggregateRouteFingerprint(for: $0) } ?? activeAggregateRoute
        let bluetooth = targetOutput?.isBluetoothTransport ?? currentOutputIsBluetooth
        let oldFrameSize = targetRoute.map { aggregateBufferFrameSize(for: $0, isBluetooth: bluetooth) }
        let oldProfile = previous.profileStore.profile(forOutputUID: output?.uid)
        let nextProfile = candidate.profile(forOutputUID: output?.uid)
        saveGeneration += 1
        let committedGeneration = saveGeneration
        lastLibraryImportGeneration = committedGeneration
        pendingPreparedSave = nil
        profileStore = candidate
        let changeProfile = mode.selectsProfile(nextProfile, replacing: oldProfile)
        if let recovery = fixedBufferRecovery,
            !recovery.matches(route: recovery.route, selection: aggregateBufferSelection(for: recovery.route))
        {
            fixedBufferRecovery = nil
        }
        let rebuild =
            oldFrameSize != targetRoute.map { aggregateBufferFrameSize(for: $0, isBluetooth: bluetooth) }
            || (targetRoute == nil && engineStartTask != nil && choicesChanged)
        let previousActive = activeProfile
        if changeProfile {
            activeProfile = nextProfile
            if mode == .replace {
                selectedProfileID = nextProfile.id
                draftProfile = nextProfile
            }
        }
        if output != nil, canUpdatePlaybackForLibraryRestore,
            (changeProfile && previousActive != nextProfile) || rebuild
        {
            synchronizeActiveProfileProcessing(rebuildBuffer: rebuild)
        }
        notifyModelDidChange()
        await storeWriter.recordLibraryCommit(generation: committedGeneration)
        if mode == .replace {
            await LibraryBackupFile.pruneAutomaticBackups(in: backupsDirectory)
            return localized("Library replaced. Find the previous library in Show Backups in Finder.")
        }
        return localized("Library added.")
    }

    func commitProfileStore(_ store: ProfileStore) throws {
        let prepared = try ProfilePersistence.PreparedSave(store)
        profileStore = store
        saveStore(prepared: prepared)
    }

    private func saveStore(prepared: ProfilePersistence.PreparedSave? = nil) {
        guard !profileStoreIsProtected else {
            pendingSaveTask?.cancel()
            pendingSaveTask = nil
            return
        }
        saveGeneration += 1
        let generation = saveGeneration
        pendingPreparedSave = prepared
        let store = profileStore
        let storeWriter = storeWriter
        let saveDebounceDelay = timing.saveDebounceDelay

        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: saveDebounceDelay)
                try Task.checkCancellation()
                try await storeWriter.save(store, prepared: prepared, generation: generation)
                if self?.saveGeneration == generation {
                    self?.pendingPreparedSave = nil
                }
            } catch is CancellationError {
            } catch {
                guard let self, self.saveGeneration == generation, !Task.isCancelled else {
                    return
                }
                self.statusMessage = localized("Save failed: \(error.localizedDescription)")
                self.notifyModelDidChange()
            }
        }
    }

    func flushStoreBeforeQuit() async -> Bool {
        guard !profileStoreIsProtected else {
            return true
        }
        do {
            while true {
                let generation = saveGeneration
                pendingSaveTask?.cancel()
                try await storeWriter.saveAndSynchronize(
                    profileStore, prepared: pendingPreparedSave, generation: generation
                )
                if generation == saveGeneration {
                    pendingSaveTask = nil
                    pendingPreparedSave = nil
                    return true
                }
            }
        } catch {
            statusMessage = localized("Quit canceled: failed to save profiles: \(error.localizedDescription)")
            notifyModelDidChange()
            return false
        }
    }

    func beginSettingsCommand() throws {
        guard acceptsSettingsCommands,
            lifecycleState != .terminating
        else {
            throw SettingsCommandFailure(message: localized("GlassEQ is shutting down."))
        }
        activeSettingsCommandCount += 1
    }

    func finishSettingsCommand() {
        activeSettingsCommandCount -= 1
        guard activeSettingsCommandCount == 0 else {
            return
        }
        let waiters = settingsCommandDrainWaiters
        settingsCommandDrainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func stopAcceptingSettingsCommandsAndWait() async {
        acceptsSettingsCommands = false
        await settingsCoordinator.cancelPendingFileImportPickers()
        await fallbackEditor?.cancelPendingFileImportPickers()
        guard activeSettingsCommandCount > 0 else {
            return
        }
        await withCheckedContinuation { continuation in
            settingsCommandDrainWaiters.append(continuation)
        }
    }

    func resumeSettingsCommandsAfterCancelledQuit() {
        guard lifecycleState != .terminating else {
            return
        }
        acceptsSettingsCommands = true
    }

    func resetUnsupportedProfileStore() async throws {
        guard storeProtection.resetButtonTitle != nil else {
            throw SettingsCommandFailure(
                message: storeProtection.editFailure
                    ?? localized("Profile store reset is only available while the current store is protected."))
        }
        pendingSaveTask?.cancel()
        await pendingSaveTask?.value
        pendingSaveTask = nil

        let result = try await storeWriter.resetUnsupportedStore()
        storeProtection = .init()
        profileStore = result.store
        activeProfile = result.store.profile(forOutputUID: currentOutputUID.isEmpty ? nil : currentOutputUID)
        selectedProfileID = activeProfile.id
        draftProfile = activeProfile
        clearProgrammeComparisonSession()
        statusMessage = localized(
            "Profiles reset for this GlassEQ version; previous store backed up to \(result.backupURL.lastPathComponent)."
        )
        notifyModelDidChange()
    }

    func retryAudioEngine() {
        guard !isGloballyBypassed, lifecycleState.acceptsAudioWork, pendingMismatchMute == nil,
            pendingOutputTransitionAction == .none,
            licenseStopTask == nil
        else {
            return
        }
        if processingWasStopped {
            start()
            return
        }
        guard processingIsLicensed else {
            blockProcessingForLicense()
            return
        }
        let needsOutputObservation =
            needsMenuRecovery && (!defaultOutputListenerIsRegistered || confirmedDefaultOutput == nil)
        if processingIntent.awaitsRetry || retryPlayback != nil || needsOutputObservation {
            renderWatchdog.reset()
            start(preservingProfileFor: currentOutputUID)
            return
        }
        if needsMenuRecovery { retryProfileOutputUID = currentOutputUID }
        onboardingAudioCaptureState = .pending
        guard lifecycleState != .waking else {
            requestWakeReconnectAttempt()
            return
        }
        renderWatchdog.reset()
        let restoredFixedFrameSize = fixedBufferRecovery?.preferredFrameSize
        clearFixedBufferRecoveryAndRestorePreference()
        if let restoredFixedFrameSize,
            case .running(let output) = engine.state
        {
            pendingAggregateBufferIncrease = nil
            statusMessage = localized(
                "Rebuilding \(output.name) with \(restoredFixedFrameSize)-frame buffers..."
            )
            scheduleEngineStart(output: output, aggregateBufferFrameSize: restoredFixedFrameSize)
            notifyModelDidChange()
            return
        }
        restartEngineWithActiveProfile()
    }

    @concurrent
    private static func defaultOutputMatchesBufferRoute(
        _ route: AggregateAudioRouteFingerprint, output: AudioOutputDevice,
        lookup: any DefaultOutputLookingUp, engine: any AudioEngineControlling
    ) async -> Bool {
        guard let current = await lookup.readDefaultOutput(), current.matchesRenderRoute(output) else { return false }
        return (try? engine.aggregateRouteFingerprint(for: current)) == route
    }

    func setAggregateBufferMode(
        _ mode: SettingsAggregateBufferMode, for route: AggregateAudioRouteFingerprint, retryAutomatic: Bool = false
    ) async throws {
        guard let (displayedRoute, output) = editableBufferOutput, displayedRoute == route else {
            throw SettingsCommandFailure(message: localized("Buffer settings are unavailable for the selected output."))
        }
        let generation = engineStartGeneration
        let isCurrent = await Self.defaultOutputMatchesBufferRoute(
            route, output: output, lookup: defaultOutputLookup, engine: engine)
        try Task.checkCancellation()
        guard acceptsSettingsCommands, isCurrent, generation == engineStartGeneration,
            editableBufferOutput?.route == route
        else {
            throw SettingsCommandFailure(
                message: localized("The output changed. Choose a buffer size for the current output."))
        }
        let selection = aggregateBufferSelection(for: route)
        if retryAutomatic {
            guard selection.mode == .automatic else {
                throw SettingsCommandFailure(
                    message: localized("The buffer setting changed. Check the current setting and try again."))
            }
            guard
                selection.automaticFrameSize
                    > AggregateBufferPolicyStore.defaultFrameSize(isBluetooth: output.isBluetoothTransport)
            else { return }
        }
        if profileStoreIsProtected && profileStore.fixedBuffers != nil { try ensureProfileStoreWritable() }
        var store = profileStore
        var prepared: ProfilePersistence.PreparedSave?
        if !profileStoreIsProtected && selection.mode != mode {
            var choices = aggregateBufferPolicyStore.fixedChoices.filter { $0.route != route }
            if mode != .automatic { choices.append(OutputBufferPreference(route: route, mode: mode)) }
            store.fixedBuffers = choices
            prepared = try ProfilePersistence.PreparedSave(store)
        }
        if retryAutomatic {
            try aggregateBufferPolicyStore.retryAutomaticBuffer(for: route, isBluetooth: output.isBluetoothTransport)
        } else {
            try aggregateBufferPolicyStore.setMode(mode, for: route)
        }
        if let prepared {
            profileStore = store
            saveStore(prepared: prepared)
        }
        fixedBufferRecovery = nil
        pendingAggregateBufferIncrease = nil
        let frameSize = aggregateBufferSelection(for: route).frameSize
        statusMessage =
            retryAutomatic
            ? localized("Retrying \(frameSize)-frame buffers on \(output.name)...")
            : localized("Rebuilding \(output.name) with \(frameSize)-frame buffers...")
        scheduleEngineStart(output: output, aggregateBufferFrameSize: frameSize)
        notifyModelDidChange()
    }

    func openPrivacySettings() throws {
        let urls = [
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
            URL(string: "x-apple.systempreferences:com.apple.preference.security"),
        ].compactMap { $0 }
        for url in urls where openURL(url) {
            return
        }
        throw SettingsCommandFailure(
            message: localized(
                "Could not open System Settings. Open Privacy & Security manually and enable system audio capture for GlassEQ."
            )
        )
    }

    func openPrivacySettingsForOnboarding() {
        do {
            try openPrivacySettings()
            if case .permissionDenied = onboardingAudioCaptureState {
                onboardingAudioCaptureState = .permissionDenied(settingsError: nil)
            }
        } catch {
            onboardingAudioCaptureState = .permissionDenied(
                settingsError: error.localizedDescription
            )
            notifyModelDidChange()
        }
    }

    private func processingStatus(outputName: String) -> String {
        guard !outputName.isEmpty, outputName != noOutputName else {
            return localized("Processing \(activeProfile.name)")
        }
        return localized("Processing \(outputName) with \(activeProfile.name)")
    }

    func startMetricsPolling() {
        guard lifecycleState != .terminating else {
            return
        }
        guard metricsTask == nil else {
            return
        }

        engineMetrics = engine.snapshotMetrics()
        notifyMetricsDidChange()

        metricsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else {
                    return
                }
                self.engineMetrics = self.engine.snapshotMetrics()
                self.notifyMetricsDidChange()
            }
        }
    }

    func stopMetricsPolling() {
        metricsTask?.cancel()
        metricsTask = nil
    }

    private func startRenderWatchdog() {
        renderWatchdogTask?.cancel()
        renderWatchdog.pause()
        guard case .running(let output) = engine.state else {
            return
        }
        let generation = engineStartGeneration
        let route = AudioRenderWatchdogRoute(
            outputDeviceUID: output.uid,
            nativeOutputStreamIndex: activeAggregateRoute?.nativeOutputStreamIndex,
            nominalSampleRate: output.nominalSampleRate
        )
        let initialMetrics = engine.snapshotMetrics()
        _ = renderWatchdog.observe(
            generation: generation,
            route: route,
            isRunning: true,
            playedFrames: initialMetrics.playedFrames
        )
        renderWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.timing.renderWatchdogPollInterval ?? .milliseconds(500))
                guard let self,
                    !Task.isCancelled,
                    self.isRunning,
                    self.engineStartTask == nil,
                    self.engineStartGeneration == generation
                else {
                    return
                }
                let metrics = self.engine.snapshotMetrics()
                guard
                    let action = self.renderWatchdog.observe(
                        generation: generation,
                        route: route,
                        isRunning: true,
                        playedFrames: metrics.playedFrames
                    )
                else {
                    continue
                }
                self.handleRenderWatchdogAction(action)
                return
            }
        }
    }

    private func handleRenderWatchdogAction(_ action: AudioRenderWatchdogAction) {
        guard case .running(let output) = engine.state else { return }
        switch action {
        case .restart:
            recordAutomaticRecovery(.renderStall)
            let route = activeAggregateRoute ?? (try? engine.aggregateRouteFingerprint(for: output))
            let frameSize =
                route.map {
                    aggregateBufferFrameSize(for: $0, isBluetooth: output.isBluetoothTransport)
                } ?? AggregateBufferPolicyStore.defaultFrameSize(isBluetooth: output.isBluetoothTransport)
            statusMessage = localized(
                "Audio rendering stalled; rebuilding \(output.name)..."
            )
            scheduleEngineWork(.recoverRenderStall(output: output, frameSize: frameSize))
            notifyModelDidChange()
        case .stop:
            suspendUntilRetry(
                localized(
                    "Audio rendering stalled again, so GlassEQ stopped processing. Retry the audio engine when ready."
                ))
        }
    }

    private func preserveFailedStartForRetry() {
        if processingIntent == .requested, retryPlayback == .muted {
            recordRetryFailure(playback: .muted)
        }
    }

    private func recordRetryFailure(playback: RetryPlayback) {
        let failure = RetryFailure(message: statusMessage, captureState: onboardingAudioCaptureState)
        processingIntent = .awaitingRetry(failure, playback)
    }

    private func restoreRetryAfterInterruption(_ reason: RetryFailure, playback: RetryPlayback) {
        if playback == .muted, !engine.holdsProcessingMute, pendingRendererSuspensions == 0 {
            scheduleRendererSuspension()
        }
        statusMessage = reason.message
        onboardingAudioCaptureState = reason.captureState
        startObserver(sendInitialValue: true)
        notifyModelDidChange()
    }

    private func suspendUntilRetry(_ message: String) {
        statusMessage = message
        onboardingAudioCaptureState = .failed(message: message)
        recordRetryFailure(playback: .muted)
        clearProgrammeComparisonSession()
        invalidatePendingOutputChange()
        invalidatePendingEngineStart()
        scheduleRendererSuspension()
        lifecycleState = .stopped
        notifyModelDidChange()
    }

    func notifyModelDidChange() {
        engineIsHoldingMute = engine.holdsProcessingMute
        settingsCoordinator.modelDidChange()
        fallbackEditor?.accept(snapshot: settingsSnapshot())
    }

    private func notifyMetricsDidChange() {
        settingsCoordinator.metricsDidChange()
        fallbackEditor?.accept(metrics: settingsMetricsSnapshot())
    }

    private func stopObserver() {
        retryProfileOutputUID = nil
        observedDefaultOutput = nil
        defaultOutputListenerIsRegistered = false
        observerCallbackGeneration += 1
        let observerToStop = observer
        observer = nil
        Task {
            await observerToStop?.stopAsync()
        }
    }

    private func invalidatePendingOutputChange() {
        outputChangeGeneration += 1
        outputChangeTask?.cancel()
        outputChangeTask = nil
        pendingOutputTransitionAction = .none
    }

    private func invalidatePendingEngineStart() {
        pendingMismatchMute = nil
        engineStartGeneration += 1
        engineStartTask?.cancel()
        engineStartTask = nil
        latestProfileActivation = nil
        clearFixedBufferRecoveryAndRestorePreference()
        pauseEngineMonitoring()
        pendingEngineStartOutput = nil
        activeAggregateRoute = nil
        pendingAggregateBufferIncrease = nil
    }

    private func installLifecycleObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        observe(NSWorkspace.willSleepNotification, in: workspaceCenter) { $0.handleWillSleep() }
        for name in [
            NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification,
            NSWorkspace.screensDidWakeNotification,
        ] {
            observe(name, in: workspaceCenter) { $0.handleDidWake() }
        }
        observe(NSApplication.willTerminateNotification) { await $0.cleanupForTerminationAndWait() }
    }

    private func observe(
        _ name: Notification.Name, in center: NotificationCenter = .default,
        perform: @escaping @MainActor @Sendable (GlassEQAppModel) async -> Void
    ) {
        lifecycleObserverTokens.append(
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    if let self { await perform(self) }
                }
            })
    }

    func handleWillSleep() {
        guard lifecycleState.acceptsAudioWork else { return }

        preserveFailedStartForRetry()
        let keepMute = processingIntent.needsProtection && processingIsLicensed && !isGloballyBypassed
        invalidatePendingOutputChange()
        invalidatePendingEngineStart()
        stopObserver()
        if !keepMute {
            scheduleEngineStop(updateMetrics: false)
        } else if processingIntent == .requested {
            scheduleRendererSuspension()
        }
        clearProgrammeComparisonSession()
        lifecycleState = .sleeping
        if !processingIntent.awaitsRetry || !keepMute {
            onboardingAudioCaptureState = processingIntent == .requested ? .pending : .idle
            statusMessage = localized("Paused for system sleep")
        }
        notifyModelDidChange()
    }

    func handleDidWake() {
        guard lifecycleState == .sleeping else {
            return
        }

        guard processingIsLicensed else {
            lifecycleState = .stopped
            blockProcessingForLicense()
            return
        }
        guard processingIntent == .requested else {
            lifecycleState = .stopped
            if case .awaitingRetry(let reason, let playback) = processingIntent {
                restoreRetryAfterInterruption(reason, playback: playback)
                return
            } else {
                statusMessage = localized("Stopped")
                onboardingAudioCaptureState = .idle
            }
            notifyModelDidChange()
            return
        }
        beginAudioReconnect()
    }

    private func beginAudioReconnect() {
        invalidatePendingOutputChange()
        wakeReconnectAttempts = 0
        lifecycleState = .waking
        onboardingAudioCaptureState = .pending
        statusMessage = localized("Reconnecting audio output...")
        notifyModelDidChange()
        scheduleWakeAttempt(after: licenseStopTask)
    }

    private func scheduleWakeAttempt(after licenseStop: Task<Void, Never>? = nil) {
        let delay = timing.wakeReconnectDelayOverride ?? WakeReconnectPolicy.retryDelay
        outputChangeTask = Task { @MainActor [weak self] in
            await licenseStop?.value
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled,
                self?.lifecycleState == .waking
            else { return }
            self?.requestWakeReconnectAttempt()
        }
    }

    private func requestWakeReconnectAttempt() {
        guard lifecycleState == .waking else {
            return
        }
        wakeReconnectAttempts += 1
        startObserver(sendInitialValue: true)
    }

    func cleanupForTerminationAndWait() async {
        await stopAcceptingSettingsCommandsAndWait()
        guard lifecycleState != .terminating else { return }
        lifecycleState = .terminating
        acceptsSettingsCommands = false
        stopAudioCoordination(resetWatchdog: false)
        onboardingAudioCaptureState = .idle
        notifyModelDidChange()
        // Queue the engine stop before awaiting Settings helper cleanup or the Keychain checkpoint
        // so neither a stalled helper pipe nor a slow Security call can delay returning to dry playback.
        let stopTask = enqueueEngineStop()
        await settingsCoordinator.shutdownAndWait()
        if case let .provider(provider) = licensing {
            await finishLicenseOperationBeforeTermination()
            await provider.checkpoint()
            _ = await stopTask.value
            await provider.shutdown()
        } else {
            _ = await stopTask.value
        }
    }

    private func classifiedAudioEngineFailure(_ error: Error) -> AudioEngineFailure? {
        if let failure = error as? AudioEngineFailure { return failure }
        if let coreAudioError = error as? CoreAudioError { return classifyCoreAudioError(coreAudioError) }
        return nil
    }

    private func audioEngineFailureCategory(_ error: Error) -> AudioEngineFailure.Category? {
        if let failure = classifiedAudioEngineFailure(error) { return failure.category }
        return error is AudioDeviceAvailabilityError ? .outputDeviceUnavailable : nil
    }

    private func onboardingAudioFailureState(
        for error: Error,
        message: String
    ) -> OnboardingAudioCaptureState {
        if audioEngineFailureCategory(error) == .systemAudioCapturePermission {
            return .permissionDenied(settingsError: nil)
        }
        return .failed(message: message)
    }

    private func audioEngineStatusMessage(_ error: Error) -> String {
        if let failure = classifiedAudioEngineFailure(error) {
            return audioEngineStatusMessage(failure)
        }
        if let availabilityError = error as? AudioDeviceAvailabilityError {
            switch availabilityError {
            case .unsupportedOutputChannelCount,
                .unsupportedOutputBufferFrameSize:
                return localized("Output format unsupported: \(availabilityError.description)")
            default:
                return localized("Default output unavailable: \(availabilityError.description)")
            }
        }
        return localized("Audio engine failed: \(error.localizedDescription)")
    }

    private func audioEngineStatusMessage(_ failure: AudioEngineFailure) -> String {
        switch failure.category {
        case .systemAudioCapturePermission:
            return localized("System audio capture permission required. Enable GlassEQ in System Settings, then retry.")
        case .outputDeviceUnavailable:
            return localized("Default output unavailable: \(failure.userMessage)")
        case .deviceFormatUnsupported:
            return localized("Output format unsupported: \(failure.operation)")
        case .coreAudioOperationFailed:
            if let status = failure.status {
                return localized("Audio engine failed at \(failure.operation) (\(formatOSStatus(status)))")
            }
            return localized("Audio engine failed: \(failure.userMessage)")
        }
    }

    private static var profileReadFailureMessage: String {
        localized("GlassEQ could not read your profile library. When the file is accessible, relaunch GlassEQ.")
    }

    private static var migrationFailureMessage: String {
        localized(
            "Your library is read-only because GlassEQ could not safely upgrade it. You can export the library or relaunch to try again."
        )
    }

    private static var profileRecoveryFailureMessage: String {
        localized(
            "Your profile library is read-only because its backup or repair failed. Relaunch GlassEQ to try again.")
    }

    private static func profileStoreLoadStatusMessage(_ status: ProfileStoreLoadStatus) -> String? {
        switch status {
        case .loaded, .missingStore:
            return nil
        case .readFailed:
            return profileReadFailureMessage
        case .repairedReferences(let summary):
            return profileStoreRepairStatus(summary)
        case .repairedInvalidStore:
            return localized("Profile store was invalid; backed it up and repaired valid profiles")
        case .recoveredDefaults:
            return localized("Profile store was invalid; backed it up and restored defaults")
        case .migrationBackupFailed:
            return migrationFailureMessage
        case .backupFailed:
            return profileRecoveryFailureMessage
        case let .unsupportedSchemaVersion(version, maximumSupported):
            return localized(
                "Profile store was written by a newer GlassEQ version (schema \(version)); using defaults without modifying it. This build supports schema \(maximumSupported)."
            )
        case let .oversizedStore(byteCount, maximum):
            return localized(
                "Profile store is at least \(byteCount) bytes, above this build's \(maximum)-byte limit; using defaults without modifying it."
            )
        }
    }

    private static func profileStoreRepairStatus(_ summary: ProfileStoreRepairSummary) -> String {
        if summary.repairedFallbackProfileID && summary.removedOutputMappings > 0 {
            return localized("Profile store repaired: reset fallback and removed unavailable output mappings")
        }
        if summary.repairedFallbackProfileID {
            return localized("Profile store repaired: fallback reset")
        }
        if summary.removedInvalidProfiles > 0 {
            return localized("Profile store repaired: removed invalid profile")
        }
        if summary.removedOutputMappings > 0 || summary.deduplicatedOutputMappings > 0 {
            return localized("Profile store repaired: removed unavailable output mapping")
        }
        return localized("Profile store repaired")
    }
}

private struct MenuBarView: View {
    @Bindable var model: GlassEQAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(localized("GlassEQ"))
                    .font(.headline)
                Spacer()
                if model.canControlMenuProcessing {
                    if model.needsMenuRecovery {
                        Label {
                            Text(localized("Needs attention"))
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    } else {
                        Toggle(localized("Equalizer"), isOn: $model.menuProcessingEnabled)
                            .toggleStyle(.switch)
                            .accessibilityHint(
                                Text(localized("Turns equalization on or off for all outputs and profiles")))
                    }
                } else {
                    Button(localized("Open Setup Guide")) {
                        dismiss()
                        model.requestOnboardingPresentation()
                    }
                }
            }

            if model.retryPlayback == .muted {
                Label {
                    Text(localized("Output is muted"))
                } icon: {
                    Image(systemName: "speaker.slash").foregroundStyle(.orange)
                }
                .font(.headline)
            }
            Divider()

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text(
                        model.currentOutputUID.isEmpty || model.confirmedDefaultOutput != nil
                            ? localized("Output") : localized("Last Output")
                    )
                    .foregroundStyle(.secondary)
                    Text(model.currentOutputName)
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                GridRow {
                    Text(localized("Profile"))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    if model.retryPlayback == .muted {
                        Text(model.activeProfileName)
                            .accessibilityLabel(Text(localized("Profile")))
                            .accessibilityValue(Text(model.activeProfileName))
                    } else {
                        Picker(localized("Active Profile"), selection: $model.activeProfileID) {
                            ForEach(model.profileStore.profiles) { profile in
                                Text(profile.name).tag(profile.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityHint(Text(localized("Selects the profile to use on this output")))
                    }
                }
            }

            if let detail = model.menuStatusDetail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .permissionDenied(let settingsError) = model.onboardingAudioCaptureState {
                Button(localized("Open Privacy Settings")) { model.openPrivacySettingsForOnboarding() }
                if let settingsError { Text(settingsError).font(.callout) }
            }
            if model.needsMenuRecovery {
                HStack {
                    Button(localized("Retry Audio Engine")) { model.retryAudioEngine() }
                    Button(
                        model.retryPlayback == .muted ? localized("Play Without EQ") : localized("Turn Off Equalizer")
                    ) {
                        model.playWithoutEQ()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            if let message = model.licenseStatusMessage {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            #if DEBUG
                Toggle(localized("Reject audio startup for testing"), isOn: $model.rejectStartupForTesting)
                Button(localized("Test render watchdog")) {
                    model.simulateRenderStallForTesting()
                }
                .disabled(!model.isRunning || model.isGloballyBypassed)
                .accessibilityHint(Text(localized("Freezes render progress metrics without stopping audio")))
            #endif

            Divider()

            HStack {
                Button(localized("Settings…"), systemImage: "gearshape") {
                    dismiss()
                    model.openSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
                Spacer()
                HStack(spacing: 12) {
                    Button(localized("About")) {
                        dismiss()
                        model.requestAboutPresentation()
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(localized("About GlassEQ")))
                    Button(localized("Quit")) { NSApplication.shared.terminate(nil) }
                        .buttonStyle(.borderless)
                        .keyboardShortcut("q", modifiers: .command)
                        .accessibilityLabel(Text(localized("Quit GlassEQ")))
                }
            }
        }
        .padding(16)
    }
}

private extension ProfileStore {
    mutating func clearLegacyBypass() {
        for index in profiles.indices where profiles[index].isBypassed {
            profiles[index].isBypassed = false
        }
    }
}
