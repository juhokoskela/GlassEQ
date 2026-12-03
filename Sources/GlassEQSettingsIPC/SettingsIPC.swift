import Darwin
import Foundation
import GlassEQCore
import Synchronization

package enum SettingsBundleIdentity {
    package static let host: String = {
        #if DEBUG
            let debugHost = "com.glasseq.app.debug"
            if Bundle.main.bundleIdentifier == debugHost || Bundle.main.bundleIdentifier == debugHost + ".settings" {
                return debugHost
            }
        #endif
        return "com.glasseq.app"
    }()
    package static let helper = host + ".settings"
}

public enum SettingsPipeProcessSignalPolicy {
    private static let ignoreSIGPIPEOnce: Void = {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
    }()

    public static func ignoreBrokenPipeSignal() {
        _ = ignoreSIGPIPEOnce
    }
}

public enum SettingsImportFormat: String, CaseIterable, Codable, Identifiable, Sendable {
    case autoEQ = "AutoEQ / EqualizerAPO"
    case rew = "REW"

    public var id: String { rawValue }

    package func importProfile(_ text: String, name: String) throws -> EQProfile {
        switch self {
        case .autoEQ: try EQProfileTextImporter.importAutoEQ(text, profileName: name)
        case .rew: try EQProfileTextImporter.importREW(text, profileName: name)
        }
    }
}

public typealias SettingsProfileKind = EQMode
public typealias SettingsAggregateBufferMode = GlassEQCore.AggregateBufferMode
public typealias SettingsAudioCallbackSizeObservationDTO = AudioCallbackSizeObservation

public enum SettingsSection: String, Codable, Equatable, Sendable {
    case output
}

public struct SettingsAggregateBufferDTO: Codable, Equatable, Sendable {
    public var mode: SettingsAggregateBufferMode
    public var automaticFrameSize: UInt32
    public var defaultFrameSize: UInt32
    public var route: AggregateAudioRouteFingerprint?
    public var isAvailable: Bool { route != nil }

    public init(
        mode: SettingsAggregateBufferMode = .automatic,
        automaticFrameSize: UInt32 = 16,
        defaultFrameSize: UInt32 = 16,
        route: AggregateAudioRouteFingerprint? = nil
    ) {
        self.mode = mode
        self.automaticFrameSize = automaticFrameSize
        self.defaultFrameSize = defaultFrameSize
        self.route = route
    }
}

public enum SettingsAudioHealth: String, Codable, Equatable, Sendable {
    case stopped
    case stable
    case recovering
    case needsAttention
}

public enum SettingsAudioRecoveryReason: String, Codable, Equatable, Sendable {
    case renderStall
    case deadlineMisses
    case timestampDiscontinuity
}

public struct SettingsAudioStatusDTO: Codable, Equatable, Sendable {
    public var health: SettingsAudioHealth
    public var isUsingSaferBuffer: Bool

    public init(
        health: SettingsAudioHealth = .stopped,
        isUsingSaferBuffer: Bool = false
    ) {
        self.health = health
        self.isUsingSaferBuffer = isUsingSaferBuffer
    }
}

public struct SettingsAudioRouteDTO: Codable, Equatable, Sendable {
    public var transport: String
    public var isBluetoothTransport: Bool?
    public var observedDeviceSampleRate: Double
    public var activeDeviceSampleRate: Double
    public var processingSampleRate: Double
    public var nativeOutputStreamIndex: Int?
    public var physicalDeviceBufferFrameSize: UInt32?
    public var aggregateBufferFrameSize: UInt32?
    public var physicalOutputStreamChannelCounts: [Int]
    public var aggregateInputStreamChannelCounts: [Int]
    public var aggregateOutputStreamChannelCounts: [Int]
    public var physicalInputSafetyOffsetFrames: UInt32?
    public var physicalOutputSafetyOffsetFrames: UInt32?
    public var aggregateInputSafetyOffsetFrames: UInt32?
    public var aggregateOutputSafetyOffsetFrames: UInt32?

    public init(
        transport: String = "Unknown",
        isBluetoothTransport: Bool? = nil,
        observedDeviceSampleRate: Double = 0,
        activeDeviceSampleRate: Double = 0,
        processingSampleRate: Double = 0,
        nativeOutputStreamIndex: Int? = nil,
        physicalDeviceBufferFrameSize: UInt32? = nil,
        aggregateBufferFrameSize: UInt32? = nil,
        physicalOutputStreamChannelCounts: [Int] = [],
        aggregateInputStreamChannelCounts: [Int] = [],
        aggregateOutputStreamChannelCounts: [Int] = [],
        physicalInputSafetyOffsetFrames: UInt32? = nil,
        physicalOutputSafetyOffsetFrames: UInt32? = nil,
        aggregateInputSafetyOffsetFrames: UInt32? = nil,
        aggregateOutputSafetyOffsetFrames: UInt32? = nil
    ) {
        self.transport = transport
        self.isBluetoothTransport = isBluetoothTransport
        self.observedDeviceSampleRate = observedDeviceSampleRate
        self.activeDeviceSampleRate = activeDeviceSampleRate
        self.processingSampleRate = processingSampleRate
        self.nativeOutputStreamIndex = nativeOutputStreamIndex
        self.physicalDeviceBufferFrameSize = physicalDeviceBufferFrameSize
        self.aggregateBufferFrameSize = aggregateBufferFrameSize
        self.physicalOutputStreamChannelCounts = physicalOutputStreamChannelCounts
        self.aggregateInputStreamChannelCounts = aggregateInputStreamChannelCounts
        self.aggregateOutputStreamChannelCounts = aggregateOutputStreamChannelCounts
        self.physicalInputSafetyOffsetFrames = physicalInputSafetyOffsetFrames
        self.physicalOutputSafetyOffsetFrames = physicalOutputSafetyOffsetFrames
        self.aggregateInputSafetyOffsetFrames = aggregateInputSafetyOffsetFrames
        self.aggregateOutputSafetyOffsetFrames = aggregateOutputSafetyOffsetFrames
    }
}

public struct SettingsAudioObservationDTO: Codable, Equatable, Sendable {
    public var resetAt: Date?
    public var observationDurationSeconds: Double
    public var runtimeStartedAt: Date?
    public var runtimeDurationSeconds: Double

    public init(
        resetAt: Date? = nil,
        observationDurationSeconds: Double = 0,
        runtimeStartedAt: Date? = nil,
        runtimeDurationSeconds: Double = 0
    ) {
        self.resetAt = resetAt
        self.observationDurationSeconds = observationDurationSeconds
        self.runtimeStartedAt = runtimeStartedAt
        self.runtimeDurationSeconds = runtimeDurationSeconds
    }
}

public struct SettingsAudioRecoveryDTO: Codable, Equatable, Sendable {
    public var runtimeRebuilds: UInt64
    public var automaticRecoveries: UInt64
    public var bufferEscalations: UInt64
    public var lastReason: SettingsAudioRecoveryReason?
    public var lastRecoveryAt: Date?

    public init(
        runtimeRebuilds: UInt64 = 0,
        automaticRecoveries: UInt64 = 0,
        bufferEscalations: UInt64 = 0,
        lastReason: SettingsAudioRecoveryReason? = nil,
        lastRecoveryAt: Date? = nil
    ) {
        self.runtimeRebuilds = runtimeRebuilds
        self.automaticRecoveries = automaticRecoveries
        self.bufferEscalations = bufferEscalations
        self.lastReason = lastReason
        self.lastRecoveryAt = lastRecoveryAt
    }
}

public struct SettingsAudioDiagnosticsDTO: Codable, Equatable, Sendable {
    public var status: SettingsAudioStatusDTO
    public var route: SettingsAudioRouteDTO
    public var observation: SettingsAudioObservationDTO
    public var recovery: SettingsAudioRecoveryDTO

    public init(
        status: SettingsAudioStatusDTO = SettingsAudioStatusDTO(),
        route: SettingsAudioRouteDTO = SettingsAudioRouteDTO(),
        observation: SettingsAudioObservationDTO = SettingsAudioObservationDTO(),
        recovery: SettingsAudioRecoveryDTO = SettingsAudioRecoveryDTO()
    ) {
        self.status = status
        self.route = route
        self.observation = observation
        self.recovery = recovery
    }
}

@dynamicMemberLookup
public struct SettingsAudioMetricsDTO: Codable, Equatable, Sendable {
    public var engine: AudioEngineMetrics
    public var diagnostics: SettingsAudioDiagnosticsDTO

    public init(
        _ engine: AudioEngineMetrics = AudioEngineMetrics(),
        diagnostics: SettingsAudioDiagnosticsDTO = SettingsAudioDiagnosticsDTO()
    ) {
        self.engine = engine
        self.diagnostics = diagnostics
    }

    public subscript<Value>(dynamicMember keyPath: WritableKeyPath<AudioEngineMetrics, Value>) -> Value {
        get { engine[keyPath: keyPath] }
        set { engine[keyPath: keyPath] = newValue }
    }
}

public struct SettingsProfileStoreProtectionDTO: Codable, Equatable, Sendable {
    public var isProtected: Bool
    public var message: String
    public var resetButtonTitle: String
    public var canExportLibrary: Bool

    public init(
        isProtected: Bool = false,
        message: String = "",
        resetButtonTitle: String = "", canExportLibrary: Bool = false
    ) {
        self.isProtected = isProtected
        self.message = message
        self.canExportLibrary = !isProtected || canExportLibrary
        self.resetButtonTitle = resetButtonTitle
    }

    public static var unprotected: SettingsProfileStoreProtectionDTO {
        SettingsProfileStoreProtectionDTO()
    }
}

public enum SettingsEqualizerState: String, Codable, Equatable, Sendable {
    case unavailable, off, on, needsRecovery, permissionDenied

    public var needsRecoveryAction: Bool { self == .needsRecovery || self == .permissionDenied }
}

public struct SettingsRuntimeStateDTO: Codable, Equatable, Sendable {
    public var selectedProfileID: UUID
    public var activeProfileID: UUID
    public var activeProfileMatchesLibrary: Bool
    public var activatingProfileID: UUID?
    public var activeProfileName: String
    public var currentOutputName: String
    public var currentOutputUID: String
    /// Identifies a live device whose UID cannot be stored in a profile mapping.
    public var unassignableOutputRevision: Int?
    public var currentOutputSampleRate: Double
    public var currentProcessingSampleRate: Double
    public var currentOutputChannelCount: Int
    public var currentOutputBufferFrameSize: UInt32
    public var currentOutputMappedProfileID: UUID?
    public var aggregateBuffer: SettingsAggregateBufferDTO
    public var fallbackProfileID: UUID
    public var statusMessage: String
    public var isRunning: Bool
    public var offersPlaybackHandback: Bool
    public var equalizer: SettingsEqualizerState
    public var programmeComparison: EQProgrammeComparisonSnapshot
    public var profileStoreProtection: SettingsProfileStoreProtectionDTO

    public init(
        selectedProfileID: UUID,
        activeProfileID: UUID,
        activeProfileMatchesLibrary: Bool = true,
        activatingProfileID: UUID? = nil,
        activeProfileName: String,
        currentOutputName: String,
        currentOutputUID: String,
        unassignableOutputRevision: Int? = nil,
        currentOutputSampleRate: Double,
        currentProcessingSampleRate: Double,
        currentOutputChannelCount: Int,
        currentOutputBufferFrameSize: UInt32,
        currentOutputMappedProfileID: UUID?,
        aggregateBuffer: SettingsAggregateBufferDTO = SettingsAggregateBufferDTO(),
        fallbackProfileID: UUID,
        statusMessage: String,
        isRunning: Bool,
        offersPlaybackHandback: Bool = false,
        equalizer: SettingsEqualizerState = .unavailable,
        programmeComparison: EQProgrammeComparisonSnapshot = EQProgrammeComparisonSnapshot(),
        profileStoreProtection: SettingsProfileStoreProtectionDTO = .unprotected
    ) {
        self.selectedProfileID = selectedProfileID
        self.activeProfileID = activeProfileID
        self.activeProfileMatchesLibrary = activeProfileMatchesLibrary
        self.activatingProfileID = activatingProfileID
        self.activeProfileName = activeProfileName
        self.currentOutputName = currentOutputName
        self.currentOutputUID = currentOutputUID
        self.unassignableOutputRevision = unassignableOutputRevision
        self.currentOutputSampleRate = currentOutputSampleRate
        self.currentProcessingSampleRate = currentProcessingSampleRate
        self.currentOutputChannelCount = currentOutputChannelCount
        self.currentOutputBufferFrameSize = currentOutputBufferFrameSize
        self.currentOutputMappedProfileID = currentOutputMappedProfileID
        self.aggregateBuffer = aggregateBuffer
        self.fallbackProfileID = fallbackProfileID
        self.statusMessage = statusMessage
        self.isRunning = isRunning
        self.offersPlaybackHandback = offersPlaybackHandback
        self.equalizer = equalizer
        self.programmeComparison = programmeComparison
        self.profileStoreProtection = profileStoreProtection
    }
}

@dynamicMemberLookup
public struct SettingsSnapshotDTO: Codable, Equatable, Sendable {
    public var profiles: [EQProfile]
    public var draftProfile: EQProfile
    public var runtime: SettingsRuntimeStateDTO
    public var metrics: SettingsAudioMetricsDTO

    public init(
        profiles: [EQProfile],
        draftProfile: EQProfile,
        runtime: SettingsRuntimeStateDTO,
        metrics: SettingsAudioMetricsDTO = SettingsAudioMetricsDTO()
    ) {
        self.profiles = profiles
        self.draftProfile = draftProfile
        self.runtime = runtime
        self.metrics = metrics
    }

    public subscript<Value>(dynamicMember keyPath: WritableKeyPath<SettingsRuntimeStateDTO, Value>) -> Value {
        get { runtime[keyPath: keyPath] }
        set { runtime[keyPath: keyPath] = newValue }
    }

    public static var disconnected: SettingsSnapshotDTO {
        let profile = EQProfile.flatGraphic31
        return SettingsSnapshotDTO(
            profiles: [profile],
            draftProfile: profile,
            runtime: SettingsRuntimeStateDTO(
                selectedProfileID: profile.id,
                activeProfileID: profile.id,
                activeProfileName: profile.name,
                currentOutputName: "No output",
                currentOutputUID: "",
                currentOutputSampleRate: 0,
                currentProcessingSampleRate: 0,
                currentOutputChannelCount: 0,
                currentOutputBufferFrameSize: 0,
                currentOutputMappedProfileID: nil,
                aggregateBuffer: SettingsAggregateBufferDTO(),
                fallbackProfileID: profile.id,
                statusMessage: "Connecting to GlassEQ...",
                isRunning: false,
                programmeComparison: EQProgrammeComparisonSnapshot(),
                profileStoreProtection: .unprotected
            )
        )
    }
}

public enum SettingsFileImportMode: String, Codable, Equatable, Sendable {
    case single
    case stereoPair
}

public struct SettingsImpulseResponseChannelDTO: Codable, Equatable, Sendable {
    public var filename: String
    public var frameCount: Int
    public var sampleRate: Double

    public init(filename: String, frameCount: Int, sampleRate: Double) {
        self.filename = filename
        self.frameCount = frameCount
        self.sampleRate = sampleRate
    }
}

public enum SettingsFileImportSelectionDTO: Codable, Equatable, Sendable {
    case text(suggestedName: String, filename: String, text: String)
    case impulseResponse(
        profile: EQProfile,
        channels: [SettingsImpulseResponseChannelDTO],
        sourceFileCount: Int
    )
    case stereoText(profile: EQProfile, leftFilename: String, rightFilename: String)
}

public enum SettingsLibraryImportMode: String, Codable, Equatable, Sendable {
    case merge
    case replace
}

public struct SettingsLibraryImportAssignmentsDTO: Codable, Equatable, Sendable {
    public var fallbackName: String
    public var assignedProfileName: String?
    public var incompatibleImpulseRate: Double?

    public init(fallbackName: String, assignedProfileName: String?, incompatibleImpulseRate: Double?) {
        self.fallbackName = fallbackName
        self.assignedProfileName = assignedProfileName
        self.incompatibleImpulseRate = incompatibleImpulseRate
    }
}

extension SettingsRuntimeStateDTO {
    package var libraryImportOutputUID: String? {
        SettingsLibraryImportPreviewDTO.outputIdentifier(currentOutputUID)
    }

    package var hasCurrentOutput: Bool { libraryImportOutputUID != nil || unassignableOutputRevision != nil }

    package var libraryImportProcessingRate: Double? {
        guard hasCurrentOutput, equalizer != .off, equalizer != .unavailable,
            currentProcessingSampleRate.isFinite, currentProcessingSampleRate > 0
        else { return nil }
        return currentProcessingSampleRate
    }
}

/// What importing a saved library would do, shown before the user chooses merge or replace.
public struct SettingsLibraryImportPreviewDTO: Codable, Equatable, Sendable {
    public var filename: String
    public var createdAt: Date
    public var appVersion: String?
    public var profileCount: Int
    public var outputMappingCount: Int
    public var hasBufferPreferences: Bool
    public var merge: ProfileLibraryMergeSummary?
    public var outputUID: String?
    public var unassignableOutputRevision: Int?
    public var processingSampleRate: Double?
    public var outputChannelCount: Int?
    public var mergeAssignments: SettingsLibraryImportAssignmentsDTO?
    public var replaceAssignments: SettingsLibraryImportAssignmentsDTO?
    public var mergeFailure: String?
    public var replaceFailure: String?

    package static func outputIdentifier(_ uid: String) -> String? {
        !uid.isEmpty && uid.utf8.count <= ProfilePersistence.maxOutputUIDUTF8Bytes ? uid : nil
    }

    package func matchesOutputIdentity(_ runtime: SettingsRuntimeStateDTO) -> Bool {
        outputUID == runtime.libraryImportOutputUID && unassignableOutputRevision == runtime.unassignableOutputRevision
    }

    package func matchesOutput(_ runtime: SettingsRuntimeStateDTO) -> Bool {
        guard mergeAssignments != nil || replaceAssignments != nil else { return true }
        return matchesOutputIdentity(runtime)
            && processingSampleRate == runtime.libraryImportProcessingRate
            && (processingSampleRate == nil || outputChannelCount == runtime.currentOutputChannelCount)
    }

    public init(
        filename: String, createdAt: Date, appVersion: String?, profileCount: Int,
        outputMappingCount: Int, hasBufferPreferences: Bool, merge: ProfileLibraryMergeSummary?, mergeFailure: String?,
        replaceFailure: String?
    ) {
        self.filename = filename
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.profileCount = profileCount
        self.outputMappingCount = outputMappingCount
        self.hasBufferPreferences = hasBufferPreferences
        self.merge = merge
        self.replaceFailure = replaceFailure
        self.mergeFailure = mergeFailure
    }
}

public enum SettingsCommand: Codable, Equatable, Sendable {
    case createProfile(SettingsProfileKind)
    case duplicateProfile(UUID)
    case deleteProfile(UUID)
    case applyProfile(EQProfile)
    case useProfileForCurrentOutput(EQProfile, outputUID: String)
    case setOutputAssignment(outputUID: String, profileID: UUID?)
    case setFallbackProfile(UUID)
    case importProfile(format: SettingsImportFormat, name: String, text: String)
    case importParsedProfile(EQProfile)
    case chooseImportFiles(mode: SettingsFileImportMode)
    case startProgrammeComparison(EQProfile)
    case selectProgrammeComparison(EQProgrammeComparisonSelection)
    case stopProgrammeComparison
    case resetDiagnostics
    case setAggregateBufferMode(SettingsAggregateBufferMode, route: AggregateAudioRouteFingerprint)
    case retryAutomaticAggregateBuffer(route: AggregateAudioRouteFingerprint)
    case retryAudioEngine
    case setEqualizerEnabled(Bool)
    case playWithoutEQ
    case openPrivacySettings
    case startMetricsPolling
    case stopMetricsPolling
    case resetUnsupportedProfileStore
    case showAbout
    case showSetupGuide
    case showLibraryBackups
    case exportLibrary
    case chooseLibraryBackup
    case applyLibraryImport(SettingsLibraryImportMode)
    case cancelLibraryImport

    /// Commands that block in the main app on an open or save panel until the user dismisses it.
    public var presentsFilePanel: Bool {
        switch self {
        case .chooseImportFiles, .exportLibrary, .chooseLibraryBackup:
            true
        default:
            false
        }
    }
}

public enum SettingsProfileActivationOutcome: String, Codable, Equatable, Sendable {
    case applied, superseded
}

public struct SettingsCommandResponse: Codable, Equatable, Sendable {
    public var snapshot: SettingsSnapshotDTO?
    public var profileActivation: SettingsProfileActivationOutcome?
    public var importSucceeded: Bool?
    public var fileImportSelection: SettingsFileImportSelectionDTO?
    public var libraryImportPreview: SettingsLibraryImportPreviewDTO?
    /// The outcome of a library export or import in words, for the Settings window to show.
    public var libraryMessage: String?

    public init(
        snapshot: SettingsSnapshotDTO? = nil,
        profileActivation: SettingsProfileActivationOutcome? = nil,
        importSucceeded: Bool? = nil,
        fileImportSelection: SettingsFileImportSelectionDTO? = nil,
        libraryImportPreview: SettingsLibraryImportPreviewDTO? = nil,
        libraryMessage: String? = nil
    ) {
        self.snapshot = snapshot
        self.profileActivation = profileActivation
        self.importSucceeded = importSucceeded
        self.fileImportSelection = fileImportSelection
        self.libraryImportPreview = libraryImportPreview
        self.libraryMessage = libraryMessage
    }
}

public struct SettingsCommandFailure: Codable, Equatable, Error, LocalizedError, Sendable {
    public var message: String

    public init(message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public enum SettingsEvent: Codable, Equatable, Sendable {
    case snapshotChanged(SettingsSnapshotDTO)
    case runtimeStateChanged(SettingsRuntimeStateDTO, draftProfile: EQProfile? = nil)
    case metricsChanged(SettingsAudioMetricsDTO)
    case commandFailed(SettingsCommandFailure)
    case focusRequested
    case sectionRequested(SettingsSection)
    case shutdown
}

public enum SettingsPipeRequestKind: String, Codable, Equatable, Sendable {
    case connect
    case ready
    case command
    case cancel
    case disconnect
}

public enum SettingsPipeMessage: Codable, Equatable, Sendable {
    case bootstrap(sessionToken: String)
    case request(sessionToken: String, id: String, kind: SettingsPipeRequestKind, command: SettingsCommand?)
    case response(sessionToken: String, id: String, response: SettingsCommandResponse?, error: String?)
    case event(sessionToken: String, event: SettingsEvent)

    public var sessionToken: String {
        switch self {
        case .bootstrap(let sessionToken),
            .request(let sessionToken, _, _, _),
            .response(let sessionToken, _, _, _),
            .event(let sessionToken, _):
            sessionToken
        }
    }

    public func validateSessionToken(_ expected: String) throws {
        guard Self.constantTimeEquals(sessionToken, expected) else {
            throw SettingsPipeError.sessionTokenMismatch
        }
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        let count = max(lhsBytes.count, rhsBytes.count)
        var difference = lhsBytes.count ^ rhsBytes.count
        for index in 0..<count {
            let lhsByte = index < lhsBytes.count ? Int(lhsBytes[index]) : 0
            let rhsByte = index < rhsBytes.count ? Int(rhsBytes[index]) : 0
            difference |= lhsByte ^ rhsByte
        }
        return difference == 0
    }
}

public enum SettingsPipeError: Error, Equatable, LocalizedError, Sendable {
    case sessionTokenMismatch
    case frameTooLarge(byteCount: Int, maximum: Int)

    public var errorDescription: String? {
        switch self {
        case .sessionTokenMismatch:
            return "Settings IPC session was invalid."
        case let .frameTooLarge(byteCount, maximum):
            return "Settings IPC frame is \(byteCount) bytes, which exceeds the \(maximum)-byte limit."
        }
    }
}

public enum SettingsPipeCodec {
    public static let maximumLineBytes = 8 * 1_024 * 1_024

    public static func encodeLine(
        _ message: SettingsPipeMessage,
        maximumLineBytes: Int = Self.maximumLineBytes
    ) throws -> Data {
        var data = try JSONEncoder().encode(message)
        guard data.count + 1 <= maximumLineBytes else {
            throw SettingsPipeError.frameTooLarge(byteCount: data.count + 1, maximum: maximumLineBytes)
        }
        data.append(0x0A)
        return data
    }

    public static func decodeLine(_ data: Data) throws -> SettingsPipeMessage {
        try JSONDecoder().decode(SettingsPipeMessage.self, from: data)
    }
}

public struct SettingsPipeLineBuffer: Sendable {
    public var bufferedByteCount: Int { buffer.count }

    private let maximumLineBytes: Int
    private var buffer = Data()

    public init(maximumLineBytes: Int = SettingsPipeCodec.maximumLineBytes) {
        self.maximumLineBytes = maximumLineBytes
    }

    public mutating func append(_ chunk: Data) throws -> [Data] {
        guard !chunk.isEmpty else {
            return []
        }

        var lines: [Data] = []
        var start = chunk.startIndex
        while let newlineIndex = chunk[start...].firstIndex(of: 0x0A) {
            let segment = chunk[start..<newlineIndex]
            let lineBytes = buffer.count + segment.count + 1
            guard lineBytes <= maximumLineBytes else {
                throw SettingsPipeError.frameTooLarge(byteCount: lineBytes, maximum: maximumLineBytes)
            }
            buffer.append(segment)
            if !buffer.isEmpty {
                lines.append(buffer)
                buffer = Data()
            }
            start = chunk.index(after: newlineIndex)
        }
        let tail = chunk[start...]
        let tailBytes = buffer.count + tail.count
        guard tailBytes <= maximumLineBytes else {
            throw SettingsPipeError.frameTooLarge(byteCount: tailBytes, maximum: maximumLineBytes)
        }
        buffer.append(tail)

        return lines
    }

    public mutating func removeAll(keepingCapacity: Bool = false) {
        buffer.removeAll(keepingCapacity: keepingCapacity)
    }
}

public final class SettingsPipeReadPump: @unchecked Sendable {
    private let queue: DispatchQueue
    private let onMessages: @Sendable (Result<[SettingsPipeMessage], any Error>) -> Void
    private let onEndOfFile: @Sendable () -> Void
    private var buffer: SettingsPipeLineBuffer

    public init(
        label: String,
        maximumLineBytes: Int = SettingsPipeCodec.maximumLineBytes,
        onMessages: @escaping @Sendable (Result<[SettingsPipeMessage], any Error>) -> Void,
        onEndOfFile: @escaping @Sendable () -> Void
    ) {
        self.queue = DispatchQueue(label: label)
        self.buffer = SettingsPipeLineBuffer(maximumLineBytes: maximumLineBytes)
        self.onMessages = onMessages
        self.onEndOfFile = onEndOfFile
    }

    private var mainActorDelivery: SettingsPipeOrderedMainActorDelivery?

    package convenience init(
        label: String,
        handle: FileHandle,
        receive: @escaping @MainActor (Result<[SettingsPipeMessage], any Error>) -> Void,
        endOfFile: @escaping @MainActor () -> Void
    ) {
        let delivery = SettingsPipeOrderedMainActorDelivery()
        self.init(
            label: label,
            onMessages: { result in
                delivery.enqueue { receive(result) }
            }, onEndOfFile: { delivery.enqueue(endOfFile) })
        mainActorDelivery = delivery
        install(on: handle)
    }

    public func install(on handle: FileHandle) {
        handle.readabilityHandler = { [weak self] handle in
            guard let self else {
                return
            }
            let data = handle.availableData
            queue.async { [self] in
                if data.isEmpty {
                    self.onEndOfFile()
                } else {
                    self.onMessages(Result { try self.buffer.append(data).map(SettingsPipeCodec.decodeLine) })
                }
            }
        }
    }

    public func invalidate(handle: FileHandle?) {
        mainActorDelivery?.invalidate()
        handle?.readabilityHandler = nil
        queue.async { [weak self] in
            self?.buffer.removeAll(keepingCapacity: false)
        }
    }
}

public final class SettingsPipeOrderedMainActorDelivery: Sendable {
    private let isActive = Mutex(true)

    public init() {}

    public func enqueue(_ operation: @escaping @MainActor () -> Void) {
        guard isActive.withLock({ $0 }) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive.withLock({ $0 }) else { return }
            operation()
        }
    }

    public func invalidate() {
        isActive.withLock { $0 = false }
    }
}

public struct SettingsPipeWriteSink: Sendable {
    fileprivate let write: @Sendable (Data) throws -> Void
    fileprivate let close: @Sendable () throws -> Void

    public init(
        _ writeBody: @escaping @Sendable (Data) throws -> Void,
        close closeBody: @escaping @Sendable () throws -> Void = {}
    ) {
        self.write = writeBody
        self.close = closeBody
    }

    public init(fileHandle: FileHandle) {
        SettingsPipeProcessSignalPolicy.ignoreBrokenPipeSignal()
        self.init({ try fileHandle.write(contentsOf: $0) }, close: { try fileHandle.close() })
    }

}

public enum SettingsPipeWritePumpError: Error, Equatable, LocalizedError, Sendable {
    case closed

    public var errorDescription: String? {
        switch self {
        case .closed:
            return "Settings IPC pipe is closed."
        }
    }
}

public final class SettingsPipeWritePump: @unchecked Sendable {
    private let queue: DispatchQueue
    private let sink: SettingsPipeWriteSink
    // The writer queue owns the sink and serializes every transition to closed.
    private var isClosed = false

    public init(label: String, sink: SettingsPipeWriteSink) {
        self.queue = DispatchQueue(label: label)
        self.sink = sink
    }

    public convenience init(label: String, fileHandle: FileHandle) {
        self.init(label: label, sink: SettingsPipeWriteSink(fileHandle: fileHandle))
    }

    public func enqueue(
        _ message: SettingsPipeMessage,
        completion: @escaping @Sendable (Result<Void, any Error>) -> Void = { _ in }
    ) {
        queue.async { [self] in
            completion(
                Result {
                    guard !isClosed else { throw SettingsPipeWritePumpError.closed }
                    try sink.write(SettingsPipeCodec.encodeLine(message))
                })
        }
    }

    public func drainAndClose(
        completion: @escaping @Sendable (Result<Void, any Error>) -> Void = { _ in }
    ) {
        queue.async { [self] in
            completion(
                Result {
                    guard !isClosed else { return }
                    isClosed = true
                    try sink.close()
                })
        }
    }

    public func drainAndClose() async -> Result<Void, any Error> {
        await withCheckedContinuation { continuation in
            drainAndClose { result in
                continuation.resume(returning: result)
            }
        }
    }

}
