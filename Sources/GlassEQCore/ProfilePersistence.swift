import Foundation

public struct ProfileStoreLoadResult: Equatable, Sendable {
    public var store: ProfileStore
    public var status: ProfileStoreLoadStatus

    public init(store: ProfileStore, status: ProfileStoreLoadStatus) {
        self.store = store
        self.status = status
    }
}

public enum ProfileStoreLoadStatus: Equatable, Sendable {
    case loaded
    case missingStore
    case readFailed
    case repairedReferences(ProfileStoreRepairSummary)
    case repairedInvalidStore(backupURL: URL, ProfileStoreRepairSummary)
    case recoveredDefaults(backupURL: URL)
    case backupFailed
    case migrationBackupFailed
    case unsupportedSchemaVersion(version: Int, maximumSupported: Int)
    case oversizedStore(byteCount: Int, maximum: Int)
}

public enum ProfileStoreValidationError: Error, Equatable, Sendable, LocalizedError {
    case inputTooLarge(byteCount: Int, maximum: Int)
    case unsupportedSchemaVersion(version: Int, maximumSupported: Int)
    case invalidProfileCount(count: Int, allowed: ClosedRange<Int>)
    case invalidOutputMappingCount(count: Int, allowed: ClosedRange<Int>)
    case invalidBufferPreferences
    case duplicateProfileID(profileID: UUID)
    case missingFallbackProfile(profileID: UUID)
    case emptyProfileName(profileID: UUID)
    case profileNameTooLong(profileID: UUID, byteCount: Int, maximum: Int)
    case outputUIDTooLong(mappingIndex: Int, byteCount: Int, maximum: Int)
    case valueOutOfRange(profileID: UUID, field: String, value: Double, range: ClosedRange<Double>)
    case tooManyFilters(profileID: UUID, channel: String, count: Int, maximum: Int)
    case tooManyActiveFilters(profileID: UUID, channel: String, count: Int, maximum: Int)
    case invalidGraphicBandCount(profileID: UUID, channel: String, count: Int, expected: Int)
    case missingConvolutionSource(profileID: UUID, channel: String)
    case unexpectedConvolutionSource(profileID: UUID, channel: String)
    case invalidMagnitudePointCount(profileID: UUID, channel: String, count: Int, allowed: ClosedRange<Int>)
    case unsupportedSynthesisVersion(profileID: UUID, version: UInt16)
    case duplicateMagnitudeFrequency(profileID: UUID, channel: String, frequency: Double)
    case invalidImpulseSampleRate(profileID: UUID, channel: String, sampleRate: Double)
    case invalidImpulseFrameCount(profileID: UUID, channel: String, count: Int, allowed: ClosedRange<Int>)
    case nonFiniteImpulseSample(profileID: UUID, channel: String, frame: Int)

    public var errorDescription: String? {
        switch self {
        case let .inputTooLarge(byteCount, maximum):
            return "Profile store is \(byteCount) bytes, which exceeds the \(maximum)-byte limit."
        case let .unsupportedSchemaVersion(version, maximumSupported):
            return "Profile store schema \(version) is newer than this build supports (\(maximumSupported))."
        case let .invalidProfileCount(count, allowed):
            return "Profile store has \(count) profiles; expected \(allowed.lowerBound)...\(allowed.upperBound)."
        case let .invalidOutputMappingCount(count, allowed):
            return "Profile store has \(count) output mappings; expected \(allowed.lowerBound)...\(allowed.upperBound)."
        case .invalidBufferPreferences:
            return "The library contains invalid or duplicate fixed buffer preferences."
        case let .duplicateProfileID(profileID):
            return "Profile store contains duplicate profile ID \(profileID)."
        case let .missingFallbackProfile(profileID):
            return "Profile store fallback profile \(profileID) does not exist."
        case .emptyProfileName:
            return "Profile store contains an empty profile name."
        case let .profileNameTooLong(_, byteCount, maximum):
            return
                "Profile store contains a profile name with \(byteCount) UTF-8 bytes, which exceeds the \(maximum)-byte limit."
        case let .outputUIDTooLong(mappingIndex, byteCount, maximum):
            return
                "Output mapping \(mappingIndex) has \(byteCount) UTF-8 bytes, which exceeds the \(maximum)-byte limit."
        case let .valueOutOfRange(_, field, value, range):
            return
                "Profile store contains \(field) \(format(value)), outside the allowed range \(format(range.lowerBound))...\(format(range.upperBound))."
        case let .tooManyFilters(_, channel, count, maximum):
            return
                "Profile store contains \(count) \(channel) filters, which exceeds the \(maximum)-filter channel limit."
        case let .tooManyActiveFilters(_, channel, count, maximum):
            return
                "Profile store contains \(count) active \(channel) filters, which exceeds the \(maximum)-filter channel limit."
        case let .invalidGraphicBandCount(_, channel, count, expected):
            return "Graphic profile contains \(count) active \(channel) bands; expected \(expected)."
        case let .missingConvolutionSource(_, channel):
            return "Convolution profile is missing its \(channel) source."
        case let .unexpectedConvolutionSource(_, channel):
            return "Non-convolution profile contains an unexpected \(channel) convolution source."
        case let .invalidMagnitudePointCount(_, channel, count, allowed):
            return
                "Convolution profile contains \(count) \(channel) magnitude points; expected \(allowed.lowerBound)...\(allowed.upperBound)."
        case let .unsupportedSynthesisVersion(_, version):
            return "Convolution profile uses unsupported synthesis version \(version)."
        case let .duplicateMagnitudeFrequency(_, channel, frequency):
            return "Convolution profile contains duplicate \(channel) frequency \(format(frequency))."
        case let .invalidImpulseSampleRate(_, channel, sampleRate):
            return
                "Convolution profile contains an invalid \(channel) impulse-response sample rate (\(format(sampleRate)) Hz)."
        case let .invalidImpulseFrameCount(_, channel, count, allowed):
            return
                "Convolution profile contains \(count) \(channel) impulse-response frames; expected \(allowed.lowerBound)...\(allowed.upperBound)."
        case let .nonFiniteImpulseSample(_, channel, frame):
            return "Convolution profile contains a non-finite \(channel) impulse-response sample at frame \(frame)."
        }
    }

    private func format(_ value: Double) -> String {
        String(format: "%g", value)
    }
}

public enum ProfilePersistence {
    private static let maxProfileBytes = 5 * 1_024 * 1_024
    // Reserve space for 256 fixed choices, including JSON escaping of 512-byte route UIDs.
    public static let maxStoreBytes = maxProfileBytes + 1_024 * 1_024
    package static let maxBufferPreferenceCount = 256
    public static let profileCountRange = 1...64
    public static let outputMappingCountRange = 0...256
    public static let maxProfileNameUTF8Bytes = 120
    public static let maxOutputUIDUTF8Bytes = 512
    public static let maxFiltersPerChannel = 128
    public static let magnitudePointCountRange = 2...2_048
    public static let impulseFrameCountRange = 1...ImpulseResponseSource.maximumFrameCount
    public static let impulseSampleRateRange: ClosedRange<Double> = 8_000...384_000
    public static let frequencyRange: ClosedRange<Double> = 1...24_000
    public static let gainRange: ClosedRange<Double> = -120...120
    public static let preampRange: ClosedRange<Double> = -120...120
    public static let qRange: ClosedRange<Double> = 0.01...100

    package static func boundedProfileName(_ name: String, format: (String) -> String) -> String {
        let formatted = format(name)
        let overflow = formatted.utf8.count - maxProfileNameUTF8Bytes
        guard overflow > 0 else { return formatted }
        let budget = name.utf8.count - overflow
        var base = name
        while base.utf8.count > budget, !base.isEmpty {
            base.removeLast()
        }
        return format(base)
    }

    public static var decoder: JSONDecoder { JSONDecoder() }

    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    public static func encode(_ store: ProfileStore) throws -> Data {
        try encoder.encode(store)
    }

    public static func decode(_ data: Data) throws -> ProfileStore {
        try validateStoreSize(byteCount: data.count)
        let store = try decoder.decode(ProfileStore.self, from: data)
        try validate(store)
        return store
    }

    public static func validate(_ store: ProfileStore) throws {
        guard (1...ProfileStore.currentSchemaVersion).contains(store.schemaVersion) else {
            throw ProfileStoreValidationError.unsupportedSchemaVersion(
                version: store.schemaVersion,
                maximumSupported: ProfileStore.currentSchemaVersion
            )
        }

        if let choices = store.fixedBuffers {
            guard choices.count <= maxBufferPreferenceCount,
                choices.allSatisfy({ $0.route.isValid && $0.mode != .automatic }),
                Set(choices.map(\.route)).count == choices.count
            else { throw ProfileStoreValidationError.invalidBufferPreferences }
        }

        guard profileCountRange.contains(store.profiles.count) else {
            throw ProfileStoreValidationError.invalidProfileCount(
                count: store.profiles.count,
                allowed: profileCountRange
            )
        }

        guard outputMappingCountRange.contains(store.outputMappings.count) else {
            throw ProfileStoreValidationError.invalidOutputMappingCount(
                count: store.outputMappings.count,
                allowed: outputMappingCountRange
            )
        }

        var profileIDs = Set<UUID>()
        for profile in store.profiles {
            guard profileIDs.insert(profile.id).inserted else {
                throw ProfileStoreValidationError.duplicateProfileID(profileID: profile.id)
            }
        }
        guard profileIDs.contains(store.fallbackProfileID) else {
            throw ProfileStoreValidationError.missingFallbackProfile(profileID: store.fallbackProfileID)
        }

        for profile in store.profiles {
            try validate(profile)
        }

        for (index, mapping) in store.outputMappings.enumerated() {
            let byteCount = mapping.outputDeviceUID.utf8.count
            guard byteCount <= maxOutputUIDUTF8Bytes else {
                throw ProfileStoreValidationError.outputUIDTooLong(
                    mappingIndex: index,
                    byteCount: byteCount,
                    maximum: maxOutputUIDUTF8Bytes
                )
            }
        }
    }

    public static func validateForCommit(_ store: ProfileStore) throws {
        _ = try encodeForCommit(store)
    }

    public static func save(_ store: ProfileStore, to url: URL) throws {
        try PreparedSave(store).write(to: url)
    }

    package struct PreparedSave: Sendable {
        private let data: Data

        package init(_ store: ProfileStore) throws {
            data = try encodeForCommit(store)
        }

        package func write(to url: URL) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        }
    }

    public static func load(from url: URL, timestamp: Date = Date()) -> ProfileStoreLoadResult {
        let data: Data
        do {
            data = try Data(contentsOf: url, maximumBytes: maxStoreBytes) {
                ProfileStoreValidationError.inputTooLarge(byteCount: $0, maximum: maxStoreBytes)
            }
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return ProfileStoreLoadResult(store: ProfileStore(), status: .missingStore)
        } catch let ProfileStoreValidationError.inputTooLarge(byteCount, _) {
            return ProfileStoreLoadResult(
                store: ProfileStore(),
                status: .oversizedStore(byteCount: byteCount, maximum: maxStoreBytes)
            )
        } catch {
            return ProfileStoreLoadResult(store: ProfileStore(), status: .readFailed)
        }

        let schemaVersion: Int
        do {
            schemaVersion =
                try decoder.decode(ProfileStoreSchemaEnvelope.self, from: data).schemaVersion
                ?? ProfileStore.initialSchemaVersion
        } catch {
            return recoverInvalidStore(at: url, timestamp: timestamp)
        }
        if schemaVersion > ProfileStore.currentSchemaVersion {
            return ProfileStoreLoadResult(
                store: ProfileStore(),
                status: .unsupportedSchemaVersion(
                    version: schemaVersion,
                    maximumSupported: ProfileStore.currentSchemaVersion
                )
            )
        }

        var store: ProfileStore
        do {
            store = try decoder.decode(ProfileStore.self, from: data)
        } catch {
            guard let recovered = recoverableStore(from: data, schemaVersion: schemaVersion) else {
                return recoverInvalidStore(at: url, timestamp: timestamp)
            }
            return repairInvalidDecodedStore(
                recovered.store,
                initialRepairSummary: ProfileStoreRepairSummary(removedInvalidProfiles: recovered.removedProfiles),
                at: url,
                timestamp: timestamp
            )
        }
        let repairSummary = store.repairReferences()
        do {
            try validate(store)
        } catch {
            return repairInvalidDecodedStore(
                store,
                initialRepairSummary: repairSummary,
                at: url,
                timestamp: timestamp
            )
        }

        let migrating = store.schemaVersion < ProfileStore.currentSchemaVersion
        if repairSummary.didRepair || migrating {
            var committedStore = store
            committedStore.upgradeSchema()
            var migrationBackup: URL?
            do {
                let prepared = try PreparedSave(committedStore)
                if migrating {
                    let backup = uniqueBackupURL(
                        migrationBackupURL(for: url, fromSchemaVersion: store.schemaVersion, timestamp: timestamp))
                    try FileManager.default.copyItem(at: url, to: backup)
                    migrationBackup = backup
                }
                try prepared.write(to: url)
                store = committedStore
            } catch {
                if migrating {
                    if let migrationBackup { try? FileManager.default.removeItem(at: migrationBackup) }
                    return ProfileStoreLoadResult(store: store, status: .migrationBackupFailed)
                }
            }
            return ProfileStoreLoadResult(
                store: store, status: repairSummary.didRepair ? .repairedReferences(repairSummary) : .loaded)
        }

        return ProfileStoreLoadResult(store: store, status: .loaded)
    }

    public static func migrationBackupURL(
        for storeURL: URL,
        fromSchemaVersion schemaVersion: Int,
        timestamp: Date = Date()
    ) -> URL {
        backupURL(for: storeURL, reason: "schema-\(schemaVersion)", timestamp: timestamp)
    }

    public static func invalidStoreBackupURL(for storeURL: URL, timestamp: Date = Date()) -> URL {
        backupURL(for: storeURL, reason: "invalid", timestamp: timestamp)
    }

    private static func backupURL(for storeURL: URL, reason: String, timestamp: Date) -> URL {
        let baseName = storeURL.deletingPathExtension().lastPathComponent
        let suffix = storeURL.pathExtension.isEmpty ? "" : ".\(storeURL.pathExtension)"
        return storeURL.deletingLastPathComponent().appendingPathComponent(
            "\(baseName).\(reason)-\(timestampString(from: timestamp))\(suffix)")
    }

    public static func resetUnsupportedStore(
        at url: URL,
        timestamp: Date = Date()
    ) throws -> (store: ProfileStore, backupURL: URL) {
        let store = ProfileStore()
        let backupURL = uniqueBackupURL(invalidStoreBackupURL(for: url, timestamp: timestamp))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: backupURL)
        do {
            try save(store, to: url)
        } catch {
            try? FileManager.default.moveItem(at: backupURL, to: url)
            throw error
        }
        return (store, backupURL)
    }

    public static func defaultStoreURL(
        applicationSupportDirectory: URL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
    ) -> URL {
        applicationSupportDirectory
            .appendingPathComponent("GlassEQ", isDirectory: true)
            .appendingPathComponent("Profiles.json")
    }

    private static func validateStoreSize(byteCount: Int) throws {
        guard byteCount <= maxStoreBytes else {
            throw ProfileStoreValidationError.inputTooLarge(byteCount: byteCount, maximum: maxStoreBytes)
        }
    }

    private static func encodeForCommit(_ store: ProfileStore) throws -> Data {
        try validate(store)
        var committedStore = store
        committedStore.upgradeSchema()
        let data = try encode(committedStore)
        try validateStoreSize(byteCount: data.count)
        if data.count > maxProfileBytes {
            let hadChoices = committedStore.fixedBuffers != nil
            committedStore.fixedBuffers = nil
            let profileBytes = hadChoices ? try encode(committedStore).count : data.count
            guard profileBytes <= maxProfileBytes else {
                throw ProfileStoreValidationError.inputTooLarge(byteCount: profileBytes, maximum: maxProfileBytes)
            }
        }
        return data
    }

    private struct ProfileStoreSchemaEnvelope: Decodable {
        let schemaVersion: Int?
    }

    private struct StoreReferences: Decodable {
        let outputMappings: [OutputDeviceProfileMapping]
        let fallbackProfileID: UUID
    }

    private static func recoverableStore(from data: Data, schemaVersion: Int) -> (
        store: ProfileStore, removedProfiles: Int
    )? {
        guard let references = try? decoder.decode(StoreReferences.self, from: data),
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let rawProfiles = object["profiles"] as? [Any]
        else { return nil }

        // Preserve the recovery format's JSONSerialization number and Unicode semantics.
        func decodeElement<Value: Decodable>(_ raw: Any) -> Value? {
            guard JSONSerialization.isValidJSONObject(raw), let bytes = try? JSONSerialization.data(withJSONObject: raw)
            else { return nil }
            return try? decoder.decode(Value.self, from: bytes)
        }

        let profiles: [EQProfile] = rawProfiles.compactMap(decodeElement)
        var store = ProfileStore(
            schemaVersion: schemaVersion, profiles: profiles, outputMappings: references.outputMappings,
            fallbackProfileID: references.fallbackProfileID
        )
        if let choices = object["fixedBuffers"] {
            store.fixedBuffers = (choices as? [Any] ?? []).compactMap(decodeElement)
        }
        return (store, rawProfiles.count - profiles.count)
    }

    private static func validate(_ profile: EQProfile) throws {
        let trimmedName = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ProfileStoreValidationError.emptyProfileName(profileID: profile.id)
        }

        let nameByteCount = profile.name.utf8.count
        guard nameByteCount <= maxProfileNameUTF8Bytes else {
            throw ProfileStoreValidationError.profileNameTooLong(
                profileID: profile.id,
                byteCount: nameByteCount,
                maximum: maxProfileNameUTF8Bytes
            )
        }

        try validate(profile.preampDB, in: preampRange, field: "preamp", profileID: profile.id)
        try validate(profile.leftPreampDB, in: preampRange, field: "left preamp", profileID: profile.id)
        try validate(profile.rightPreampDB, in: preampRange, field: "right preamp", profileID: profile.id)

        let activeCounts = try EQProfileChannel.allCases.map { channel in
            let count = try validateFilters(
                profile[channel: channel].filters, channel: channel.rawValue, profileID: profile.id)
            return (channel, count)
        }
        if let expected = graphicBandCount(for: profile.mode) {
            for (channel, count) in activeCounts where profile.activeChannels.contains(channel) && count != expected {
                throw ProfileStoreValidationError.invalidGraphicBandCount(
                    profileID: profile.id, channel: channel.rawValue, count: count, expected: expected)
            }
        }

        try validateConvolutionSources(profile)
    }

    private static func validateFilters(
        _ filters: [EQFilter],
        channel: String,
        profileID: UUID
    ) throws -> Int {
        var activeCount = 0

        for filter in filters {
            try validate(filter.frequency, in: frequencyRange, field: "frequency", profileID: profileID)
            try validate(filter.gainDB, in: gainRange, field: "gain", profileID: profileID)
            try validate(filter.q, in: qRange, field: "Q", profileID: profileID)

            if filter.isEnabled {
                activeCount += 1
            }
        }

        guard activeCount <= maxFiltersPerChannel else {
            throw ProfileStoreValidationError.tooManyActiveFilters(
                profileID: profileID,
                channel: channel,
                count: activeCount,
                maximum: maxFiltersPerChannel
            )
        }

        guard filters.count <= maxFiltersPerChannel else {
            throw ProfileStoreValidationError.tooManyFilters(
                profileID: profileID,
                channel: channel,
                count: filters.count,
                maximum: maxFiltersPerChannel
            )
        }

        return activeCount
    }

    private static func validate(_ value: Double, in range: ClosedRange<Double>, field: String, profileID: UUID) throws
    {
        guard value.isFinite, range.contains(value) else {
            throw ProfileStoreValidationError.valueOutOfRange(
                profileID: profileID,
                field: field,
                value: value,
                range: range
            )
        }
    }

    private static func validateConvolutionSources(_ profile: EQProfile) throws {
        guard profile.mode == .convolution else {
            if EQProfileChannel.allCases.contains(where: { profile[channel: $0].convolution != nil }) {
                throw ProfileStoreValidationError.unexpectedConvolutionSource(profileID: profile.id, channel: "profile")
            }
            return
        }

        for channel in profile.activeChannels where profile[channel: channel].convolution == nil {
            throw ProfileStoreValidationError.missingConvolutionSource(profileID: profile.id, channel: channel.rawValue)
        }
        let channels: [EQProfileChannel] =
            profile.channelMode == .linked ? [.linked, .left, .right] : [.left, .right, .linked]
        for channel in channels {
            if let source = profile[channel: channel].convolution {
                try validateConvolutionSource(source, channel: channel.rawValue, profileID: profile.id)
            }
        }
    }

    private static func validateConvolutionSource(
        _ source: EQConvolutionSource,
        channel: String,
        profileID: UUID
    ) throws {
        switch source {
        case .magnitudeCurve(let curve):
            guard curve.synthesisVersion == MinimumPhaseFIRCompiler.synthesisVersion else {
                throw ProfileStoreValidationError.unsupportedSynthesisVersion(
                    profileID: profileID,
                    version: curve.synthesisVersion
                )
            }
            guard magnitudePointCountRange.contains(curve.points.count) else {
                throw ProfileStoreValidationError.invalidMagnitudePointCount(
                    profileID: profileID,
                    channel: channel,
                    count: curve.points.count,
                    allowed: magnitudePointCountRange
                )
            }
            var frequencies = Set<Double>()
            for point in curve.points {
                try validate(
                    point.frequency,
                    in: frequencyRange,
                    field: "\(channel) magnitude frequency",
                    profileID: profileID
                )
                try validate(
                    point.gainDB,
                    in: gainRange,
                    field: "\(channel) magnitude gain",
                    profileID: profileID
                )
                guard frequencies.insert(point.frequency).inserted else {
                    throw ProfileStoreValidationError.duplicateMagnitudeFrequency(
                        profileID: profileID,
                        channel: channel,
                        frequency: point.frequency
                    )
                }
            }
        case .impulseResponse(let impulse):
            guard impulse.sampleRate.isFinite,
                impulseSampleRateRange.contains(impulse.sampleRate)
            else {
                throw ProfileStoreValidationError.invalidImpulseSampleRate(
                    profileID: profileID,
                    channel: channel,
                    sampleRate: impulse.sampleRate
                )
            }
            guard impulseFrameCountRange.contains(impulse.samples.count) else {
                throw ProfileStoreValidationError.invalidImpulseFrameCount(
                    profileID: profileID,
                    channel: channel,
                    count: impulse.samples.count,
                    allowed: impulseFrameCountRange
                )
            }
            if let frame = impulse.samples.firstIndex(where: { !$0.isFinite }) {
                throw ProfileStoreValidationError.nonFiniteImpulseSample(
                    profileID: profileID,
                    channel: channel,
                    frame: frame
                )
            }
        }
    }

    private static func graphicBandCount(for mode: EQMode) -> Int? {
        switch mode {
        case .graphic10: 10
        case .graphic31: 31
        case .parametric, .convolution: nil
        }
    }

    private static func repairInvalidDecodedStore(
        _ decodedStore: ProfileStore,
        initialRepairSummary: ProfileStoreRepairSummary,
        at url: URL,
        timestamp: Date
    ) -> ProfileStoreLoadResult {
        var store = decodedStore
        var summary = initialRepairSummary
        let backupURL = uniqueBackupURL(invalidStoreBackupURL(for: url, timestamp: timestamp))

        do {
            try FileManager.default.copyItem(at: url, to: backupURL)
        } catch {
            return ProfileStoreLoadResult(store: ProfileStore(), status: .backupFailed)
        }

        var routes = Set<AggregateAudioRouteFingerprint>()
        store.fixedBuffers = store.fixedBuffers.map { choices in
            Array(
                choices.filter { $0.route.isValid && $0.mode != .automatic && routes.insert($0.route).inserted }.prefix(
                    maxBufferPreferenceCount))
        }
        let profileCountBeforeRepair = store.profiles.count
        var seenProfileIDs = Set<UUID>()
        store.profiles = store.profiles.filter { profile in
            guard seenProfileIDs.insert(profile.id).inserted else {
                return false
            }
            return (try? validate(profile)) != nil
        }
        summary.removedInvalidProfiles += profileCountBeforeRepair - store.profiles.count

        if store.profiles.isEmpty {
            return restoreDefaults(at: url, backupURL: backupURL)
        }

        if store.profiles.count > profileCountRange.upperBound {
            summary.removedInvalidProfiles += store.profiles.count - profileCountRange.upperBound
            store.profiles = Array(store.profiles.prefix(profileCountRange.upperBound))
        }

        let mappingCountBeforeLengthRepair = store.outputMappings.count
        store.outputMappings.removeAll { mapping in
            mapping.outputDeviceUID.utf8.count > maxOutputUIDUTF8Bytes
        }
        summary.removedOutputMappings += mappingCountBeforeLengthRepair - store.outputMappings.count

        if store.outputMappings.count > outputMappingCountRange.upperBound {
            summary.removedOutputMappings += store.outputMappings.count - outputMappingCountRange.upperBound
            store.outputMappings = Array(store.outputMappings.prefix(outputMappingCountRange.upperBound))
        }

        summary.merge(store.repairReferences())

        if store.schemaVersion >= ProfileStore.initialSchemaVersion,
            store.schemaVersion < ProfileStore.currentSchemaVersion
        {
            store.upgradeSchema()
        }

        do {
            try validate(store)
            try save(store, to: url)
            return ProfileStoreLoadResult(store: store, status: .repairedInvalidStore(backupURL: backupURL, summary))
        } catch {
            return restoreDefaults(at: url, backupURL: backupURL)
        }
    }

    private static func restoreDefaults(at url: URL, backupURL: URL) -> ProfileStoreLoadResult {
        let store = ProfileStore()
        do {
            try save(store, to: url)
            return ProfileStoreLoadResult(store: store, status: .recoveredDefaults(backupURL: backupURL))
        } catch {
            return ProfileStoreLoadResult(store: store, status: .backupFailed)
        }
    }

    private static func recoverInvalidStore(at url: URL, timestamp: Date) -> ProfileStoreLoadResult {
        let store = ProfileStore()
        let backupURL = uniqueBackupURL(invalidStoreBackupURL(for: url, timestamp: timestamp))

        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: backupURL)
        } catch {
            return ProfileStoreLoadResult(store: store, status: .backupFailed)
        }

        try? save(store, to: url)
        return ProfileStoreLoadResult(store: store, status: .recoveredDefaults(backupURL: backupURL))
    }

    private static func uniqueBackupURL(_ first: URL) -> URL {
        guard FileManager.default.fileExists(atPath: first.path) else {
            return first
        }

        let directory = first.deletingLastPathComponent()
        let baseName = first.deletingPathExtension().lastPathComponent
        let pathExtension = first.pathExtension
        for index in 2...999 {
            let candidateName =
                pathExtension.isEmpty
                ? "\(baseName)-\(index)"
                : "\(baseName)-\(index).\(pathExtension)"
            let candidate = directory.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return directory.appendingPathComponent(UUID().uuidString + "-" + first.lastPathComponent)
    }

    private static func timestampString(from date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)

        return String(
            format: "%04d%02d%02d-%02d%02d%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0,
            components.second ?? 0
        )
    }
}

extension Data {
    package init(
        contentsOf url: URL, maximumBytes: Int, beforeRead: () throws -> Void = {}, tooLarge: (Int) -> any Error
    ) throws {
        let knownFileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        if let knownFileSize, knownFileSize > maximumBytes { throw tooLarge(knownFileSize) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try self.init(
            reading: handle, maximumBytes: maximumBytes, knownFileSize: knownFileSize,
            beforeRead: beforeRead, tooLarge: tooLarge)
    }

    init(
        reading handle: FileHandle, maximumBytes: Int, knownFileSize: Int? = nil,
        beforeRead: () throws -> Void = {}, tooLarge: (Int) -> any Error
    ) throws {
        if let knownFileSize, knownFileSize > maximumBytes { throw tooLarge(knownFileSize) }
        self.init(capacity: Swift.max(knownFileSize ?? 0, 0))
        repeat {
            try beforeRead()
            let size = Swift.min(64 * 1_024, maximumBytes - count + 1)
            guard let chunk = try handle.read(upToCount: size), !chunk.isEmpty else { return }
            append(chunk)
        } while count <= maximumBytes
        throw tooLarge(count)
    }
}
