import Foundation
import GlassEQCore
import Testing

@Suite
struct ProfileLibraryBackupCodecTests {
    private let createdAt = Date(timeIntervalSince1970: 1_704_067_200)

    private func makeLibrary() -> ProfileStore {
        var convolution = EQProfile.flatConvolution
        convolution.name = "Room"
        convolution.convolution = .impulseResponse(
            ImpulseResponseSource(sampleRate: 48_000, samples: [1, 0.5, 0.25, 0.125]))
        let parametric = EQProfile(
            name: "Speakers", mode: .parametric,
            filters: [EQFilter(kind: .peak, frequency: 100, gainDB: 3, q: 1)])
        return ProfileStore(
            profiles: [parametric, convolution],
            outputMappings: [OutputDeviceProfileMapping(outputDeviceUID: "speakers", profileID: parametric.id)],
            fallbackProfileID: convolution.id
        )
    }

    @Test
    func mergingAConflictingProfileTwiceReusesItsCopy() throws {
        let current = makeLibrary()
        var incoming = current
        incoming.profiles[0].preampDB = -3
        incoming.outputMappings = [
            OutputDeviceProfileMapping(outputDeviceUID: "new-output", profileID: incoming.profiles[0].id)
        ]
        let first = try ProfileLibraryMerge.merge(current: current, incoming: incoming)
        let second = try ProfileLibraryMerge.merge(current: first.store, incoming: incoming)
        #expect(second.store == first.store)
        #expect(second.summary.copiedProfiles == 0)
        #expect(second.summary.unchangedProfiles == incoming.profiles.count)
    }

    private func rawBackupData(for store: ProfileStore) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(ProfileLibraryBackup(createdAt: createdAt, appVersion: nil, profileStore: store))
    }

    @Test
    func emptyLibraryIsRefusedInsteadOfBecomingDefaults() throws {
        #expect(throws: ProfileLibraryBackupError.self) {
            try ProfileLibraryBackupCodec.decode(rawBackupData(for: ProfileStore(profiles: [])))
        }
    }

    @Test
    func roundTripsProfilesImpulseResponsesMappingsFallbackAndPreferences() throws {
        var store = makeLibrary()
        store.fixedBuffers = [
            OutputBufferPreference(
                route: .init(outputDeviceUID: "usb", nativeOutputStreamIndex: 0, nominalSampleRate: 48_000),
                mode: .frames64)
        ]
        let backup = ProfileLibraryBackup(createdAt: createdAt, appVersion: "v1.0 (20)", profileStore: store)
        let data = try ProfileLibraryBackupCodec.encode(backup)
        let decoded = try ProfileLibraryBackupCodec.decode(data)

        #expect(decoded == backup)
        #expect(decoded.profileStore.profiles[1].convolution == backup.profileStore.profiles[1].convolution)
        let json = try #require(String(bytes: data, encoding: .utf8))
        #expect(json.contains("\"format\":\"glasseq-profile-library\""))
        #expect(json.contains("\"createdAt\":\"2024-01-01T00:00:00Z\""))
    }

    @Test
    func encodesOnlyChannelFiltersThatDifferFromTheLinkedFilters() throws {
        let filter = EQFilter(kind: .peak, frequency: 1_000, gainDB: 3, q: 1)
        let linked = EQProfile(name: "Linked", mode: .parametric, filters: [filter])
        var inactiveEdit = EQProfile(name: "Linked with saved left edit", mode: .parametric, filters: [filter])
        inactiveEdit.leftFilters[0].id = UUID()
        let stereo = EQProfile(
            name: "Stereo", mode: .parametric, channelMode: .stereo, filters: [filter], rightFilters: [])
        let backup = ProfileLibraryBackup(
            createdAt: createdAt, appVersion: nil, profileStore: ProfileStore(profiles: [linked, inactiveEdit, stereo]))

        let data = try ProfileLibraryBackupCodec.encode(backup)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let store = try #require(json["profileStore"] as? [String: Any])
        let profiles = try #require(store["profiles"] as? [[String: Any]])
        #expect(profiles.map { $0["leftFilters"] != nil } == [false, true, false])
        #expect(profiles.map { $0["rightFilters"] != nil } == [false, false, true])
        #expect(try ProfileLibraryBackupCodec.decode(data) == backup)
    }

    @Test
    func readsFromAFileAndRejectsOversizedFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlassEQCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let backup = ProfileLibraryBackup(createdAt: createdAt, appVersion: nil, profileStore: makeLibrary())
        let url = directory.appendingPathComponent("library.json")
        try ProfileLibraryBackupCodec.encode(backup).write(to: url)

        #expect(try ProfileLibraryBackupCodec.read(from: url) == backup)

        let oversized = directory.appendingPathComponent("oversized.json")
        try Data(repeating: UInt8(ascii: " "), count: ProfileLibraryBackup.maxBytes + 1).write(to: oversized)
        #expect(
            throws: ProfileLibraryBackupError.inputTooLarge(
                byteCount: ProfileLibraryBackup.maxBytes + 1, maximum: ProfileLibraryBackup.maxBytes)
        ) {
            try ProfileLibraryBackupCodec.read(from: oversized)
        }
    }

    @Test
    func rejectsFilesThatAreNotLibraries() {
        #expect(throws: ProfileLibraryBackupError.notALibraryBackup) {
            try ProfileLibraryBackupCodec.decode(Data("not json".utf8))
        }
        #expect(throws: ProfileLibraryBackupError.notALibraryBackup) {
            try ProfileLibraryBackupCodec.decode(try ProfilePersistence.encode(makeLibrary()))
        }
        #expect(throws: ProfileLibraryBackupError.notALibraryBackup) {
            try ProfileLibraryBackupCodec.decode(Data("{\"format\":\"other\",\"version\":1}".utf8))
        }
    }

    @Test
    func rejectsNewerFormatAndNewerStoreSchema() throws {
        let newerFormat = Data(
            "{\"format\":\"glasseq-profile-library\",\"version\":2,\"createdAt\":\"2024-01-01T00:00:00Z\",\"profileStore\":{}}"
                .utf8)
        #expect(throws: ProfileLibraryBackupError.unsupportedVersion(version: 2, maximum: 1)) {
            try ProfileLibraryBackupCodec.decode(newerFormat)
        }

        let library = makeLibrary()
        let futureStore = ProfileStore(
            schemaVersion: ProfileStore.currentSchemaVersion + 1,
            profiles: library.profiles, outputMappings: library.outputMappings,
            fallbackProfileID: library.fallbackProfileID)
        let data = try rawBackupData(for: futureStore)
        #expect(
            throws: ProfileLibraryBackupError.unsupportedStoreSchema(
                version: ProfileStore.currentSchemaVersion + 1, maximum: ProfileStore.currentSchemaVersion)
        ) {
            try ProfileLibraryBackupCodec.decode(data)
        }
    }

    @Test
    func distinguishesUnknownStoreSchemasFromMalformedCurrentProfiles() {
        func document(schemaVersion: Int) -> Data {
            Data(
                """
                {
                  "format": "glasseq-profile-library", "version": 1, "createdAt": "2024-01-01T00:00:00Z",
                  "profileStore": {
                    "schemaVersion": \(schemaVersion), "profiles": {"storage": "future profiles"},
                    "outputMappings": [], "fallbackProfileID": "00000000-0000-0000-0000-000000000001"
                  }
                }
                """.utf8)
        }

        let current = ProfileStore.currentSchemaVersion
        #expect(throws: ProfileLibraryBackupError.unsupportedStoreSchema(version: current + 1, maximum: current)) {
            try ProfileLibraryBackupCodec.decode(document(schemaVersion: current + 1))
        }
        #expect(throws: ProfileLibraryBackupError.invalidStore("The library contains unreadable profile data.")) {
            try ProfileLibraryBackupCodec.decode(document(schemaVersion: current))
        }
    }

    @Test
    func rejectsDuplicateProfileIdentifiersAndOversizedPreferences() throws {
        var duplicated = makeLibrary()
        duplicated.profiles.append(duplicated.profiles[0])
        let data = try rawBackupData(for: duplicated)

        #expect {
            try ProfileLibraryBackupCodec.decode(data)
        } throws: { error in
            if case .invalidStore = error as? ProfileLibraryBackupError {
                return true
            }
            return false
        }

        var invalid = makeLibrary()
        invalid.fixedBuffers = [
            OutputBufferPreference(
                route: .init(outputDeviceUID: "", nativeOutputStreamIndex: 0, nominalSampleRate: 48_000),
                mode: .frames64)
        ]
        #expect(throws: ProfileStoreValidationError.invalidBufferPreferences) {
            try ProfileLibraryBackupCodec.encode(.init(createdAt: createdAt, appVersion: nil, profileStore: invalid))
        }
    }

    @Test
    func repairsDanglingReferencesInsteadOfRejectingThem() throws {
        var store = makeLibrary()
        store.outputMappings.append(OutputDeviceProfileMapping(outputDeviceUID: "gone", profileID: UUID()))
        store.fallbackProfileID = UUID()
        let data = try rawBackupData(for: store)

        let decoded = try ProfileLibraryBackupCodec.decode(data)

        #expect(decoded.profileStore.outputMappings.count == 1)
        #expect(decoded.profileStore.fallbackProfileID == store.profiles[0].id)
    }
}

@Suite
struct ProfileLibraryMergeTests {
    private func profile(_ name: String, gain: Double = 0) -> EQProfile {
        EQProfile(name: name, mode: .parametric, filters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: gain, q: 1)])
    }

    @Test
    func addsNewProfilesCopiesConflictsAndSkipsIdenticalOnes() throws {
        let shared = profile("Shared")
        var edited = shared
        edited.filters[0].gainDB = 6
        let mine = profile("Mine")
        let theirs = profile("Theirs")
        let current = ProfileStore(profiles: [mine, shared], fallbackProfileID: mine.id)
        let incoming = ProfileStore(profiles: [theirs, edited, shared], fallbackProfileID: theirs.id)

        let result = try ProfileLibraryMerge.merge(current: current, incoming: incoming)

        #expect(result.summary.addedProfiles == 1)
        #expect(result.summary.copiedProfiles == 1)
        #expect(result.summary.unchangedProfiles == 1)
        #expect(result.store.profiles.count == 4)
        #expect(result.store.fallbackProfileID == mine.id)
        #expect(result.store.profiles.map(\.name) == ["Mine", "Shared", "Theirs", "Shared (imported)"])
        let copy = result.store.profiles[3]
        #expect(copy.id != shared.id)
        #expect(copy.filters == edited.filters)
        #expect(result.store.profiles[1] == shared)
    }

    @Test
    func keepsExistingMappingsAndRemapsCopiedProfiles() throws {
        let shared = profile("Shared")
        var edited = shared
        edited.preampDB = -3
        let mine = profile("Mine")
        let current = ProfileStore(
            profiles: [mine, shared],
            outputMappings: [OutputDeviceProfileMapping(outputDeviceUID: "speakers", profileID: mine.id)],
            fallbackProfileID: mine.id)
        let incoming = ProfileStore(
            profiles: [edited],
            outputMappings: [
                OutputDeviceProfileMapping(outputDeviceUID: "speakers", profileID: edited.id),
                OutputDeviceProfileMapping(outputDeviceUID: "headphones", profileID: edited.id),
            ],
            fallbackProfileID: edited.id)

        let result = try ProfileLibraryMerge.merge(current: current, incoming: incoming)

        #expect(result.summary.addedMappings == 1)
        #expect(result.summary.skippedMappings == 1)
        let headphones = try #require(result.store.outputMappings.first { $0.outputDeviceUID == "headphones" })
        #expect(headphones.profileID == result.store.profiles[2].id)
        #expect(result.store.profile(forOutputUID: "speakers") == mine)
    }

    @Test
    func refusesAMergeThatWouldExceedTheProfileLimit() {
        let limit = ProfilePersistence.profileCountRange.upperBound
        let current = ProfileStore(profiles: (0..<limit).map { profile("Current \($0)") })
        let incoming = ProfileStore(profiles: [profile("One more")])

        #expect(throws: ProfileLibraryBackupError.tooManyProfiles(count: limit + 1, maximum: limit)) {
            try ProfileLibraryMerge.merge(current: current, incoming: incoming)
        }
    }

    @Test
    func copiedNamesStayWithinTheNameLimit() throws {
        let longName = String(repeating: "x", count: ProfilePersistence.maxProfileNameUTF8Bytes)
        let shared = profile(longName)
        var edited = shared
        edited.preampDB = -1
        let current = ProfileStore(profiles: [shared])

        let result = try ProfileLibraryMerge.merge(current: current, incoming: ProfileStore(profiles: [edited]))

        let copy = result.store.profiles[1]
        #expect(copy.name.utf8.count == ProfilePersistence.maxProfileNameUTF8Bytes)
        #expect(copy.name.hasSuffix(ProfileLibraryMerge.copiedProfileNameSuffix))
    }
}
