import AppKit
import CoreAudio
import GlassEQAudio
import GlassEQCore
import GlassEQLicensing
import GlassEQSettingsIPC
import GlassEQSettingsUI
import SwiftUI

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
                .onAppear { model.foregroundWindowDidAppear() }
                .onDisappear { model.foregroundWindowDidDisappear() }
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
                .onAppear {
                    model.foregroundWindowDidAppear()
                }
                .onDisappear {
                    model.finishOnboarding()
                    model.foregroundWindowDidDisappear()
                }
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
            .onAppear {
                model.foregroundWindowDidAppear()
                model.inProcessSettingsDidAppear()
            }
            .onDisappear {
                model.inProcessSettingsDidDisappear()
                model.foregroundWindowDidDisappear()
            }
        }
        .defaultSize(width: 1180, height: 720)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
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
    private static let allowImmediateTermination = NSLock()
    nonisolated(unsafe) private static var shouldAllowImmediateTermination = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.allowImmediateTermination.lock()
        let allowImmediateTermination = Self.shouldAllowImmediateTermination
        Self.shouldAllowImmediateTermination = false
        Self.allowImmediateTermination.unlock()
        if allowImmediateTermination {
            return .terminateNow
        }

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

    static func allowNextTerminationImmediately() {
        allowImmediateTermination.lock()
        shouldAllowImmediateTermination = true
        allowImmediateTermination.unlock()
    }
}

typealias ImportFormat = SettingsImportFormat
typealias SettingsSnapshot = SettingsSnapshotDTO

extension SettingsImportFormat {
    var title: String {
        switch self {
        case .autoEQ:
            localized("AutoEQ / EqualizerAPO")
        case .rew:
            localized("REW")
        }
    }
}

private extension Notification.Name {
    static let glassEQModelDidChange = Notification.Name("com.glasseq.modelDidChange")
    static let glassEQMetricsDidChange = Notification.Name("com.glasseq.metricsDidChange")
}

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

private let appResourcesBundle: Bundle = {
    let resourceBundleName = "GlassEQ_GlassEQApp.bundle"
    let candidates = [
        Bundle.main.resourceURL?.appendingPathComponent(resourceBundleName),
        Bundle.main.bundleURL.appendingPathComponent(resourceBundleName),
        Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent(resourceBundleName),
    ].compactMap { $0 }

    for candidate in candidates {
        if let bundle = Bundle(url: candidate) {
            return bundle
        }
    }

    return Bundle.main
}()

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

    func beginProgrammeComparison(profile _: EQProfile) -> Bool { false }

    func setProgrammeComparisonSelection(_: EQProgrammeComparisonSelection) {}

    func snapshotProgrammeComparison() -> EQProgrammeComparisonSnapshot {
        EQProgrammeComparisonSnapshot()
    }

    func snapshotLatencyMetadata() -> AudioEngineLatencyMetadata? { nil }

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
    func start(sendInitialValue: Bool) throws
    func stop()
    func startAsync(sendInitialValue: Bool) async throws
    func stopAsync() async
}

extension DefaultOutputObserving {
    func startAsync(sendInitialValue: Bool) async throws {
        try start(sendInitialValue: sendInitialValue)
    }

    func stopAsync() async {
        stop()
    }
}

extension DefaultOutputDeviceObserver: DefaultOutputObserving {}

protocol DefaultOutputObservingMaking {
    func makeObserver(onChange: @escaping DefaultOutputObserverHandler) -> any DefaultOutputObserving
}

struct CoreAudioDefaultOutputObserverFactory: DefaultOutputObservingMaking {
    func makeObserver(onChange: @escaping DefaultOutputObserverHandler) -> any DefaultOutputObserving {
        DefaultOutputDeviceObserver(onEvent: onChange)
    }
}

@MainActor
protocol WorkspaceOpening {
    func open(_ url: URL) -> Bool
}

extension NSWorkspace: WorkspaceOpening {}

extension SettingsAudioMetricsDTO {
    init(
        _ metrics: AudioEngineMetrics,
        diagnostics: SettingsAudioDiagnosticsDTO = SettingsAudioDiagnosticsDTO()
    ) {
        self.init(
            capturedFrames: metrics.capturedFrames,
            playedFrames: metrics.playedFrames,
            playbackUnderrunEvents: metrics.playbackUnderrunEvents,
            playbackUnderrunFrames: metrics.playbackUnderrunFrames,
            droppedInputFrames: metrics.droppedInputFrames,
            saturatedSamples: metrics.saturatedSamples,
            inputTimestampDiscontinuities: metrics.inputTimestampDiscontinuities,
            outputTimestampDiscontinuities: metrics.outputTimestampDiscontinuities,
            pairedTimestampDiscontinuities: metrics.pairedTimestampDiscontinuities,
            qualifyingPairedTimestampDiscontinuities:
                metrics.qualifyingPairedTimestampDiscontinuities,
            lastInputTimestampJumpFrames: metrics.lastInputTimestampJumpFrames,
            lastOutputTimestampJumpFrames: metrics.lastOutputTimestampJumpFrames,
            lastInputHostIntervalErrorNanoseconds:
                metrics.lastInputHostIntervalErrorNanoseconds,
            lastOutputHostIntervalErrorNanoseconds:
                metrics.lastOutputHostIntervalErrorNanoseconds,
            timestampJumpIntervalObservations: metrics.timestampJumpIntervalObservations,
            minimumTimestampJumpIntervalNanoseconds:
                metrics.minimumTimestampJumpIntervalNanoseconds,
            maximumTimestampJumpIntervalNanoseconds:
                metrics.maximumTimestampJumpIntervalNanoseconds,
            averageTimestampJumpIntervalNanoseconds:
                metrics.averageTimestampJumpIntervalNanoseconds,
            maximumCaptureCallbackFrames: metrics.maximumCaptureCallbackFrames,
            maximumPlaybackCallbackFrames: metrics.maximumPlaybackCallbackFrames,
            captureCallbackSizeObservations: metrics.captureCallbackSizeObservations.map {
                SettingsAudioCallbackSizeObservationDTO(
                    frameCount: $0.frameCount,
                    observations: $0.observations
                )
            },
            playbackCallbackSizeObservations: metrics.playbackCallbackSizeObservations.map {
                SettingsAudioCallbackSizeObservationDTO(
                    frameCount: $0.frameCount,
                    observations: $0.observations
                )
            },
            renderDeadlineMisses: metrics.renderDeadlineMisses,
            callbackStartStarvations: metrics.callbackStartStarvations,
            renderOverruns: metrics.renderOverruns,
            tapToOutputLatencyObservations: metrics.tapToOutputLatencyObservations,
            minimumTapToOutputLatencyNanoseconds: metrics.minimumTapToOutputLatencyNanoseconds,
            maximumTapToOutputLatencyNanoseconds: metrics.maximumTapToOutputLatencyNanoseconds,
            averageTapToOutputLatencyNanoseconds: metrics.averageTapToOutputLatencyNanoseconds,
            callbackTimingObservations: metrics.callbackTimingObservations,
            minimumInputAgeNanoseconds: metrics.minimumInputAgeNanoseconds,
            maximumInputAgeNanoseconds: metrics.maximumInputAgeNanoseconds,
            averageInputAgeNanoseconds: metrics.averageInputAgeNanoseconds,
            minimumOutputLeadNanoseconds: metrics.minimumOutputLeadNanoseconds,
            maximumOutputLeadNanoseconds: metrics.maximumOutputLeadNanoseconds,
            averageOutputLeadNanoseconds: metrics.averageOutputLeadNanoseconds,
            renderTiming: SettingsAudioRenderTimingDTO(
                callbackStartLatenessObservations:
                    metrics.renderTiming.callbackStartLatenessObservations,
                callbackStartLatenessP50Nanoseconds:
                    metrics.renderTiming.callbackStartLatenessP50Nanoseconds,
                callbackStartLatenessP99Nanoseconds:
                    metrics.renderTiming.callbackStartLatenessP99Nanoseconds,
                callbackStartLatenessP999Nanoseconds:
                    metrics.renderTiming.callbackStartLatenessP999Nanoseconds,
                callbackStartLatenessP9999Nanoseconds:
                    metrics.renderTiming.callbackStartLatenessP9999Nanoseconds,
                maximumCallbackStartLatenessNanoseconds:
                    metrics.renderTiming.maximumCallbackStartLatenessNanoseconds,
                directHeadObservations: metrics.renderTiming.directHeadObservations,
                directHeadP50Nanoseconds: metrics.renderTiming.directHeadP50Nanoseconds,
                directHeadP99Nanoseconds: metrics.renderTiming.directHeadP99Nanoseconds,
                directHeadP999Nanoseconds: metrics.renderTiming.directHeadP999Nanoseconds,
                directHeadP9999Nanoseconds: metrics.renderTiming.directHeadP9999Nanoseconds,
                maximumDirectHeadNanoseconds: metrics.renderTiming.maximumDirectHeadNanoseconds,
                tailWorkObservations: metrics.renderTiming.tailWorkObservations,
                tailWorkP50Nanoseconds: metrics.renderTiming.tailWorkP50Nanoseconds,
                tailWorkP99Nanoseconds: metrics.renderTiming.tailWorkP99Nanoseconds,
                tailWorkP999Nanoseconds: metrics.renderTiming.tailWorkP999Nanoseconds,
                tailWorkP9999Nanoseconds: metrics.renderTiming.tailWorkP9999Nanoseconds,
                maximumTailWorkNanoseconds: metrics.renderTiming.maximumTailWorkNanoseconds,
                totalRenderObservations: metrics.renderTiming.totalRenderObservations,
                totalRenderP50Nanoseconds: metrics.renderTiming.totalRenderP50Nanoseconds,
                totalRenderP99Nanoseconds: metrics.renderTiming.totalRenderP99Nanoseconds,
                totalRenderP999Nanoseconds: metrics.renderTiming.totalRenderP999Nanoseconds,
                totalRenderP9999Nanoseconds: metrics.renderTiming.totalRenderP9999Nanoseconds,
                maximumTotalRenderNanoseconds: metrics.renderTiming.maximumTotalRenderNanoseconds,
                completionLatenessObservations:
                    metrics.renderTiming.completionLatenessObservations,
                completionLatenessP50Nanoseconds:
                    metrics.renderTiming.completionLatenessP50Nanoseconds,
                completionLatenessP99Nanoseconds:
                    metrics.renderTiming.completionLatenessP99Nanoseconds,
                completionLatenessP999Nanoseconds:
                    metrics.renderTiming.completionLatenessP999Nanoseconds,
                completionLatenessP9999Nanoseconds:
                    metrics.renderTiming.completionLatenessP9999Nanoseconds,
                maximumCompletionLatenessNanoseconds:
                    metrics.renderTiming.maximumCompletionLatenessNanoseconds,
                tailCompletionObservations: metrics.renderTiming.tailCompletionObservations,
                minimumTailCompletionSlackFrames:
                    metrics.renderTiming.minimumTailCompletionSlackFrames,
                tailDeadlineMisses: metrics.renderTiming.tailDeadlineMisses
            ),
            diagnostics: diagnostics
        )
    }
}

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

private final class EngineWorkExecutor: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never> = Task {}

    @discardableResult
    func enqueue<T: Sendable>(
        priority: TaskPriority? = nil,
        _ operation: @Sendable @escaping () -> T
    ) -> Task<T, Never> {
        lock.lock()
        let previous = tail
        let task = Task(priority: priority) {
            _ = await previous.value
            return operation()
        }
        tail = Task {
            _ = await task.value
        }
        lock.unlock()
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
    var activeProfile: EQProfile {
        didSet {
            activeProfileName = activeProfile.name
        }
    }
    private(set) var activeProfileName: String
    private(set) var isGloballyBypassed: Bool
    private var legacyBypassedProfileIDs: Set<UUID>?
    private let bypassDefaults: UserDefaults?
    private static let bypassKey = "equalizer.isBypassed"
    private static let legacyBypassIDsKey = "equalizer.pendingLegacyBypassIDs"
    var activeProfileID: UUID {
        get { activeProfile.id }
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
    private let observerFactory: any DefaultOutputObservingMaking
    private let workspaceOpener: any WorkspaceOpening
    private let profileImportOperation: @Sendable (ImportFormat, String, String) async -> Result<EQProfile, any Error>
    private let outputChangeSettlingDelayOverride: Duration?
    private let outputChangeSleep: @MainActor @Sendable (Duration) async throws -> Void
    private let wakeReconnectDelayOverride: Duration?
    private let saveDebounceDelay: Duration
    private var observer: (any DefaultOutputObserving)?
    private var metricsTask: Task<Void, Never>?
    private var programmeComparisonTask: Task<Void, Never>?
    private var renderWatchdogTask: Task<Void, Never>?
    private var renderWatchdog: AudioRenderWatchdog
    private let renderWatchdogPollInterval: Duration
    private var aggregateStabilityTask: Task<Void, Never>?
    private var outputChangeTask: Task<Void, Never>?
    private var pendingOutputTransitionAction = PendingOutputTransitionAction.none
    private var engineStartTask: Task<Void, Never>?
    private var activeSettingsCommandCount = 0
    private var acceptsSettingsCommands = true
    private var settingsCommandDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingSaveTask: Task<Void, Never>?
    @ObservationIgnored private var saveGeneration = 0
    @ObservationIgnored private var pendingPreparedSave: ProfilePersistence.PreparedSave?
    private var lifecycleObserverTokens: [NSObjectProtocol] = []
    private var lastHandledDefaultOutput: AudioOutputDevice?
    private var wakeReconnectAttempts = 0
    private var observerCallbackGeneration = 0
    private var assignmentGeneration = 0
    private var outputChangeGeneration = 0
    private var engineStartGeneration = 0
    private var pendingEngineStartOutput: AudioOutputDevice?
    private var activeAggregateRoute: AggregateAudioRouteFingerprint?
    private let aggregateBufferPolicyStore: AggregateBufferPolicyStore
    private let aggregateStabilitySettlingDelay: Duration
    private let aggregateCleanSessionDuration: Duration
    private let aggregateBufferNotifier: any AggregateBufferChangeNotifying
    private var pendingAggregateBufferIncrease: PendingAggregateBufferIncrease?
    private var fixedBufferRecovery: FixedBufferRecovery?
    private var diagnosticsResetAt = Date()
    private var diagnosticsResetInstant = ContinuousClock.now
    private var diagnosticsRuntimeStartedAt: Date?
    private var diagnosticsRuntimeStartedInstant: ContinuousClock.Instant?
    private var diagnosticsHasStartedRuntime = false
    private var diagnosticsRuntimeRebuilds: UInt64 = 0
    private var diagnosticsAutomaticRecoveries: UInt64 = 0
    private var diagnosticsBufferEscalations: UInt64 = 0
    private var diagnosticsLastRecoveryReason: SettingsAudioRecoveryReason?
    private var diagnosticsLastRecoveryAt: Date?
    private var diagnosticsObservedDeviceSampleRate = 0.0
    private var diagnosticsTransportType: UInt32?
    private var diagnosticsLatencyMetadata: AudioEngineLatencyMetadata?
    private let storeURL: URL
    private var lastLibraryImportGeneration = 0
    private(set) var pendingLibraryImport: PendingLibraryImport?
    private let storeWriter: ProfileStoreWriter
    private var profilePersistenceMode: ProfilePersistenceMode = .normal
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
    enum RetryPlayback { case muted, handedBack }

    private enum ProcessingIntent: Equatable {
        case stopped
        case requested
        case awaitingRetry(String, RetryPlayback)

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
    private let licenseStopTransitionTimeout: Duration
    private(set) var licenseSnapshot: LicenseSnapshot?
    @ObservationIgnored private var lastAppliedLicenseSequence: UInt64 = 0
    @ObservationIgnored private var licenseStopTask: Task<Void, Never>?
    private var licenseOperation = LicenseOperation.idle
    private let licenseOperationCancellationGrace: Duration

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

    private enum ProfilePersistenceMode: Equatable, Sendable {
        case normal
        case recoveryBackupFailed
        case migrationBackupFailed
        case unsupportedSchema(version: Int, maximumSupported: Int)
        case oversizedStore(byteCount: Int, maximum: Int)

        var isProtected: Bool {
            switch self {
            case .normal:
                return false
            case .unsupportedSchema, .oversizedStore, .recoveryBackupFailed, .migrationBackupFailed:
                return true
            }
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
    }

    private struct EngineProfileConfirmation: Sendable {
        var activeProfile: EQProfile

        init(_ rollback: ProfileRollback) {
            activeProfile = rollback.activeProfile
        }
    }

    private struct FailedEngineProfileAttempt: Sendable {
        struct MappingChange: Sendable {
            var outputUID: String
            var previous: OutputDeviceProfileMapping?
            var previousIndex: Int?
            var attempted: OutputDeviceProfileMapping?
        }

        var id = UUID()
        let generation: Int
        var profileID: UUID
        var previousProfile: EQProfile?
        var previousProfileIndex: Int?
        var attemptedProfile: EQProfile?
        var previousSelectedProfileID: UUID
        var attemptedSelectedProfileID: UUID
        var previousDraftProfile: EQProfile
        var attemptedDraftProfile: EQProfile
        var mappingChanges: [MappingChange]

        init(profileID: UUID, previous: ProfileRollback?, attempted: ProfileRollback, generation: Int) {
            self.generation = generation
            self.profileID = profileID
            attemptedProfile = attempted.profileStore.profiles.first { $0.id == profileID }
            attemptedSelectedProfileID = attempted.selectedProfileID
            attemptedDraftProfile = attempted.draftProfile

            guard let previous else {
                previousProfile = attemptedProfile
                previousProfileIndex = attempted.profileStore.profiles.firstIndex { $0.id == profileID }
                previousSelectedProfileID = attempted.selectedProfileID
                previousDraftProfile = attempted.draftProfile
                mappingChanges = []
                return
            }
            previousProfile = previous.profileStore.profiles.first { $0.id == profileID }
            previousProfileIndex = previous.profileStore.profiles.firstIndex { $0.id == profileID }
            previousSelectedProfileID = previous.selectedProfileID
            previousDraftProfile = previous.draftProfile
            let outputUIDs = Set(previous.profileStore.outputMappings.map(\.outputDeviceUID))
                .union(attempted.profileStore.outputMappings.map(\.outputDeviceUID))
            mappingChanges = outputUIDs.compactMap { outputUID in
                let previousMapping = previous.profileStore.outputMappings.first {
                    $0.outputDeviceUID == outputUID
                }
                let attemptedMapping = attempted.profileStore.outputMappings.first {
                    $0.outputDeviceUID == outputUID
                }
                guard previousMapping != attemptedMapping else {
                    return nil
                }
                return MappingChange(
                    outputUID: outputUID,
                    previous: previousMapping,
                    previousIndex: previous.profileStore.outputMappings.firstIndex {
                        $0.outputDeviceUID == outputUID
                    },
                    attempted: attemptedMapping
                )
            }
        }
    }

    private struct EngineProfileReconciliation: Sendable {
        var confirmation: EngineProfileConfirmation
        var failedAttempts: [FailedEngineProfileAttempt]
    }

    private final class ConfirmedEngineProfileState: @unchecked Sendable {
        private let lock = NSLock()
        private var confirmation: EngineProfileConfirmation?
        private var failedAttempts: [FailedEngineProfileAttempt] = []

        func reconciliation(
            after failedAttempt: FailedEngineProfileAttempt,
            fallback: EngineProfileConfirmation?
        ) -> EngineProfileReconciliation? {
            lock.withLock {
                appendIfNeeded(failedAttempt)
                guard let confirmation = confirmation ?? fallback else {
                    return nil
                }
                return EngineProfileReconciliation(
                    confirmation: confirmation,
                    failedAttempts: failedAttempts
                )
            }
        }

        func recordCancelledAttempt(_ failedAttempt: FailedEngineProfileAttempt) {
            lock.withLock {
                appendIfNeeded(failedAttempt)
            }
        }

        func activeProfileID() -> UUID? {
            lock.withLock { confirmation?.activeProfile.id }
        }

        func confirm(_ confirmation: EngineProfileConfirmation) {
            lock.withLock {
                self.confirmation = confirmation
                failedAttempts = []
            }
        }

        func acknowledge(_ reconciliation: EngineProfileReconciliation) {
            guard let lastAppliedID = reconciliation.failedAttempts.last?.id else {
                return
            }
            lock.withLock {
                guard let lastAppliedIndex = failedAttempts.firstIndex(where: { $0.id == lastAppliedID }) else {
                    return
                }
                failedAttempts.removeFirst(lastAppliedIndex + 1)
            }
        }

        func clear() {
            lock.withLock {
                confirmation = nil
                failedAttempts = []
            }
        }

        private func appendIfNeeded(_ failedAttempt: FailedEngineProfileAttempt) {
            guard !failedAttempts.contains(where: { $0.id == failedAttempt.id }) else {
                return
            }
            failedAttempts.append(failedAttempt)
        }
    }

    private enum EngineWork: Sendable {
        case start(
            output: AudioOutputDevice,
            profile: EQProfile,
            rollback: ProfileRollback?,
            aggregateBufferFrameSize: UInt32
        )
        case restart(profile: EQProfile, rollback: ProfileRollback?)
        case recoverRenderStall(
            output: AudioOutputDevice,
            profile: EQProfile,
            aggregateBufferFrameSize: UInt32
        )

        var profile: EQProfile {
            switch self {
            case .start(_, let profile, _, _),
                .restart(let profile, _),
                .recoverRenderStall(_, let profile, _):
                return profile
            }
        }

        var rollback: ProfileRollback? {
            switch self {
            case .start(_, _, let rollback, _), .restart(_, let rollback):
                return rollback
            case .recoverRenderStall:
                return nil
            }
        }
    }

    private enum EngineWorkResult: Sendable {
        case success(AudioOutputDevice, AudioEngineLatencyMetadata?)
        case profileChangeNotApplied(any Error, AudioOutputDevice, EngineProfileReconciliation?)
        case routeChanged(AudioOutputDevice)
        case failure(any Error, AudioOutputDevice?)
        case cancelled
    }

    private struct EngineWorkFailure: Error, LocalizedError, Sendable {
        var message: String

        var errorDescription: String? {
            message
        }
    }

    init(
        profileStore providedStore: ProfileStore? = nil,
        storeURL: URL = ProfilePersistence.defaultStoreURL(),
        engine: any AudioEngineControlling = SystemTapAudioEngine(),
        defaultOutputLookup: any DefaultOutputLookingUp = CoreAudioDefaultOutputLookup(),
        observerFactory: any DefaultOutputObservingMaking = CoreAudioDefaultOutputObserverFactory(),
        bypassDefaults: UserDefaults? = nil,
        autoStart: Bool = true,
        installLifecycleObservers shouldInstallLifecycleObservers: Bool = true,
        registerAppDelegate: Bool = true,
        workspaceOpener: any WorkspaceOpening = NSWorkspace.shared,
        profileImportOperation: (@Sendable (ImportFormat, String, String) async -> Result<EQProfile, any Error>)? = nil,
        saveDebounceDelay: Duration = .milliseconds(250),
        outputChangeSettlingDelayOverride: Duration? = nil,
        outputChangeSleep: @escaping @MainActor @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        wakeReconnectDelayOverride: Duration? = nil,
        aggregateBufferPolicyURL: URL? = nil,
        aggregateStabilitySettlingDelay: Duration = .seconds(2),
        aggregateCleanSessionDuration: Duration = .seconds(5 * 60),
        renderWatchdogStallThreshold: Duration = AudioRenderWatchdog.defaultStallThreshold,
        renderWatchdogRepeatedFailureWindow: Duration = AudioRenderWatchdog.defaultRepeatedFailureWindow,
        renderWatchdogPollInterval: Duration = .milliseconds(500),
        aggregateBufferNotifier: (any AggregateBufferChangeNotifying)? = nil,
        licensing: LicensingSource = .disabled,
        licenseStopTransitionTimeout: Duration = .milliseconds(500),
        licenseOperationCancellationGrace: Duration = .seconds(3)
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
        let persistenceMode: ProfilePersistenceMode
        switch loadResult?.status {
        case let .unsupportedSchemaVersion(version, maximumSupported):
            persistenceMode = .unsupportedSchema(version: version, maximumSupported: maximumSupported)
        case let .oversizedStore(byteCount, maximum):
            persistenceMode = .oversizedStore(byteCount: byteCount, maximum: maximum)
        case .migrationBackupFailed:
            persistenceMode = .migrationBackupFailed
        case .backupFailed:
            persistenceMode = .recoveryBackupFailed
        case nil, .missingStore, .loaded, .repairedReferences, .repairedInvalidStore, .recoveredDefaults:
            persistenceMode = .normal
        }
        self.bypassDefaults = bypassDefaults
        let savedBypass = bypassDefaults?.object(forKey: Self.bypassKey) as? Bool
        var legacyIDs = Set(loadedStore.profiles.lazy.filter(\.isBypassed).map(\.id))
        if savedBypass == nil {
            // The store can be flushed before the first route arrives, including while unlicensed.
            if let pending = bypassDefaults?.stringArray(forKey: Self.legacyBypassIDsKey) {
                legacyIDs.formUnion(pending.compactMap(UUID.init(uuidString:)))
            }
            if !legacyIDs.isEmpty {
                bypassDefaults?.set(legacyIDs.map(\.uuidString), forKey: Self.legacyBypassIDsKey)
            }
        }
        self.legacyBypassedProfileIDs = savedBypass == nil && !legacyIDs.isEmpty ? legacyIDs : nil
        self.isGloballyBypassed = savedBypass ?? legacyIDs.contains(loadedStore.fallbackProfileID)
        loadedStore.clearLegacyBypass()
        let initialProfile = loadedStore.profile(forOutputUID: nil)
        self.profileStore = loadedStore
        self.activeProfile = initialProfile
        self.activeProfileName = initialProfile.name
        self.selectedProfileID = initialProfile.id
        self.draftProfile = initialProfile
        self.engine = engine
        self.defaultOutputLookup = defaultOutputLookup
        self.observerFactory = observerFactory
        self.workspaceOpener = workspaceOpener
        self.profileImportOperation =
            profileImportOperation ?? { format, name, text in
                await Task.detached(priority: .userInitiated) {
                    Result<EQProfile, Error> {
                        switch format {
                        case .autoEQ:
                            try EQProfileTextImporter.importAutoEQ(text, profileName: name)
                        case .rew:
                            try EQProfileTextImporter.importREW(text, profileName: name)
                        }
                    }
                }.value
            }
        self.saveDebounceDelay = saveDebounceDelay
        self.outputChangeSettlingDelayOverride = outputChangeSettlingDelayOverride
        self.outputChangeSleep = outputChangeSleep
        self.wakeReconnectDelayOverride = wakeReconnectDelayOverride
        self.storeURL = storeURL
        self.storeWriter = ProfileStoreWriter(url: storeURL)
        self.aggregateBufferPolicyStore = AggregateBufferPolicyStore(
            url: aggregateBufferPolicyURL ?? AggregateBufferPolicyStore.defaultURL()
        )
        self.aggregateBufferPolicyStore.libraryChoices = loadedStore.fixedBuffers
        self.aggregateStabilitySettlingDelay = aggregateStabilitySettlingDelay
        self.aggregateCleanSessionDuration = aggregateCleanSessionDuration
        self.renderWatchdog = AudioRenderWatchdog(
            stallThreshold: renderWatchdogStallThreshold,
            repeatedFailureWindow: renderWatchdogRepeatedFailureWindow
        )
        self.renderWatchdogPollInterval = renderWatchdogPollInterval
        self.licensing = licensing
        self.licenseStopTransitionTimeout = licenseStopTransitionTimeout
        self.licenseOperationCancellationGrace = licenseOperationCancellationGrace
        self.aggregateBufferNotifier =
            aggregateBufferNotifier
            ?? (registerAppDelegate
                ? AggregateBufferNotifier.shared
                : NoopAggregateBufferNotifier())
        self.profilePersistenceMode = persistenceMode
        if registerAppDelegate {
            lifecycleLog.record("GlassEQ launched. " + statusMessage)
            GlassEQAppDelegate.model = self
            if OnboardingState.isComplete {
                AggregateBufferNotifier.shared.start()
            }
            lifecycleObserverTokens.append(
                NotificationCenter.default.addObserver(
                    forName: .glassEQOpenOutputSettingsRequest,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        self?.openAggregateBufferSettings()
                    }
                }
            )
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
            toggleMenuProcessing()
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
            && statusMessage == processingStatus(outputName: currentOutputName, profileName: activeProfile.name)
        {
            return nil
        }
        return statusMessage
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
        SettingsSnapshot(
            profiles: profileStore.profiles,
            selectedProfileID: selectedProfileID,
            draftProfile: draftProfile,
            activeProfileID: activeProfile.id,
            activeProfileMatchesLibrary: profileStore.profiles.contains(activeProfile),
            activeProfileName: activeProfile.name,
            currentOutputName: currentOutputName,
            currentOutputUID: processingWasStopped ? "" : currentOutputUID,
            currentOutputSampleRate: currentOutputSampleRate,
            currentProcessingSampleRate: processingSampleRateForSettings(),
            currentOutputChannelCount: currentOutputChannelCount,
            currentOutputBufferFrameSize: currentOutputBufferFrameSize,
            currentOutputMappedProfileID: currentOutputMappedProfileID,
            aggregateBuffer: aggregateBufferSnapshot(),
            fallbackProfileID: profileStore.fallbackProfileID,
            statusMessage: statusMessage,
            metrics: settingsMetricsSnapshot(),
            isRunning: isRunning,
            offersPlaybackHandback: retryPlayback == .muted,
            equalizer: settingsEqualizerState,
            programmeComparison: programmeComparison,
            profileStoreProtection: profileStoreProtectionSnapshot()
        )
    }

    private func processingSampleRateForSettings() -> Double {
        guard !currentOutputUID.isEmpty,
            currentOutputSampleRate.isFinite,
            currentOutputSampleRate > 0
        else {
            return 0
        }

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

    private func aggregateBufferSnapshot() -> SettingsAggregateBufferDTO {
        guard let activeAggregateRoute else {
            return SettingsAggregateBufferDTO()
        }
        let selection = aggregateBufferSelection(for: activeAggregateRoute)
        let activeAutomaticFrameSize =
            selection.mode == .automatic
                && lifecycleState == .running
                && currentOutputBufferFrameSize > 0
            ? currentOutputBufferFrameSize
            : selection.automaticFrameSize
        return SettingsAggregateBufferDTO(
            mode: selection.mode,
            automaticFrameSize: activeAutomaticFrameSize,
            defaultFrameSize: AggregateBufferPolicyStore.defaultFrameSize(isBluetooth: currentOutputIsBluetooth),
            isAvailable: isRunning
                && engineStartTask == nil
                && engineIsRunning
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
        let selectedFrameSize: UInt32 =
            switch buffer.mode {
            case .automatic:
                buffer.automaticFrameSize
            case .frames16:
                16
            case .frames32:
                32
            case .frames64:
                64
            case .frames128:
                128
            }
        let selectedBufferIsSafer =
            switch buffer.mode {
            case .automatic:
                buffer.automaticFrameSize > buffer.defaultFrameSize
            case .frames16, .frames32, .frames64, .frames128:
                currentOutputBufferFrameSize > selectedFrameSize
            }
        let isUsingSaferBuffer = buffer.isAvailable && selectedBufferIsSafer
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
                observedDeviceSampleRate: diagnosticsObservedDeviceSampleRate,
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
                resetAt: diagnosticsResetAt,
                observationDurationSeconds: Self.durationSeconds(
                    diagnosticsResetInstant.duration(to: .now)
                ),
                runtimeStartedAt: diagnosticsRuntimeStartedAt,
                runtimeDurationSeconds: diagnosticsRuntimeStartedInstant.map {
                    Self.durationSeconds($0.duration(to: .now))
                } ?? 0
            ),
            recovery: SettingsAudioRecoveryDTO(
                runtimeRebuilds: diagnosticsRuntimeRebuilds,
                automaticRecoveries: diagnosticsAutomaticRecoveries,
                bufferEscalations: diagnosticsBufferEscalations,
                lastReason: diagnosticsLastRecoveryReason,
                lastRecoveryAt: diagnosticsLastRecoveryAt
            )
        )
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return floor(
            max(
                Double(components.seconds)
                    + Double(components.attoseconds) / 1_000_000_000_000_000_000,
                0
            ))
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

    private func profileStoreProtectionSnapshot() -> SettingsProfileStoreProtectionDTO {
        switch profilePersistenceMode {
        case .normal:
            return .unprotected
        case .migrationBackupFailed:
            return SettingsProfileStoreProtectionDTO(
                isProtected: true, message: Self.migrationFailureMessage, canExportLibrary: true)
        case .recoveryBackupFailed:
            return SettingsProfileStoreProtectionDTO(
                isProtected: true,
                message: Self.profileRecoveryFailureMessage,
                resetButtonTitle: localized("Back up and reset profiles")
            )
        case let .unsupportedSchema(version, maximumSupported):
            return SettingsProfileStoreProtectionDTO(
                isProtected: true,
                message: localized(
                    "Profiles are read-only because this store was written by a newer GlassEQ schema \(version). This build supports schema \(maximumSupported)."
                ),
                resetButtonTitle: localized("Reset profiles for this version")
            )
        case let .oversizedStore(byteCount, maximum):
            return SettingsProfileStoreProtectionDTO(
                isProtected: true,
                message: localized(
                    "Profiles are read-only because this store is at least \(byteCount) bytes, above this build's \(maximum)-byte limit."
                ),
                resetButtonTitle: localized("Reset profiles for this version")
            )
        }
    }

    func ensureProfileStoreWritable() throws {
        guard !profilePersistenceMode.isProtected else {
            throw SettingsCommandFailure(message: unsupportedProfileStoreEditMessage())
        }
    }

    private func unsupportedProfileStoreEditMessage() -> String {
        switch profilePersistenceMode {
        case .normal:
            return ""
        case .migrationBackupFailed:
            return Self.migrationFailureMessage
        case .recoveryBackupFailed:
            return Self.profileRecoveryFailureMessage
        case .unsupportedSchema, .oversizedStore:
            return localized("Profile store is protected; reset profiles before editing it.")
        }
    }

    func start() {
        guard lifecycleState != .terminating,
            lifecycleState != .sleeping
        else {
            return
        }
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
        if lifecycleState != .sleeping, lifecycleState != .terminating {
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
        guard snapshot.sequence > lastAppliedLicenseSequence else {
            return
        }
        let wasLicensed = processingIsLicensed
        if !snapshot.content.permitsProcessing { preserveFailedStartForRetry() }
        licenseSnapshot = snapshot
        lastAppliedLicenseSequence = snapshot.sequence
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

    /// Expiry while processing. The active bank fades to identity filters and unity preamp through
    /// the normal click-free transition, and the tap is torn down only after that transition has
    /// completed. `stop()` does not fade, so stopping earlier would cut the blend. Dry playback
    /// restoration still outranks the fade: a transition that never completes is stopped anyway.
    private func stopProcessingForLicense() async {
        guard lifecycleState != .terminating,
            lifecycleState != .sleeping
        else {
            return
        }
        stopObserver()
        invalidatePendingOutputChange()
        invalidatePendingEngineStart()
        metricsTask?.cancel()
        metricsTask = nil
        renderWatchdog.reset()
        clearProgrammeComparisonSession()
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
            let fadeTask = engineWorkExecutor.enqueue(priority: .userInitiated) { () -> DSPTransitionProgress.Target? in
                engine.updateDSP(profile: identity)
            }
            if let target = await fadeTask.value {
                await waitForDSPTransition(reaching: target)
            }
        }

        guard lifecycleState != .terminating,
            lifecycleState != .sleeping
        else {
            return
        }
        pendingOutputTransitionAction = .none
        scheduleEngineStop(updateMetrics: true)
        statusMessage = licenseBlockedStatusMessage()
        onboardingAudioCaptureState = .idle
        notifyModelDidChange()
    }

    private func waitForDSPTransition(reaching target: DSPTransitionProgress.Target) async {
        let deadline = ContinuousClock.now + licenseStopTransitionTimeout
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
            verificationNeededStatusMessage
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
        case .monthlyRecovery:
            return recoveryStatusMessage(terms: content.terms)
        case .monthlyGrace:
            return graceStatusMessage(terms: content.terms)
        case .verificationNeeded:
            return verificationNeededStatusMessage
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

    private var verificationNeededStatusMessage: String {
        localized("License could not be verified. Processing continues under the cached license.")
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
            let outcome: Result<LicenseSnapshot, LicensingError>
            do throws(LicensingError) {
                outcome = .success(try await operation(provider))
            } catch {
                outcome = .failure(error)
            }
            guard let self else {
                return
            }
            switch outcome {
            case let .success(snapshot):
                licenseOperation = .idle
                applyLicenseSnapshot(snapshot)
            case let .failure(error):
                licenseOperation = .failed(LicenseOperationFailureMessage.text(for: error))
            }
            notifyModelDidChange()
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
        let grace = Task { [licenseOperationCancellationGrace] in
            try await Task.sleep(for: licenseOperationCancellationGrace)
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
        if hasStartedAudio {
            retryAudioEngine()
        } else {
            start()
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
        guard lifecycleState != .terminating,
            lifecycleState != .sleeping
        else {
            return
        }

        guard observer == nil else {
            if let observer {
                startObserverAsync(observer, generation: observerCallbackGeneration, sendInitialValue: sendInitialValue)
            }
            return
        }

        observerCallbackGeneration += 1
        let generation = observerCallbackGeneration
        let observer = observerFactory.makeObserver { [weak self] result, reason in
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
                guard self.observer === observer,
                    self.observerCallbackGeneration == generation
                else {
                    return
                }
                statusMessage = localized("Default output observer failed: \(error.localizedDescription)")
                if lifecycleState == .waking {
                    scheduleWakeReconnectRetry(status: statusMessage)
                } else {
                    lifecycleState = .stopped
                    onboardingAudioCaptureState = .failed(message: statusMessage)
                }
            }
            guard self.observer === observer,
                self.observerCallbackGeneration == generation
            else {
                return
            }
            notifyModelDidChange()
        }
    }

    func stop() {
        guard lifecycleState != .terminating else {
            return
        }
        processingIntent = .stopped
        stopObserver()
        invalidatePendingOutputChange()
        invalidatePendingEngineStart()
        metricsTask?.cancel()
        metricsTask = nil
        renderWatchdogTask?.cancel()
        renderWatchdogTask = nil
        renderWatchdog.reset()
        scheduleEngineStop(updateMetrics: true)
        clearProgrammeComparisonSession()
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
        if let saved = profileStore.profiles.first(where: { $0.id == profile.id }), saved == profile {
            activeProfile = saved
        } else {
            var store = profileStore
            upsertProfile(profile, in: &store)
            try commitProfileStore(store)
            activeProfile = profile
        }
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

    private func withCurrentOutput(_ outputUID: String, assign: () throws -> Void) async throws {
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
        guard !processingWasStopped, lifecycleState != .sleeping, lifecycleState != .terminating,
            !outputUID.isEmpty, outputUID == currentOutputUID, let output, output.uid == outputUID,
            let lastHandledDefaultOutput,
            output.matchesRenderRoute(lastHandledDefaultOutput)
        else {
            throw SettingsCommandFailure(
                message: localized("The output changed. Choose a profile for the current output."))
        }
        try assign()
    }

    func assignEditedProfile(_ profile: EQProfile, to outputUID: String) async throws {
        let original = try savedProfile(profile.id)
        try await withCurrentOutput(outputUID) {
            guard try savedProfile(profile.id) == original else {
                throw SettingsCommandFailure(
                    message: localized("The saved profile changed. Review it before assigning it."))
            }
            try useForCurrentOutput(profile: profile)
        }
    }

    func setOutputAssignment(outputUID: String, profileID: UUID?) async throws {
        try await withCurrentOutput(outputUID) {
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
        activeProfile = profile
        selectedProfileID = profile.id
        draftProfile = profile
        if needsProcessingUpdate { synchronizeActiveProfileProcessing(rollback: rollback) }
        notifyModelDidChange()
    }

    func setBypass(_ bypass: Bool) {
        guard lifecycleState != .terminating, processingIsLicensed, licenseStopTask == nil else { return }
        if !bypass && !processingWasStopped {
            do {
                try ensureCompatibleWithCurrentOutput(activeProfile)
            } catch {
                reportProfileActionFailure(error)
                return
            }
        }
        recordGlobalBypass(bypass)
        if bypass {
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
            if wasWaking || observer == nil { startObserver(sendInitialValue: true) }
        } else if processingWasStopped || !hasStartedAudio {
            start()
        } else {
            synchronizeActiveProfileProcessing()
        }
        notifyModelDidChange()
    }

    private func recordGlobalBypass(_ bypass: Bool) {
        legacyBypassedProfileIDs = nil
        isGloballyBypassed = bypass
        bypassDefaults?.set(bypass, forKey: Self.bypassKey)
        bypassDefaults?.removeObject(forKey: Self.legacyBypassIDsKey)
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
        statusMessage = localized("Importing \(format.title)...")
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
                statusMessage = processingStatus(
                    outputName: currentOutputName,
                    profileName: activeProfile.name
                )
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
        let now = Date()
        diagnosticsResetAt = now
        diagnosticsResetInstant = .now
        diagnosticsRuntimeRebuilds = 0
        diagnosticsAutomaticRecoveries = 0
        diagnosticsBufferEscalations = 0
        diagnosticsLastRecoveryReason = nil
        diagnosticsLastRecoveryAt = nil
        if isRunning {
            diagnosticsRuntimeStartedAt = now
            diagnosticsRuntimeStartedInstant = .now
            diagnosticsHasStartedRuntime = true
        } else {
            diagnosticsRuntimeStartedAt = nil
            diagnosticsRuntimeStartedInstant = nil
            diagnosticsHasStartedRuntime = false
        }
        engineMetrics = engine.snapshotMetrics()
        notifyModelDidChange()
    }

    private func recordDiagnosticsRuntimeStart(
        latencyMetadata: AudioEngineLatencyMetadata?
    ) {
        if diagnosticsHasStartedRuntime {
            diagnosticsRuntimeRebuilds &+= 1
        }
        diagnosticsHasStartedRuntime = true
        diagnosticsRuntimeStartedAt = Date()
        diagnosticsRuntimeStartedInstant = .now
        diagnosticsLatencyMetadata = latencyMetadata
    }

    private func recordDiagnosticsRuntimeStop() {
        diagnosticsRuntimeStartedAt = nil
        diagnosticsRuntimeStartedInstant = nil
        diagnosticsLatencyMetadata = nil
    }

    private func recordAutomaticRecovery(_ reason: SettingsAudioRecoveryReason) {
        diagnosticsAutomaticRecoveries &+= 1
        diagnosticsLastRecoveryReason = reason
        diagnosticsLastRecoveryAt = Date()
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
    private func addProfile(_ profile: EQProfile, name: String, status: String? = nil) throws -> EQProfile {
        try ensureProfileStoreWritable()
        var profile = profile
        profile.id = UUID()
        profile.isBypassed = false
        profile.name = uniqueProfileName(name)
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
        try addProfile(source, name: localized("\(source.name) Copy"), status: localized("Duplicated \(source.name)"))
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
            id != confirmedEngineProfileState.activeProfileID()
        else {
            throw SettingsCommandFailure(
                message: localized("Switch to another profile before deleting the active profile"))
        }

        let previousSelection = selectedProfileID
        var store = profileStore
        store.profiles.removeAll { $0.id == id }
        store.outputMappings.removeAll { $0.profileID == id }
        if store.fallbackProfileID == id {
            store.fallbackProfileID = activeProfile.id
        }

        let nextSelectionID: UUID
        let nextDraft: EQProfile
        if previousSelection == id {
            let nextIndex = min(deletedIndex, store.profiles.count - 1)
            nextDraft = store.profiles[nextIndex]
            nextSelectionID = nextDraft.id
        } else {
            nextSelectionID = previousSelection
            nextDraft = draftProfile
        }

        try commitProfileStore(store)
        selectedProfileID = nextSelectionID
        draftProfile = nextDraft
        statusMessage = localized("Deleted profile")
        notifyModelDidChange()
    }

    private func uniqueProfileName(_ name: String) -> String {
        let existing = Set(profileStore.profiles.map(\.name))
        guard existing.contains(name) else {
            return name
        }

        var index = 2
        while existing.contains(localized("\(name) \(index)")) {
            index += 1
        }
        return localized("\(name) \(index)")
    }

    private func upsertProfile(_ profile: EQProfile, in store: inout ProfileStore) {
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
        let processingSampleRate = processingSampleRateForSettings()
        guard
            let message = impulseResponseCompatibilityFailureMessage(
                profile: profile,
                processingSampleRate: processingSampleRate,
                outputChannelCount: currentOutputChannelCount
            )
        else {
            return
        }
        throw SettingsCommandFailure(message: message)
    }

    private func impulseResponseCompatibilityFailureMessage(
        profile: EQProfile,
        processingSampleRate: Double,
        outputChannelCount: Int
    ) -> String? {
        guard profile.mode == .convolution else {
            return nil
        }

        let sources: [EQConvolutionSource?]
        if profile.channelMode == .linked {
            sources = [profile.convolution]
        } else {
            sources = (0..<max(outputChannelCount, 1)).map { channel in
                switch channel {
                case 0:
                    profile.leftConvolution
                case 1:
                    profile.rightConvolution
                default:
                    profile.convolution
                }
            }
        }

        let impulseResponses = sources.compactMap { source -> ImpulseResponseSource? in
            guard let source,
                case .impulseResponse(let impulse) = source
            else {
                return nil
            }
            return impulse
        }
        guard !impulseResponses.isEmpty else {
            return nil
        }
        guard processingSampleRate.isFinite,
            processingSampleRate > 0
        else {
            return localized(
                "\(profile.name) uses an imported impulse response, but GlassEQ has not measured the current DSP sample rate yet. Select a non-impulse-response profile to start this output first."
            )
        }

        guard
            let mismatch = impulseResponses.first(where: {
                abs($0.sampleRate - processingSampleRate) >= 0.5
            })
        else {
            return nil
        }
        return impulseResponseSampleRateMismatchMessage(
            profileName: profile.name,
            sourceSampleRate: mismatch.sampleRate,
            processingSampleRate: processingSampleRate
        )
    }

    private func impulseResponseSampleRateMismatchMessage(
        profileName: String,
        sourceSampleRate: Double,
        processingSampleRate: Double
    ) -> String {
        localized(
            "\(profileName) uses a \(localizedFrequency(sourceSampleRate)) impulse response, but the current DSP runs at \(localizedFrequency(processingSampleRate)). Choose a matching output or import an impulse response at this sample rate."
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
        guard lifecycleState != .terminating,
            lifecycleState != .sleeping,
            lifecycleState != .waking,
            pendingOutputTransitionAction != .stopped
        else {
            return
        }

        let processingSampleRate = processingSampleRateForSettings()
        if let message = impulseResponseCompatibilityFailureMessage(
            profile: activeProfile,
            processingSampleRate: processingSampleRate,
            outputChannelCount: currentOutputChannelCount
        ) {
            disableActiveProfileProcessing(
                updateMetrics: true,
                onboardingState: .failed(message: message)
            )
            statusMessage = message
            notifyModelDidChange()
            return
        }

        statusMessage = localized("Reconnecting audio output...")
        scheduleEngineWork(.restart(profile: activeProfile, rollback: rollback))
        notifyModelDidChange()
    }

    private func scheduleDefaultOutputChange(
        _ result: Result<AudioOutputDevice, Error>,
        reason: DefaultOutputDeviceChangeReason,
        observerGeneration: Int
    ) {
        // Observer callbacks can arrive after stop/sleep/restart; the generation gates them to
        // the observer instance that is currently allowed to drive engine state.
        guard observerGeneration == observerCallbackGeneration,
            lifecycleState != .terminating,
            lifecycleState != .sleeping
        else {
            return
        }
        if isGloballyBypassed, lifecycleState == .waking, case .failure = result {
            // A fresh device lookup cannot confirm that the observer attached its device listeners.
            handleDefaultOutputChange(result)
            return
        }
        if processingIntent.awaitsRetry {
            if case .success(let output) = result {
                refreshCurrentOutputMetadata(from: output)
                diagnosticsObservedDeviceSampleRate = output.nominalSampleRate
                notifyModelDidChange()
            }
            return
        }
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
                        scheduleEngineResumeAfterCancelledTransition()
                    }
                    statusMessage = runningEngineStatusMessage(for: output)
                    onboardingAudioCaptureState = .running(outputName: output.name)
                    startAggregateStabilityMonitoring()
                    notifyModelDidChange()
                }
                return
            }
        }

        outputChangeGeneration += 1
        let generation = outputChangeGeneration
        outputChangeTask?.cancel()
        let shouldStopEngine =
            !isGloballyBypassed
            && shouldStopEngineForSettlingOutputChange(
                result,
                reason: reason
            )
        let shouldMuteOutput = !isGloballyBypassed && shouldMuteForSettlingOutputChange(result)
        if shouldStopEngine, pendingOutputTransitionAction != .stopped {
            suspendForOutputSettlement()
        } else if shouldMuteOutput, pendingOutputTransitionAction == .none {
            pendingOutputTransitionAction = .muted
            onboardingAudioCaptureState = .pending
            scheduleEngineMuteForTransition()
        }
        let settlingDelay = outputChangeSettlingDelay(
            for: result,
            transitionAction: pendingOutputTransitionAction
        )
        if shouldStopEngine || shouldMuteOutput {
            statusMessage = outputChangeStatusMessage(for: result)
            notifyModelDidChange()
        }
        let sleep = outputChangeSleep
        outputChangeTask = Task { @MainActor [weak self] in
            try? await sleep(settlingDelay)
            guard !Task.isCancelled,
                self?.observerCallbackGeneration == observerGeneration
            else {
                return
            }
            guard self?.outputChangeGeneration == generation else {
                return
            }
            guard self?.lifecycleState != .terminating,
                self?.lifecycleState != .sleeping
            else {
                return
            }
            guard let self else {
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

    private func shouldStopEngineForSettlingOutputChange(
        _ result: Result<AudioOutputDevice, Error>,
        reason: DefaultOutputDeviceChangeReason
    ) -> Bool {
        let hasOwnedGraph = isRunning || engineStartTask != nil || engineStateNeedsStop
        guard hasOwnedGraph else {
            return false
        }
        if engineStartTask != nil {
            if case .failure = result { return true }
            if case .success(let next) = result {
                let uid = pendingEngineStartOutput?.uid ?? currentOutputUID
                let rate = pendingEngineStartOutput?.nominalSampleRate ?? currentOutputSampleRate
                if next.uid != uid || next.nominalSampleRate != rate { return true }
            }
        }
        if reason.requiresFreshAudioGraph {
            return true
        }

        guard case .success(let output) = result,
            !currentOutputUID.isEmpty,
            output.uid == currentOutputUID,
            output.nominalSampleRate != currentOutputSampleRate
                || output.outputChannelCount != currentOutputChannelCount
        else {
            return false
        }

        return true
    }

    private func shouldMuteForSettlingOutputChange(_ result: Result<AudioOutputDevice, Error>) -> Bool {
        guard case .success(let output) = result,
            !currentOutputUID.isEmpty
        else {
            return false
        }

        let outputChanged =
            output.uid != currentOutputUID
            || output.nominalSampleRate != currentOutputSampleRate
            || output.outputChannelCount != currentOutputChannelCount
        return outputChanged
            && (isRunning || engineStartTask != nil || engineStateNeedsStop)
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
        if let outputChangeSettlingDelayOverride {
            return outputChangeSettlingDelayOverride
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
        currentOutputUID = output.uid
        currentOutputSampleRate = output.nominalSampleRate
        currentOutputChannelCount = output.outputChannelCount
        currentOutputBufferFrameSize = output.bufferFrameSize
    }

    private func handleDefaultOutputChange(_ result: Result<AudioOutputDevice, Error>) {
        guard lifecycleState != .terminating,
            lifecycleState != .sleeping
        else {
            return
        }

        clearProgrammeComparisonSession(restoringEqualizedRendererIfRunning: true)
        let rollback = profileRollback()
        switch result {
        case .success(let output):
            diagnosticsObservedDeviceSampleRate = output.nominalSampleRate
            lastHandledDefaultOutput = output
            refreshCurrentOutputMetadata(from: output)
            activeProfile = profileStore.profile(forOutputUID: output.uid)
            if let legacyBypassedProfileIDs {
                recordGlobalBypass(legacyBypassedProfileIDs.contains(activeProfile.id))
            }
            selectedProfileID = activeProfile.id
            draftProfile = activeProfile

            if isGloballyBypassed {
                disableActiveProfileProcessing(
                    updateMetrics: false,
                    onboardingState: .bypassed
                )
            } else if let message = impulseResponseCompatibilityFailureMessage(
                profile: activeProfile,
                processingSampleRate: processingSampleRateForSettings(),
                outputChannelCount: output.outputChannelCount
            ) {
                disableActiveProfileProcessing(
                    updateMetrics: false,
                    onboardingState: .failed(message: message)
                )
                statusMessage = message
            } else {
                scheduleEngineStart(output: output, profile: activeProfile, rollback: rollback)
            }
        case .failure(let error):
            diagnosticsObservedDeviceSampleRate = 0
            diagnosticsTransportType = nil
            diagnosticsLatencyMetadata = nil
            lastHandledDefaultOutput = nil
            if lifecycleState == .waking {
                scheduleWakeReconnectRetry(
                    status: localized("Waiting for audio output after wake: \(error.localizedDescription)"))
                return
            }
            invalidatePendingEngineStart()
            if !isGloballyBypassed { scheduleRendererSuspension() }
            lifecycleState = .stopped
            statusMessage = localized("Default output unavailable: \(error.localizedDescription)")
            onboardingAudioCaptureState = .failed(message: statusMessage)
        }
        notifyModelDidChange()
    }

    private func scheduleEngineWork(_ work: EngineWork) {
        guard lifecycleState != .terminating,
            lifecycleState != .sleeping
        else {
            return
        }
        // Every tap start passes through here, so this alone guarantees a non-permitting license
        // never starts the tap. The earlier gates exist to leave coherent status behind.
        guard !isGloballyBypassed else { return }
        guard processingIsLicensed else {
            blockProcessingForLicense()
            return
        }

        guard !processingIntent.awaitsRetry, licenseStopTask == nil else { return }
        processingIntent = .requested
        engineStartGeneration += 1
        let generation = engineStartGeneration
        onboardingAudioCaptureState = .pending
        pauseEngineMonitoring()
        engineStartTask?.cancel()
        switch work {
        case .start(let output, _, _, _):
            pendingEngineStartOutput = output
        case .restart:
            pendingEngineStartOutput = nil
        case .recoverRenderStall(let output, _, _):
            pendingEngineStartOutput = output
        }

        let engine = engine
        let defaultOutputLookup = defaultOutputLookup
        let engineWorkExecutor = engineWorkExecutor
        let attemptedRollback = profileRollback()
        let confirmation = EngineProfileConfirmation(attemptedRollback)
        let failedAttempt = FailedEngineProfileAttempt(
            profileID: work.profile.id,
            previous: work.rollback,
            attempted: attemptedRollback, generation: saveGeneration
        )
        let confirmedEngineProfileState = confirmedEngineProfileState
        let expectedOutput = lastHandledDefaultOutput
        let bufferSelections = aggregateBufferPolicyStore.selectionSnapshot()
        let workTask = engineWorkExecutor.enqueue(priority: .userInitiated) {
            Self.performEngineWork(
                work,
                confirmation: confirmation,
                failedAttempt: failedAttempt,
                confirmedState: confirmedEngineProfileState,
                engine: engine,
                defaultOutputLookup: defaultOutputLookup,
                expectedOutput: expectedOutput,
                bufferSelections: bufferSelections
            )
        }

        engineStartTask = Task { @MainActor [weak self] in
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
        }
    }

    private func scheduleEngineStart(
        output: AudioOutputDevice,
        profile: EQProfile,
        rollback: ProfileRollback?,
        aggregateBufferFrameSize requestedFrameSize: UInt32? = nil
    ) {
        let route = try? engine.aggregateRouteFingerprint(for: output)
        let frameSize =
            requestedFrameSize
            ?? route.map { aggregateBufferFrameSize(for: $0, isBluetooth: output.isBluetoothTransport) }
            ?? AggregateBufferPolicyStore.defaultFrameSize(isBluetooth: output.isBluetoothTransport)
        scheduleEngineWork(
            .start(
                output: output,
                profile: profile,
                rollback: rollback,
                aggregateBufferFrameSize: frameSize
            ))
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
        guard selection.mode != .automatic,
            let fixedBufferRecovery,
            fixedBufferRecovery.route == route,
            fixedBufferRecovery.preferredFrameSize == selection.frameSize
        else {
            return selection.frameSize
        }
        return fixedBufferRecovery.session.runtimeFrameSize
    }

    private func activeAggregateRouteFingerprint(
        for output: AudioOutputDevice
    ) -> AggregateAudioRouteFingerprint? {
        return try? engine.aggregateRouteFingerprint(for: output)
    }

    private func clearFixedBufferRecoveryAndRestorePreference() {
        guard let fixedBufferRecovery else {
            return
        }
        let preferredFrameSize = fixedBufferRecovery.preferredFrameSize
        self.fixedBufferRecovery = nil
        let engine = engine
        engineWorkExecutor.enqueue(priority: .userInitiated) {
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
        guard lifecycleState != .terminating,
            lifecycleState != .sleeping
        else {
            return
        }

        guard !processingWasStopped, !isGloballyBypassed, !processingIntent.awaitsRetry else { return }

        guard pendingOutputTransitionAction != .stopped else {
            return
        }

        guard processingIsLicensed else {
            blockProcessingForLicense()
            return
        }

        let processingSampleRate = processingSampleRateForSettings()
        if let message = impulseResponseCompatibilityFailureMessage(
            profile: activeProfile,
            processingSampleRate: processingSampleRate,
            outputChannelCount: currentOutputChannelCount
        ) {
            disableActiveProfileProcessing(
                updateMetrics: true,
                onboardingState: .failed(message: message)
            )
            statusMessage = message
            return
        }

        if rebuildBuffer, let output = outputForBufferRebuild {
            fixedBufferRecovery = nil
            pendingAggregateBufferIncrease = nil
            scheduleEngineStart(output: output, profile: activeProfile, rollback: rollback)
            return
        }
        if hasPendingProfileReplacingEngineWork {
            reschedulePendingEngineStartWithActiveProfile(rollback: rollback)
            return
        }

        if lifecycleState == .waking {
            reschedulePendingEngineStartWithActiveProfile()
            return
        }

        startObserver(sendInitialValue: false)
        if isRunning {
            if engine.updateDSP(profile: activeProfile) != nil {
                confirmedEngineProfileState.confirm(EngineProfileConfirmation(profileRollback()))
                statusMessage = processingStatus(outputName: currentOutputName, profileName: activeProfile.name)
                onboardingAudioCaptureState = .running(outputName: currentOutputName)
            } else {
                restartEngineWithActiveProfile(rollback: rollback)
            }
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
        if case .failed = onboardingState {
            scheduleRendererSuspension()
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

    func toggleMenuProcessing() {
        setBypass(menuProcessingEnabled)
    }

    private var engineStateNeedsStop: Bool {
        switch engine.state {
        case .running, .failed:
            return true
        case .stopped:
            return engine.holdsProcessingMute
        }
    }

    private func scheduleRendererSuspension() {
        guard processingIsLicensed else { return }
        pendingRendererSuspensions += 1
        recordDiagnosticsRuntimeStop()
        let engine = engine
        let generation = engineStartGeneration
        let confirmedState = confirmedEngineProfileState
        let task = engineWorkExecutor.enqueue(priority: .userInitiated) {
            confirmedState.clear()
            return Result { try engine.suspendRenderer() }
        }
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self else { return }
            self.pendingRendererSuspensions -= 1
            guard self.engineStartGeneration == generation else { return }
            if case .failure(let error) = result {
                self.statusMessage = self.audioEngineStatusMessage(error)
            }
            self.notifyModelDidChange()
        }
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

    private func scheduleEngineMuteForTransition() {
        let engine = engine
        let engineWorkExecutor = engineWorkExecutor
        engineWorkExecutor.enqueue(priority: .userInitiated) {
            engine.muteOutputForTransition()
        }
    }

    private func scheduleEngineResumeAfterCancelledTransition() {
        let engine = engine
        let engineWorkExecutor = engineWorkExecutor
        engineWorkExecutor.enqueue(priority: .userInitiated) {
            engine.resumeOutputAfterCancelledTransition()
        }
    }

    private func enqueueEngineStop() -> Task<AudioEngineMetrics, Never> {
        let engine = engine
        let engineWorkExecutor = engineWorkExecutor
        let confirmedEngineProfileState = confirmedEngineProfileState
        return engineWorkExecutor.enqueue(priority: .userInitiated) {
            engine.stop()
            confirmedEngineProfileState.clear()
            return engine.snapshotMetrics()
        }
    }

    nonisolated private static func performEngineWork(
        _ work: EngineWork,
        confirmation: EngineProfileConfirmation,
        failedAttempt: FailedEngineProfileAttempt,
        confirmedState: ConfirmedEngineProfileState,
        engine: any AudioEngineControlling,
        defaultOutputLookup: any DefaultOutputLookingUp,
        expectedOutput: AudioOutputDevice?,
        bufferSelections: [AggregateAudioRouteFingerprint: AggregateBufferSelection]
    ) -> EngineWorkResult {
        var attemptedOutput: AudioOutputDevice?
        do {
            let output: AudioOutputDevice
            switch work {
            case .start(
                let requestedOutput,
                let profile,
                let rollback,
                let aggregateBufferFrameSize
            ):
                guard !Task.isCancelled else {
                    confirmedState.recordCancelledAttempt(failedAttempt)
                    return .cancelled
                }
                attemptedOutput = requestedOutput
                do {
                    engine.setPreferredAggregateBufferFrameSize(aggregateBufferFrameSize)
                    try engine.start(output: requestedOutput, profile: profile)
                } catch {
                    if case .running(let activeOutput) = engine.state {
                        guard activeOutput.matchesRenderRoute(requestedOutput) else {
                            try engine.suspendRenderer()
                            confirmedState.clear()
                            throw error
                        }
                        return .profileChangeNotApplied(
                            error,
                            activeOutput,
                            confirmedState.reconciliation(
                                after: failedAttempt,
                                fallback: rollback.map(EngineProfileConfirmation.init)
                            )
                        )
                    }
                    throw error
                }
                if case .running(let activeOutput) = engine.state {
                    output = activeOutput
                } else {
                    output = requestedOutput
                }
            case .restart(let profile, let rollback):
                switch engine.state {
                case .running(let runningOutput):
                    guard !Task.isCancelled else {
                        confirmedState.recordCancelledAttempt(failedAttempt)
                        return .cancelled
                    }
                    attemptedOutput = runningOutput
                    do {
                        try engine.update(profile: profile)
                    } catch {
                        if case .running(let activeOutput) = engine.state {
                            return .profileChangeNotApplied(
                                error,
                                activeOutput,
                                confirmedState.reconciliation(
                                    after: failedAttempt,
                                    fallback: rollback.map(EngineProfileConfirmation.init)
                                )
                            )
                        }
                        throw error
                    }
                    guard case .running(let activeOutput) = engine.state else {
                        return .failure(
                            EngineWorkFailure(message: localized("Default output unavailable")),
                            attemptedOutput
                        )
                    }
                    output = activeOutput
                case .stopped, .failed:
                    let defaultOutput = try defaultOutputLookup.defaultOutputDevice()
                    guard expectedOutput?.matchesRenderRoute(defaultOutput) == true else {
                        return .routeChanged(defaultOutput)
                    }
                    attemptedOutput = defaultOutput
                    if Task.isCancelled {
                        confirmedState.recordCancelledAttempt(failedAttempt)
                        return .cancelled
                    }
                    let route = try? engine.aggregateRouteFingerprint(for: defaultOutput)
                    let selection = route.flatMap { bufferSelections[$0] }
                    let defaultFrameSize = AggregateBufferPolicyStore.defaultFrameSize(
                        isBluetooth: defaultOutput.isBluetoothTransport
                    )
                    let frameSize =
                        selection.map {
                            $0.mode == .automatic ? max($0.frameSize, defaultFrameSize) : $0.frameSize
                        } ?? defaultFrameSize
                    engine.setPreferredAggregateBufferFrameSize(frameSize)
                    try engine.start(output: defaultOutput, profile: profile)
                    if case .running(let activeOutput) = engine.state {
                        output = activeOutput
                    } else {
                        output = defaultOutput
                    }
                }
            case .recoverRenderStall(
                let requestedOutput,
                let profile,
                let aggregateBufferFrameSize
            ):
                attemptedOutput = requestedOutput
                try engine.suspendRenderer()
                confirmedState.clear()
                guard !Task.isCancelled else {
                    confirmedState.recordCancelledAttempt(failedAttempt)
                    return .cancelled
                }
                engine.setPreferredAggregateBufferFrameSize(aggregateBufferFrameSize)
                try engine.start(output: requestedOutput, profile: profile)
                if case .running(let activeOutput) = engine.state {
                    output = activeOutput
                } else {
                    output = requestedOutput
                }
            }
            confirmedState.confirm(confirmation)
            return .success(output, engine.snapshotLatencyMetadata())
        } catch AudioDeviceAvailabilityError.defaultOutputChanged(let current) {
            confirmedState.clear()
            return .routeChanged(current)
        } catch {
            switch engine.state {
            case .running:
                break
            case .stopped, .failed:
                confirmedState.clear()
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
        guard case .success = result else {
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
        aggregateBufferNotifier.notifyBluetoothBufferDefault()
    }

    private func completeEngineWork(_ result: EngineWorkResult, generation: Int) {
        guard generation == engineStartGeneration,
            lifecycleState != .terminating,
            lifecycleState != .sleeping
        else {
            return
        }

        engineStartTask = nil
        pendingEngineStartOutput = nil

        switch result {
        case .success(let output, let latencyMetadata):
            refreshCurrentOutputMetadata(from: output)
            recordDiagnosticsRuntimeStart(latencyMetadata: latencyMetadata)
            activeAggregateRoute = activeAggregateRouteFingerprint(for: output)
            clearFixedBufferRecoveryIfRouteChanged()
            lifecycleState = .running
            onboardingAudioCaptureState = .running(outputName: output.name)
            wakeReconnectAttempts = 0
            statusMessage = runningEngineStatusMessage(for: output)
            completePendingAggregateBufferIncreaseIfNeeded(output: output)
            notifyBluetoothBufferDefaultIfNeeded()
            startAggregateStabilityMonitoring()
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
        case .profileChangeNotApplied(_, let output, let reconciliation):
            refreshCurrentOutputMetadata(from: output)
            activeAggregateRoute = activeAggregateRouteFingerprint(for: output)
            clearFixedBufferRecoveryIfRouteChanged()
            if let reconciliation {
                restoreEngineProfileReconciliation(reconciliation, persist: true)
                confirmedEngineProfileState.acknowledge(reconciliation)
                statusMessage = localized(
                    "Profile change was not applied; audio is still running with \(reconciliation.confirmation.activeProfile.name)."
                )
            } else {
                statusMessage = localized(
                    "Profile change was not applied; audio is still running with \(activeProfile.name).")
            }
            lifecycleState = .running
            onboardingAudioCaptureState = .running(outputName: output.name)
            wakeReconnectAttempts = 0
            pendingAggregateBufferIncrease = nil
            notifyBluetoothBufferDefaultIfNeeded()
            startAggregateStabilityMonitoring()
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
        case .cancelled:
            return
        }
        if lifecycleState == .running {
            startRenderWatchdog()
        } else {
            renderWatchdog.pause()
        }
        notifyModelDidChange()
    }

    private func runningEngineStatusMessage(for output: AudioOutputDevice) -> String {
        return processingStatus(
            outputName: output.name,
            profileName: activeProfile.name
        )
    }

    private func clearFixedBufferRecoveryIfRouteChanged() {
        guard let fixedBufferRecovery else {
            return
        }
        let selection = aggregateBufferSelection(for: fixedBufferRecovery.route)
        if activeAggregateRoute != fixedBufferRecovery.route
            || selection.mode == .automatic
            || selection.frameSize != fixedBufferRecovery.preferredFrameSize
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
        let settlingDelay = aggregateStabilitySettlingDelay
        let cleanSessionDuration = aggregateCleanSessionDuration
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
            var sessionHadQualifyingInterruption = false
            var cleanSessionRecorded = false
            let cleanSessionDeadline = ContinuousClock.now.advanced(
                by: cleanSessionDuration
            )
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
                if nextCount > qualifyingBaseline {
                    let occurrenceCount = nextCount - qualifyingBaseline
                    qualifyingBaseline = nextCount
                    sessionHadQualifyingInterruption = true
                    if protectedHeadset {
                        self.suspendUntilRetry(
                            localized("Headset timing changed. Retry when the call route has settled."))
                        return
                    }
                    if selection.mode == .automatic {
                        if self.handleQualifyingAggregateInterruption(
                            on: route,
                            occurrences: occurrenceCount
                        ) {
                            return
                        }
                    }
                } else if nextCount < qualifyingBaseline {
                    qualifyingBaseline = nextCount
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

                if !cleanSessionRecorded,
                    !sessionHadQualifyingInterruption,
                    ContinuousClock.now >= cleanSessionDeadline
                {
                    cleanSessionRecorded = true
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

    private func handleFixedAggregateDeadlineBurst(
        on route: AggregateAudioRouteFingerprint
    ) -> Bool {
        guard activeAggregateRoute == route,
            lifecycleState == .running,
            engineStartTask == nil,
            case .running(let output) = engine.state
        else {
            return false
        }
        let selection = aggregateBufferSelection(for: route)
        guard selection.mode != .automatic else {
            return false
        }

        var recovery: FixedBufferRecovery
        if let fixedBufferRecovery,
            fixedBufferRecovery.route == route,
            fixedBufferRecovery.preferredFrameSize == selection.frameSize
        {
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

        switch action {
        case .rebuild(let frameSize):
            recordAutomaticRecovery(.deadlineMisses)
            pendingAggregateBufferIncrease = PendingAggregateBufferIncrease(
                route: route,
                outputName: output.name,
                previousFrameSize: frameSize,
                newFrameSize: frameSize,
                kind: .fixedRebuild
            )
            statusMessage = localized(
                "Audio deadlines were missed; rebuilding \(output.name) with \(frameSize)-frame buffers..."
            )
            notifyModelDidChange()
            scheduleEngineStart(
                output: output,
                profile: activeProfile,
                rollback: nil,
                aggregateBufferFrameSize: frameSize
            )
        case .temporarilyIncrease(let frameSize):
            recordAutomaticRecovery(.deadlineMisses)
            pendingAggregateBufferIncrease = PendingAggregateBufferIncrease(
                route: route,
                outputName: output.name,
                previousFrameSize: previousFrameSize,
                newFrameSize: frameSize,
                kind: .fixedTemporaryIncrease
            )
            statusMessage = localized(
                "\(selection.frameSize)-frame processing became unstable; temporarily switching \(output.name) to \(frameSize)-frame buffers..."
            )
            notifyModelDidChange()
            scheduleEngineStart(
                output: output,
                profile: activeProfile,
                rollback: nil,
                aggregateBufferFrameSize: frameSize
            )
        case .stop:
            suspendUntilRetry(
                localized(
                    "\(recovery.session.runtimeFrameSize)-frame processing missed audio deadlines again, so GlassEQ stopped processing. Retry the audio engine when ready."
                ))
        }
        return true
    }

    private func handleQualifyingAggregateInterruption(
        on route: AggregateAudioRouteFingerprint,
        occurrences: UInt64
    ) -> Bool {
        guard activeAggregateRoute == route,
            lifecycleState == .running,
            engineStartTask == nil,
            case .running(let output) = engine.state
        else {
            return false
        }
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
            notifyModelDidChange()
            scheduleEngineStart(
                output: output,
                profile: activeProfile,
                rollback: nil,
                aggregateBufferFrameSize: nextFrameSize
            )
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
        guard activeAggregateRoute == route,
            lifecycleState == .running,
            engineStartTask == nil,
            case .running(let output) = engine.state
        else {
            return false
        }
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
            notifyModelDidChange()
            scheduleEngineStart(
                output: output,
                profile: activeProfile,
                rollback: nil,
                aggregateBufferFrameSize: nextFrameSize
            )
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
            switch pendingAggregateBufferIncrease.kind {
            case .automatic, .fixedTemporaryIncrease:
                diagnosticsBufferEscalations &+= 1
            case .fixedRebuild:
                break
            }
        }
        switch pendingAggregateBufferIncrease.kind {
        case .automatic:
            aggregateBufferNotifier.notifyBufferIncrease(
                outputName: pendingAggregateBufferIncrease.outputName,
                previousFrameSize: pendingAggregateBufferIncrease.previousFrameSize,
                newFrameSize: pendingAggregateBufferIncrease.newFrameSize
            )
        case .fixedRebuild:
            aggregateBufferNotifier.notifyFixedBufferRebuild(
                outputName: pendingAggregateBufferIncrease.outputName,
                frameSize: pendingAggregateBufferIncrease.newFrameSize
            )
        case .fixedTemporaryIncrease:
            let preferredFrameSize = aggregateBufferSelection(
                for: pendingAggregateBufferIncrease.route
            ).frameSize
            aggregateBufferNotifier.notifyTemporaryBufferIncrease(
                outputName: pendingAggregateBufferIncrease.outputName,
                preferredFrameSize: preferredFrameSize,
                runtimeFrameSize: pendingAggregateBufferIncrease.newFrameSize
            )
        }
    }

    private func restoreEngineProfileReconciliation(
        _ reconciliation: EngineProfileReconciliation,
        persist: Bool
    ) {
        for failedAttempt in reconciliation.failedAttempts.reversed()
        where failedAttempt.generation >= lastLibraryImportGeneration {
            if failedAttempt.previousProfile != failedAttempt.attemptedProfile,
                profileStore.profiles.first(where: { $0.id == failedAttempt.profileID })
                    == failedAttempt.attemptedProfile
            {
                profileStore.profiles.removeAll { $0.id == failedAttempt.profileID }
                if let previousProfile = failedAttempt.previousProfile {
                    let insertionIndex = min(
                        failedAttempt.previousProfileIndex ?? profileStore.profiles.endIndex,
                        profileStore.profiles.endIndex
                    )
                    profileStore.profiles.insert(
                        previousProfile,
                        at: insertionIndex
                    )
                }
            }
            for mappingChange in failedAttempt.mappingChanges.reversed() {
                let currentMapping = profileStore.outputMappings.first {
                    $0.outputDeviceUID == mappingChange.outputUID
                }
                guard currentMapping == mappingChange.attempted else {
                    continue
                }
                profileStore.outputMappings.removeAll {
                    $0.outputDeviceUID == mappingChange.outputUID
                }
                if let previousMapping = mappingChange.previous {
                    profileStore.outputMappings.insert(
                        previousMapping,
                        at: min(
                            mappingChange.previousIndex ?? profileStore.outputMappings.endIndex,
                            profileStore.outputMappings.endIndex
                        )
                    )
                }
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
                $0.id == confirmation.activeProfile.id
            } ?? profileStore.profiles[0]
        profileStore.outputMappings.removeAll { !profileIDs.contains($0.profileID) }
        if !profileIDs.contains(profileStore.fallbackProfileID) {
            profileStore.fallbackProfileID = storedConfirmation.id
        }
        activeProfile = confirmation.activeProfile
        if !profileStore.profiles.contains(where: { $0.id == selectedProfileID }) {
            selectedProfileID = storedConfirmation.id
        }
        if !profileStore.profiles.contains(where: { $0.id == draftProfile.id }) {
            draftProfile =
                profileStore.profiles.first(where: { $0.id == selectedProfileID })
                ?? storedConfirmation
        }
        if persist {
            saveStore()
        }
    }

    private func reschedulePendingEngineStartWithActiveProfile(rollback: ProfileRollback? = nil) {
        guard hasPendingProfileReplacingEngineWork else {
            return
        }
        if let output = pendingEngineStartOutput {
            scheduleEngineStart(output: output, profile: activeProfile, rollback: rollback)
        } else {
            scheduleEngineWork(.restart(profile: activeProfile, rollback: rollback))
        }
    }

    private var hasPendingProfileReplacingEngineWork: Bool {
        engineStartTask != nil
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
        outputChangeGeneration += 1
        let generation = outputChangeGeneration
        outputChangeTask?.cancel()
        pendingOutputTransitionAction = .none
        outputChangeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: self?.wakeReconnectDelayOverride ?? WakeReconnectPolicy.retryDelay)
            guard !Task.isCancelled,
                self?.outputChangeGeneration == generation,
                self?.lifecycleState == .waking
            else {
                return
            }
            self?.requestWakeReconnectAttempt()
        }
    }

    func makeLibraryBackup() throws -> ProfileLibraryBackup {
        if profilePersistenceMode != .migrationBackupFailed { try ensureProfileStoreWritable() }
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
        let pending = try await PendingLibraryImport.prepare(
            backup, filename: filename, current: makeLibraryBackup().profileStore, generation: saveGeneration)
        try Task.checkCancellation()
        guard pending.generation == saveGeneration else { throw Self.libraryPreviewChanged }
        pendingLibraryImport = pending
        return pending.preview
    }

    private static var libraryPreviewChanged: SettingsCommandFailure {
        SettingsCommandFailure(message: localized("The library changed after the preview. Open the file again."))
    }

    func cancelLibraryImport() { pendingLibraryImport = nil }

    private var backupsDirectory: URL { LibraryBackupFile.automaticBackupsDirectory(besideStoreAt: storeURL) }

    func showLibraryBackups() throws {
        try FileManager.default.createDirectory(at: backupsDirectory, withIntermediateDirectories: true)
        guard workspaceOpener.open(backupsDirectory) else {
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
        guard let chosen = mode == .replace ? pending.replacement : pending.addition else {
            throw SettingsCommandFailure(
                message: (mode == .replace ? pending.preview.replaceFailure : pending.preview.mergeFailure)
                    ?? localized("This library cannot be imported."))
        }
        let candidate = chosen.store
        if candidate == previous.profileStore && !(mode == .replace && hasPendingProfileReplacingEngineWork) {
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
        try Task.checkCancellation()
        guard pending.generation == saveGeneration else { throw Self.libraryPreviewChanged }
        guard rename(staged.path, storeURL.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        uncommittedBackup = nil
        let choicesChanged = previous.profileStore.fixedBuffers != candidate.fixedBuffers
        let targetOutput = choicesChanged ? outputForBufferRebuild : nil
        let targetRoute = targetOutput.flatMap(activeAggregateRouteFingerprint) ?? activeAggregateRoute
        let bluetooth = targetOutput?.isBluetoothTransport ?? currentOutputIsBluetooth
        let oldFrameSize = targetRoute.map { aggregateBufferFrameSize(for: $0, isBluetooth: bluetooth) }
        let oldProfile = previous.profileStore.profile(forOutputUID: currentOutputUID)
        let nextProfile = candidate.profile(forOutputUID: currentOutputUID)
        saveGeneration += 1
        let committedGeneration = saveGeneration
        lastLibraryImportGeneration = committedGeneration
        pendingPreparedSave = nil
        profileStore = candidate
        let changeProfile = mode == .replace || oldProfile != nextProfile
        if let recovery = fixedBufferRecovery {
            let selection = aggregateBufferSelection(for: recovery.route)
            if selection.mode == .automatic || selection.frameSize != recovery.preferredFrameSize {
                fixedBufferRecovery = nil
            }
        }
        let rebuild =
            oldFrameSize != targetRoute.map { aggregateBufferFrameSize(for: $0, isBluetooth: bluetooth) }
            || (targetRoute == nil && hasPendingProfileReplacingEngineWork && choicesChanged)
        let previousActive = activeProfile
        if changeProfile {
            activeProfile = nextProfile
            if mode == .replace {
                selectedProfileID = nextProfile.id
                draftProfile = nextProfile
            }
        }
        if processingIntent == .requested && ((changeProfile && previousActive != nextProfile) || rebuild) {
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
        guard !profilePersistenceMode.isProtected else {
            pendingSaveTask?.cancel()
            pendingSaveTask = nil
            return
        }
        saveGeneration += 1
        let generation = saveGeneration
        pendingPreparedSave = prepared
        let store = profileStore
        let storeWriter = storeWriter
        let saveDebounceDelay = saveDebounceDelay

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
        guard !profilePersistenceMode.isProtected else {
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
        if profilePersistenceMode == .migrationBackupFailed {
            throw SettingsCommandFailure(message: Self.migrationFailureMessage)
        }
        guard profilePersistenceMode.isProtected else {
            throw SettingsCommandFailure(
                message: localized("Profile store reset is only available while the current store is protected."))
        }
        pendingSaveTask?.cancel()
        await pendingSaveTask?.value
        pendingSaveTask = nil

        let result = try await storeWriter.resetUnsupportedStore()
        profilePersistenceMode = .normal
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

    func requestQuit() {
        Task { @MainActor [weak self] in
            guard let self else {
                NSApplication.shared.terminate(nil)
                return
            }
            await self.stopAcceptingSettingsCommandsAndWait()
            guard await self.flushStoreBeforeQuit() else {
                self.resumeSettingsCommandsAfterCancelledQuit()
                return
            }
            await self.cleanupForTerminationAndWait()
            GlassEQAppDelegate.allowNextTerminationImmediately()
            NSApplication.shared.terminate(nil)
        }
    }

    func retryAudioEngine() {
        guard !isGloballyBypassed, lifecycleState != .terminating,
            lifecycleState != .sleeping,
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
        if processingIntent.awaitsRetry || retryPlayback != nil {
            renderWatchdog.reset()
            start()
            return
        }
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
            notifyModelDidChange()
            scheduleEngineStart(
                output: output,
                profile: activeProfile,
                rollback: nil,
                aggregateBufferFrameSize: restoredFixedFrameSize
            )
            return
        }
        restartEngineWithActiveProfile()
    }

    func retryAutomaticAggregateBuffer() throws {
        try setAggregateBufferMode(.automatic, retryAutomatic: true)
    }

    func setAggregateBufferMode(_ mode: SettingsAggregateBufferMode, retryAutomatic: Bool = false) throws {
        guard let route = activeAggregateRoute, isRunning, engineStartTask == nil,
            case .running(let output) = engine.state
        else {
            throw SettingsCommandFailure(
                message: localized("Automatic buffer tuning is unavailable on this output route."))
        }
        if profilePersistenceMode.isProtected && profileStore.fixedBuffers != nil { try ensureProfileStoreWritable() }
        var store = profileStore
        var prepared: ProfilePersistence.PreparedSave?
        if !profilePersistenceMode.isProtected && aggregateBufferSelection(for: route).mode != mode {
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
        notifyModelDidChange()
        scheduleEngineStart(output: output, profile: activeProfile, rollback: nil, aggregateBufferFrameSize: frameSize)
    }

    func openPrivacySettings() throws {
        let urls = [
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
            URL(string: "x-apple.systempreferences:com.apple.preference.security"),
        ].compactMap { $0 }
        for url in urls where workspaceOpener.open(url) {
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

    private func processingStatus(outputName: String, profileName: String) -> String {
        guard !outputName.isEmpty, outputName != noOutputName else {
            return localized("Processing \(profileName)")
        }
        return localized("Processing \(outputName) with \(profileName)")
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
                try? await Task.sleep(for: self?.renderWatchdogPollInterval ?? .milliseconds(500))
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
                self.handleRenderWatchdogAction(action, generation: generation)
                return
            }
        }
    }

    private func handleRenderWatchdogAction(
        _ action: AudioRenderWatchdogAction,
        generation: Int
    ) {
        guard isRunning,
            engineStartTask == nil,
            engineStartGeneration == generation,
            case .running(let output) = engine.state
        else {
            return
        }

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
            notifyModelDidChange()
            scheduleEngineWork(
                .recoverRenderStall(
                    output: output,
                    profile: activeProfile,
                    aggregateBufferFrameSize: frameSize
                ))
        case .stop:
            suspendUntilRetry(
                localized(
                    "Audio rendering stalled again, so GlassEQ stopped processing. Retry the audio engine when ready."
                ))
        }
    }

    private func preserveFailedStartForRetry() {
        if processingIntent == .requested, retryPlayback == .muted {
            processingIntent = .awaitingRetry(statusMessage, .muted)
        }
    }

    private func restoreRetryAfterInterruption(_ reason: String, playback: RetryPlayback) {
        if playback == .muted, !engine.holdsProcessingMute, pendingRendererSuspensions == 0 {
            scheduleRendererSuspension()
        }
        statusMessage = reason
        onboardingAudioCaptureState = .failed(message: reason)
        startObserver(sendInitialValue: true)
        notifyModelDidChange()
    }

    private func suspendUntilRetry(_ message: String) {
        processingIntent = .awaitingRetry(message, .muted)
        clearProgrammeComparisonSession()
        invalidatePendingOutputChange()
        invalidatePendingEngineStart()
        scheduleRendererSuspension()
        lifecycleState = .stopped
        statusMessage = message
        onboardingAudioCaptureState = .failed(message: message)
        notifyModelDidChange()
    }

    func notifyModelDidChange() {
        engineIsHoldingMute = engine.holdsProcessingMute
        NotificationCenter.default.post(name: .glassEQModelDidChange, object: self)
        settingsCoordinator.modelDidChange()
        fallbackEditor?.accept(snapshot: settingsSnapshot())
    }

    private func notifyMetricsDidChange() {
        NotificationCenter.default.post(name: .glassEQMetricsDidChange, object: self)
        settingsCoordinator.metricsDidChange()
        fallbackEditor?.accept(metrics: settingsMetricsSnapshot())
    }

    private func stopObserver() {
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
        engineStartGeneration += 1
        engineStartTask?.cancel()
        engineStartTask = nil
        clearFixedBufferRecoveryAndRestorePreference()
        pauseEngineMonitoring()
        pendingEngineStartOutput = nil
        activeAggregateRoute = nil
        pendingAggregateBufferIncrease = nil
    }

    private func installLifecycleObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        lifecycleObserverTokens.append(
            workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in
                    self?.handleWillSleep()
                }
            }
        )
        lifecycleObserverTokens.append(
            workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in
                    self?.handleDidWake()
                }
            }
        )
        lifecycleObserverTokens.append(
            workspaceCenter.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleDidWake()
                }
            }
        )
        lifecycleObserverTokens.append(
            workspaceCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in
                    self?.handleDidWake()
                }
            }
        )
        lifecycleObserverTokens.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    await self?.cleanupForTerminationAndWait()
                }
            }
        )
    }

    func handleWillSleep() {
        guard lifecycleState != .terminating, lifecycleState != .sleeping else {
            return
        }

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
        let generation = outputChangeGeneration
        wakeReconnectAttempts = 0
        lifecycleState = .waking
        onboardingAudioCaptureState = .pending
        statusMessage = localized("Reconnecting audio output...")
        notifyModelDidChange()
        let initialDelay = wakeReconnectDelayOverride ?? .seconds(1)
        let licenseStop = licenseStopTask
        outputChangeTask = Task { @MainActor [weak self] in
            await licenseStop?.value
            try? await Task.sleep(for: initialDelay)
            guard !Task.isCancelled,
                self?.outputChangeGeneration == generation,
                self?.lifecycleState == .waking
            else {
                return
            }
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

    func cleanupForTermination() {
        guard prepareForTermination(shutdownSettings: true) else {
            return
        }
        scheduleEngineStop(updateMetrics: false)
    }

    func cleanupForTerminationAndWait() async {
        await stopAcceptingSettingsCommandsAndWait()
        guard prepareForTermination(shutdownSettings: false) else {
            return
        }
        await settingsCoordinator.shutdownAndWait()
        // The engine stop is queued before the Keychain checkpoint so a slow Security call can
        // never delay the return to dry playback.
        let stopTask = enqueueEngineStop()
        if case let .provider(provider) = licensing {
            await finishLicenseOperationBeforeTermination()
            await provider.checkpoint()
        }
        _ = await stopTask.value
        if case let .provider(provider) = licensing {
            await provider.shutdown()
        }
    }

    private func prepareForTermination(shutdownSettings: Bool) -> Bool {
        guard lifecycleState != .terminating else {
            return false
        }
        lifecycleState = .terminating
        acceptsSettingsCommands = false
        invalidatePendingOutputChange()
        invalidatePendingEngineStart()
        metricsTask?.cancel()
        metricsTask = nil
        stopObserver()
        clearProgrammeComparisonSession()
        onboardingAudioCaptureState = .idle
        if shutdownSettings {
            settingsCoordinator.shutdown()
        }
        notifyModelDidChange()
        return true
    }

    private func audioEngineFailureCategory(_ error: Error) -> AudioEngineFailure.Category? {
        if let failure = error as? AudioEngineFailure {
            return failure.category
        }
        if let coreAudioError = error as? CoreAudioError {
            return classifyCoreAudioError(coreAudioError).category
        }
        if error is AudioDeviceAvailabilityError {
            return .outputDeviceUnavailable
        }
        return nil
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
        if let coreAudioError = error as? CoreAudioError {
            return audioEngineStatusMessage(classifyCoreAudioError(coreAudioError))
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
                    Text(model.processingWasStopped ? localized("Last Output") : localized("Output"))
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
                    Button(localized("Quit")) { model.requestQuit() }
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
