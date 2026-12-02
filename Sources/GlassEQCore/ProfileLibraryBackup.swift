import Foundation

/// A complete profile library as one portable document: every profile with its embedded impulse
/// response, the output mappings, the fallback profile, and the app's per-route buffer preferences.
public struct ProfileLibraryBackup: Codable, Equatable, Sendable {
    public static let formatIdentifier = "glasseq-profile-library"
    public static let currentVersion = 1
    /// Leave room for the backup envelope around a full store.
    public static let maxBytes = ProfilePersistence.maxStoreBytes + 262_144

    public let format: String
    public let version: Int
    public var createdAt: Date
    public var appVersion: String?
    public var profileStore: ProfileStore

    public init(
        createdAt: Date,
        appVersion: String?,
        profileStore: ProfileStore
    ) {
        format = Self.formatIdentifier
        version = Self.currentVersion
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.profileStore = profileStore
    }
}

public enum ProfileLibraryBackupError: Error, Equatable, Sendable, LocalizedError {
    case inputTooLarge(byteCount: Int, maximum: Int)
    case notALibraryBackup
    case unsupportedVersion(version: Int, maximum: Int)
    case unsupportedStoreSchema(version: Int, maximum: Int)
    case invalidStore(String)
    case tooManyProfiles(count: Int, maximum: Int)

    public var errorDescription: String? {
        switch self {
        case let .inputTooLarge(byteCount, maximum):
            "The file is \(byteCount) bytes, above the \(maximum)-byte limit for a GlassEQ library."
        case .notALibraryBackup:
            "The file is not a GlassEQ profile library."
        case let .unsupportedVersion(version, maximum):
            "The library was saved by a newer GlassEQ (format \(version)). This version reads format \(maximum) and earlier."
        case let .unsupportedStoreSchema(version, maximum):
            "The library's profiles use schema \(version), newer than the schema \(maximum) this version reads."
        case let .invalidStore(reason):
            "The library's profiles are damaged: \(reason)"
        case let .tooManyProfiles(count, maximum):
            "Importing would leave \(count) profiles, above the limit of \(maximum)."
        }
    }
}

public enum ProfileLibraryBackupCodec {
    private struct VersionedBackup: Decodable {
        private enum Key: String, CodingKey {
            case format, version, profileStore, schemaVersion
        }

        let backup: ProfileLibraryBackup

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            guard try fields.decode(String.self, forKey: .format) == ProfileLibraryBackup.formatIdentifier else {
                throw ProfileLibraryBackupError.notALibraryBackup
            }
            let version = try fields.decode(Int.self, forKey: .version)
            guard (1...ProfileLibraryBackup.currentVersion).contains(version) else {
                throw ProfileLibraryBackupError.unsupportedVersion(
                    version: version, maximum: ProfileLibraryBackup.currentVersion)
            }
            let schema = try? fields.nestedContainer(keyedBy: Key.self, forKey: .profileStore)
                .decode(Int.self, forKey: .schemaVersion)
            if let schema, !(ProfileStore.initialSchemaVersion...ProfileStore.currentSchemaVersion).contains(schema) {
                throw ProfileLibraryBackupError.unsupportedStoreSchema(
                    version: schema, maximum: ProfileStore.currentSchemaVersion)
            }
            do {
                backup = try ProfileLibraryBackup(from: decoder)
            } catch {
                throw ProfileLibraryBackupError.invalidStore("The library contains unreadable profile data.")
            }
        }
    }

    public static func encode(_ backup: ProfileLibraryBackup) throws -> Data {
        try ProfilePersistence.validate(backup.profileStore)
        var committed = backup
        committed.profileStore.upgradeSchema()
        // Compact output: a pretty-printed store nested one level deeper would grow past the
        // store's own size limit before the backup limit allows for it.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(committed)
        guard data.count <= ProfileLibraryBackup.maxBytes else {
            throw ProfileLibraryBackupError.inputTooLarge(byteCount: data.count, maximum: ProfileLibraryBackup.maxBytes)
        }
        return data
    }

    /// Decodes untrusted input. The envelope is checked before the payload so a newer format fails
    /// with its version rather than a decoding error, and the store is validated and its references
    /// repaired exactly as a loaded store would be.
    public static func decode(_ data: Data) throws -> ProfileLibraryBackup {
        guard data.count <= ProfileLibraryBackup.maxBytes else {
            throw ProfileLibraryBackupError.inputTooLarge(byteCount: data.count, maximum: ProfileLibraryBackup.maxBytes)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var backup: ProfileLibraryBackup
        do {
            backup = try decoder.decode(VersionedBackup.self, from: data).backup
        } catch let error as ProfileLibraryBackupError {
            throw error
        } catch {
            throw ProfileLibraryBackupError.notALibraryBackup
        }
        guard (backup.appVersion?.utf8.count ?? 0) <= 128 else { throw ProfileLibraryBackupError.notALibraryBackup }
        guard !backup.profileStore.profiles.isEmpty else {
            throw ProfileLibraryBackupError.invalidStore(
                ProfileStoreValidationError.invalidProfileCount(count: 0, allowed: ProfilePersistence.profileCountRange)
                    .localizedDescription)
        }
        _ = backup.profileStore.repairReferences()
        backup.profileStore.upgradeSchema()
        do {
            try ProfilePersistence.validate(backup.profileStore)
        } catch {
            throw ProfileLibraryBackupError.invalidStore(error.localizedDescription)
        }
        return backup
    }

    /// Reads at most the size limit plus one byte so an oversized file is rejected without being
    /// loaded whole.
    public static func read(from url: URL) throws -> ProfileLibraryBackup {
        let data = try Data(contentsOf: url, maximumBytes: ProfileLibraryBackup.maxBytes) {
            ProfileLibraryBackupError.inputTooLarge(byteCount: $0, maximum: ProfileLibraryBackup.maxBytes)
        }
        return try decode(data)
    }
}

public struct ProfileLibraryMergeSummary: Codable, Equatable, Sendable {
    /// Profiles whose identifier was new to the library.
    public var addedProfiles = 0
    /// Profiles whose identifier already existed with different contents; they were added under a
    /// new identifier so nothing in the current library changed.
    public var copiedProfiles = 0
    /// Profiles identical to one already in the library.
    public var unchangedProfiles = 0
    /// Output mappings for outputs that had no mapping.
    public var addedMappings = 0
    /// Output mappings left alone because the output already had one.
    public var skippedMappings = 0
    public var addedBufferPreferences = 0

    public init() {}
}

/// Adds a saved library to the current one without replacing anything already there.
public enum ProfileLibraryMerge {
    public static let copiedProfileNameSuffix = " (imported)"

    public static func merge(current: ProfileStore, incoming: ProfileStore) throws -> (
        store: ProfileStore, summary: ProfileLibraryMergeSummary
    ) {
        var store = current
        var summary = ProfileLibraryMergeSummary()
        var remappedIDs: [UUID: UUID] = [:]

        for profile in incoming.profiles {
            if let existing = current.profiles.first(where: { $0.id == profile.id }) {
                if existing == profile {
                    summary.unchangedProfiles += 1
                    continue
                }
                var copy = profile
                copy.name = copiedName(for: profile.name)
                if let existingCopy = current.profiles.first(where: { candidate in
                    var comparable = candidate
                    comparable.id = copy.id
                    return comparable == copy
                }) {
                    remappedIDs[profile.id] = existingCopy.id
                    summary.unchangedProfiles += 1
                    continue
                }
                copy.id = UUID()
                remappedIDs[profile.id] = copy.id
                store.profiles.append(copy)
                summary.copiedProfiles += 1
            } else {
                store.profiles.append(profile)
                summary.addedProfiles += 1
            }
        }

        let mappedUIDs = Set(current.outputMappings.map(\.outputDeviceUID))
        for mapping in incoming.outputMappings {
            let profileID = remappedIDs[mapping.profileID] ?? mapping.profileID
            guard !mappedUIDs.contains(mapping.outputDeviceUID), store.profiles.contains(where: { $0.id == profileID })
            else {
                summary.skippedMappings += 1
                continue
            }
            store.outputMappings.append(
                OutputDeviceProfileMapping(outputDeviceUID: mapping.outputDeviceUID, profileID: profileID))
            summary.addedMappings += 1
        }

        let currentRoutes = Set((current.fixedBuffers ?? []).map(\.route))
        let added = (incoming.fixedBuffers ?? []).filter { !currentRoutes.contains($0.route) }
        if !added.isEmpty { store.fixedBuffers = (current.fixedBuffers ?? []) + added }
        summary.addedBufferPreferences = added.count
        do {
            try ProfilePersistence.validate(store)
        } catch let ProfileStoreValidationError.invalidProfileCount(count, allowed) where count > allowed.upperBound {
            throw ProfileLibraryBackupError.tooManyProfiles(count: count, maximum: allowed.upperBound)
        }
        return (store, summary)
    }

    private static func copiedName(for name: String) -> String {
        let suffix = copiedProfileNameSuffix
        let budget = ProfilePersistence.maxProfileNameUTF8Bytes - suffix.utf8.count
        var base = name
        while base.utf8.count > budget, !base.isEmpty {
            base.removeLast()
        }
        return base + suffix
    }
}
