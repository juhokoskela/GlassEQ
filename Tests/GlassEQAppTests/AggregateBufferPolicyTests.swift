import Foundation
import GlassEQAudio
import GlassEQSettingsIPC
import Testing
@testable import GlassEQApp

@MainActor
@Suite
struct AggregateBufferPolicyTests {
    @Test
    func automaticBufferClimbsTheReliabilityLadderAndPersists() throws {
        let url = temporaryPolicyURL()
        let route = fingerprint(uid: "route", stream: 1, sampleRate: 48_000)
        let store = AggregateBufferPolicyStore(url: url)
        let start = Date(timeIntervalSince1970: 1_000)

        #expect(store.selection(for: route).frameSize == 16)
        #expect(try store.recordAutomaticFailure(for: route, at: start) == nil)
        #expect(try store.recordAutomaticFailure(for: route, at: start.addingTimeInterval(1)) == 32)
        #expect(try store.recordAutomaticFailure(for: route, at: start.addingTimeInterval(2)) == nil)
        #expect(try store.recordAutomaticFailure(for: route, at: start.addingTimeInterval(3)) == 64)
        #expect(try store.recordAutomaticFailure(for: route, occurrences: 2, at: start.addingTimeInterval(4)) == 128)
        #expect(try store.recordAutomaticFailure(for: route, occurrences: 2) == nil)

        let reloaded = AggregateBufferPolicyStore(url: url)
        #expect(reloaded.selection(for: route).automaticFrameSize == 128)
        #expect(reloaded.selection(for: route).frameSize == 128)
    }

    @Test
    func bluetoothAutomaticStartsAtSixtyFourAndNeverLearnsBelowIt() throws {
        let url = temporaryPolicyURL()
        let route = fingerprint(uid: "bluetooth", stream: 0, sampleRate: 48_000)
        let store = AggregateBufferPolicyStore(url: url)

        #expect(store.selection(for: route, isBluetooth: true).frameSize == 64)
        // A previously learned smaller request must also respect the Bluetooth floor.
        #expect(try store.recordAutomaticFailure(for: route, occurrences: 2) == 32)
        #expect(store.selection(for: route, isBluetooth: true).frameSize == 64)
        #expect(try store.recordAutomaticFailure(for: route, isBluetooth: true, occurrences: 2) == 128)

        let reloaded = AggregateBufferPolicyStore(url: url)
        #expect(reloaded.selection(for: route, isBluetooth: true).frameSize == 128)
        #expect(try reloaded.recordCleanAutomaticSession(for: route, isBluetooth: true) == nil)
        #expect(try reloaded.recordCleanAutomaticSession(for: route, isBluetooth: true) == nil)
        #expect(try reloaded.recordCleanAutomaticSession(for: route, isBluetooth: true) == 64)
        for _ in 0..<4 {
            #expect(try reloaded.recordCleanAutomaticSession(for: route, isBluetooth: true) == nil)
        }
        #expect(reloaded.selection(for: route, isBluetooth: true).frameSize == 64)
        #expect(try reloaded.recordAutomaticFailure(for: route, isBluetooth: true, occurrences: 2) == 128)
        try reloaded.retryAutomaticBuffer(for: route, isBluetooth: true)
        #expect(reloaded.selection(for: route, isBluetooth: true).frameSize == 64)
    }

    @Test(arguments: [SettingsAggregateBufferMode.frames16, .frames32, .frames64, .frames128])
    func bluetoothFixedChoicesSurviveReloadAndOverrideTheDefault(mode: SettingsAggregateBufferMode) throws {
        let url = temporaryPolicyURL()
        let route = fingerprint(uid: "fixed-bluetooth", stream: 0, sampleRate: 48_000)
        try AggregateBufferPolicyStore(url: url).setMode(mode, for: route)
        let reloaded = AggregateBufferPolicyStore(url: url)
        let selection = reloaded.selection(for: route, isBluetooth: true)
        #expect(selection.mode == mode)
        #expect(selection.frameSize == reloaded.selection(for: route).frameSize)
        #expect(selection.automaticFrameSize == 64)
        #expect(try reloaded.recordAutomaticFailure(for: route, isBluetooth: true, occurrences: 2) == nil)
        try reloaded.setMode(.automatic, for: route)
        #expect(reloaded.selection(for: route, isBluetooth: true).frameSize == 64)
    }

    @Test
    func learningIsIsolatedByDeviceStreamAndSampleRate() throws {
        let store = AggregateBufferPolicyStore(url: temporaryPolicyURL())
        let learned = fingerprint(uid: "device", stream: 0, sampleRate: 48_000)
        let otherStream = fingerprint(uid: "device", stream: 1, sampleRate: 48_000)
        let otherRate = fingerprint(uid: "device", stream: 0, sampleRate: 96_000)

        #expect(try store.recordAutomaticFailure(for: learned, occurrences: 2) == 32)

        #expect(store.selection(for: learned).frameSize == 32)
        #expect(store.selection(for: otherStream).frameSize == 16)
        #expect(store.selection(for: otherRate).frameSize == 16)
    }

    @Test
    func fixedModeSuppressesLearningAndRetryRestoresAutomaticSixteen() throws {
        let store = AggregateBufferPolicyStore(url: temporaryPolicyURL())
        let route = fingerprint(uid: "fixed", stream: 0, sampleRate: 48_000)

        try store.setMode(.frames16, for: route)
        #expect(try store.recordAutomaticFailure(for: route) == nil)
        #expect(store.selection(for: route).mode == .frames16)

        try store.setMode(.automatic, for: route)
        #expect(try store.recordAutomaticFailure(for: route) == nil)
        #expect(try store.recordAutomaticFailure(for: route) == 32)
        try store.retryAutomaticBuffer(for: route)

        #expect(store.selection(for: route).mode == .automatic)
        #expect(store.selection(for: route).frameSize == 16)
    }

    @Test
    func failedPersistenceDoesNotChangeTheInMemorySelection() {
        let store = AggregateBufferPolicyStore(
            url: URL(fileURLWithPath: "/dev/null/aggregate-buffer-policy.json")
        )
        let route = fingerprint(uid: "unwritable", stream: 0, sampleRate: 48_000)

        #expect(throws: (any Error).self) {
            try store.recordAutomaticFailure(for: route)
        }
        #expect(store.selection(for: route).frameSize == 16)
    }

    @Test
    func isolatedFailuresOutsideTheFiveMinuteWindowDoNotIncreaseTheBuffer() throws {
        let store = AggregateBufferPolicyStore(url: temporaryPolicyURL())
        let route = fingerprint(uid: "isolated", stream: 0, sampleRate: 48_000)
        let start = Date(timeIntervalSince1970: 2_000)

        #expect(try store.recordAutomaticFailure(for: route, at: start) == nil)
        #expect(
            try store.recordAutomaticFailure(
                for: route,
                at: start.addingTimeInterval(AggregateBufferPolicyStore.failureWindow + 1)
            ) == nil)
        #expect(store.selection(for: route).frameSize == 16)
    }

    @Test
    func failureEvidenceSurvivesRelaunchWithinTheWindow() throws {
        let url = temporaryPolicyURL()
        let route = fingerprint(uid: "persisted-evidence", stream: 0, sampleRate: 48_000)
        let start = Date(timeIntervalSince1970: 3_000)
        let store = AggregateBufferPolicyStore(url: url)

        #expect(try store.recordAutomaticFailure(for: route, at: start) == nil)

        let reloaded = AggregateBufferPolicyStore(url: url)
        #expect(
            try reloaded.recordAutomaticFailure(
                for: route,
                at: start.addingTimeInterval(10)
            ) == 32)
    }

    @Test
    func threeCleanSessionsRetryOneLowerRungAtATime() throws {
        let store = AggregateBufferPolicyStore(url: temporaryPolicyURL())
        let route = fingerprint(uid: "clean", stream: 0, sampleRate: 48_000)

        #expect(try store.recordAutomaticFailure(for: route, occurrences: 2) == 32)
        #expect(try store.recordAutomaticFailure(for: route, occurrences: 2) == 64)

        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == 32)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == 16)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
    }

    @Test
    func aFailureResetsCleanSessionProgress() throws {
        let store = AggregateBufferPolicyStore(url: temporaryPolicyURL())
        let route = fingerprint(uid: "reset-clean", stream: 0, sampleRate: 48_000)
        let start = Date(timeIntervalSince1970: 4_000)

        #expect(try store.recordAutomaticFailure(for: route, occurrences: 2, at: start) == 32)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordAutomaticFailure(for: route, at: start.addingTimeInterval(1)) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == 16)
    }

    @Test
    func cleanSessionsDescendFromTheStoredAutomaticRung() throws {
        let store = AggregateBufferPolicyStore(url: temporaryPolicyURL())
        let route = fingerprint(uid: "stored-rung", stream: 0, sampleRate: 48_000)

        #expect(try store.recordAutomaticFailure(for: route, occurrences: 2) == 32)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        #expect(try store.recordCleanAutomaticSession(for: route) == 16)
        #expect(store.selection(for: route).automaticFrameSize == 16)
    }

    @Test
    func cleanSessionsStopOnceTheStoredRequestReachesTheFloor() throws {
        let store = AggregateBufferPolicyStore(url: temporaryPolicyURL())
        let route = fingerprint(uid: "floor", stream: 0, sampleRate: 48_000)

        for _ in 0..<6 {
            #expect(try store.recordCleanAutomaticSession(for: route) == nil)
        }
        #expect(store.selection(for: route).automaticFrameSize == 16)
    }

    @Test
    func persistedPolicyRejectsOversizedFilesAndRecordAmplification() throws {
        let url = temporaryPolicyURL()
        defer {
            try? FileManager.default.removeItem(at: url)
        }
        let route = fingerprint(uid: "route-0", stream: 0, sampleRate: 48_000)

        try Data(
            repeating: 0x20,
            count: AggregateBufferPolicyStore.maximumStoreBytes + 1
        ).write(to: url)
        #expect(AggregateBufferPolicyStore(url: url).selection(for: route).frameSize == 16)

        let records: [[String: Any]] = (0...AggregateBufferPolicyStore.maximumRecordCount).map { index in
            [
                "automaticFrameSize": 64,
                "cleanSessionCount": 0,
                "failureCount": 0,
                "mode": "automatic",
                "route": [
                    "nativeOutputStreamIndex": 0,
                    "nominalSampleRate": 48_000,
                    "outputDeviceUID": "route-\(index)",
                ],
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "records": records,
            "schemaVersion": 2,
        ])
        try data.write(to: url)

        #expect(AggregateBufferPolicyStore(url: url).selection(for: route).frameSize == 16)
    }

    @Test
    func schemaTwoRecordsMissingOptionalCountersSurviveReloadAlongWithOtherRoutes() throws {
        let url = temporaryPolicyURL()
        defer {
            try? FileManager.default.removeItem(at: url)
        }
        let sparseRoute = fingerprint(uid: "sparse-route", stream: 0, sampleRate: 48_000)
        let fullRoute = fingerprint(uid: "full-route", stream: 1, sampleRate: 48_000)
        let data = try JSONSerialization.data(withJSONObject: [
            "records": [
                [
                    "automaticFrameSize": 64,
                    "mode": "automatic",
                    "route": [
                        "nativeOutputStreamIndex": 0,
                        "nominalSampleRate": 48_000,
                        "outputDeviceUID": "sparse-route",
                    ],
                ],
                [
                    "automaticFrameSize": 32,
                    "cleanSessionCount": 2,
                    "failureCount": 1,
                    "mode": "frames128",
                    "route": [
                        "nativeOutputStreamIndex": 1,
                        "nominalSampleRate": 48_000,
                        "outputDeviceUID": "full-route",
                    ],
                ],
            ],
            "schemaVersion": 2,
        ])
        try data.write(to: url)

        let reloaded = AggregateBufferPolicyStore(url: url)

        #expect(reloaded.selection(for: sparseRoute).frameSize == 64)
        #expect(reloaded.selection(for: fullRoute).mode == .frames128)
        #expect(reloaded.selection(for: fullRoute).automaticFrameSize == 32)
    }

    @Test
    func noopModeUpdateDoesNotConsumeRecordCapacity() throws {
        let url = temporaryPolicyURL()
        defer {
            try? FileManager.default.removeItem(at: url)
        }
        let store = AggregateBufferPolicyStore(url: url)

        for index in 0..<AggregateBufferPolicyStore.maximumRecordCount {
            let route = fingerprint(uid: "noop-\(index)", stream: 0, sampleRate: 48_000)
            try store.setMode(.automatic, for: route)
        }
        let persistedRoute = fingerprint(uid: "persisted", stream: 0, sampleRate: 48_000)
        try store.setMode(.frames32, for: persistedRoute)

        #expect(store.selection(for: persistedRoute).mode == .frames32)
    }

    private func fingerprint(
        uid: String,
        stream: Int,
        sampleRate: Double
    ) -> AggregateAudioRouteFingerprint {
        AggregateAudioRouteFingerprint(
            outputDeviceUID: uid,
            nativeOutputStreamIndex: stream,
            nominalSampleRate: sampleRate
        )
    }

    private func temporaryPolicyURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AggregateBufferPolicyTests-\(UUID().uuidString).json")
    }
}
