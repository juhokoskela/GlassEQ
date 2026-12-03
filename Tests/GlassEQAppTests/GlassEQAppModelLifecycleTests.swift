import CoreAudio
import Foundation
import GlassEQAudio
import GlassEQCore
import GlassEQLicensing
import GlassEQSettingsIPC
import class GlassEQSettingsUI.GlassEQSettingsViewModel
import func GlassEQSettingsUI.localizedDecimal
import enum GlassEQSettingsUI.SettingsFileImportPicker
import protocol GlassEQSettingsUI.SettingsCommanding
@testable import class GlassEQSettingsUI.SettingsController
import Observation
import Synchronization
import Testing
@testable import GlassEQApp

@MainActor
@Suite
struct GlassEQAppModelLifecycleTests {
    @Test(arguments: [SettingsLibraryImportMode.merge, .replace])
    func libraryRestoreAfterObserverRegistrationFailsUsesTheFallback(mode: SettingsLibraryImportMode) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory(startError: TestAudioError.startFailed)
        let lookup = FakeDefaultOutputLookup(.success(output))
        let model = makeModel(storeURL: url, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero)
        model.start()
        defer { model.stop() }
        try #require(await waitUntil { model.onboardingAudioCaptureState.isFailure })
        let restored = makeProfile(name: "Restored")
        var backup = try model.makeLibraryBackup()
        backup.profileStore.profiles.append(restored)
        backup.profileStore.outputMappings = [.init(outputDeviceUID: output.uid, profileID: restored.id)]
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(preview.outputUID == nil && preview.processingSampleRate == nil)
        let before = lookup.defaultOutputCalls
        _ = try await model.performSettingsCommand(.applyLibraryImport(mode))
        #expect(lookup.defaultOutputCalls == before && engine.startCalls.isEmpty)
        let saved = ProfilePersistence.load(from: url).store
        #expect(saved.profile(forOutputUID: output.uid) == restored)
        #expect(model.activeProfile == saved.profile(forOutputUID: nil))
    }

    @Test(arguments: [512, 513], [false, true])
    func libraryRestoreKeepsThePlayingOutputWhenItsUIDExceedsTheMappingLimit(bytes: Int, bypassed: Bool) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput(uid: String(repeating: "a", count: bytes), name: "Studio DAC")
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let model = makeModel(
            initiallyBypassed: bypassed, storeURL: url, engine: engine, lookup: lookup,
            observers: observers, outputDelay: .zero)
        model.start()
        defer { model.stop() }
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.currentOutputUID == output.uid && (bypassed || model.isRunning) })
        let restored = makeImpulseResponseProfile(name: "Studio 96 kHz", sampleRate: 96_000)
        var backup = try model.makeLibraryBackup()
        backup.profileStore.profiles.append(restored)
        backup.profileStore.fallbackProfileID = restored.id
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        let runtime = model.settingsSnapshot().runtime
        let canMap = bytes <= ProfilePersistence.maxOutputUIDUTF8Bytes
        #expect(runtime.currentOutputUID == (canMap ? output.uid : ""))
        #expect(preview.outputUID == (canMap ? output.uid : nil))
        if !canMap {
            #expect(!runtime.aggregateBuffer.isAvailable)
            let uidBytes = Data(output.uid.utf8)
            #expect(try JSONEncoder().encode(runtime).range(of: uidBytes) == nil)
            #expect(try JSONEncoder().encode(preview).range(of: uidBytes) == nil)
        }
        #expect(preview.matchesOutput(runtime))
        #expect(preview.replaceAssignments?.fallbackName == restored.name)
        #expect(preview.replaceAssignments?.incompatibleImpulseRate == (bypassed ? nil : 96_000))
        _ = try await model.performSettingsCommand(.applyLibraryImport(.replace))
        #expect(model.activeProfile == restored)
        #expect(ProfilePersistence.load(from: url).store.profile(forOutputUID: output.uid) == restored)
        if bypassed {
            #expect(engine.startCalls.isEmpty && !engine.holdsProcessingMute)
        } else {
            #expect(await waitUntil { !model.isRunning && engine.holdsProcessingMute })
        }
    }

    @Test(arguments: [SettingsLibraryImportMode.merge, .replace])
    func anotherLongOutputUIDInvalidatesTheLibraryPreview(mode: SettingsLibraryImportMode) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let first = makeOutput(uid: String(repeating: "a", count: 513), name: "Studio")
        var second = first
        second.uid = String(repeating: "b", count: 513)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(first))
        let model = makeModel(
            initiallyBypassed: true, storeURL: url, engine: engine, lookup: lookup, observers: observers,
            outputDelay: .zero)
        model.start()
        defer { model.stop() }
        observers.observers[0].emit(.success(first))
        try #require(await waitUntil { model.currentOutputUID == first.uid })
        let restored = makeProfile(name: "Restored")
        var backup = try model.makeLibraryBackup()
        backup.profileStore.profiles.append(restored)
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        lookup.result = .success(second)
        await #expect(throws: SettingsCommandFailure.self) { _ = try await model.applyLibraryImport(mode: mode) }
        #expect(!model.profileStore.profiles.contains(restored) && !FileManager.default.fileExists(atPath: url.path))
        observers.observers[0].emit(.success(second))
        try #require(await waitUntil { model.currentOutputUID == second.uid })
        #expect(!preview.matchesOutput(model.settingsSnapshot().runtime))
        let updated = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(updated.matchesOutput(model.settingsSnapshot().runtime))
        _ = try await model.applyLibraryImport(mode: mode)
        #expect(ProfilePersistence.load(from: url).store.profiles.contains(restored))
    }

    @Test
    func libraryRestoreChecksTheFirstEnabledRendererStartBeforeItCompletes() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(storeURL: url, engine: engine, observers: observers, outputDelay: .zero)
        engine.block(.start(outputUID: output.uid))
        defer { engine.unblock(.start(outputUID: output.uid)) }
        model.start()
        defer { model.stop() }
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { engine.startCalls.count == 1 })
        let restored = makeImpulseResponseProfile(name: "Studio 96 kHz", sampleRate: 96_000)
        var backup = try model.makeLibraryBackup()
        backup.profileStore.profiles.append(restored)
        backup.profileStore.fallbackProfileID = restored.id
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(!model.isRunning && preview.processingSampleRate == output.nominalSampleRate)
        #expect(preview.replaceAssignments?.incompatibleImpulseRate == 96_000)
        _ = try await model.performSettingsCommand(.applyLibraryImport(.replace))
        #expect(model.activeProfile == restored && model.onboardingAudioCaptureState.isFailure)
    }

    @Test(arguments: [SettingsLibraryImportMode.merge, .replace], [false, true])
    func restoringACompatibleProfileWaitsForRetryIfAcquiringTheMuteFailed(
        mode: SettingsLibraryImportMode, permissionDenied: Bool
    ) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput()
        let impulse = makeImpulseResponseProfile(name: "Studio 96 kHz", sampleRate: 96_000)
        let plain = makeProfile(name: "Studio speakers")
        let local = ProfileStore(profiles: [impulse, plain], fallbackProfileID: impulse.id)
        let engine = FakeAudioEngine()
        engine.suspensionError =
            permissionDenied
            ? CoreAudioError(
                operation: "AudioHardwareCreateProcessTap(processing mute)", status: kAudioDevicePermissionsError)
            : TestAudioError.startFailed
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(store: local, storeURL: url, engine: engine, observers: observers, outputDelay: .zero)
        model.start()
        defer { model.stop() }
        observers.observers[0].emit(.success(output))
        try #require(
            await waitUntil { model.statusMessage.contains(permissionDenied ? "then retry" : "Audio engine failed") })
        let failure = model.statusMessage
        #expect(!engine.holdsProcessingMute && engine.startCalls.isEmpty)
        #expect(model.settingsSnapshot().equalizer == (permissionDenied ? .permissionDenied : .needsRecovery))
        var backup = try model.makeLibraryBackup()
        backup.profileStore.outputMappings = [.init(outputDeviceUID: output.uid, profileID: plain.id)]
        _ = try await model.stageLibraryImport(backup, filename: "Studio.json")
        _ = try await model.performSettingsCommand(.applyLibraryImport(mode))
        #expect(model.activeProfile == plain && model.statusMessage == failure)
        #expect(model.needsMenuRecovery && engine.startCalls.isEmpty)
        model.handleWillSleep()
        model.handleDidWake()
        let observer = try #require(observers.observers.last)
        observer.emit(.success(output), reason: .initial)
        try #require(await waitUntil { model.settingsSnapshot().currentOutputUID == output.uid })
        #expect(model.statusMessage == failure && model.retryPlayback == .handedBack)
        #expect(model.settingsSnapshot().equalizer == (permissionDenied ? .permissionDenied : .needsRecovery))
        #expect(engine.startCalls.isEmpty && !engine.holdsProcessingMute)
        engine.suspensionError = nil
        model.retryAudioEngine()
        observer.emit(.success(output), reason: .initial)
        try #require(await waitUntil { model.isRunning })
        #expect(engine.startCalls.map(\.profile) == [plain])
    }

    @Test(.serialized, arguments: [SettingsLibraryImportMode.merge, .replace], [false, true])
    func restoreWhileMismatchMuteAcquisitionIsPending(
        mode: SettingsLibraryImportMode, permissionDenied: Bool
    ) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput()
        let impulse = makeImpulseResponseProfile(name: "Studio 96 kHz", sampleRate: 96_000)
        let plain = makeProfile(name: "Studio speakers")
        let local = ProfileStore(profiles: [impulse, plain], fallbackProfileID: impulse.id)
        let engine = FakeAudioEngine()
        engine.suspensionError =
            permissionDenied
            ? CoreAudioError(
                operation: "AudioHardwareCreateProcessTap(processing mute)", status: kAudioDevicePermissionsError)
            : TestAudioError.startFailed
        let blocker = FakeStartBlocker()
        engine.suspensionBlocker = blocker
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(store: local, storeURL: url, engine: engine, observers: observers, outputDelay: .zero)
        model.start()
        defer {
            blocker.unblock()
            model.stop()
        }
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.needsMenuRecovery })
        try #require(await waitUntil { blocker.waitUntilEntered(timeout: .now()) })
        #expect(!engine.holdsProcessingMute && engine.startCalls.isEmpty)
        var backup = try model.makeLibraryBackup()
        backup.profileStore.outputMappings = [.init(outputDeviceUID: output.uid, profileID: plain.id)]
        _ = try await model.stageLibraryImport(backup, filename: "Studio.json")
        _ = try await model.performSettingsCommand(.applyLibraryImport(mode))
        #expect(model.activeProfile == plain)
        #expect(engine.startCalls.isEmpty)
        blocker.unblock()
        try #require(
            await waitUntil {
                model.statusMessage.contains(permissionDenied ? "then retry" : "Audio engine failed")
                    || !engine.startCalls.isEmpty
            })
        #expect(engine.startCalls.isEmpty)
        #expect(model.settingsSnapshot().equalizer == (permissionDenied ? .permissionDenied : .needsRecovery))
    }

    @Test(
        .serialized, arguments: [SettingsEqualizerState.permissionDenied, .needsRecovery],
        [(mapped: true, queued: true), (true, false), (false, true), (false, false)])
    func failedMismatchMuteWaitsForRetryAcrossOutputChanges(
        failure: SettingsEqualizerState, destination: (mapped: Bool, queued: Bool)
    ) async throws {
        let headphones = makeOutput(uid: "headphones", name: "Headphones", id: 401)
        let speakers = makeOutput(uid: "speakers", name: "Speakers", id: 402)
        let impulse = makeImpulseResponseProfile(name: "96 kHz headphones", sampleRate: 96_000)
        let fallback = makeProfile(name: "Fallback")
        let assigned = makeProfile(name: "Speakers")
        var store = makeMappedStore(fallback: fallback, assigning: impulse, to: headphones)
        if destination.mapped {
            store.profiles.append(assigned)
            store.outputMappings.append(.init(outputDeviceUID: speakers.uid, profileID: assigned.id))
        }
        let settlement = OutputSettlementGate()
        let acquisition = FakeStartBlocker()
        let engine = FakeAudioEngine()
        engine.suspensionBlocker = acquisition
        engine.suspensionError =
            failure == .permissionDenied
            ? CoreAudioError(
                operation: "AudioHardwareCreateProcessTap(processing mute)", status: kAudioDevicePermissionsError)
            : TestAudioError.startFailed
        let lookup = FakeDefaultOutputLookup(.success(headphones))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            store: store, engine: engine, lookup: lookup, observers: observers,
            outputSleep: { await settlement.sleep(for: $0) })
        model.start()
        defer {
            model.stop()
            acquisition.unblock()
            settlement.release()
        }

        let observer = try #require(observers.observers.first)
        observer.emit(.success(headphones), reason: .initial)
        try #require(await waitUntil { acquisition.waitUntilEntered(timeout: .now()) })
        lookup.result = .success(speakers)
        if destination.queued {
            settlement.hold()
            observer.emit(.success(speakers), reason: .defaultOutputDevice)
            try #require(await waitUntil { settlement.waitCount == 1 })
        }
        acquisition.unblock()
        let errorText = failure == .permissionDenied ? "then retry" : "Audio engine failed"
        try #require(await waitUntil { model.statusMessage.contains(errorText) })
        let message = model.statusMessage
        if destination.queued {
            settlement.release()
        } else {
            observer.emit(.success(speakers), reason: .defaultOutputDevice)
        }
        try #require(await waitUntil { model.settingsSnapshot().currentOutputUID == speakers.uid })
        let expected = destination.mapped ? assigned : fallback
        #expect(model.activeProfile == expected && model.draftProfile == expected)
        #expect(model.statusMessage == message && model.retryPlayback == .handedBack)
        #expect(engine.startCalls.isEmpty && !engine.holdsProcessingMute)
        try #require(model.settingsSnapshot().equalizer == failure)

        engine.suspensionError = nil
        _ = try await model.performSettingsCommand(.retryAudioEngine)
        observer.emit(.success(speakers), reason: .initial)
        try #require(await waitUntil { model.isRunning })
        #expect(engine.startCalls.map(\.output) == [speakers])
        #expect(engine.startCalls.map(\.profile) == [expected])
    }

    enum MismatchMuteEvent: CaseIterable {
        case none, stop, bypass, licenseExpires, observedRouteChange, unobservedRouteChange, unavailableOutput
        case bufferNotificationBeforeEngineFailure, formatNotificationBeforePermissionDenial, newSampleRate
        case editedProfile, unobservedFormatChange, incompatibleReplacement
    }

    @Test(.serialized, arguments: [SettingsLibraryImportMode.merge, .replace], MismatchMuteEvent.allCases)
    func restoredPlaybackAfterMuteAcquisitionUsesTheLatestRouteAndSelection(
        mode: SettingsLibraryImportMode, event: MismatchMuteEvent
    ) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let desk = makeOutput()
        let headset = makeOutput(uid: "headset", name: "Headset", id: 302)
        let impulse = makeImpulseResponseProfile(name: "Studio 96 kHz", sampleRate: 96_000)
        let plain = makeProfile(name: "Studio speakers")
        let headphones = makeProfile(name: "Headphones")
        let local = ProfileStore(
            profiles: [impulse, plain, headphones],
            outputMappings: [.init(outputDeviceUID: headset.uid, profileID: headphones.id)],
            fallbackProfileID: impulse.id)
        let engine = FakeAudioEngine()
        let blocker = FakeStartBlocker()
        engine.suspensionBlocker = blocker
        let lookup = FakeDefaultOutputLookup(.success(desk))
        let observers = FakeDefaultOutputObserverFactory()
        let license = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .monthlyActive))
        let model = makeModel(
            store: local, storeURL: url, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero,
            licensing: .provider(license))
        try #require(await waitUntil { model.licenseSnapshot != nil })
        model.start()
        defer {
            blocker.unblock()
            model.stop()
        }
        observers.observers[0].emit(.success(desk))
        try #require(await waitUntil { model.needsMenuRecovery })
        try #require(await waitUntil { blocker.waitUntilEntered(timeout: .now()) })
        var backup = try model.makeLibraryBackup()
        backup.profileStore.outputMappings.append(.init(outputDeviceUID: desk.uid, profileID: plain.id))
        _ = try await model.stageLibraryImport(backup, filename: "Studio.json")
        _ = try await model.performSettingsCommand(.applyLibraryImport(mode))
        #expect(ProfilePersistence.load(from: url).store.profile(forOutputUID: desk.uid) == plain)
        #expect(model.activeProfile == plain && engine.startCalls.isEmpty)

        switch event {
        case .none:
            model.retryAudioEngine()
            blocker.unblock()
            try #require(await waitUntil { model.isRunning })
            #expect(engine.startCalls.map(\.profile) == [plain])
        case .stop, .bypass, .licenseExpires:
            switch event {
            case .stop: model.stop()
            case .bypass: model.setBypass(true)
            default:
                license.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
                try #require(await waitUntil { model.licenseSnapshot?.content.permitsProcessing == false })
            }
            blocker.unblock()
            try #require(await waitUntil { engine.handbackCount > 0 })
            #expect(engine.startCalls.isEmpty && !engine.holdsProcessingMute)
        case .unavailableOutput:
            lookup.result = .failure(TestAudioError.defaultOutputUnavailable)
            blocker.unblock()
            try #require(await waitUntil { model.statusMessage.contains("Default output unavailable") })
            #expect(model.needsMenuRecovery && model.retryPlayback == .muted)
            #expect(model.activeProfile == plain && model.settingsSnapshot().currentOutputUID.isEmpty)
            #expect(engine.startCalls.isEmpty && engine.stopCallCount == 1)
            lookup.result = .success(desk)
            model.retryAudioEngine()
            observers.observers[0].emit(.success(desk))
            try #require(await waitUntil { model.isRunning })
            #expect(engine.startCalls.map(\.profile) == [plain])
        case .bufferNotificationBeforeEngineFailure, .formatNotificationBeforePermissionDenial, .newSampleRate:
            var changed = desk
            let reason: DefaultOutputDeviceChangeReason
            switch event {
            case .bufferNotificationBeforeEngineFailure:
                engine.suspensionError = TestAudioError.startFailed
                changed.bufferFrameSize += 128
                reason = .bufferFrameSize
            case .formatNotificationBeforePermissionDenial:
                engine.suspensionError = CoreAudioError(
                    operation: "AudioHardwareCreateProcessTap(processing mute)", status: kAudioDevicePermissionsError)
                changed.outputChannelCount += 2
                reason = .streamConfiguration
            default:
                changed.nominalSampleRate = 96_000
                reason = .nominalSampleRate
            }
            lookup.result = .success(changed)
            observers.observers[0].emit(.success(changed), reason: reason)
            try #require(
                await waitUntil {
                    model.currentOutputBufferFrameSize == changed.bufferFrameSize
                        && model.currentOutputChannelCount == changed.outputChannelCount
                        && model.currentOutputSampleRate == changed.nominalSampleRate
                })
            #expect(engine.startCalls.isEmpty && model.activeProfile == plain)
            blocker.unblock()
            if event == .newSampleRate {
                try #require(await waitUntil { model.isRunning })
                #expect(engine.startCalls.map(\.output) == [changed] && engine.startCalls.map(\.profile) == [plain])
            } else {
                let denied = event == .formatNotificationBeforePermissionDenial
                try #require(
                    await waitUntil { model.statusMessage.contains(denied ? "then retry" : "Audio engine failed") })
                #expect(engine.startCalls.isEmpty)
                #expect(model.settingsSnapshot().equalizer == (denied ? .permissionDenied : .needsRecovery))
            }
        case .observedRouteChange, .unobservedRouteChange:
            lookup.result = .success(headset)
            if event == .observedRouteChange {
                observers.observers[0].emit(.success(headset))
                try #require(await waitUntil { model.currentOutputUID == headset.uid })
                blocker.unblock()
            } else {
                let before = lookup.defaultOutputCalls
                blocker.unblock()
                try #require(await waitUntil { lookup.defaultOutputCalls > before && engine.holdsProcessingMute })
                observers.observers[0].emit(.success(headset))
            }
            try #require(await waitUntil { model.isRunning })
            #expect(engine.startCalls.map(\.output.uid) == [headset.uid])
            #expect(engine.startCalls.map(\.profile) == [headphones])
        case .editedProfile, .unobservedFormatChange, .incompatibleReplacement:
            let gate = OutputSettlementGate()
            gate.hold()
            defer { gate.release() }
            lookup.blockNextLookup(gate)
            blocker.unblock()
            try #require(await waitUntil { gate.waitCount == 1 })
            if event != .incompatibleReplacement {
                var edited = headphones
                edited.preampDB = -4
                try model.apply(profile: edited)
                var current = desk
                if event == .unobservedFormatChange {
                    current.nominalSampleRate = 96_000
                    lookup.result = .success(current)
                }
                gate.release()
                try #require(await waitUntil { model.isRunning })
                #expect(engine.startCalls.map(\.profile) == [edited])
                #expect(engine.startCalls.map(\.output) == [current])
            } else {
                let replacement = makeImpulseResponseProfile(name: "Room 192 kHz", sampleRate: 192_000)
                let newer = ProfileLibraryBackup(
                    createdAt: Date(), appVersion: nil, profileStore: .init(profiles: [replacement]))
                _ = try await model.stageLibraryImport(newer, filename: "Later.json")
                _ = try await model.applyLibraryImport(mode: .replace)
                gate.release()
                try #require(await waitUntil { model.statusMessage.contains(replacement.name) })
                #expect(engine.startCalls.isEmpty && engine.holdsProcessingMute && engine.stopCallCount == 1)
            }
        }
    }

    @Test(arguments: [SettingsLibraryImportMode.merge, .replace])
    func libraryRestoreResumesPlaybackWhenItResolvesTheImpulseRateMismatch(mode: SettingsLibraryImportMode) async throws
    {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput()
        let impulse = makeImpulseResponseProfile(name: "Studio 96 kHz", sampleRate: 96_000)
        let plain = makeProfile(name: "Studio speakers")
        let local = ProfileStore(profiles: [impulse, plain], fallbackProfileID: impulse.id)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(store: local, storeURL: url, engine: engine, observers: observers, outputDelay: .zero)
        model.start()
        defer { model.stop() }
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.needsMenuRecovery && engine.holdsProcessingMute })
        #expect(engine.startCalls.isEmpty)
        var backup = try model.makeLibraryBackup()
        backup.profileStore.outputMappings = [.init(outputDeviceUID: output.uid, profileID: plain.id)]
        _ = try await model.stageLibraryImport(backup, filename: "Studio.json")
        _ = try await model.performSettingsCommand(.applyLibraryImport(mode))
        #expect(await waitUntil { model.isRunning && engine.startCalls.last?.profile == plain })
        #expect(model.activeProfile == plain && !model.statusMessage.contains(impulse.name))
    }

    @Test(arguments: [SettingsLibraryImportMode.merge, .replace])
    func libraryRestoreRejectsAnOutputChangeAfterPreview(mode: SettingsLibraryImportMode) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let desk = makeOutput(uid: "desk", name: "Desk DAC")
        let headset = makeOutput(uid: "headset", name: "Headset", id: 302)
        let current = makeProfile(name: "Room speakers")
        let impulse = makeImpulseResponseProfile(name: "Studio headphones", sampleRate: 96_000)
        let local = ProfileStore(profiles: [current, impulse], fallbackProfileID: current.id)
        try ProfilePersistence.save(local, to: url)
        let original = try Data(contentsOf: url)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(desk))
        let model = makeModel(
            store: local, storeURL: url, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero)
        await startOnOutput(desk, model: model, engine: engine, observers: observers)
        defer { model.stop() }
        var incoming = local
        incoming.outputMappings = [.init(outputDeviceUID: headset.uid, profileID: impulse.id)]
        let backup = ProfileLibraryBackup(createdAt: Date(), appVersion: nil, profileStore: incoming)
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(preview.outputUID == desk.uid)
        #expect(preview.mergeAssignments?.incompatibleImpulseRate == nil)
        #expect(preview.replaceAssignments?.incompatibleImpulseRate == nil)

        let gate = OutputSettlementGate()
        gate.hold()
        lookup.blockNextLookup(gate)
        let apply = Task { try await model.performSettingsCommand(.applyLibraryImport(mode)) }
        defer { gate.release() }
        try #require(await waitUntil { gate.waitCount == 1 })
        lookup.result = .success(headset)
        gate.release()
        await #expect(throws: SettingsCommandFailure.self) { _ = try await apply.value }
        #expect(model.profileStore == local)
        #expect(try Data(contentsOf: url) == original)
        observers.observers[0].emit(.success(headset))
        try #require(await waitUntil { model.currentOutputUID == headset.uid && model.isRunning })
        #expect(model.activeProfile == current)
        let updated = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(updated.mergeAssignments?.incompatibleImpulseRate == 96_000)
        #expect(updated.replaceAssignments?.incompatibleImpulseRate == 96_000)
    }

    @Test(arguments: [false, true])
    func libraryRestoreWithoutAnOutputRequiresThePreviewToRemainCurrent(outputAppears: Bool) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let lookup = FakeDefaultOutputLookup(.failure(TestAudioError.defaultOutputUnavailable))
        let observers = FakeDefaultOutputObserverFactory()
        let engine = FakeAudioEngine()
        let model = makeModel(storeURL: url, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero)
        model.start()
        observers.observers[0].emit(.failure(TestAudioError.defaultOutputUnavailable))
        try #require(await waitUntil { lookup.defaultOutputCalls > 0 && model.onboardingAudioCaptureState.isFailure })
        defer { model.stop() }
        var backup = try model.makeLibraryBackup()
        let added = makeProfile(name: "Room")
        backup.profileStore.profiles.append(added)
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(preview.outputUID == nil)
        if outputAppears {
            lookup.result = .success(makeOutput())
            await #expect(throws: SettingsCommandFailure.self) { _ = try await model.applyLibraryImport(mode: .merge) }
            #expect(!model.profileStore.profiles.contains(added))
            #expect(!FileManager.default.fileExists(atPath: url.path))
        } else {
            _ = try await model.applyLibraryImport(mode: .merge)
            #expect(ProfilePersistence.load(from: url).store.profiles.contains(added))
        }
        #expect(engine.startCalls.isEmpty)
    }

    @Test(arguments: [SettingsLibraryImportMode.merge, .replace])
    func restoringDuringRecoveryUsesTheObservedOutputBeforeDSPResumes(mode: SettingsLibraryImportMode) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let desk = makeOutput(uid: "desk", name: "Desk")
        let headset = makeOutput(uid: "headset", name: "Headset", id: 302)
        let engine = FakeAudioEngine()
        engine.startError = TestAudioError.startFailed
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(desk))
        let model = makeModel(storeURL: url, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero)
        model.start()
        defer { model.stop() }
        observers.observers[0].emit(.success(desk))
        try #require(await waitUntil { model.settingsSnapshot().offersPlaybackHandback })
        model.handleWillSleep()
        lookup.result = .success(headset)
        model.handleDidWake()
        try #require(await waitUntil { observers.observers.count == 2 })
        observers.observers[1].emit(.success(headset))
        try #require(await waitUntil { model.settingsSnapshot().currentOutputUID == headset.uid })
        let added = makeProfile(name: "Restored")
        var backup = try model.makeLibraryBackup()
        backup.profileStore.profiles.append(added)
        backup.profileStore.outputMappings = [.init(outputDeviceUID: headset.uid, profileID: added.id)]
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(preview.outputUID == headset.uid)
        #expect(preview.processingSampleRate == model.settingsSnapshot().runtime.libraryImportProcessingRate)
        #expect(preview.mergeAssignments?.assignedProfileName == added.name)
        #expect(preview.replaceAssignments?.assignedProfileName == added.name)
        _ = try await model.performSettingsCommand(.applyLibraryImport(mode))
        #expect(ProfilePersistence.load(from: url).store.profile(forOutputUID: headset.uid) == added)
        #expect(model.activeProfile == added)
        #expect(model.settingsSnapshot().offersPlaybackHandback && engine.startCalls.count == 1)
    }

    @Test(arguments: [SettingsLibraryImportMode.merge, .replace], [false, true])
    func restoringDuringRecoveryChecksTheConfirmedFormatAndLeavesRetryToTheUser(
        mode: SettingsLibraryImportMode, permissionDenied: Bool
    ) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput()
        let engine = FakeAudioEngine()
        engine.startError =
            permissionDenied
            ? CoreAudioError(operation: "AudioHardwareCreateProcessTap", status: kAudioDevicePermissionsError)
            : TestAudioError.startFailed
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let model = makeModel(storeURL: url, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero)
        model.start()
        defer { model.stop() }
        observers.observers[0].emit(.success(output))
        try #require(
            await waitUntil {
                model.settingsSnapshot().equalizer == (permissionDenied ? .permissionDenied : .needsRecovery)
            })
        let profile = makeImpulseResponseProfile(name: "Restored", sampleRate: 96_000)
        var backup = try model.makeLibraryBackup()
        backup.profileStore.profiles.append(profile)
        backup.profileStore.outputMappings = [.init(outputDeviceUID: output.uid, profileID: profile.id)]
        var preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(preview.processingSampleRate == output.nominalSampleRate)
        #expect(preview.mergeAssignments?.incompatibleImpulseRate == 96_000)
        #expect(preview.replaceAssignments?.incompatibleImpulseRate == 96_000)
        var changed = output
        changed.outputChannelCount = 1
        lookup.result = .success(changed)
        await #expect(throws: SettingsCommandFailure.self) { _ = try await model.applyLibraryImport(mode: mode) }
        #expect(!model.profileStore.profiles.contains(profile))
        lookup.result = .success(output)
        preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(preview.outputChannelCount == output.outputChannelCount)
        _ = try await model.applyLibraryImport(mode: mode)
        #expect(model.activeProfile == profile)
        #expect(!model.isRunning && engine.startCalls.count == 1 && model.needsMenuRecovery)
        let failure = model.statusMessage
        var compatible = try model.makeLibraryBackup()
        compatible.profileStore.outputMappings = []
        _ = try await model.stageLibraryImport(compatible, filename: "Compatible.json")
        _ = try await model.applyLibraryImport(mode: .replace)
        #expect(model.activeProfile == compatible.profileStore.profile(forOutputUID: nil))
        #expect(!model.isRunning && engine.startCalls.count == 1 && model.statusMessage == failure)
    }

    @Test(arguments: [SettingsLibraryImportMode.merge, .replace], [false, true])
    func licensingHandbackPreservesLibraryRestore(mode: SettingsLibraryImportMode, expiresWhilePlaying: Bool)
        async throws
    {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let desk = makeOutput(uid: "desk", name: "Desk DAC")
        let headset = makeOutput(uid: "headset", name: "Headset", id: 302)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(desk))
        let source = FakeLicenseSnapshotSource(
            initial: makeLicenseSnapshot(state: expiresWhilePlaying ? .monthlyActive : .unlicensed))
        let model = makeModel(
            storeURL: url, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero,
            licensing: .provider(source))
        try #require(await waitUntil { model.licenseSnapshot != nil })
        if expiresWhilePlaying {
            await startOnOutput(desk, model: model, engine: engine, observers: observers)
            source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
            try #require(await waitUntil { !model.isRunning && engine.stopCallCount > 0 })
        } else {
            model.start()
        }
        defer { model.stop() }
        lookup.result = .success(headset)
        var backup = try model.makeLibraryBackup()
        let restored = makeProfile(name: "Restored")
        backup.profileStore.profiles.append(restored)
        let lookups = lookup.defaultOutputCalls
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(preview.outputUID == nil && preview.processingSampleRate == nil)
        _ = try await model.performSettingsCommand(.applyLibraryImport(mode))
        #expect(ProfilePersistence.load(from: url).store.profiles.contains(restored))
        #expect(!model.isRunning && engine.startCalls.count == (expiresWhilePlaying ? 1 : 0))
        #expect(lookup.defaultOutputCalls == lookups)
    }

    @Test(arguments: [false, true])
    func replacingWithoutAnOutputSelectsTheFallbackAndKeepsTheLastOutputsMapping(explicitStop: Bool) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let room = makeProfile(name: "Room speakers")
        let headphones = makeProfile(name: "Headphones")
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let local = ProfileStore(profiles: [room, headphones], fallbackProfileID: room.id)
        let model = makeModel(
            store: local, storeURL: url, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        defer { model.stop() }
        if explicitStop {
            model.stop()
        } else {
            lookup.result = .failure(TestAudioError.defaultOutputUnavailable)
            observers.observers[0].emit(.failure(TestAudioError.defaultOutputUnavailable))
            try #require(
                await waitUntil {
                    model.onboardingAudioCaptureState.isFailure && !model.isRunning
                        && model.settingsSnapshot().currentProcessingSampleRate == 0
                })
        }
        var backup = try model.makeLibraryBackup()
        backup.profileStore.outputMappings = [.init(outputDeviceUID: output.uid, profileID: headphones.id)]
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")
        #expect(preview.outputUID == nil)
        #expect(preview.replaceAssignments?.fallbackName == room.name)
        _ = try await model.applyLibraryImport(mode: .replace)
        #expect(model.activeProfile == room && model.draftProfile == room && model.selectedProfileID == room.id)
        #expect(ProfilePersistence.load(from: url).store.profile(forOutputUID: output.uid) == headphones)
        #expect(!model.isRunning && engine.startCalls.count == 1)
    }

    @Test
    func addingUnrelatedProfilesKeepsTheCurrentBankAndOmitsTheMuteWarning() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let current = makeProfile(name: "Room speakers")
        let fallback = makeImpulseResponseProfile(name: "Studio headphones", sampleRate: 96_000)
        let local = ProfileStore(profiles: [current, fallback], fallbackProfileID: current.id)
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(store: local, storeURL: url, engine: engine, observers: observers, outputDelay: .zero)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        defer { model.stop() }
        try model.setFallbackProfile(fallback.id)
        var incoming = try model.makeLibraryBackup()
        let identical = try await model.stageLibraryImport(incoming, filename: "Studio.json")
        #expect(identical.replaceAssignments?.fallbackName == fallback.name)
        #expect(identical.replaceAssignments?.incompatibleImpulseRate == nil)
        #expect(try await model.applyLibraryImport(mode: .replace) == "The library is already up to date.")
        #expect(model.isRunning && model.activeProfile == current)
        incoming.profileStore.profiles.append(makeProfile(name: "Unrelated"))
        let preview = try await model.stageLibraryImport(incoming, filename: "Studio.json")
        #expect(preview.mergeAssignments?.fallbackName == fallback.name)
        #expect(preview.mergeAssignments?.incompatibleImpulseRate == nil)
        #expect(preview.replaceAssignments?.incompatibleImpulseRate == 96_000)
        _ = try await model.performSettingsCommand(.applyLibraryImport(.merge))
        #expect(model.isRunning && model.activeProfile == current)
        #expect(engine.updateDSPCalls.isEmpty && engine.stopCallCount == 0)
    }

    @Test
    func replacingAnIdenticalLibraryWarnsWhenItWouldSupersedeAPendingBank() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let original = makeProfile(name: "Room speakers")
        let fallback = makeImpulseResponseProfile(name: "Studio headphones", sampleRate: 96_000)
        let local = ProfileStore(profiles: [original, fallback], fallbackProfileID: original.id)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(store: local, storeURL: url, engine: engine, observers: observers, outputDelay: .zero)
        await startOnOutput(makeOutput(), model: model, engine: engine, observers: observers)
        defer { model.stop() }
        var edited = original
        edited.preampDB = -4
        engine.rejectProfileUpdates()
        engine.block(.update(profileID: edited.id))
        defer { engine.unblock(.update(profileID: edited.id)) }
        try model.apply(profile: edited)
        try #require(await waitUntil { engine.updateCalls.count == 1 })
        try model.setFallbackProfile(fallback.id)
        let identical = try model.makeLibraryBackup()
        let preview = try await model.stageLibraryImport(identical, filename: "Studio.json")
        #expect(preview.replaceAssignments?.incompatibleImpulseRate == 96_000)
        #expect(preview.mergeAssignments?.incompatibleImpulseRate == nil)
        _ = try await model.applyLibraryImport(mode: .replace)
        #expect(model.activeProfile == fallback && model.onboardingAudioCaptureState.isFailure)
    }

    @Test(arguments: [false, true])
    func libraryPreviewShowsAssignmentsAndAnIncompatibleRestoredFallback(bypassed: Bool) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput(uid: "desk", name: "Desk DAC")
        let current = makeProfile(name: "Room speakers")
        let fallback = makeProfile(name: "Night listening")
        let incoming = makeImpulseResponseProfile(name: "Studio headphones", sampleRate: 96_000)
        let profiles = [current, fallback, incoming]
        let local = ProfileStore(
            profiles: profiles, outputMappings: [.init(outputDeviceUID: output.uid, profileID: current.id)],
            fallbackProfileID: fallback.id)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            store: local, initiallyBypassed: bypassed, storeURL: url, engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)), observers: observers, outputDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.currentOutputUID == output.uid && (bypassed || model.isRunning) })
        defer { model.stop() }

        let saved = ProfileStore(profiles: profiles, fallbackProfileID: incoming.id)
        let backup = ProfileLibraryBackup(createdAt: Date(), appVersion: nil, profileStore: saved)
        let preview = try await model.stageLibraryImport(backup, filename: "Studio.json")

        #expect(preview.outputUID == output.uid && preview.processingSampleRate == (bypassed ? nil : 48_000))
        var route = model.settingsSnapshot().runtime
        route.currentOutputName = "Renamed"
        route.currentOutputBufferFrameSize += 128
        #expect(preview.matchesOutput(route))
        route.currentOutputChannelCount += 1
        #expect(preview.matchesOutput(route) == bypassed)
        route.currentOutputChannelCount -= 1
        route.currentProcessingSampleRate *= 2
        #expect(preview.matchesOutput(route) == bypassed)
        route.currentOutputUID = ""
        #expect(!preview.matchesOutput(route))
        #expect(
            preview.mergeAssignments
                == .init(fallbackName: fallback.name, assignedProfileName: current.name, incompatibleImpulseRate: nil))
        #expect(
            preview.replaceAssignments
                == .init(
                    fallbackName: incoming.name, assignedProfileName: nil,
                    incompatibleImpulseRate: bypassed ? nil : 96_000))
        _ = try await model.performSettingsCommand(.applyLibraryImport(.replace))
        #expect(ProfilePersistence.load(from: url).store.profile(forOutputUID: output.uid) == incoming)
        if bypassed {
            #expect(engine.startCalls.isEmpty)
        } else {
            try #require(await waitUntil { model.lifecycleState == .stopped && engine.stopCallCount > 0 })
            #expect(engine.holdsProcessingMute)
        }
    }

    @Test
    func addingAnotherInstallationsFactoryLibraryKeepsLocalChoicesAndFitsTheLimit() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let local = makeProfile(name: "Keep my speakers")
        var current = ProfileStore()
        current.profiles.append(local)
        current.fallbackProfileID = local.id
        current.outputMappings = [.init(outputDeviceUID: "speakers", profileID: local.id)]
        current.fixedBuffers = []
        let model = makeModel(store: current, storeURL: url)

        // Recreate the identifiers carried on disk by a separate installation.
        // Using the shared static presets for both libraries would hide per-process UUIDs.
        var incoming = ProfileStore()
        let tags = ["1F", "0A", "00"]
        for (index, tag) in tags.enumerated() {
            let prefix = "E584587F-AC62-8724-A29C-BB5A2E31" + tag
            var profile = incoming.profiles[index]
            profile.id = try #require(UUID(uuidString: prefix + "00"))
            for band in profile.filters.indices {
                let suffix = String(format: "%02X", band + 1)
                profile.filters[band].id = try #require(UUID(uuidString: prefix + suffix))
            }
            profile.leftFilters = profile.filters
            profile.rightFilters = profile.filters
            incoming.profiles[index] = profile
        }
        incoming.profiles += (1...58).map { makeProfile(name: "Saved correction \($0)") }
        incoming.fallbackProfileID = incoming.profiles[2].id
        incoming.outputMappings = ["speakers", "headphones"].map {
            .init(outputDeviceUID: $0, profileID: incoming.profiles[1].id)
        }
        incoming.fixedBuffers = []
        let backup = ProfileLibraryBackup(createdAt: Date(), appVersion: nil, profileStore: incoming)
        let file = url.deletingLastPathComponent().appending(path: "Studio.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await LibraryBackupIO.saveBackup(backup, to: file)
        let imported = try await LibraryBackupIO.read(from: file)
        let preview = try await model.stageLibraryImport(imported, filename: file.lastPathComponent)

        let summary = try #require(preview.merge)
        #expect(summary.unchangedProfiles == 3 && summary.addedProfiles == 58 && summary.copiedProfiles == 0)
        _ = try await model.performSettingsCommand(.applyLibraryImport(.merge))
        let added = ProfilePersistence.load(from: url).store
        #expect(added.profiles.count == 62 && added.fallbackProfileID == local.id)
        #expect(added.profile(forOutputUID: "speakers") == local)
        #expect(added.profile(forOutputUID: "headphones") == current.profiles[1])

        // A legacy archive carries its original opaque IDs, including the fallback and assignments.
        var legacy = imported
        let legacyID = UUID()
        legacy.profileStore.profiles[1].id = legacyID
        legacy.profileStore.fallbackProfileID = legacyID
        legacy.profileStore.outputMappings = [.init(outputDeviceUID: "headphones", profileID: legacyID)]
        let legacyPreview = try await model.stageLibraryImport(legacy, filename: file.lastPathComponent)
        #expect(legacyPreview.merge?.addedProfiles == 1)
        _ = try await model.performSettingsCommand(.applyLibraryImport(.replace))
        #expect(ProfilePersistence.load(from: url).store == legacy.profileStore)
        let directory = LibraryBackupFile.automaticBackupsDirectory(besideStoreAt: url)
        let outgoing = try #require(
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        #expect(try ProfileLibraryBackupCodec.read(from: outgoing).profileStore == added)
    }

    @Test
    func replaceBacksUpTheOutgoingLibraryAndPreservesStop() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(storeURL: url, engine: engine, observers: observers, outputDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(makeOutput()))
        try #require(await waitUntil { model.isRunning })
        model.stop()
        try #require(await waitUntil { model.processingWasStopped && !model.isRunning })
        let previous = try model.makeLibraryBackup()
        var incoming = previous
        incoming.profileStore = ProfileStore(profiles: [makeProfile(name: "Restored")])
        let route = AggregateAudioRouteFingerprint(
            outputDeviceUID: "usb", nativeOutputStreamIndex: 0, nominalSampleRate: 48000)
        incoming.profileStore.fixedBuffers = [OutputBufferPreference(route: route, mode: .frames64)]
        _ = try await model.stageLibraryImport(incoming, filename: "Library.json")
        _ = try await model.applyLibraryImport(mode: .replace)
        #expect(model.processingWasStopped)
        #expect(engine.startCalls.count == 1)
        #expect(ProfilePersistence.load(from: url).store == incoming.profileStore)
        #expect(try model.makeLibraryBackup().profileStore == incoming.profileStore)
        let directory = LibraryBackupFile.automaticBackupsDirectory(besideStoreAt: url)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let backup = try #require(files.first)
        #expect(try ProfileLibraryBackupCodec.read(from: backup).profileStore == previous.profileStore)
    }

    @Test
    func rejectedAudioUpdateDoesNotUndoLibraryReplacement() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(storeURL: url, engine: engine, observers: observers, outputDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(makeOutput()))
        try #require(await waitUntil { model.isRunning })
        let playing = model.activeProfile
        engine.rejectProfileUpdates()
        var backup = try model.makeLibraryBackup()
        backup.profileStore = ProfileStore(profiles: [makeProfile(name: "Restored")])
        _ = try await model.stageLibraryImport(backup, filename: "Library.json")
        _ = try await model.applyLibraryImport(mode: .replace)
        try #require(await waitUntil { model.statusMessage.contains("not applied") })
        #expect(model.activeProfile == playing)
        #expect(!model.settingsSnapshot().activeProfileMatchesLibrary)
        #expect(ProfilePersistence.load(from: url).store.profiles == backup.profileStore.profiles)
        model.stop()
    }

    @Test
    func olderEngineFailureCannotRevertRestoredProfile() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let engine = FakeAudioEngine()
        let model = makeModel(storeURL: url, engine: engine)
        model.retryAudioEngine()
        try #require(await waitUntil { model.isRunning })
        var edited = model.activeProfile
        edited.preampDB = -5
        engine.rejectProfileUpdates()
        engine.block(.update(profileID: edited.id))
        defer { engine.unblock(.update(profileID: edited.id)) }
        try model.apply(profile: edited)
        try #require(await waitUntil { engine.updateCalls.count == 1 })
        var backup = try model.makeLibraryBackup()
        backup.profileStore.profiles.append(makeProfile(name: "Imported"))
        _ = try await model.stageLibraryImport(backup, filename: "Library.json")
        _ = try await model.applyLibraryImport(mode: .replace)
        engine.unblock(.update(profileID: edited.id))
        try #require(await waitUntil { model.statusMessage.contains("not applied") })
        #expect(model.activeProfile.preampDB != edited.preampDB)
        #expect(model.profileStore.profiles == backup.profileStore.profiles)
        #expect(await model.flushStoreBeforeQuit())
        #expect(ProfilePersistence.load(from: url).store.profiles == backup.profileStore.profiles)
        model.stop()
    }

    @Test(arguments: [SettingsAggregateBufferMode.frames16, .frames64])
    func addingFixedChoiceRebuildsOnlyForADifferentFrameSize(mode: SettingsAggregateBufferMode) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput()
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(storeURL: url, engine: engine, observers: observers, outputDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.isRunning && model.currentOutputBufferFrameSize == 16 })
        let route = try #require(try engine.aggregateRouteFingerprint(for: output))
        var backup = try model.makeLibraryBackup()
        backup.profileStore.fixedBuffers = [OutputBufferPreference(route: route, mode: mode)]
        _ = try await model.stageLibraryImport(backup, filename: "Library.json")
        _ = try await model.applyLibraryImport(mode: .merge)
        if mode == .frames64 {
            try #require(await waitUntil { model.currentOutputBufferFrameSize == 64 })
        }
        #expect(engine.startCalls.count == (mode == .frames64 ? 2 : 1))
        #expect(model.settingsSnapshot().aggregateBuffer.mode == mode)
        model.stop()
    }

    @Test
    func importedBufferChoiceSupersedesAPendingProfileUpdate() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput()
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let model = makeModel(storeURL: url, engine: engine)
        model.retryAudioEngine()
        try #require(await waitUntil { model.isRunning })
        var edited = model.activeProfile
        edited.preampDB = -3
        engine.updateDSPResult = false
        engine.block(.update(profileID: edited.id))
        defer { engine.unblock(.update(profileID: edited.id)) }
        try model.apply(profile: edited)
        try #require(await waitUntil { engine.updateCalls.count == 1 })
        let route = try #require(try engine.aggregateRouteFingerprint(for: output))
        var backup = try model.makeLibraryBackup()
        backup.profileStore.fixedBuffers = [OutputBufferPreference(route: route, mode: .frames64)]
        _ = try await model.stageLibraryImport(backup, filename: "Library.json")
        _ = try await model.applyLibraryImport(mode: .merge)
        engine.unblock(.update(profileID: edited.id))
        try #require(await waitUntil { model.currentOutputBufferFrameSize == 64 })
        #expect(engine.startCalls.count == 2)
        model.stop()
    }

    @Test
    func restoringBeforeAudioSetupDoesNotStartCapture() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let engine = FakeAudioEngine()
        let model = makeModel(storeURL: url, engine: engine)
        var backup = try model.makeLibraryBackup()
        backup.profileStore = ProfileStore(profiles: [makeProfile(name: "Restored")])
        _ = try await model.stageLibraryImport(backup, filename: "Library.json")
        _ = try await model.applyLibraryImport(mode: .replace)
        #expect(model.onboardingAudioCaptureState == .idle)
        #expect(engine.startCalls.isEmpty)
    }

    @Test
    func failedLibraryReplacementKeepsOutgoingLibrary() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let model = makeModel(storeURL: url)
        let previous = try model.makeLibraryBackup()
        var incoming = previous
        incoming.profileStore = ProfileStore(profiles: [makeProfile(name: "Incoming")])
        _ = try await model.stageLibraryImport(incoming, filename: "Library.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        await #expect(throws: POSIXError.self) { try await model.applyLibraryImport(mode: .replace) }
        #expect(try model.makeLibraryBackup().profileStore == previous.profileStore)
        let directory = LibraryBackupFile.automaticBackupsDirectory(besideStoreAt: url)
        let copies = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(copies.isEmpty)
    }

    @Test
    func staleLibraryPreviewPreservesLaterEdits() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let model = makeModel(storeURL: url)
        let backup = try model.makeLibraryBackup()
        _ = try await model.stageLibraryImport(backup, filename: "Library.json")
        try model.duplicateProfile(id: model.activeProfile.id)
        await #expect(throws: SettingsCommandFailure.self) { try await model.applyLibraryImport(mode: .replace) }
        #expect(model.profileStore.profiles.count == 2)
        #expect(await model.flushStoreBeforeQuit())
        #expect(ProfilePersistence.load(from: url).store.profiles.count == 2)
    }

    @Test(arguments: [
        kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB,
    ])
    func outputDiagnosticsPublishBluetoothTransportMetadata(transport: UInt32) async {
        let output = makeOutput(uid: "transport-output", name: "Output", transportType: transport)
        let (model, _, _, observers) = makeRouteModel(output: output)
        model.start()
        observers.observers[0].emit(.success(output))
        await waitUntil { model.lifecycleState == .running }

        #expect(model.settingsSnapshot().metrics.diagnostics.route.isBluetoothTransport == output.isBluetoothTransport)
    }

    @Test
    func outputDiagnosticsDescribeTheRuntimeAndSurviveRebuilds() async throws {
        let output = makeOutput(
            uid: "diagnostic-output",
            name: "Diagnostic Output",
            bufferFrameSize: 16,
            transportType: kAudioDeviceTransportTypeUSB
        )
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        engine.latencyMetadata = AudioEngineLatencyMetadata(
            physicalDevice: AudioDeviceLatencyMetadata(
                objectID: output.id,
                bufferFrameSize: 16,
                inputStreamChannelCounts: [],
                outputStreamChannelCounts: [2],
                inputLatencyFrames: 0,
                inputSafetyOffsetFrames: 0,
                inputSafetyOffsetSettable: false,
                outputLatencyFrames: 10,
                outputSafetyOffsetFrames: 71,
                outputSafetyOffsetSettable: false
            ),
            aggregateDevice: AudioDeviceLatencyMetadata(
                objectID: 200,
                bufferFrameSize: 16,
                inputStreamChannelCounts: [2],
                outputStreamChannelCounts: [2],
                inputLatencyFrames: 0,
                inputSafetyOffsetFrames: 32,
                inputSafetyOffsetSettable: false,
                outputLatencyFrames: 0,
                outputSafetyOffsetFrames: 64,
                outputSafetyOffsetSettable: false
            )
        )
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero
        )

        await startOnOutput(output, model: model, engine: engine, observers: observers)

        var diagnostics = model.settingsSnapshot().metrics.diagnostics
        #expect(diagnostics.status.health == .stable)
        #expect(!diagnostics.status.isUsingSaferBuffer)
        #expect(diagnostics.route.transport == "USB")
        #expect(diagnostics.route.observedDeviceSampleRate == 48_000)
        #expect(diagnostics.route.activeDeviceSampleRate == 48_000)
        #expect(diagnostics.route.physicalOutputStreamChannelCounts == [2])
        #expect(diagnostics.route.aggregateInputSafetyOffsetFrames == 32)
        #expect(diagnostics.recovery.runtimeRebuilds == 0)
        #expect(diagnostics.observation.runtimeStartedAt != nil)

        try await model.setAggregateBufferMode(.frames32, for: #require(model.settingsSnapshot().aggregateBuffer.route))
        await waitUntil {
            engine.startCalls.count == 2 && model.currentOutputBufferFrameSize == 32
        }

        diagnostics = model.settingsSnapshot().metrics.diagnostics
        #expect(diagnostics.recovery.runtimeRebuilds == 1)
        #expect(diagnostics.status.isUsingSaferBuffer == false)

        model.resetDiagnostics()
        diagnostics = model.settingsSnapshot().metrics.diagnostics
        #expect(diagnostics.recovery.runtimeRebuilds == 0)
        #expect(diagnostics.observation.runtimeStartedAt != nil)
        #expect(diagnostics.observation.observationDurationSeconds >= 0)
    }

    @Test
    func renderWatchdogRetainsMuteAcrossOneAutomaticRebuild() async {
        let output = makeOutput(uid: "watchdog-rebuild", name: "Watchdog Rebuild")
        let engine = FakeAudioEngine()
        let model = makeModel(
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            renderWatchdogStallThreshold: .milliseconds(50),
            renderWatchdogRepeatedFailureWindow: .seconds(1),
            renderWatchdogPollInterval: .milliseconds(5)
        )

        model.retryAudioEngine()
        await waitUntil {
            engine.startCalls.count == 2 && model.lifecycleState == .running
        }

        #expect(
            engine.events.prefix(3) == [
                "start:\(output.uid)",
                "stop",
                "start:\(output.uid)",
            ])
        model.stop()
    }

    enum RetryFormat: CaseIterable { case unchanged, changeBeforeRetry, changeDuringRetry }

    @Test(arguments: [false, true], RetryFormat.allCases)
    func heldRetryPreservesTheAppliedProfileAndDraftOnTheSameOutput(impulse: Bool, format: RetryFormat) async throws {
        let output = makeOutput(uid: "held-studio", name: "Studio")
        let other = makeProfile(name: "Other")
        let applied = impulse ? makeImpulseResponseProfile(name: "Room", sampleRate: 48_000) : makeProfile(name: "Room")
        let store = ProfileStore(profiles: [other, applied], fallbackProfileID: other.id)
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            store: store, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero,
            renderWatchdogStallThreshold: .milliseconds(50), renderWatchdogPollInterval: .milliseconds(5))
        defer { model.stop() }
        let observer = await startOnOutput(output, model: model, engine: engine, observers: observers)
        _ = try await model.performSettingsCommand(.applyProfile(applied))
        try #require(await waitUntil { model.retryPlayback == .muted && engine.state == .stopped })
        model.selectProfile(other.id)
        var draft = other
        draft.preampDB = -7.5
        model.draftProfile = draft

        var changed = output
        if format != .unchanged { changed.nominalSampleRate = 96_000 }
        lookup.result = .success(changed)
        if format == .changeBeforeRetry {
            observer.emit(.success(changed), reason: .nominalSampleRate)
            try #require(await waitUntil { model.currentOutputSampleRate == 96_000 })
            #expect(model.activeProfile == applied)
            #expect(model.selectedProfileID == other.id)
            #expect(model.draftProfile == draft)
            #expect(model.retryPlayback == .muted)
        }
        let attempts = engine.startCalls.count

        _ = try await model.performSettingsCommand(.retryAudioEngine)
        observer.emit(.success(changed), reason: .initial)
        if impulse, format != .unchanged {
            try #require(
                await waitUntil {
                    model.statusMessage.contains(ImpulseResponseSource.sampleRateLabel(96_000))
                        && model.retryPlayback == .muted
                })
            #expect(engine.startCalls.count == attempts)
            #expect(!model.isRunning)
            lookup.result = .success(output)
            observer.emit(.success(output), reason: .nominalSampleRate)
        }
        try #require(await waitUntil { model.isRunning && engine.startCalls.count == attempts + 1 })
        #expect(engine.startCalls.last?.output == (impulse ? output : changed))
        #expect(engine.startCalls.last?.profile == applied)
        #expect(model.selectedProfileID == other.id)
        #expect(model.activeProfile == applied)
        #expect(model.draftProfile == draft)
    }

    @Test
    func repeatedRenderStallKeepsOutputMutedAndRetryAvailable() async throws {
        let output = makeOutput(uid: "watchdog-stop", name: "Watchdog Stop")
        let destination = makeOutput(uid: "after-stall", name: "Changed output")
        let previousAssignment = makeProfile(name: "Saved destination profile")
        let mapped = makeProfile(name: "Profile for waking output")
        var store = makeMappedStore(
            fallback: makeProfile(name: "Fallback"), assigning: previousAssignment, to: destination)
        store.profiles.append(mapped)
        let engine = FakeAudioEngine()
        engine.playingOnStartNumber = 2
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let model = makeModel(
            store: store,
            engine: engine,
            lookup: lookup, observers: observers, outputDelay: .zero,
            renderWatchdogStallThreshold: .milliseconds(50),
            renderWatchdogPollInterval: .milliseconds(5)
        )

        model.retryAudioEngine()
        try #require(
            await waitUntil {
                engine.startCalls.count == 2 && model.settingsSnapshot().aggregateBuffer.isAvailable
            })
        try model.startProgrammeComparison(profile: makeProfile(name: "Unsaved audition"))
        try #require(model.programmeComparison.isActive)
        engine.playingOnStartNumber = nil
        try #require(
            await waitUntil {
                engine.startCalls.count == 2 && engine.stopCallCount == 2 && model.lifecycleState == .stopped
            })

        #expect(!model.isRunning)
        #expect(!model.settingsSnapshot().programmeComparison.isActive)
        let pollsAtStop = engine.snapshotProgrammeComparisonCallCount
        try await Task.sleep(for: .milliseconds(150))
        #expect(engine.snapshotProgrammeComparisonCallCount == pollsAtStop)
        #expect(engine.updateDSPCalls.isEmpty)
        #expect(model.statusMessage.contains("stalled again"))
        #expect(engine.holdsProcessingMute)
        #expect(engine.handbackCount == 0)
        model.handleWillSleep()
        lookup.result = .success(destination)
        model.handleDidWake()
        try #require(await waitUntil { observers.observers.first?.startCalls == [true] })
        let observer = observers.observers[0]
        observer.emit(.success(destination), reason: .initial)
        await waitUntil { model.currentOutputUID == destination.uid }
        #expect(engine.holdsProcessingMute)
        #expect(model.lifecycleState == .stopped)
        #expect(model.statusMessage.contains("stalled again"))
        #expect(model.activeProfile == previousAssignment)
        #expect(model.settingsSnapshot().currentProcessingSampleRate == destination.nominalSampleRate)
        _ = try await model.performSettingsCommand(
            .setOutputAssignment(outputUID: destination.uid, profileID: mapped.id))
        #expect(model.profileStore.profile(forOutputUID: destination.uid) == mapped)
        #expect(model.profileStore.profile(forOutputUID: output.uid) != mapped)
        #expect(engine.startCalls.count == 2)
        #expect(engine.holdsProcessingMute)
        model.retryAudioEngine()
        observer.emit(.success(destination))
        await waitUntil { model.isRunning && engine.startCalls.last?.output == destination }
        #expect(engine.startCalls.last?.profile == mapped)
        model.stop()
    }

    @Test(arguments: [SettingsAggregateBufferMode.automatic, .frames16, .frames128])
    func enablingBypassedBluetoothLoadsTheSavedBufferPolicy(mode: SettingsAggregateBufferMode) async throws {
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let profile = makeProfile(name: "Bypassed Bluetooth")
        let output = makeOutput(
            uid: "bypassed-bluetooth", name: "AirPods", transportType: kAudioDeviceTransportTypeBluetooth)
        try AggregateBufferPolicyStore(
            url: storeURL.deletingPathExtension().appendingPathExtension("aggregate-buffer-policy.json")
        ).setMode(
            mode,
            for: AggregateAudioRouteFingerprint(
                outputDeviceUID: output.uid,
                nativeOutputStreamIndex: 0,
                nominalSampleRate: output.nominalSampleRate
            ))
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            store: ProfileStore(profiles: [profile], fallbackProfileID: profile.id),
            initiallyBypassed: true,
            storeURL: storeURL,
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero
        )
        model.start()
        observers.observers[0].emit(.success(output))
        await waitUntil { model.currentOutputUID == output.uid && model.lifecycleState == .stopped }
        #expect(engine.startCalls.isEmpty)

        model.setBypass(false)
        await waitUntil { model.settingsSnapshot().aggregateBuffer.isAvailable }
        let expected: UInt32 = mode == .automatic ? 64 : mode == .frames16 ? 16 : 128
        #expect(engine.startCalls.first?.aggregateBufferFrameSize == expected)
        #expect(model.settingsSnapshot().aggregateBuffer.mode == mode)
        #expect(model.settingsSnapshot().aggregateBuffer.defaultFrameSize == 64)
    }

    @Test(arguments: [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE])
    func bluetoothUsesAutomaticSixtyFourAndHonorsFixedBuffers(transport: UInt32) async throws {
        let output = makeOutput(uid: "bluetooth-policy", name: "AirPods", transportType: transport)
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let notifier = FakeAggregateBufferNotifier()
        let model = makeModel(
            engine: engine,
            lookup: lookup,
            observers: observers,
            outputDelay: .zero,
            aggregateBufferNotifier: notifier
        )

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        #expect(engine.startCalls.last?.aggregateBufferFrameSize == 64)
        #expect(model.settingsSnapshot().aggregateBuffer.defaultFrameSize == 64)
        #expect(model.settingsMetricsSnapshot().diagnostics.status.health == .stable)

        #expect(notifier.bluetoothNoticeCount == (OnboardingState.isComplete ? 1 : 0))

        let route = try #require(model.settingsSnapshot().aggregateBuffer.route)
        try await model.setAggregateBufferMode(.frames16, for: route)
        await waitUntil { model.settingsSnapshot().aggregateBuffer.isAvailable && engine.startCalls.count == 2 }
        #expect(engine.startCalls.last?.aggregateBufferFrameSize == 16)
        #expect(model.settingsSnapshot().aggregateBuffer.mode == .frames16)

        try await model.setAggregateBufferMode(.frames128, for: route)
        await waitUntil { model.settingsSnapshot().aggregateBuffer.isAvailable && engine.startCalls.count == 3 }
        #expect(engine.startCalls.last?.aggregateBufferFrameSize == 128)

        try await model.setAggregateBufferMode(.automatic, for: route)
        await waitUntil { model.settingsSnapshot().aggregateBuffer.isAvailable && engine.startCalls.count == 4 }
        #expect(engine.startCalls.last?.aggregateBufferFrameSize == 64)
        #expect(model.settingsSnapshot().aggregateBuffer.mode == .automatic)

        let usb = makeOutput(uid: "usb-policy", name: "USB DAC", transportType: kAudioDeviceTransportTypeUSB)
        let noticesBeforeUSB = notifier.bluetoothNoticeCount
        lookup.result = .success(usb)
        observers.observers[0].emit(.success(usb))
        await waitUntil { model.lifecycleState == .running && engine.startCalls.count == 5 }
        #expect(engine.startCalls.last?.aggregateBufferFrameSize == 16)
        #expect(model.settingsSnapshot().aggregateBuffer.defaultFrameSize == 16)
        #expect(notifier.bluetoothNoticeCount == noticesBeforeUSB)
    }

    @Test
    func automaticAggregateBufferClimbsToOneTwentyEightAfterQualifyingInterruptions() async throws {
        let output = makeOutput(uid: "adaptive-aggregate", name: "Adaptive Aggregate")
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let notifier = FakeAggregateBufferNotifier()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero,
            renderWatchdogPollInterval: .seconds(30),
            aggregateBufferNotifier: notifier
        )
        defer { model.stop() }

        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.isRunning })
        #expect(engine.startCalls.map(\.aggregateBufferFrameSize) == [16])

        for (index, frameSize) in [UInt32(32), 64, 128].enumerated() {
            // Each replacement monitor takes a fresh baseline after start completion.
            // With Settings closed and the watchdog parked, only that monitor polls.
            let readsAtStart = engine.snapshotMetricsCallCount
            try #require(await waitUntil { engine.snapshotMetricsCallCount > readsAtStart })
            if frameSize == 128 {
                engine.metrics.qualifyingPairedTimestampDiscontinuities += 2
            } else {
                let readsBeforeFirstInterruption = engine.snapshotMetricsCallCount
                engine.metrics.qualifyingPairedTimestampDiscontinuities += 1
                try #require(await waitUntil { engine.snapshotMetricsCallCount > readsBeforeFirstInterruption })
                #expect(engine.startCalls.count == index + 1)
                engine.metrics.qualifyingPairedTimestampDiscontinuities += 1
            }

            try #require(await waitUntil { notifier.calls.count == index + 1 })
            #expect(engine.startCalls.last?.aggregateBufferFrameSize == frameSize)
            #expect(model.settingsSnapshot().aggregateBuffer.automaticFrameSize == frameSize)
        }
    }

    @Test
    func fixedBufferRebuildsOnceThenUsesTemporarySaferRung() async throws {
        let output = makeOutput(uid: "fixed-recovery", name: "Fixed Recovery")
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let notifier = FakeAggregateBufferNotifier()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero,
            renderWatchdogPollInterval: .seconds(30),
            aggregateBufferNotifier: notifier
        )
        defer { model.stop() }

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        try await model.setAggregateBufferMode(.frames16, for: #require(model.settingsSnapshot().aggregateBuffer.route))
        try #require(
            await waitUntil { engine.startCalls.count == 2 && model.settingsSnapshot().aggregateBuffer.isAvailable })

        for expectedNotifications in 1...2 {
            let reads = engine.snapshotMetricsCallCount
            try #require(await waitUntil { engine.snapshotMetricsCallCount > reads })
            engine.metrics.renderDeadlineMisses += 3
            try #require(await waitUntil { notifier.calls.count == expectedNotifications })
        }

        #expect(notifier.calls.map(\.kind) == [.fixedRebuild, .fixedTemporaryIncrease])
        #expect(engine.startCalls.map(\.aggregateBufferFrameSize) == [16, 16, 16, 32])

        let temporarySnapshot = model.settingsSnapshot()
        #expect(temporarySnapshot.aggregateBuffer.mode == .frames16)
        #expect(temporarySnapshot.currentOutputBufferFrameSize == 32)
        #expect(temporarySnapshot.metrics.diagnostics.status.isUsingSaferBuffer)

        model.retryAudioEngine()
        try #require(
            await waitUntil {
                engine.startCalls.count == 5 && model.settingsSnapshot().aggregateBuffer.isAvailable
            })
        let restoredSnapshot = model.settingsSnapshot()
        #expect(engine.startCalls.last?.aggregateBufferFrameSize == 16)
        #expect(restoredSnapshot.aggregateBuffer.mode == .frames16)
        #expect(restoredSnapshot.currentOutputBufferFrameSize == 16)
        #expect(!restoredSnapshot.metrics.diagnostics.status.isUsingSaferBuffer)
    }

    @Test
    func retryAfterFixedBufferRecoveryStopRestoresConfiguredRung() async throws {
        let output = makeOutput(uid: "fixed-stop-retry", name: "Fixed Stop Retry")
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            observers: observers,
            outputDelay: .zero
        )

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        try await model.setAggregateBufferMode(.frames16, for: #require(model.settingsSnapshot().aggregateBuffer.route))
        await waitUntil {
            engine.startCalls.count == 2
                && engine.startCalls[1].aggregateBufferFrameSize == 16
        }

        for (misses, expectedStartCount, expectedFrameSize) in [
            (3, 3, UInt32(16)),
            (6, 4, UInt32(32)),
            (9, 5, UInt32(64)),
            (12, 6, UInt32(128)),
        ] {
            try? await Task.sleep(for: .milliseconds(50))
            engine.metrics.renderDeadlineMisses = UInt64(misses)
            await waitUntil {
                engine.startCalls.count == expectedStartCount
                    && engine.startCalls.last?.aggregateBufferFrameSize == expectedFrameSize
            }
        }

        try? await Task.sleep(for: .milliseconds(50))
        engine.metrics.renderDeadlineMisses = 15
        await waitUntil {
            model.lifecycleState == .stopped
        }

        model.retryAudioEngine()
        observers.observers[0].emit(.success(output))
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 7
        }

        #expect(engine.startCalls[6].aggregateBufferFrameSize == 16)
        #expect(model.settingsSnapshot().aggregateBuffer.mode == .frames16)
        #expect(model.settingsSnapshot().currentOutputBufferFrameSize == 16)
    }

    @Test
    func stopDuringPendingFixedRecoveryRestoresConfiguredRungAfterEngineWork() async throws {
        let output = makeOutput(uid: "fixed-pending-stop", name: "Fixed Pending Stop")
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let notifier = FakeAggregateBufferNotifier()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            observers: observers,
            outputDelay: .zero,
            aggregateBufferNotifier: notifier
        )

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        try await model.setAggregateBufferMode(.frames16, for: #require(model.settingsSnapshot().aggregateBuffer.route))
        await waitUntil {
            engine.startCalls.count == 2
                && engine.startCalls[1].aggregateBufferFrameSize == 16
                && model.settingsSnapshot().aggregateBuffer.isAvailable
        }

        try? await Task.sleep(for: .milliseconds(50))
        engine.metrics.renderDeadlineMisses = 3
        await waitUntil {
            engine.startCalls.count == 3
                && engine.startCalls[2].aggregateBufferFrameSize == 16
                && notifier.calls.last?.kind == .fixedRebuild
        }

        try? await Task.sleep(for: .milliseconds(300))
        engine.block(.setBufferSize(32))
        engine.metrics.renderDeadlineMisses = 6
        try? await Task.sleep(for: .milliseconds(350))
        #expect(
            engine.waitUntilBlocked(
                .setBufferSize(32),
                timeout: .now() + 1
            ))

        model.stop()
        engine.unblock(.setBufferSize(32))
        await waitUntil {
            model.lifecycleState == .stopped && engine.stopCallCount >= 1
        }

        model.retryAudioEngine()
        #expect(observers.observers.count == 2)
        observers.observers.last?.emit(.success(output))
        await waitUntil {
            model.lifecycleState == .running
                && engine.startCalls.last?.aggregateBufferFrameSize == 16
        }

        #expect(engine.startCalls.last?.aggregateBufferFrameSize == 16)
        #expect(model.settingsSnapshot().aggregateBuffer.mode == .frames16)
    }

    @Test
    func automaticAggregateBufferIgnoresInterruptionsBeforeRouteSettles() async {
        let output = makeOutput(uid: "settling-aggregate", name: "Settling Aggregate")
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            observers: observers,
            outputDelay: .zero,
            aggregateStabilityDelay: .seconds(1)
        )

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.metrics.qualifyingPairedTimestampDiscontinuities = 1
        try? await Task.sleep(for: .milliseconds(350))

        #expect(engine.startCalls.count == 1)
        #expect(model.settingsSnapshot().aggregateBuffer.automaticFrameSize == 16)
    }

    @Test
    func automaticAggregateBufferRetriesLowerRungAfterThreeCleanRuns() async throws {
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let output = makeOutput(uid: "clean-aggregate", name: "Clean Aggregate")
        let route = AggregateAudioRouteFingerprint(
            outputDeviceUID: output.uid,
            nativeOutputStreamIndex: 0,
            nominalSampleRate: output.nominalSampleRate
        )
        let policyStoreURL = storeURL.deletingPathExtension()
            .appendingPathExtension("aggregate-buffer-policy.json")
        let policyStore = AggregateBufferPolicyStore(url: policyStoreURL)
        #expect(
            try policyStore.recordAutomaticFailure(
                for: route,
                occurrences: 2
            ) == 32)
        #expect(try policyStore.recordCleanAutomaticSession(for: route) == nil)
        #expect(try policyStore.recordCleanAutomaticSession(for: route) == nil)
        #expect(AggregateBufferPolicyStore(url: policyStoreURL).selection(for: route).frameSize == 32)

        let engine = FakeAudioEngine()
        #expect(try engine.aggregateRouteFingerprint(for: output) == route)
        engine.reflectPreferredAggregateBufferFrameSize = true
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            storeURL: storeURL,
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero,
            aggregateCleanSessionDuration: .zero
        )

        model.start()
        observers.observers[0].emit(.success(output))
        let scheduledRetry = await waitUntil(maxAttempts: 500) {
            engine.startCalls.count == 2
        }
        let completedRetry = await waitUntil(maxAttempts: 500) {
            model.settingsSnapshot().currentOutputBufferFrameSize == 16
        }

        #expect(scheduledRetry)
        #expect(completedRetry)
        #expect(engine.startCalls.count == 2)
        #expect(engine.startCalls.first?.aggregateBufferFrameSize == 32)
        #expect(engine.startCalls.last?.aggregateBufferFrameSize == 16)
        #expect(model.settingsSnapshot().currentOutputBufferFrameSize == 16)
        #expect(model.settingsSnapshot().aggregateBuffer.automaticFrameSize == 16)
    }

    @Test(arguments: [UInt32(64), UInt32(512)])
    func automaticCleanSessionsAtTheFloorDoNotRestartForLargerAppliedFrameSize(
        appliedFrameSize: UInt32
    ) async throws {
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let output = makeOutput(
            uid: "stored-clean-rung-\(appliedFrameSize)",
            name: "Stored Clean Rung"
        )
        let engine = FakeAudioEngine()
        engine.forcedAppliedAggregateBufferFrameSize = appliedFrameSize
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            storeURL: storeURL,
            engine: engine,
            observers: observers,
            outputDelay: .zero,
            aggregateCleanSessionDuration: .zero,
            renderWatchdogPollInterval: .seconds(30)
        )

        model.start()
        observers.observers[0].emit(.success(output))
        await waitUntil {
            model.lifecycleState == .running
                && engine.startCalls.count == 1
                && model.settingsSnapshot().currentOutputBufferFrameSize == appliedFrameSize
        }

        for expectedStartCount in 2...3 {
            let snapshotCount = engine.snapshotMetricsCallCount
            await waitUntil {
                engine.snapshotMetricsCallCount >= snapshotCount + 2
            }
            try await model.setAggregateBufferMode(
                .automatic, for: #require(model.settingsSnapshot().aggregateBuffer.route))
            await waitUntil {
                engine.startCalls.count == expectedStartCount
            }
        }
        let snapshotCount = engine.snapshotMetricsCallCount
        await waitUntil {
            engine.snapshotMetricsCallCount >= snapshotCount + 2
        }
        await settleAsyncWork()

        #expect(
            engine.startCalls.map(\.aggregateBufferFrameSize)
                == [16, 16, 16]
        )
        let selection = AggregateBufferPolicyStore(
            url: storeURL.deletingPathExtension()
                .appendingPathExtension("aggregate-buffer-policy.json")
        ).selection(
            for: AggregateAudioRouteFingerprint(
                outputDeviceUID: output.uid,
                nativeOutputStreamIndex: 0,
                nominalSampleRate: output.nominalSampleRate
            ))
        #expect(selection.automaticFrameSize == 16)
        #expect(model.settingsSnapshot().currentOutputBufferFrameSize == appliedFrameSize)
    }

    @Test(arguments: [UInt32(16), 256])
    func automaticBufferRetryUsesTheLearnedRequestWhenTheOutputClampsFrames(applied: UInt32) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput(uid: "clamped", name: "USB DAC")
        let engine = FakeAudioEngine()
        engine.forcedAppliedAggregateBufferFrameSize = applied
        let route = try #require(try engine.aggregateRouteFingerprint(for: output))
        let policy = AggregateBufferPolicyStore(
            url: url.deletingPathExtension().appendingPathExtension("aggregate-buffer-policy.json"))
        try #require(try policy.recordAutomaticFailure(for: route, occurrences: 2) == 32)
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            storeURL: url, engine: engine, lookup: FakeDefaultOutputLookup(.success(output)), observers: observers,
            outputDelay: .zero)
        defer { model.stop() }
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        let before = model.settingsSnapshot()
        #expect(before.currentOutputBufferFrameSize == applied)
        #expect(before.aggregateBuffer.automaticFrameSize == 32)
        #expect(before.metrics.diagnostics.status.isUsingSaferBuffer == (applied > 16))

        _ = try await model.performSettingsCommand(.retryAutomaticAggregateBuffer(route: route))
        try #require(
            await waitUntil { model.settingsSnapshot().aggregateBuffer.isAvailable && engine.startCalls.count == 2 })
        let retried = model.settingsSnapshot()
        #expect(retried.aggregateBuffer.automaticFrameSize == 16)
        #expect(retried.currentOutputBufferFrameSize == applied)
        #expect(!retried.metrics.diagnostics.status.isUsingSaferBuffer)
        _ = try await model.performSettingsCommand(.retryAutomaticAggregateBuffer(route: route))
        #expect(engine.startCalls.map(\.aggregateBufferFrameSize) == [32, 16])

        _ = try await model.performSettingsCommand(.setAggregateBufferMode(.frames32, route: route))
        try #require(await waitUntil { model.settingsSnapshot().aggregateBuffer.isAvailable })
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.retryAutomaticAggregateBuffer(route: route))
        }
        #expect(model.settingsSnapshot().aggregateBuffer.mode == .frames32)
        #expect(!model.settingsSnapshot().metrics.diagnostics.status.isUsingSaferBuffer)
    }

    @Test(arguments: [
        DefaultOutputDeviceChangeReason.defaultOutputDevice, .nominalSampleRate, .streamConfiguration,
    ])
    func bufferChangesAndRetriesRequireTheDisplayedRoute(reason: DefaultOutputDeviceChangeReason) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let first = makeOutput(uid: "desk", name: "Desk DAC")
        var next = first
        if reason == .defaultOutputDevice { next = makeOutput(uid: "headphones", name: "Headphones", id: 101) }
        if reason == .nominalSampleRate { next.nominalSampleRate = 96_000 }
        let nextRoute = AggregateAudioRouteFingerprint(
            outputDeviceUID: next.uid, nativeOutputStreamIndex: reason == .streamConfiguration ? 1 : 0,
            nominalSampleRate: next.nominalSampleRate)
        var store = ProfileStore(profiles: [makeProfile(name: "Fallback")])
        store.fixedBuffers = [OutputBufferPreference(route: nextRoute, mode: .frames64)]
        try ProfilePersistence.save(store, to: url)
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(first))
        let settlement = OutputSettlementGate()
        let model = makeModel(
            loadFromDisk: true, storeURL: url, engine: engine, lookup: lookup, observers: observers,
            outputDelay: .zero, outputSleep: { await settlement.sleep(for: $0) })
        defer { settlement.release(); model.stop() }
        let observer = await startOnOutput(first, model: model, engine: engine, observers: observers)
        let displayed = try #require(model.settingsSnapshot().aggregateBuffer.route)
        let commands: [SettingsCommand] = [
            .setAggregateBufferMode(.frames128, route: displayed), .retryAutomaticAggregateBuffer(route: displayed),
        ]

        lookup.result = .success(next)
        engine.nativeOutputStreamIndex = nextRoute.nativeOutputStreamIndex
        for command in commands {
            await #expect(throws: SettingsCommandFailure.self) { _ = try await model.performSettingsCommand(command) }
        }
        try #require(await waitUntil { model.settingsSnapshot().aggregateBuffer.isAvailable })
        #expect(engine.startCalls.count == 1)

        settlement.hold()
        observer.emit(.success(next), reason: reason)
        try #require(await waitUntil { settlement.waitCount == 1 })
        #expect(!model.settingsSnapshot().aggregateBuffer.isAvailable)
        for command in commands {
            await #expect(throws: SettingsCommandFailure.self) { _ = try await model.performSettingsCommand(command) }
        }
        #expect(engine.startCalls.count == 1)

        settlement.release()
        try #require(await waitUntil { model.settingsSnapshot().aggregateBuffer.route == nextRoute })
        for command in commands {
            await #expect(throws: SettingsCommandFailure.self) { _ = try await model.performSettingsCommand(command) }
        }
        #expect(engine.startCalls.map(\.aggregateBufferFrameSize) == [16, 64])
        #expect(model.settingsSnapshot().aggregateBuffer.mode == .frames64)
        #expect(await model.flushStoreBeforeQuit())
        #expect(ProfilePersistence.load(from: url).store.fixedBuffers == store.fixedBuffers)
    }

    @Test
    func bufferChangeDoesNotOutliveTheRendererWhileCheckingTheDefaultOutput() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let output = makeOutput()
        let engine = FakeAudioEngine()
        engine.reflectPreferredAggregateBufferFrameSize = true
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let model = makeModel(
            bypassDefaults: InMemoryBypassDefaults(bypassed: false), storeURL: url, engine: engine, lookup: lookup,
            observers: observers, outputDelay: .zero)
        defer { model.stop() }
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        let route = try #require(model.settingsSnapshot().aggregateBuffer.route)
        let gate = OutputSettlementGate()
        gate.hold()
        lookup.blockNextLookup(gate)
        let pending = Task { try await model.performSettingsCommand(.setAggregateBufferMode(.frames128, route: route)) }
        defer { gate.release(); pending.cancel() }
        try #require(await waitUntil { gate.waitCount == 1 })
        model.menuProcessingEnabled = false
        try #require(await waitUntil { !engine.holdsProcessingMute })
        model.menuProcessingEnabled = true
        try #require(await waitUntil { model.settingsSnapshot().aggregateBuffer.route == route })
        gate.release()

        await #expect(throws: SettingsCommandFailure.self) { _ = try await pending.value }
        #expect(engine.startCalls.map(\.aggregateBufferFrameSize) == [16, 16])
        #expect((model.profileStore.fixedBuffers ?? []).isEmpty)
    }

    @Test(arguments: [false, true])
    func changingTheBufferPublishesRebuildState(comparing: Bool) async throws {
        let output = makeOutput(uid: "rebuilding-aggregate", name: "Rebuilding Aggregate")
        let (model, engine, _, observers) = makeRouteModel(output: output)
        engine.reflectPreferredAggregateBufferFrameSize = true
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        model.inProcessSettingsDidAppear()
        let settings = try #require(model.fallbackEditor)
        try #require(settings.snapshot.aggregateBuffer.isAvailable)
        let saved = model.activeProfile
        var draft = saved
        draft.preampDB = -6
        if comparing {
            _ = try await model.performSettingsCommand(.startProgrammeComparison(draft))
            _ = try await model.performSettingsCommand(.selectProgrammeComparison(.reference))
            try #require(settings.snapshot.programmeComparison.isActive)
        }

        engine.block(.start(outputUID: output.uid))
        defer { engine.unblock(.start(outputUID: output.uid)) }
        let route = try #require(settings.snapshot.aggregateBuffer.route)
        let fingerprintCalls = engine.fingerprintCalls
        _ = try await model.performSettingsCommand(.setAggregateBufferMode(.frames32, route: route))
        #expect(engine.fingerprintCalls == fingerprintCalls + 1)
        #expect(!settings.snapshot.aggregateBuffer.isAvailable)
        #expect(!settings.snapshot.programmeComparison.isActive)
        await #expect(throws: SettingsCommandFailure.self) {
            try await model.setAggregateBufferMode(.frames64, for: route)
        }
        engine.unblock(.start(outputUID: output.uid))
        try #require(
            await waitUntil {
                settings.snapshot.aggregateBuffer.isAvailable && model.currentOutputBufferFrameSize == 32
            })
        #expect(engine.startCalls.last?.profile == saved)

        let auditions = engine.programmeComparisonCalls.count
        _ = try await model.performSettingsCommand(.startProgrammeComparison(draft))
        #expect(settings.snapshot.programmeComparison.isActive)
        #expect(engine.programmeComparisonCalls.count == auditions + 1)
        model.stop()
    }

    @Test
    func retryRunningEngineUpdatesActiveProfileWithoutDefaultLookup() async {
        let runningOutput = makeOutput(uid: "running-output", name: "Running Output")
        let defaultOutput = makeOutput(uid: "default-output", name: "Default Output")
        let engine = FakeAudioEngine()
        engine.state = .running(output: runningOutput)
        let lookup = FakeDefaultOutputLookup(.success(defaultOutput))
        let model = makeModel(engine: engine, lookup: lookup)

        model.retryAudioEngine()
        await waitUntil {
            model.lifecycleState == .running && engine.updateCalls.count == 1
        }

        #expect(engine.updateCalls.map(\.id) == [model.activeProfile.id])
        #expect(engine.startCalls.isEmpty)
        #expect(lookup.defaultOutputCalls == 0)
        #expect(model.currentOutputUID == runningOutput.uid)
        #expect(model.currentOutputName == runningOutput.name)
        #expect(model.isRunning)
        #expect(model.lifecycleState == .running)
    }

    @Test
    func preservingRetryFailureDoesNotMutateTheProfileStore() async {
        let running = makeProfile(name: "Retry Running")
        let inactive = makeProfile(name: "Retry Inactive")
        let output = makeOutput(uid: "retry-preserved-output", name: "Retry Preserved Output")
        let store = ProfileStore(
            profiles: [running, inactive],
            outputMappings: [
                OutputDeviceProfileMapping(
                    outputDeviceUID: output.uid,
                    profileID: running.id
                )
            ],
            fallbackProfileID: inactive.id
        )
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.updateError = TestAudioError.updateFailed
        engine.updateErrorPreservesRunningState = true

        model.retryAudioEngine()

        await waitUntil {
            engine.updateCalls.count == 1 && model.statusMessage.contains("not applied")
        }

        #expect(model.profileStore == store)
        #expect(model.activeProfile == running)
        #expect(engine.state == .running(output: output))
    }

    @Test
    func retryStoppedEngineQueriesDefaultOutputAndStarts() async {
        let output = makeOutput(uid: "default-output", name: "Default Output")
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let model = makeModel(engine: engine, lookup: lookup)

        model.retryAudioEngine()
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 1
        }

        #expect(lookup.defaultOutputCalls == 1)
        #expect(engine.updateCalls.isEmpty)
        #expect(engine.startCalls.map(\.output) == [output])
        #expect(model.currentOutputUID == output.uid)
        #expect(model.currentOutputName == output.name)
        #expect(model.isRunning)
        #expect(model.lifecycleState == .running)
    }

    @Test
    func retryFailedEngineKeepsOutputMetadataWhenStartFails() async {
        let output = makeOutput(uid: "metadata-output", name: "Metadata Output")
        let engine = FakeAudioEngine()
        engine.state = .failed("Previous failure")
        engine.startError = TestAudioError.startFailed
        let lookup = FakeDefaultOutputLookup(.success(output))
        let model = makeModel(engine: engine, lookup: lookup)

        model.retryAudioEngine()
        await waitUntil {
            lookup.defaultOutputCalls == 1
                && engine.startCalls.count == 1
                && model.lifecycleState == .stopped
                && model.currentOutputUID == output.uid
        }

        #expect(lookup.defaultOutputCalls == 1)
        #expect(engine.startCalls.map(\.output) == [output])
        #expect(model.currentOutputUID == output.uid)
        #expect(model.currentOutputName == output.name)
        #expect(!model.isRunning)
        #expect(model.lifecycleState == .stopped)
    }

    @Test
    func profileAppliedDuringRouteStartIsRepublishedAfterTheRouteSettles() async throws {
        let firstOutput = makeOutput(uid: "profile-first", name: "Profile First", id: 200)
        let secondOutput = makeOutput(uid: "profile-second", name: "Profile Second", id: 300)
        let initialProfile = makeProfile(name: "Initial")
        let appliedProfile = makeProfile(name: "Applied During Route Start")
        let store = ProfileStore(
            profiles: [initialProfile, appliedProfile],
            fallbackProfileID: initialProfile.id
        )
        let (model, engine, lookup, observers) = makeRouteModel(output: firstOutput, store: store)

        let observer = await startOnOutput(firstOutput, model: model, engine: engine, observers: observers)

        engine.block(.start(outputUID: secondOutput.uid))
        lookup.result = .success(secondOutput)
        observer.emit(.success(secondOutput))
        await waitUntil {
            engine.startCalls.count == 2
        }
        #expect(engine.waitUntilBlocked(.start(outputUID: secondOutput.uid), timeout: .now() + 1))

        try model.apply(profile: appliedProfile)
        #expect(engine.updateDSPCalls.isEmpty)

        engine.unblock(.start(outputUID: secondOutput.uid))
        await waitUntil {
            model.lifecycleState == .running
                && model.currentOutputUID == secondOutput.uid
                && engine.startCalls.count == 3
                && engine.startCalls.last?.profile == appliedProfile
                && model.activeProfile == appliedProfile
                && model.statusMessage
                    == localized("Processing \(secondOutput.name) with \(appliedProfile.name)")
        }

        #expect(engine.startCalls.last?.profile == appliedProfile)
        #expect(model.activeProfile == appliedProfile)
        #expect(model.statusMessage == localized("Processing \(secondOutput.name) with \(appliedProfile.name)"))
    }

    @Test
    func profileStartFailureDuringPendingRouteRestoresTheRunningProfile() async throws {
        let firstOutput = makeOutput(uid: "rollback-first", name: "Rollback First", id: 200)
        let secondOutput = makeOutput(uid: "rollback-second", name: "Rollback Second", id: 300)
        let initialProfile = makeProfile(name: "Initial")
        let requestedProfile = makeProfile(name: "Requested During Route Start")
        let store = ProfileStore(
            profiles: [initialProfile, requestedProfile],
            fallbackProfileID: initialProfile.id
        )
        let (model, engine, lookup, observers) = makeRouteModel(output: firstOutput, store: store)

        let observer = await startOnOutput(firstOutput, model: model, engine: engine, observers: observers)

        engine.block(.start(outputUID: secondOutput.uid))
        lookup.result = .success(secondOutput)
        observer.emit(.success(secondOutput))
        await waitUntil {
            engine.startCalls.count == 2
        }
        #expect(engine.waitUntilBlocked(.start(outputUID: secondOutput.uid), timeout: .now() + 1))

        engine.rejectStartKeepingRunningProfile(requestedProfile)
        try model.apply(profile: requestedProfile)
        engine.unblock(.start(outputUID: secondOutput.uid))

        await waitUntil {
            engine.startCalls.count == 3
                && model.lifecycleState == .running
                && model.statusMessage.contains("not applied")
        }

        #expect(engine.startCalls.last?.profile == requestedProfile)
        #expect(engine.state == .running(output: secondOutput))
        #expect(model.activeProfile == initialProfile)
        #expect(model.selectedProfileID == initialProfile.id)
        #expect(model.draftProfile == initialProfile)
        #expect(model.profileStore == store)
    }

    @Test
    func routeStartFailureSuspendsThePreviousRendererAndRetryUsesTheCurrentMapping() async {
        let firstOutput = makeOutput(uid: "route-rollback-first", name: "Route Rollback First", id: 200)
        let secondOutput = makeOutput(uid: "route-rollback-second", name: "Route Rollback Second", id: 300)
        let firstProfile = makeProfile(name: "First Output Profile")
        let secondProfile = makeProfile(name: "Second Output Profile")
        let store = makeMappedStore(fallback: firstProfile, assigning: secondProfile, to: secondOutput)
        let (model, engine, lookup, observers) = makeRouteModel(output: firstOutput, store: store)

        let observer = await startOnOutput(firstOutput, model: model, engine: engine, observers: observers)

        engine.rejectStartKeepingRunningProfile(secondProfile)
        lookup.result = .success(secondOutput)
        observer.emit(.success(secondOutput))

        await waitUntil { engine.startCalls.count == 2 && model.lifecycleState == .stopped }
        #expect(engine.state == .stopped)
        #expect(engine.holdsProcessingMute)
        #expect(engine.handbackCount == 0)
        #expect(model.currentOutputUID == secondOutput.uid)
        #expect(model.activeProfile == secondProfile)
        #expect(model.profileStore == store)

        lookup.result = .success(firstOutput)
        model.retryAudioEngine()
        observer.emit(.success(firstOutput), reason: .initial)
        await waitUntil { model.lifecycleState == .running && engine.startCalls.count == 3 }
        #expect(engine.startCalls.last?.output == firstOutput)
        #expect(engine.startCalls.last?.profile == firstProfile)
        #expect(model.profileStore == store)
    }

    @Test
    func routeReversalDuringStartupKeepsDestinationMappingAndMuteOnFailure() async {
        let firstOutput = makeOutput(uid: "pending-rollback-first", name: "Pending Rollback First", id: 200)
        let secondOutput = makeOutput(uid: "pending-rollback-second", name: "Pending Rollback Second", id: 300)
        let firstProfile = makeProfile(name: "Pending First Profile")
        let secondProfile = makeProfile(name: "Pending Second Profile")
        let store = makeMappedStore(fallback: firstProfile, assigning: secondProfile, to: secondOutput)
        let (model, engine, lookup, observers) = makeRouteModel(output: firstOutput, store: store)

        engine.block(.start(outputUID: firstOutput.uid))
        model.start()
        let observer = observers.observers[0]
        observer.emit(.success(firstOutput))
        await waitUntil {
            engine.startCalls.count == 1
        }
        #expect(engine.waitUntilBlocked(.start(outputUID: firstOutput.uid), timeout: .now() + 1))
        #expect(!model.isRunning)

        engine.rejectStartKeepingRunningProfile(secondProfile)
        lookup.result = .success(secondOutput)
        observer.emit(.success(secondOutput))
        await settleAsyncWork()
        engine.unblock(.start(outputUID: firstOutput.uid))

        await waitUntil {
            engine.startCalls.count == 2
                && model.lifecycleState == .stopped
                && engine.holdsProcessingMute
        }

        #expect(!model.isRunning)
        #expect(engine.holdsProcessingMute)
        #expect(model.currentOutputUID == secondOutput.uid)
        #expect(model.activeProfile == secondProfile)
        #expect(model.selectedProfileID == secondProfile.id)
        #expect(model.draftProfile == secondProfile)
        #expect(model.profileStore == store)
        model.stop()
        await waitUntil { !engine.holdsProcessingMute }
        #expect(!engine.holdsProcessingMute)
    }

    @Test
    func routeChangeDuringProfileUpdateKeepsSavedWorkAndSuspendsOnDestinationFailure() async throws {
        let firstOutput = makeOutput(uid: "confirmed-first", name: "Confirmed First", id: 200)
        let secondOutput = makeOutput(uid: "confirmed-second", name: "Confirmed Second", id: 300)
        let confirmedProfile = makeProfile(name: "Confirmed Profile")
        var requestedProfile = confirmedProfile
        requestedProfile.name = "Requested Profile"
        let routeProfile = makeProfile(name: "Route Profile")
        let store = makeMappedStore(fallback: confirmedProfile, assigning: routeProfile, to: secondOutput)
        let (model, engine, lookup, observers) = makeRouteModel(output: firstOutput, store: store)

        let observer = await startOnOutput(firstOutput, model: model, engine: engine, observers: observers)

        try model.createProfile(kind: .graphic10)
        let createdProfile = model.draftProfile

        engine.rejectProfileUpdates()
        engine.block(.update(profileID: requestedProfile.id))
        try model.apply(profile: requestedProfile)
        await waitUntil {
            engine.updateCalls.count == 1
        }
        #expect(engine.waitUntilBlocked(.update(profileID: requestedProfile.id), timeout: .now() + 1))

        engine.rejectStartKeepingRunningProfile(routeProfile)
        lookup.result = .success(secondOutput)
        observer.emit(.success(secondOutput))
        await settleAsyncWork()
        engine.unblock(.update(profileID: requestedProfile.id))

        await waitUntil {
            engine.startCalls.count == 2
                && model.lifecycleState == .stopped && engine.holdsProcessingMute
        }

        #expect(engine.holdsProcessingMute)
        #expect(!model.isRunning)
        #expect(model.currentOutputUID == secondOutput.uid)
        #expect(model.activeProfile == routeProfile)
        #expect(model.selectedProfileID == routeProfile.id)
        #expect(model.draftProfile == routeProfile)
        #expect(model.profileStore.profiles.contains(createdProfile))
        #expect(model.profileStore.profiles.count == store.profiles.count + 1)
        #expect(model.profileStore.outputMappings == store.outputMappings)
        #expect(model.profileStore.fallbackProfileID == store.fallbackProfileID)
    }

    @Test
    func cancelledQueuedProfileChangeStillRollsBackIfItsReplacementFails() async throws {
        let firstOutput = makeOutput(uid: "queued-first", name: "Queued First", id: 200)
        let secondOutput = makeOutput(uid: "queued-second", name: "Queued Second", id: 300)
        let confirmed = makeProfile(name: "Queued Confirmed")
        var intermediate = confirmed
        intermediate.name = "Queued Intermediate"
        var final = confirmed
        final.name = "Queued Final"
        let store = ProfileStore(profiles: [confirmed], fallbackProfileID: confirmed.id)
        let (model, engine, lookup, observers) = makeRouteModel(output: firstOutput, store: store)

        let observer = await startOnOutput(firstOutput, model: model, engine: engine, observers: observers)

        engine.block(.start(outputUID: secondOutput.uid))
        lookup.result = .success(secondOutput)
        observer.emit(.success(secondOutput))
        await waitUntil { engine.startCalls.count == 2 }
        #expect(engine.waitUntilBlocked(.start(outputUID: secondOutput.uid), timeout: .now() + 1))

        try model.apply(profile: intermediate)
        await settleAsyncWork()
        #expect(engine.startCalls.count == 2)
        try model.apply(profile: final)
        engine.rejectStartKeepingRunningProfile(final)
        engine.unblock(.start(outputUID: secondOutput.uid))

        await waitUntil {
            engine.startCalls.count == 3
                && model.lifecycleState == .running
                && model.statusMessage.contains("not applied")
        }

        #expect(engine.startCalls.map(\.profile.name) == [confirmed.name, confirmed.name, final.name])
        #expect(engine.state == .running(output: secondOutput))
        #expect(model.activeProfile == confirmed)
        #expect(model.profileStore == store)
    }

    @Test
    func chainedMappingRollbackPassesThroughADeletedIntermediateProfile() async throws {
        let firstOutput = makeOutput(uid: "mapping-chain-first", name: "Mapping Chain First", id: 200)
        let secondOutput = makeOutput(uid: "mapping-chain-second", name: "Mapping Chain Second", id: 300)
        let confirmed = makeProfile(name: "Mapping Chain Confirmed")
        let intermediate = makeProfile(name: "Mapping Chain Intermediate")
        let final = makeProfile(name: "Mapping Chain Final")
        let originalMapping = OutputDeviceProfileMapping(
            outputDeviceUID: secondOutput.uid,
            profileID: confirmed.id
        )
        let store = ProfileStore(
            profiles: [confirmed, intermediate, final],
            outputMappings: [originalMapping],
            fallbackProfileID: confirmed.id
        )
        let (model, engine, lookup, observers) = makeRouteModel(output: firstOutput, store: store)

        let observer = await startOnOutput(firstOutput, model: model, engine: engine, observers: observers)

        engine.block(.start(outputUID: secondOutput.uid))
        lookup.result = .success(secondOutput)
        observer.emit(.success(secondOutput))
        await waitUntil { engine.startCalls.count == 2 }
        #expect(engine.waitUntilBlocked(.start(outputUID: secondOutput.uid), timeout: .now() + 1))

        try model.useForCurrentOutput(profile: intermediate)
        await settleAsyncWork()
        #expect(engine.startCalls.count == 2)
        try model.useForCurrentOutput(profile: final)
        try model.deleteProfile(id: intermediate.id)
        engine.rejectStartKeepingRunningProfile(final)
        engine.unblock(.start(outputUID: secondOutput.uid))

        await waitUntil {
            engine.startCalls.count == 3
                && model.lifecycleState == .running
                && model.statusMessage.contains("not applied")
        }

        #expect(model.activeProfile == confirmed)
        #expect(model.profileStore.outputMappings == [originalMapping])
        #expect(!model.profileStore.profiles.contains(where: { $0.id == intermediate.id }))
        #expect(model.profileStore.profile(forOutputUID: secondOutput.uid) == confirmed)
        #expect(engine.state == .running(output: secondOutput))
    }

    @Test
    func settingsRetryDisabledActiveProfileDoesNotStartEngine() async throws {
        let disabled = makeProfile(name: "Disabled")
        let output = makeOutput(uid: "retry-disabled-output", name: "Retry Disabled Output")
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let model = makeModel(
            store: ProfileStore(profiles: [disabled], fallbackProfileID: disabled.id),
            initiallyBypassed: true,
            engine: engine,
            lookup: lookup
        )

        let response = try await model.performSettingsCommand(.retryAudioEngine)
        await settleAsyncWork()

        #expect(response.snapshot == nil)
        let snapshot = model.settingsSnapshot()
        #expect(snapshot.statusMessage == localized("Equalizer is off"))
        #expect(snapshot.activeProfileID == disabled.id)
        #expect(engine.startCalls.isEmpty)
        #expect(engine.updateCalls.isEmpty)
        #expect(engine.updateDSPCalls.isEmpty)
        #expect(engine.stopCallCount == 0)
        #expect(lookup.defaultOutputCalls == 0)
        #expect(!model.isRunning)
        #expect(model.lifecycleState == .stopped)
    }

    @Test
    func programmeComparisonKeepsTheActiveProfileAndReturnsThroughDSPTransition() async throws {
        let active = makeProfile(name: "Active")
        let output = makeOutput(uid: "comparison-output", name: "Comparison Output")
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            store: ProfileStore(profiles: [active], fallbackProfileID: active.id),
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero
        )
        await startOnOutput(output, model: model, engine: engine, observers: observers)

        var draft = active
        draft.preampDB = -6
        draft.filters = [
            EQFilter(kind: .peak, frequency: 1_000, gainDB: 5, q: 1)
        ]
        try model.startProgrammeComparison(profile: draft)

        #expect(engine.programmeComparisonCalls == [draft])
        #expect(engine.programmeComparisonSelections == [.equalized])
        #expect(model.activeProfile == active)
        #expect(model.settingsSnapshot().programmeComparison.isActive)

        model.selectProgrammeComparison(.reference)
        #expect(engine.programmeComparisonSelections == [.equalized, .reference])
        #expect(model.settingsSnapshot().programmeComparison.selection == .reference)
        model.inProcessSettingsDidAppear()
        let settingsModel = try #require(model.fallbackEditor)

        engine.programmeComparisonSnapshot = EQProgrammeComparisonSnapshot(
            isActive: true,
            isReady: true,
            selection: .reference
        )
        await waitUntil {
            model.settingsSnapshot().programmeComparison.isReady
        }
        #expect(settingsModel.snapshot.programmeComparison.isReady)

        let publishedComparison = model.programmeComparison
        let publishedRevision = settingsModel.profileSnapshotRevision
        let nextPoll = engine.snapshotProgrammeComparisonCallCount + 1
        await waitUntil {
            engine.snapshotProgrammeComparisonCallCount >= nextPoll
        }
        #expect(engine.snapshotProgrammeComparisonCallCount >= nextPoll)
        #expect(model.programmeComparison == publishedComparison)
        #expect(settingsModel.profileSnapshotRevision == publishedRevision)

        engine.programmeComparisonSnapshot.isReady = false
        await waitUntil {
            !model.programmeComparison.isReady
        }
        #expect(!settingsModel.snapshot.programmeComparison.isReady)

        model.stopProgrammeComparison()

        #expect(engine.programmeComparisonSelections.last == .equalized)
        #expect(engine.updateDSPCalls.last == active)
        #expect(!model.settingsSnapshot().programmeComparison.isActive)
        #expect(model.activeProfile == active)
    }

    @Test
    func applyingAProfileEndsTheProgrammeComparison() async throws {
        let active = makeProfile(name: "Active")
        let output = makeOutput(uid: "comparison-apply-output", name: "Comparison Apply Output")
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            store: ProfileStore(profiles: [active], fallbackProfileID: active.id),
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero
        )
        await startOnOutput(output, model: model, engine: engine, observers: observers)

        var draft = active
        draft.preampDB = -6
        try model.startProgrammeComparison(profile: draft)
        model.selectProgrammeComparison(.reference)
        #expect(model.settingsSnapshot().programmeComparison.isActive)

        try model.apply(profile: draft)

        #expect(!model.settingsSnapshot().programmeComparison.isActive)
        #expect(engine.programmeComparisonSelections.last == .equalized)
        #expect(engine.updateDSPCalls.last == draft)
        #expect(model.activeProfile == draft)
    }

    @Test
    func outputChangeClearsProgrammeComparisonWithoutRestoringThePreviousRouteProfile() async throws {
        let firstProfile = makeProfile(name: "First Route")
        let secondProfile = makeProfile(name: "Second Route")
        let firstOutput = makeOutput(uid: "comparison-first-output", name: "First Output")
        let secondOutput = makeOutput(uid: "comparison-second-output", name: "Second Output")
        let store = makeMappedStore(fallback: firstProfile, assigning: secondProfile, to: secondOutput)
        let (model, engine, lookup, observers) = makeRouteModel(output: firstOutput, store: store)

        let observer = await startOnOutput(firstOutput, model: model, engine: engine, observers: observers)

        var comparisonProfile = firstProfile
        comparisonProfile.preampDB = -6
        try model.startProgrammeComparison(profile: comparisonProfile)
        model.selectProgrammeComparison(.reference)

        lookup.result = .success(secondOutput)
        observer.emit(.success(secondOutput))
        await waitUntil {
            model.lifecycleState == .running
                && model.currentOutputUID == secondOutput.uid
                && engine.startCalls.count == 2
        }

        #expect(!model.settingsSnapshot().programmeComparison.isActive)
        #expect(model.activeProfile == secondProfile)
        #expect(
            engine.programmeComparisonSelections == [
                .equalized,
                .reference,
                .equalized,
            ])

        let updatesBeforeStop = engine.updateDSPCalls
        model.stopProgrammeComparison()

        #expect(engine.updateDSPCalls == updatesBeforeStop)
        #expect(model.activeProfile == secondProfile)
    }

    @Test
    func startDoesNotBlockOnAsyncObserverStart() async throws {
        let startGate = ObserverStartGate()
        let observers = FakeDefaultOutputObserverFactory(startGate: startGate)
        let model = makeModel(observers: observers, outputDelay: .zero)

        let start = Date()
        model.start()
        let elapsed = Date().timeIntervalSince(start)

        #expect(elapsed < 0.05)
        let observer = try #require(observers.observers.first)
        await waitUntil {
            observer.startCalls == [true]
        }
        #expect(model.lifecycleState == .stopped)

        model.stop()
        await startGate.release()
        await waitUntil {
            observer.stopCallCount == 1
        }

        #expect(observer.stopCallCount == 1)
    }

    @Test
    func availabilityFailureDuringRouteSwitchStartsSettledDefaultOutput() async {
        let airPods = makeOutput(
            uid: "airpods-output",
            name: "AirPods",
            id: 100,
            transportType: kAudioDeviceTransportTypeBluetooth
        )
        let speakers = makeOutput(uid: "speaker-output", name: "Mac Speakers", id: 200)
        let (model, engine, lookup, observers) = makeRouteModel(output: airPods)

        let observer = await startOnOutput(airPods, model: model, engine: engine, observers: observers)

        lookup.result = .success(speakers)
        observer.emit(.failure(AudioDeviceAvailabilityError.outputDeviceNotAlive(airPods.id)))

        await waitUntil {
            model.lifecycleState == .running
                && engine.startCalls.count == 2
                && model.currentOutputUID == speakers.uid
                && model.statusMessage == localized("Processing \(speakers.name) with \(model.activeProfile.name)")
        }

        #expect(model.isRunning)
        #expect(model.currentOutputName == speakers.name)
        #expect(engine.startCalls.map(\.output) == [airPods, speakers])
        #expect(model.statusMessage == localized("Processing \(speakers.name) with \(model.activeProfile.name)"))
    }

    @Test
    func runningOutputUIDChangeMutesImmediatelyThenRebuildsSettledOutput() async {
        let speakers = makeOutput(uid: "speaker-output", name: "Mac Speakers", id: 200)
        let scarlett = makeOutput(uid: "scarlett-output", name: "Scarlett Solo", id: 300)
        let (model, engine, lookup, observers) = makeRouteModel(output: speakers, outputDelay: .milliseconds(200))

        let observer = await startOnOutput(speakers, model: model, engine: engine, observers: observers)

        let reads = engine.snapshotMetricsCallCount
        _ = model.supportSnapshot()
        #expect(engine.snapshotMetricsCallCount > reads)
        #expect(model.supportPlaybackDescription == "Processing")

        lookup.result = .success(scarlett)
        observer.emit(.success(scarlett))

        await waitUntil {
            engine.muteOutputCallCount == 1
        }
        #expect(model.supportPlaybackDescription == "Switching outputs")
        #expect(engine.muteOutputCallCount == 1)

        await waitUntil {
            engine.startCalls.map(\.output) == [speakers, scarlett]
        }

        #expect(model.currentOutputUID == scarlett.uid)
        #expect(model.lifecycleState == .running)
        #expect(engine.events == ["start:\(speakers.uid)", "mute", "start:\(scarlett.uid)"])
    }

    @Test
    func runningOutputFormatChangeStopsImmediatelyThenRebuildsSettledOutput() async {
        let initialOutput = makeOutput(
            uid: "same-output",
            name: "USB DAC",
            id: 200,
            nominalSampleRate: 48_000,
            bufferFrameSize: 256
        )
        let changedOutput = makeOutput(
            uid: "same-output",
            name: "USB DAC",
            id: 200,
            nominalSampleRate: 44_100,
            bufferFrameSize: 512
        )
        let (model, engine, lookup, observers) = makeRouteModel(output: initialOutput, outputDelay: .milliseconds(200))

        let observer = await startOnOutput(initialOutput, model: model, engine: engine, observers: observers)

        lookup.result = .success(changedOutput)
        observer.emit(.success(changedOutput))

        await waitUntil {
            engine.stopCallCount == 1
        }
        #expect(engine.muteOutputCallCount == 0)

        await waitUntil {
            engine.startCalls.map(\.output) == [initialOutput, changedOutput]
        }

        #expect(model.currentOutputSampleRate == changedOutput.nominalSampleRate)
        #expect(model.currentOutputBufferFrameSize == changedOutput.bufferFrameSize)
        #expect(engine.events == ["start:\(initialOutput.uid)", "stop", "start:\(changedOutput.uid)"])
    }

    @Test
    func globalSwitchSurvivesProfileEditsRouteChangesAndRelaunch() async throws {
        let suite = "GlassEQTests.globalBypass." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let first = makeProfile(name: "Speakers")
        var second = makeProfile(name: "Headphones")
        let speakers = makeOutput(uid: "speakers")
        let headphones = makeOutput(uid: "headphones", id: 302)
        let store = makeMappedStore(fallback: first, assigning: second, to: headphones)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let lookup = FakeDefaultOutputLookup(.success(speakers))
        let model = makeModel(
            store: store, bypassDefaults: preferences, engine: engine,
            lookup: lookup, observers: observers, outputDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(speakers))
        try #require(await waitUntil { model.isRunning })
        _ = try await model.performSettingsCommand(.setEqualizerEnabled(false))
        try #require(await waitUntil { !engine.holdsProcessingMute })
        #expect(model.settingsSnapshot().equalizer == .off)
        #expect(model.profileStore == store)
        second.preampDB = -4
        try model.apply(profile: second)
        lookup.result = .success(headphones)
        observers.observers[0].emit(.success(headphones))
        try #require(await waitUntil { model.currentOutputUID == headphones.uid })
        #expect(model.activeProfile == second)
        #expect(engine.startCalls.count == 1)
        #expect(!model.menuProcessingEnabled)
        model.stop()

        let nextEngine = FakeAudioEngine()
        let nextObservers = FakeDefaultOutputObserverFactory()
        let reopened = makeModel(
            store: model.profileStore, bypassDefaults: preferences, engine: nextEngine,
            lookup: lookup, observers: nextObservers, outputDelay: .zero)
        reopened.start()
        nextObservers.observers[0].emit(.success(headphones))
        try #require(await waitUntil { reopened.currentOutputUID == headphones.uid })
        #expect(reopened.settingsSnapshot().equalizer == .off)
        #expect(nextEngine.startCalls.isEmpty)
        reopened.menuProcessingEnabled = true
        try #require(await waitUntil { reopened.isRunning })
        #expect(reopened.settingsSnapshot().equalizer == .on)
        #expect(nextEngine.startCalls.last?.profile == second)
        reopened.stop()
    }

    @Test
    func globalBypassDuringUIDSettlementReleasesPlaybackAndFollowsTheDestination() async throws {
        let first = makeOutput(uid: "first", name: "First")
        let second = makeOutput(uid: "second", name: "Second", id: 301)
        let profile = makeProfile(name: "Original")
        let mapped = makeProfile(name: "Destination")
        let store = makeMappedStore(fallback: profile, assigning: mapped, to: second)
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(first))
        let observers = FakeDefaultOutputObserverFactory()
        let settlement = OutputSettlementGate()
        defer { settlement.release() }
        let model = makeModel(
            store: store, engine: engine, lookup: lookup, observers: observers,
            outputSleep: { await settlement.sleep(for: $0) })
        model.start()
        let observer = observers.observers[0]
        observer.emit(.success(first))
        try #require(await waitUntil { model.isRunning })
        settlement.hold()
        lookup.result = .success(second)
        observer.emit(.success(second))
        try #require(await waitUntil { settlement.waitCount == 1 && engine.muteOutputCallCount == 1 })
        model.setBypass(true)
        settlement.release()
        try #require(await waitUntil { model.currentOutputUID == second.uid && !engine.holdsProcessingMute })
        #expect(!model.isRunning)
        #expect(model.activeProfile == mapped)
        #expect(model.isGloballyBypassed)
        #expect(model.profileStore == store)
        model.stop()
    }

    @Test
    func turningOffDuringWakeRetryStillAllowsAnImmediateRestart() async throws {
        let output = makeOutput(uid: "wake-switch")
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine, lookup: lookup, observers: observers,
            outputDelay: .zero, wakeDelay: .milliseconds(100))
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.isRunning })
        model.handleWillSleep()
        model.handleDidWake()
        try #require(await waitUntil { observers.observers.count == 2 })
        lookup.result = .failure(TestAudioError.defaultOutputUnavailable)
        observers.observers[1].emit(lookup.result)
        try #require(await waitUntil { model.statusMessage.contains("Waiting for audio output after wake") })
        model.setBypass(true)
        try #require(await waitUntil { !engine.holdsProcessingMute })
        lookup.result = .success(output)
        model.setBypass(false)
        try #require(await waitUntil { model.isRunning })
        model.stop()
    }

    @Test
    func wakingFromABypassedOutputObservesTheNewMapping() async throws {
        let old = makeOutput(uid: "bypassed", name: "Bypassed")
        let new = makeOutput(uid: "enabled", name: "Enabled")
        let bypassed = makeProfile(name: "Bypassed")
        let enabled = makeProfile(name: "Enabled")
        let lookup = FakeDefaultOutputLookup(.success(old))
        let observers = FakeDefaultOutputObserverFactory()
        let engine = FakeAudioEngine()
        let store = ProfileStore(
            profiles: [bypassed, enabled],
            outputMappings: [
                OutputDeviceProfileMapping(outputDeviceUID: old.uid, profileID: bypassed.id)
            ], fallbackProfileID: enabled.id)
        let model = makeModel(
            store: store, initiallyBypassed: true, engine: engine, lookup: lookup, observers: observers,
            outputDelay: .zero, wakeDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(old))
        try #require(await waitUntil { model.onboardingAudioCaptureState == .bypassed })
        model.handleWillSleep()
        lookup.result = .success(new)
        model.handleDidWake()
        try #require(await waitUntil { observers.observers.count == 2 })
        let wakeObserver = observers.observers[1]
        for attempt in 1...12 {
            try #require(await waitUntil { wakeObserver.startCalls.count == attempt })
            wakeObserver.emit(.failure(TestAudioError.defaultOutputUnavailable))
        }
        try #require(await waitUntil { model.lifecycleState == .stopped })
        #expect(model.settingsSnapshot().metrics.diagnostics.status.health == .needsAttention)
        #expect(model.retryPlayback == nil)
        #expect(!engine.holdsProcessingMute)
        #expect(engine.stopCallCount == engine.handbackCount)
        #expect(model.activeProfile.id == bypassed.id)
        observers.observers[1].emit(.success(new))
        try #require(await waitUntil { model.activeProfile == enabled })
        #expect(!model.isRunning)
        #expect(engine.startCalls.isEmpty)
        model.stop()
    }

    @Test
    func bypassedWakeRetriesListenerRegistrationWithoutAcquiringCapture() async throws {
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory(startError: TestAudioError.defaultOutputUnavailable)
        let model = makeModel(engine: engine, observers: observers, outputDelay: .zero, wakeDelay: .zero)
        model.setBypass(true)
        model.handleWillSleep()
        model.handleDidWake()
        try #require(
            await waitUntil {
                observers.observers.count == 2 && observers.observers[1].startCalls.count == 12
                    && model.lifecycleState == .stopped
            })
        #expect(model.isGloballyBypassed)
        #expect(!engine.holdsProcessingMute)
        #expect(engine.stopCallCount == engine.handbackCount)
        #expect(engine.startCalls.isEmpty)
        model.stop()
    }

    @Test(arguments: [false, true])
    func bypassDuringFormatSettlementPreservesSettledOutput(
        reenableBeforeSettlement: Bool
    ) async {
        let initialOutput = makeOutput(
            uid: "bypass-settlement-output",
            name: "USB DAC",
            nominalSampleRate: 48_000,
            bufferFrameSize: 256
        )
        let changedOutput = makeOutput(
            uid: initialOutput.uid,
            name: initialOutput.name,
            nominalSampleRate: 44_100,
            bufferFrameSize: 512
        )
        let (model, engine, lookup, observers) = makeRouteModel(output: initialOutput, outputDelay: .milliseconds(300))

        let observer = await startOnOutput(initialOutput, model: model, engine: engine, observers: observers)

        lookup.result = .success(changedOutput)
        observer.emit(.success(changedOutput))
        await waitUntil {
            model.lifecycleState == .stopped && engine.stopCallCount == 1
        }

        model.setBypass(true)
        if reenableBeforeSettlement {
            model.setBypass(false)
        }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(engine.startCalls.map(\.output) == [initialOutput])
        #expect(model.currentOutputSampleRate == initialOutput.nominalSampleRate)

        if reenableBeforeSettlement {
            await waitUntil {
                model.lifecycleState == .running
                    && model.currentOutputSampleRate == changedOutput.nominalSampleRate
                    && engine.startCalls.count == 2
            }
            #expect(engine.startCalls.map(\.output) == [initialOutput, changedOutput])
            #expect(
                engine.events == [
                    "start:\(initialOutput.uid)",
                    "stop",
                    "stop",
                    "start:\(changedOutput.uid)",
                ])
        } else {
            await waitUntil {
                model.currentOutputSampleRate == changedOutput.nominalSampleRate
            }
            #expect(model.isGloballyBypassed)
            #expect(!model.activeProfile.isBypassed)
            #expect(model.lifecycleState == .stopped)
            #expect(engine.startCalls.map(\.output) == [initialOutput])
            await waitUntil { !engine.holdsProcessingMute }
            #expect(!engine.holdsProcessingMute)
            #expect(engine.stopCallCount == 2)
        }
        #expect(model.currentOutputBufferFrameSize == changedOutput.bufferFrameSize)
    }

    @Test(arguments: [
        DefaultOutputDeviceChangeReason.streamConfiguration,
        .deviceAlive,
    ])
    func semanticOutputChangeRebuildsEvenWhenDeviceMetadataIsUnchanged(
        reason: DefaultOutputDeviceChangeReason
    ) async throws {
        let output = makeOutput(
            uid: "semantic-change-output",
            name: "USB DAC",
            id: 200,
            nominalSampleRate: 48_000,
            bufferFrameSize: 256
        )
        let settlement = OutputSettlementGate()
        defer { settlement.release() }
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            lookup: lookup,
            observers: observers,
            outputSleep: { await settlement.sleep(for: $0) }
        )

        let observer = await startOnOutput(output, model: model, engine: engine, observers: observers)

        settlement.hold()
        observer.emit(.success(output), reason: reason)

        try #require(
            await waitUntil {
                engine.stopCallCount == 1 && settlement.waitCount == 1
            })
        #expect(engine.startCalls.count == 1)
        settlement.release()

        await waitUntil {
            engine.startCalls.count == 2 && model.lifecycleState == .running
        }

        #expect(engine.startCalls.map(\.output) == [output, output])
        #expect(engine.events == ["start:\(output.uid)", "stop", "start:\(output.uid)"])
    }

    @Test
    func profileEditDuringStoppedFormatSettlementWaitsForTheSettledRebuild() async throws {
        let profile = makeProfile(name: "Initial")
        let store = ProfileStore(profiles: [profile], fallbackProfileID: profile.id)
        let initialOutput = makeOutput(
            uid: "settling-profile-output",
            name: "USB DAC",
            nominalSampleRate: 48_000
        )
        let changedOutput = makeOutput(
            uid: initialOutput.uid,
            name: initialOutput.name,
            nominalSampleRate: 44_100
        )
        let (model, engine, lookup, observers) = makeRouteModel(
            output: initialOutput, store: store, outputDelay: .milliseconds(300))

        let observer = await startOnOutput(initialOutput, model: model, engine: engine, observers: observers)

        lookup.result = .success(changedOutput)
        observer.emit(.success(changedOutput))
        await waitUntil {
            model.lifecycleState == .stopped
                && !model.isRunning
                && engine.stopCallCount == 1
        }

        var editedProfile = profile
        editedProfile.name = "Edited During Settlement"
        engine.updateDSPResult = false
        try model.apply(profile: editedProfile)
        try? await Task.sleep(for: .milliseconds(100))

        #expect(engine.updateDSPCalls.isEmpty)
        #expect(engine.startCalls.count == 1)

        let rebuilt = await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 2
        }
        #expect(rebuilt)
        #expect(engine.startCalls[1].profile == editedProfile)
        #expect(
            engine.events == [
                "start:\(initialOutput.uid)",
                "stop",
                "start:\(changedOutput.uid)",
            ])
    }

    @Test
    func formatChangeDuringInFlightStartStopsThatGraphBeforeSettledRebuild() async throws {
        let initialOutput = makeOutput(
            uid: "in-flight-format-output",
            name: "USB DAC",
            nominalSampleRate: 44_100
        )
        let changedOutput = makeOutput(
            uid: initialOutput.uid,
            name: initialOutput.name,
            nominalSampleRate: 48_000
        )
        let settlement = OutputSettlementGate()
        defer { settlement.release() }
        let engine = FakeAudioEngine()
        engine.block(.start(outputUID: initialOutput.uid))
        defer { engine.unblock(.start(outputUID: initialOutput.uid)) }
        let lookup = FakeDefaultOutputLookup(.success(initialOutput))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            lookup: lookup,
            observers: observers,
            outputSleep: { await settlement.sleep(for: $0) }
        )
        defer { model.stop() }

        model.start()
        let observer = observers.observers[0]
        observer.emit(.success(initialOutput))
        try #require(await waitUntil { engine.startCalls.count == 1 })
        try #require(
            engine.waitUntilBlocked(
                .start(outputUID: initialOutput.uid),
                timeout: .now() + 1
            ))

        settlement.hold()
        lookup.result = .success(changedOutput)
        observer.emit(.success(changedOutput))
        try #require(
            await waitUntil {
                settlement.waitCount == 1 && model.lifecycleState == .stopped && !model.isRunning
                    && model.statusMessage == "Audio output format changed; rebuilding..."
            })
        engine.unblock(.start(outputUID: initialOutput.uid))
        try #require(await waitUntil { engine.stopCallCount == 1 })

        #expect(engine.startCalls.count == 1)
        #expect(engine.events == ["start:\(initialOutput.uid)", "stop"])
        #expect(engine.holdsProcessingMute)

        settlement.release()
        try #require(
            await waitUntil {
                model.lifecycleState == .running && engine.startCalls.count == 2
                    && model.currentOutputSampleRate == changedOutput.nominalSampleRate
            })
        #expect(engine.startCalls.map(\.output) == [initialOutput, changedOutput])
        #expect(
            engine.events == [
                "start:\(initialOutput.uid)",
                "stop",
                "start:\(changedOutput.uid)",
            ])
    }

    @Test
    func returningToOriginalFormatAfterTransitionStopStillRebuilds() async throws {
        let runningOutput = makeOutput(
            uid: "same-output",
            name: "USB DAC",
            id: 200,
            nominalSampleRate: 44_100
        )
        let transientOutput = makeOutput(
            uid: runningOutput.uid,
            name: runningOutput.name,
            id: runningOutput.id,
            nominalSampleRate: 48_000
        )
        let settlement = OutputSettlementGate()
        defer { settlement.release() }
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(runningOutput))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            lookup: lookup,
            observers: observers,
            outputSleep: { await settlement.sleep(for: $0) }
        )

        let observer = await startOnOutput(runningOutput, model: model, engine: engine, observers: observers)

        settlement.hold()
        lookup.result = .success(transientOutput)
        observer.emit(.success(transientOutput))
        try #require(
            await waitUntil {
                engine.stopCallCount == 1 && settlement.waitCount == 1
            })

        lookup.result = .success(runningOutput)
        observer.emit(.success(runningOutput))
        try #require(await waitUntil { settlement.waitCount == 2 })
        settlement.release()
        await waitUntil {
            engine.startCalls.count == 2 && model.lifecycleState == .running
        }

        #expect(engine.startCalls.map(\.output) == [runningOutput, runningOutput])
        #expect(engine.resumeOutputCallCount == 0)
        #expect(
            engine.events == [
                "start:\(runningOutput.uid)",
                "stop",
                "start:\(runningOutput.uid)",
            ])
        #expect(model.lifecycleState == .running)
    }

    @Test
    func returningToRunningOutputBeforeSettlementCancelsPendingRebuild() async {
        let runningOutput = makeOutput(uid: "running-output", name: "USB DAC", id: 200)
        let transientOutput = makeOutput(uid: "transient-output", name: "Display", id: 300)
        let (model, engine, lookup, observers) = makeRouteModel(output: runningOutput, outputDelay: .seconds(1))

        let observer = await startOnOutput(runningOutput, model: model, engine: engine, observers: observers)

        lookup.result = .success(transientOutput)
        observer.emit(.success(transientOutput))
        await waitUntil {
            model.statusMessage == "Audio output changed; rebuilding..."
        }

        lookup.result = .success(runningOutput)
        observer.emit(.success(runningOutput))
        await waitUntil {
            engine.resumeOutputCallCount == 1
        }
        try? await Task.sleep(for: .milliseconds(1_100))

        #expect(engine.startCalls.map(\.output) == [runningOutput])
        #expect(engine.events == ["start:\(runningOutput.uid)", "mute", "resume"])
        #expect(model.lifecycleState == .running)
    }

    @Test
    func revertingUnmutedBufferChangeDoesNotReprimePlayback() async {
        let runningOutput = makeOutput(
            uid: "running-output",
            name: "USB DAC",
            id: 200,
            bufferFrameSize: 256
        )
        let transientOutput = makeOutput(
            uid: runningOutput.uid,
            name: runningOutput.name,
            id: runningOutput.id,
            bufferFrameSize: 512
        )
        let (model, engine, lookup, observers) = makeRouteModel(output: runningOutput, outputDelay: .seconds(1))

        let observer = await startOnOutput(runningOutput, model: model, engine: engine, observers: observers)

        lookup.result = .success(transientOutput)
        observer.emit(.success(transientOutput))
        await settleAsyncWork()
        lookup.result = .success(runningOutput)
        observer.emit(.success(runningOutput))
        try? await Task.sleep(for: .milliseconds(1_100))

        #expect(engine.startCalls.map(\.output) == [runningOutput])
        #expect(engine.muteOutputCallCount == 0)
        #expect(engine.resumeOutputCallCount == 0)
        #expect(engine.events == ["start:\(runningOutput.uid)"])
        #expect(model.lifecycleState == .running)
    }

    @Test
    func redundantRunningOutputNotificationDoesNotMuteOrRebuild() async {
        let output = makeOutput(
            uid: "stable-output",
            name: "USB DAC",
            id: 201,
            nominalSampleRate: 48_000,
            bufferFrameSize: 512
        )
        let (model, engine, _, observers) = makeRouteModel(output: output)

        let observer = await startOnOutput(output, model: model, engine: engine, observers: observers)

        observer.emit(.success(output))
        await settleAsyncWork()

        #expect(engine.muteOutputCallCount == 0)
        #expect(engine.startCalls.map(\.output) == [output])
        #expect(model.lifecycleState == .running)
    }

    @Test
    func physicalBufferChangeRebuildsWithoutMutingBeforeSettlement() async {
        let initialOutput = makeOutput(
            uid: "buffer-change-output",
            name: "USB DAC",
            id: 202,
            nominalSampleRate: 48_000,
            bufferFrameSize: 256
        )
        let changedOutput = makeOutput(
            uid: "buffer-change-output",
            name: "USB DAC",
            id: 202,
            nominalSampleRate: 48_000,
            bufferFrameSize: 512
        )
        let (model, engine, lookup, observers) = makeRouteModel(output: initialOutput)

        let observer = await startOnOutput(initialOutput, model: model, engine: engine, observers: observers)

        lookup.result = .success(changedOutput)
        observer.emit(.success(changedOutput))
        await waitUntil {
            engine.startCalls.count == 2
        }

        #expect(engine.muteOutputCallCount == 0)
        #expect(engine.startCalls.map(\.output) == [initialOutput, changedOutput])
        #expect(model.currentOutputBufferFrameSize == changedOutput.bufferFrameSize)
    }

    @Test
    func settingsSnapshotDoesNotSubstituteAnUnknownDSPRate() {
        let output = makeOutput(
            uid: "converted-output",
            name: "Bluetooth headset",
            nominalSampleRate: 24_000
        )
        let model = makeModel(engine: FakeAudioEngine())
        model.currentOutputUID = output.uid
        model.currentOutputSampleRate = output.nominalSampleRate

        let snapshot = model.settingsSnapshot()

        #expect(snapshot.currentOutputSampleRate == 24_000)
        #expect(snapshot.currentProcessingSampleRate == 0)
    }

    @Test
    func settingsSnapshotDoesNotAssociateAStaleRuntimeWithANewRoute() {
        let oldOutput = makeOutput(
            uid: "old-output",
            name: "Speakers",
            nominalSampleRate: 48_000
        )
        let newOutput = makeOutput(
            uid: "new-output",
            name: "Bluetooth headset",
            nominalSampleRate: 24_000
        )
        let engine = FakeAudioEngine()
        engine.state = .running(output: oldOutput)
        let model = makeModel(engine: engine)
        model.currentOutputUID = newOutput.uid
        model.currentOutputSampleRate = newOutput.nominalSampleRate

        #expect(model.settingsSnapshot().currentProcessingSampleRate == 0)
    }

    @Test
    func mismatchedHeadsetImpulseResponseRemainsMutedAcrossRetries() async throws {
        let fallback = makeProfile(name: "Fallback")
        let impulse = makeImpulseResponseProfile(name: "Cold Route IR", sampleRate: 48_000)
        let output = makeOutput(
            uid: "cold-ir-output",
            name: "Bluetooth headset",
            nominalSampleRate: 24_000,
            transportType: kAudioDeviceTransportTypeBluetooth
        )
        let store = makeMappedStore(fallback: fallback, assigning: impulse, to: output)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)

        model.start()
        observers.observers[0].emit(.success(output))
        await waitUntil {
            model.currentOutputUID == output.uid
                && model.lifecycleState == .stopped
                && model.statusMessage.contains(impulse.name)
        }

        await waitUntil { engine.holdsProcessingMute }
        #expect(engine.holdsProcessingMute)
        #expect(!model.isRunning)
        #expect(engine.startCalls.isEmpty)
        #expect(model.profileStore.outputMappings == store.outputMappings)
        #expect(model.statusMessage.contains("24"))

        model.retryAudioEngine()
        await settleAsyncWork()

        #expect(engine.startCalls.isEmpty)
        #expect(model.lifecycleState == .stopped)
        #expect(model.statusMessage.contains("24"))

        try model.apply(profile: fallback)
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 1
        }

        #expect(throws: SettingsCommandFailure.self) { try model.apply(profile: impulse) }
        #expect(model.activeProfile == fallback)
    }

    @Test
    func stopThenImmediateRestartEnqueuesStopBeforeNewStart() async {
        let output = makeOutput(uid: "restart-output", name: "Restart Output")
        let (model, engine, _, observers) = makeRouteModel(output: output)

        await startOnOutput(output, model: model, engine: engine, observers: observers)

        model.stop()
        model.start()
        observers.observers.last?.emit(.success(output))

        await waitUntil {
            engine.stopCallCount == 1
                && engine.startCalls.count == 2
                && model.lifecycleState == .running
        }

        #expect(engine.events == ["start:\(output.uid)", "stop", "start:\(output.uid)"])
        #expect(model.lifecycleState == .running)
    }

    @Test
    func staleAsyncStartCompletionDoesNotReplaceNewerRouteSwitch() async {
        let firstOutput = makeOutput(uid: "first-output", name: "First Output", id: 200)
        let secondOutput = makeOutput(uid: "second-output", name: "Second Output", id: 300)
        let engine = FakeAudioEngine()
        engine.block(.start(outputUID: firstOutput.uid))
        let lookup = FakeDefaultOutputLookup(.success(firstOutput))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            lookup: lookup,
            observers: observers,
            outputDelay: .zero
        )

        model.start()
        let observer = observers.observers[0]
        observer.emit(.success(firstOutput))
        await waitUntil {
            engine.startCalls.count == 1
        }
        #expect(engine.waitUntilBlocked(.start(outputUID: firstOutput.uid), timeout: .now() + 1))

        lookup.result = .success(secondOutput)
        observer.emit(.success(secondOutput))
        engine.unblock(.start(outputUID: firstOutput.uid))
        await waitUntil {
            model.lifecycleState == .running
                && model.currentOutputUID == secondOutput.uid
                && engine.state == .running(output: secondOutput)
                && model.statusMessage
                    == localized(
                        "Processing \(secondOutput.name) with \(model.activeProfile.name)"
                    )
        }

        #expect(model.currentOutputUID == secondOutput.uid)
        #expect(model.currentOutputName == secondOutput.name)
        #expect(model.statusMessage == localized("Processing \(secondOutput.name) with \(model.activeProfile.name)"))
        #expect(engine.handbackCount == 0)

        try? await Task.sleep(for: .milliseconds(120))
        #expect(engine.state == .running(output: secondOutput))
    }

    @Test
    func userStopDuringSlowStartCleansUpAfterCancelledStartFinishes() async {
        let output = makeOutput(uid: "slow-start-output", name: "Slow Start Output", id: 200)
        let engine = FakeAudioEngine()
        engine.block(.start(outputUID: output.uid))
        let lookup = FakeDefaultOutputLookup(.success(output))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            lookup: lookup,
            observers: observers,
            outputDelay: .zero
        )

        model.start()
        observers.observers[0].emit(.success(output))
        await waitUntil {
            engine.startCalls.count == 1
        }
        #expect(engine.waitUntilBlocked(.start(outputUID: output.uid), timeout: .now() + 1))

        model.stop()
        engine.unblock(.start(outputUID: output.uid))

        await waitUntil {
            engine.stopCallCount == 2
        }

        #expect(engine.stopCallCount == 2)
        #expect(engine.state == .stopped)
        #expect(!model.isRunning)
        #expect(model.lifecycleState == .stopped)
    }

    @Test
    func staleObserverCallbackAfterStopAndRestartIsIgnored() async {
        let staleOutput = makeOutput(uid: "stale-output", name: "Stale Output")
        let liveOutput = makeOutput(uid: "live-output", name: "Live Output")
        let (model, engine, lookup, observers) = makeRouteModel(output: liveOutput)

        model.start()
        let firstObserver = observers.observers[0]
        model.stop()
        model.start()
        let secondObserver = observers.observers[1]

        firstObserver.emit(.success(staleOutput))
        await settleAsyncWork()

        #expect(engine.startCalls.isEmpty)
        #expect(lookup.defaultOutputCalls == 0)

        secondObserver.emit(.success(liveOutput))
        await waitUntil {
            engine.startCalls.map(\.output) == [liveOutput]
                && model.currentOutputUID == liveOutput.uid
                && model.lifecycleState == .running
        }

        #expect(engine.startCalls.map(\.output) == [liveOutput])
        #expect(model.currentOutputUID == liveOutput.uid)
        #expect(model.lifecycleState == .running)
    }

    @Test
    func pendingDebounceIsCancelledByStop() async {
        let output = makeOutput(uid: "delayed-output", name: "Delayed Output")
        let (model, engine, lookup, observers) = makeRouteModel(output: output, outputDelay: .milliseconds(80))

        model.start()
        observers.observers[0].emit(.success(output))
        model.stop()
        try? await Task.sleep(for: .milliseconds(120))

        #expect(engine.startCalls.isEmpty)
        #expect(lookup.defaultOutputCalls == 0)
        #expect(model.lifecycleState == .stopped)
    }

    @Test
    func sleepAndWakeCreateAFreshObserverGeneration() async {
        let output = makeOutput(uid: "wake-output", name: "Wake Output")
        let fallback = makeProfile(name: "Fallback")
        let store = ProfileStore(profiles: [fallback], fallbackProfileID: fallback.id)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store, wakeDelay: .zero)

        model.retryAudioEngine()
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 1
        }
        model.start()
        let preSleepObserver = observers.observers[0]

        model.handleWillSleep()
        #expect(model.lifecycleState == .sleeping)

        model.handleDidWake()
        await waitUntil {
            observers.observers.count == 2
        }
        #expect(model.lifecycleState == .waking)
        #expect(observers.observers.count == 2)

        preSleepObserver.emit(.success(output))
        await settleAsyncWork()
        #expect(engine.startCalls.count == 1)

        observers.observers[1].emit(.success(output))
        await waitUntil {
            engine.startCalls.count == 2 && model.lifecycleState == .running
        }
        #expect(engine.startCalls.count == 2)
        #expect(model.lifecycleState == .running)
    }

    @Test
    func exhaustedWakeReconnectRequiresAnExplicitRetry() async throws {
        let output = makeOutput(uid: "exhausted", name: "Exhausted")
        let (model, engine, lookup, observers) = makeRouteModel(output: output, wakeDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.isRunning })
        model.handleWillSleep()
        model.handleDidWake()
        try #require(await waitUntil { observers.observers.count == 2 })
        let wakeObserver = observers.observers[1]
        lookup.result = .failure(TestAudioError.defaultOutputUnavailable)
        for attempt in 1...12 {
            try #require(await waitUntil { wakeObserver.startCalls.count == attempt })
            wakeObserver.emit(.failure(TestAudioError.defaultOutputUnavailable))
        }
        try #require(await waitUntil { model.lifecycleState == .stopped && engine.holdsProcessingMute })
        let next = makeOutput(uid: "reconnected", name: "Reconnected")
        lookup.result = .success(next)
        model.handleDidWake()
        wakeObserver.emit(.success(next))
        try #require(await waitUntil { model.currentOutputUID == next.uid })
        #expect(engine.startCalls.count == 1)
        #expect(wakeObserver.startCalls.count == 12)
        model.retryAudioEngine()
        wakeObserver.emit(.success(next))
        try #require(await waitUntil { model.isRunning })
        #expect(engine.startCalls.map(\.output) == [output, next])
        model.stop()
    }

    @Test
    func wakeReconnectRetriesAfterTransientOutputFailure() async {
        let output = makeOutput(uid: "wake-retry-output", name: "Wake Retry Output")
        let (model, engine, lookup, observers) = makeRouteModel(output: output, wakeDelay: .zero)

        model.retryAudioEngine()
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 1
        }
        model.start()
        model.handleWillSleep()
        model.handleDidWake()
        await waitUntil {
            observers.observers.count == 2 && observers.observers[1].startCalls.count == 1
        }

        let wakeObserver = observers.observers[1]
        lookup.result = .failure(TestAudioError.defaultOutputUnavailable)
        wakeObserver.emit(.failure(TestAudioError.defaultOutputUnavailable))
        await waitUntil {
            wakeObserver.startCalls.count == 2 && model.lifecycleState == .waking
        }
        lookup.result = .success(output)
        wakeObserver.emit(.success(output))
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 2
        }

        #expect(model.lifecycleState == .running)
        #expect(model.isRunning)
        #expect(engine.startCalls.map(\.output) == [output, output])
    }

    @Test
    func repeatedWakeNotificationKeepsThePendingReconnectBudget() async {
        let output = makeOutput(uid: "late-session-wake-output", name: "Late Session Wake Output")
        let (model, engine, _, observers) = makeRouteModel(output: output, wakeDelay: .zero)

        await startOnOutput(output, model: model, engine: engine, observers: observers)

        model.handleWillSleep()
        model.handleDidWake()
        await waitUntil {
            observers.observers.count == 2 && observers.observers[1].startCalls == [true]
        }

        model.handleDidWake()
        await settleAsyncWork()
        #expect(observers.observers[1].startCalls == [true])

        observers.observers[1].emit(.success(output))
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 2
        }

        #expect(model.isRunning)
        #expect(model.statusMessage == localized("Processing \(output.name) with \(model.activeProfile.name)"))
    }

    @Test
    func repeatedSleepWakeCyclesCreateFreshObserversAndReconnect() async {
        let output = makeOutput(uid: "repeated-wake-output", name: "Repeated Wake Output")
        let (model, engine, _, observers) = makeRouteModel(output: output, wakeDelay: .zero)

        await startOnOutput(output, model: model, engine: engine, observers: observers)

        model.handleWillSleep()
        model.handleDidWake()
        await waitUntil {
            observers.observers.count == 2 && observers.observers[1].startCalls == [true]
        }
        observers.observers[1].emit(.success(output))
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 2
        }

        model.handleWillSleep()
        model.handleDidWake()
        await waitUntil {
            observers.observers.count == 3 && observers.observers[2].startCalls == [true]
        }
        observers.observers[1].emit(.success(output))
        await settleAsyncWork()
        #expect(engine.startCalls.count == 2)

        observers.observers[2].emit(.success(output))
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 3
        }

        #expect(observers.observers[0].stopCallCount == 1)
        #expect(observers.observers[1].stopCallCount == 1)
        #expect(model.isRunning)
        #expect(model.statusMessage == localized("Processing \(output.name) with \(model.activeProfile.name)"))
    }

    @Test
    func sleepDuringPendingWakeReconnectPreservesResumeIntent() async {
        let output = makeOutput(uid: "nested-sleep-output", name: "Nested Sleep Output")
        let (model, engine, _, observers) = makeRouteModel(output: output, wakeDelay: .zero)

        await startOnOutput(output, model: model, engine: engine, observers: observers)

        model.handleWillSleep()
        model.handleDidWake()
        await waitUntil {
            observers.observers.count == 2 && observers.observers[1].startCalls == [true]
        }

        model.handleWillSleep()
        model.handleDidWake()
        await waitUntil {
            observers.observers.count == 3 && observers.observers[2].startCalls == [true]
        }

        observers.observers[2].emit(.success(output))
        await waitUntil {
            model.lifecycleState == .running && engine.startCalls.count == 2
        }

        #expect(model.isRunning)
        #expect(model.statusMessage == localized("Processing \(output.name) with \(model.activeProfile.name)"))
    }

    @Test
    func wakeAfterStoppedSleepClearsPausedStatus() {
        let model = makeModel()

        model.handleWillSleep()
        #expect(model.lifecycleState == .sleeping)
        #expect(model.statusMessage == localized("Paused for system sleep"))

        model.handleDidWake()

        #expect(model.lifecycleState == .stopped)
        #expect(!model.isRunning)
        #expect(model.statusMessage == localized("Stopped"))
    }

    @Test
    func wakeNotificationDoesNotRebuildAnAlreadyRunningOutput() async {
        let output = makeOutput(uid: "unlock-output", name: "Unlock Output")
        let (model, engine, lookup, observers) = makeRouteModel(output: output, wakeDelay: .zero)

        let observer = await startOnOutput(output, model: model, engine: engine, observers: observers)
        let lookupCallsBeforeActivation = lookup.defaultOutputCalls

        model.handleDidWake()
        await settleAsyncWork()

        #expect(engine.muteOutputCallCount == 0)
        #expect(model.lifecycleState == .running)
        #expect(observer.startCalls == [true])
        #expect(observers.observers.count == 1)
        #expect(engine.startCalls.map(\.output) == [output])
        #expect(lookup.defaultOutputCalls == lookupCallsBeforeActivation)
        #expect(model.isRunning)
    }

    @Test
    func wakingProfileActionsUpdateStateWithoutDirectEngineMutation() async throws {
        let output = makeOutput(uid: "waking-profile-output", name: "Waking Profile Output")
        let fallback = makeProfile(name: "Fallback")
        let applied = makeProfile(name: "Applied During Wake")
        let mapped = makeProfile(name: "Mapped During Wake")
        let store = ProfileStore(
            profiles: [fallback, applied, mapped],
            fallbackProfileID: fallback.id
        )
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store, wakeDelay: .zero)

        await startOnOutput(output, model: model, engine: engine, observers: observers)

        engine.block(.start(outputUID: output.uid))
        model.handleWillSleep()
        model.handleDidWake()
        await waitUntil {
            observers.observers.count == 2 && observers.observers[1].startCalls == [true]
        }
        observers.observers[1].emit(.success(output))
        await waitUntil {
            model.lifecycleState == .waking && engine.startCalls.count == 2
        }
        #expect(engine.waitUntilBlocked(.start(outputUID: output.uid), timeout: .now() + 1))

        try model.apply(profile: applied)
        try model.useForCurrentOutput(profile: mapped)
        model.setBypass(true)

        #expect(model.lifecycleState == .stopped)
        #expect(model.activeProfile.id == mapped.id)
        #expect(model.isGloballyBypassed)
        #expect(!model.activeProfile.isBypassed)
        #expect(engine.updateCalls.isEmpty)
        #expect(engine.updateDSPCalls.isEmpty)
        #expect(model.profileStore.profile(forOutputUID: output.uid).id == mapped.id)

        engine.unblock(.start(outputUID: output.uid))
        await waitUntil {
            engine.stopCallCount == 1
        }

        #expect(!model.isRunning)
        #expect(model.lifecycleState == .stopped)
        #expect(model.statusMessage == localized("Equalizer is off"))
    }

    @Test
    func userStoppedEngineBeforeSleepDoesNotReconnectOnWake() async throws {
        let output = makeOutput(uid: "stopped-before-sleep-output", name: "Stopped Before Sleep Output")
        let (model, engine, _, observers) = makeRouteModel(output: output, wakeDelay: .zero)

        let observer = await startOnOutput(output, model: model, engine: engine, observers: observers)

        model.stop()
        model.handleWillSleep()
        model.handleDidWake()
        try #require(await waitUntil { observer.stopCallCount == 1 && engine.state == .stopped })

        #expect(engine.startCalls.map(\.output) == [output])
        #expect(observers.observers.count == 1)
        #expect(observer.startCalls == [true])
        #expect(!engine.holdsProcessingMute)
        #expect(model.processingWasStopped)
        #expect(!model.isRunning)
        #expect(model.lifecycleState == .stopped)
        #expect(model.statusMessage == localized("Stopped"))
    }

    @Test
    func disableDuringStartupSurvivesSleepAndProfileEdits() async throws {
        let output = makeOutput(uid: "stopped-during-start", name: "USB")
        let engine = FakeAudioEngine()
        engine.block(.start(outputUID: output.uid))
        defer { engine.unblock(.start(outputUID: output.uid)) }
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine, lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers, outputDelay: .zero, wakeDelay: .zero
        )
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { engine.holdsProcessingMute })
        model.stop()
        model.handleWillSleep()
        model.handleDidWake()
        engine.unblock(.start(outputUID: output.uid))
        try #require(await waitUntil { !engine.holdsProcessingMute })
        let edited = makeProfile(name: "Saved while disabled")
        try model.apply(profile: edited)
        await settleAsyncWork()
        #expect(model.activeProfile == edited)
        #expect(model.processingWasStopped)
        #expect(observers.observers.count == 1)
        #expect(engine.startCalls.count == 1)
        #expect(!model.engineIsHoldingMute)
    }

    @Test
    func cleanupForTerminationIsTerminal() async {
        let output = makeOutput(uid: "terminal-output", name: "Terminal Output")
        let (model, engine, lookup, observers) = makeRouteModel(output: output)

        model.start()
        let observer = observers.observers[0]
        await model.cleanupForTerminationAndWait()
        model.start()
        model.retryAudioEngine()
        observer.emit(.success(output))
        await settleAsyncWork()

        #expect(model.lifecycleState == .terminating)
        #expect(!model.isRunning)
        #expect(engine.startCalls.isEmpty)
        #expect(lookup.defaultOutputCalls == 0)
    }

    @Test
    func settingsCreateProfileCommandUpdatesTheLibrary() async throws {
        let model = makeModel()
        let initialCount = model.profileStore.profiles.count

        let response = try await model.performSettingsCommand(.createProfile(.parametric))

        #expect(response.snapshot == nil)
        let snapshot = model.settingsSnapshot()
        #expect(snapshot.profiles.count == initialCount + 1)
        #expect(snapshot.draftProfile.mode == .parametric)
        #expect(snapshot.selectedProfileID == snapshot.draftProfile.id)
    }

    @Test
    func settingsApplyProfileCommandRejectsInvalidProfile() async throws {
        let model = makeModel()
        var invalid = model.activeProfile
        invalid.name = "   "

        await #expect(throws: ProfileStoreValidationError.self) {
            _ = try await model.performSettingsCommand(.applyProfile(invalid))
        }
    }

    @Test
    func settingsApplyProfileRejectsDisabledFilterOverloadWithoutMutation() async throws {
        let model = makeModel()
        let initialStore = model.profileStore
        let initialActiveProfile = model.activeProfile
        var overloaded = model.activeProfile
        overloaded.filters = (0...ProfilePersistence.maxFiltersPerChannel).map {
            EQFilter(kind: .peak, frequency: Double($0 + 1), gainDB: 0, q: 1, isEnabled: false)
        }

        await #expect(
            throws: ProfileStoreValidationError.tooManyFilters(
                profileID: overloaded.id,
                channel: "linked",
                count: ProfilePersistence.maxFiltersPerChannel + 1,
                maximum: ProfilePersistence.maxFiltersPerChannel
            )
        ) {
            _ = try await model.performSettingsCommand(.applyProfile(overloaded))
        }

        #expect(model.profileStore == initialStore)
        #expect(model.activeProfile == initialActiveProfile)
    }

    @Test
    func settingsCreateProfileAtLimitThrowsWithoutMutation() async throws {
        let store = makeStore(profileCount: ProfilePersistence.profileCountRange.upperBound)
        let model = makeModel(store: store)
        let initialSelection = model.selectedProfileID

        await #expect(
            throws: ProfileStoreValidationError.invalidProfileCount(
                count: ProfilePersistence.profileCountRange.upperBound + 1,
                allowed: ProfilePersistence.profileCountRange
            )
        ) {
            _ = try await model.performSettingsCommand(.createProfile(.parametric))
        }

        #expect(model.profileStore == store)
        #expect(model.selectedProfileID == initialSelection)
    }

    @Test
    func applyingSavedFallbackEditChangesTheBankWithoutResavingTheLibrary() async throws {
        let active = makeProfile(name: "Profile")
        let engine = FakeAudioEngine()
        let output = makeOutput()
        let observers = FakeDefaultOutputObserverFactory()
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let model = makeModel(
            store: ProfileStore(profiles: [active], fallbackProfileID: active.id), storeURL: storeURL,
            engine: engine, lookup: FakeDefaultOutputLookup(.success(output)), observers: observers,
            saveDelay: .seconds(60), outputDelay: .zero
        )
        model.start()
        observers.observers[0].emit(.success(output))
        #expect(await waitUntil { model.isRunning })
        var saved = active
        saved.preampDB = -9
        try storeEditedProfile(saved, in: model)
        #expect(!model.settingsSnapshot().activeProfileMatchesLibrary)
        #expect(await model.flushStoreBeforeQuit())
        let timestamp = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: storeURL.path)
        _ = try await model.performSettingsCommand(.applyProfile(saved))
        #expect(engine.updateDSPCalls.last == saved)
        #expect(model.settingsSnapshot().activeProfileMatchesLibrary)
        #expect(await model.flushStoreBeforeQuit())
        let attributes = try FileManager.default.attributesOfItem(atPath: storeURL.path)
        #expect(attributes[.modificationDate] as? Date == timestamp)
        model.stop()
    }

    @Test
    func settingsCanRestoreDirectPlaybackAfterMutedFailure() async throws {
        let output = makeOutput()
        let engine = FakeAudioEngine()
        engine.startError = TestAudioError.startFailed
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine, lookup: FakeDefaultOutputLookup(.success(output)), observers: observers, outputDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.settingsSnapshot().offersPlaybackHandback })
        _ = try await model.performSettingsCommand(.retryAudioEngine)
        _ = try await model.performSettingsCommand(.playWithoutEQ)
        try #require(await waitUntil { !engine.holdsProcessingMute })
        #expect(model.isGloballyBypassed)
        #expect(model.settingsSnapshot().equalizer == .off)
        #expect(model.settingsSnapshot().currentOutputUID == output.uid)
        #expect(!model.settingsSnapshot().offersPlaybackHandback)
    }

    @Test(arguments: [false, true])
    func delayedAssignmentYieldsToANewerProfileCommand(applyEdit: Bool) async throws {
        let first = makeProfile(name: "First")
        let second = makeProfile(name: "Second")
        let output = makeOutput()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            store: ProfileStore(profiles: [first, second], fallbackProfileID: first.id),
            lookup: lookup, observers: observers, outputDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.isRunning })

        let gate = OutputSettlementGate()
        gate.hold()
        lookup.blockNextLookup(gate)
        defer { gate.release() }
        var draft = first
        draft.preampDB = -3
        let pending = Task {
            try await model.performSettingsCommand(.useProfileForCurrentOutput(draft, outputUID: output.uid))
        }
        try #require(await waitUntil { gate.waitCount > 0 })
        if applyEdit {
            var newer = first
            newer.preampDB = -6
            _ = try await model.performSettingsCommand(.applyProfile(newer))
        } else {
            _ = try await model.performSettingsCommand(
                .setOutputAssignment(outputUID: output.uid, profileID: second.id))
        }
        gate.release()
        await #expect(throws: SettingsCommandFailure.self) { try await pending.value }
        if applyEdit {
            #expect(model.activeProfile.preampDB == -6)
            #expect(try model.savedProfile(first.id).preampDB == -6)
            #expect(model.currentOutputMappedProfileID == nil)
        } else {
            #expect(model.activeProfile == second)
            #expect(model.currentOutputMappedProfileID == second.id)
        }
    }

    @Test
    func returningToTheStartingOutputUpdatesOpenSettings() async throws {
        let output = makeOutput()
        var transientOutput = output
        transientOutput.id += 1
        let engine = FakeAudioEngine()
        let start = FakeAudioEngine.Operation.start(outputUID: output.uid)
        let lookup = FakeDefaultOutputLookup(.success(output))
        let observers = FakeDefaultOutputObserverFactory()
        let settlement = OutputSettlementGate()
        let model = makeModel(
            engine: engine, lookup: lookup, observers: observers,
            outputSleep: { await settlement.sleep(for: $0) })
        defer {
            engine.unblock(start)
            settlement.release()
            model.stop()
        }
        engine.block(start)
        model.inProcessSettingsDidAppear()
        let settings = try #require(model.fallbackEditor)
        model.start()
        let observer = try #require(observers.observers.first)
        observer.emit(.success(output), reason: .initial)
        try #require(await waitUntil { engine.startCalls.count == 1 })
        try #require(settings.snapshot.currentOutputUID == output.uid)

        settlement.hold()
        lookup.result = .success(transientOutput)
        observer.emit(lookup.result, reason: .defaultOutputDevice)
        try #require(await waitUntil { settlement.waitCount == 1 && settings.snapshot.currentOutputUID.isEmpty })
        lookup.result = .success(output)
        observer.emit(lookup.result, reason: .defaultOutputDevice)
        try #require(await waitUntil { model.settingsSnapshot().currentOutputUID == output.uid })
        #expect(settings.snapshot.currentOutputUID == output.uid)
        #expect(!model.isRunning)
    }

    @Test
    func enablingDuringWakeRestoresTheCurrentOutputInOpenSettings() async throws {
        let output = makeOutput()
        let (model, engine, _, observers) = makeRouteModel(output: output, wakeDelay: .zero)
        let start = FakeAudioEngine.Operation.start(outputUID: output.uid)
        defer {
            engine.unblock(start)
            model.stop()
        }
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        model.inProcessSettingsDidAppear()
        let settings = try #require(model.fallbackEditor)
        model.handleWillSleep()
        try #require(settings.snapshot.currentOutputUID.isEmpty)
        model.handleDidWake()
        try #require(await waitUntil { observers.observers.count == 2 && model.defaultOutputListenerIsRegistered })
        let observer = observers.observers[1]
        _ = try await model.performSettingsCommand(.setEqualizerEnabled(false))
        try #require(await waitUntil { !engine.holdsProcessingMute })
        engine.block(start)
        model.menuProcessingEnabled = true
        let revision = settings.profileSnapshotRevision
        try #require(await waitUntil { engine.startCalls.count == 2 && settings.profileSnapshotRevision > revision })
        try #require(settings.snapshot.currentOutputUID.isEmpty)
        observer.emit(.success(output), reason: .defaultOutputDevice)
        try #require(await waitUntil { model.settingsSnapshot().currentOutputUID == output.uid })
        #expect(settings.snapshot.currentOutputUID == output.uid)
        #expect(!model.isRunning)
    }

    @Test(arguments: [false, true])
    func unavailableOutputIsShownAsLastKnownUntilAnotherDeviceIsObserved(bypass: Bool) async throws {
        let speakers = makeOutput(uid: "speakers", name: "USB Speakers")
        let headset = makeOutput(uid: "headset", name: "Headphones", id: 401)
        let userProfile = makeProfile(name: "Room EQ")
        let otherProfile = makeProfile(name: "Headphones EQ")
        let store = makeMappedStore(fallback: otherProfile, assigning: userProfile, to: speakers)
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(speakers))
        let observers = FakeDefaultOutputObserverFactory()
        let settlement = OutputSettlementGate()
        defer { settlement.release() }
        let model = makeModel(
            store: store, engine: engine, lookup: lookup, observers: observers,
            outputSleep: { await settlement.sleep(for: $0) })
        let observer = await startOnOutput(speakers, model: model, engine: engine, observers: observers)
        model.inProcessSettingsDidAppear()
        let settings = try #require(model.fallbackEditor)
        if bypass {
            _ = try await model.performSettingsCommand(.setEqualizerEnabled(false))
            try #require(await waitUntil { !engine.holdsProcessingMute })
        }
        try #require(settings.snapshot.currentOutputUID == speakers.uid)

        settlement.hold()
        lookup.result = .failure(AudioDeviceAvailabilityError.noDefaultOutput)
        observer.emit(lookup.result, reason: .deviceAlive)
        try #require(await waitUntil { settlement.waitCount == 1 })
        #expect(settings.snapshot.currentOutputUID.isEmpty)
        settlement.release()
        try #require(await waitUntil { settings.snapshot.statusMessage.contains("Default output unavailable") })
        #expect(settings.snapshot.currentOutputName == speakers.name)
        #expect(settings.snapshot.currentOutputUID.isEmpty)
        #expect(settings.snapshot.currentOutputMappedProfileID == userProfile.id)
        let support = model.supportSnapshot()
        #expect(support.currentOutputUID == speakers.uid)
        #expect(support.currentOutputMappedProfileID == userProfile.id)
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(
                .setOutputAssignment(outputUID: speakers.uid, profileID: otherProfile.id))
        }
        #expect(model.profileStore == store)

        lookup.result = .success(headset)
        observer.emit(lookup.result, reason: .defaultOutputDevice)
        try #require(await waitUntil { settings.snapshot.currentOutputUID == headset.uid })
        #expect(settings.snapshot.activeProfileID == otherProfile.id)
        #expect(settings.snapshot.currentOutputMappedProfileID == nil)
        if bypass {
            #expect(engine.startCalls.count == 1)
        } else {
            try #require(await waitUntil { settings.snapshot.aggregateBuffer.isAvailable })
            #expect(engine.startCalls.last?.profile == otherProfile)
        }
        model.stop()
    }

    @Test
    func outputAssignmentUsesSavedProfilesAndCanReturnToFallback() async throws {
        let first = makeProfile(name: "First")
        let second = makeProfile(name: "Second")
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let observers = FakeDefaultOutputObserverFactory()
        let store = ProfileStore(profiles: [first, second], fallbackProfileID: first.id)
        let model = makeModel(
            store: store, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero)
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.isRunning })
        _ = try await model.performSettingsCommand(.setOutputAssignment(outputUID: output.uid, profileID: first.id))
        #expect(model.currentOutputMappedProfileID == first.id)
        _ = try await model.performSettingsCommand(.setOutputAssignment(outputUID: output.uid, profileID: nil))
        #expect(model.currentOutputMappedProfileID == nil)
        #expect(engine.updateDSPCalls.isEmpty)
        _ = try await model.performSettingsCommand(.setOutputAssignment(outputUID: output.uid, profileID: second.id))
        #expect(model.currentOutputMappedProfileID == second.id)
        #expect(model.activeProfile == second)
        var changedFormat = output
        changedFormat.nominalSampleRate = output.nominalSampleRate == 48_000 ? 44_100 : 48_000
        lookup.result = .success(changedFormat)
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.setOutputAssignment(outputUID: output.uid, profileID: nil))
        }
        #expect(model.currentOutputMappedProfileID == second.id)
        lookup.result = .failure(AudioDeviceAvailabilityError.noDefaultOutput)
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.setOutputAssignment(outputUID: output.uid, profileID: nil))
        }
        #expect(model.currentOutputMappedProfileID == second.id)
        lookup.result = .success(output)
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.setOutputAssignment(outputUID: "previous", profileID: nil))
        }
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.setFallbackProfile(UUID()))
        }
        #expect(model.currentOutputMappedProfileID == second.id)
        _ = try await model.performSettingsCommand(.setOutputAssignment(outputUID: output.uid, profileID: nil))
        #expect(model.currentOutputMappedProfileID == nil)
        #expect(model.activeProfile == first)
        _ = try await model.performSettingsCommand(.setFallbackProfile(second.id))
        #expect(model.selectedProfileID == first.id)
        #expect(model.activeProfile == first)
        #expect(model.profileStore.fallbackProfileID == second.id)
        #expect(model.profileStore.profiles == store.profiles)
        model.stop()
        #expect(model.settingsSnapshot().currentOutputUID.isEmpty)
        #expect(model.supportSnapshot().currentOutputUID == output.uid)
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.setOutputAssignment(outputUID: output.uid, profileID: first.id))
        }
        #expect(model.currentOutputMappedProfileID == nil)
    }

    @Test
    func settingsCopiesAndImportCollisionsFitCompleteGraphemesAroundGeneratedSuffixes() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let cluster = "👩🏽‍💻"
        let limit = ProfilePersistence.maxProfileNameUTF8Bytes
        let name = String(repeating: cluster, count: limit / cluster.utf8.count)
        #expect(name.utf8.count == limit)
        let source = makeProfile(name: name)
        try ProfilePersistence.save(ProfileStore(profiles: [source], fallbackProfileID: source.id), to: url)
        let model = makeModel(
            loadFromDisk: true, bypassDefaults: InMemoryBypassDefaults(bypassed: false), storeURL: url)
        let prefix = String(name.dropLast())

        _ = try await model.performSettingsCommand(.duplicateProfile(source.id))
        let first = model.draftProfile
        #expect(first.name == prefix + " Copy")
        #expect(first.id != source.id)
        _ = try await model.performSettingsCommand(.duplicateProfile(source.id))
        #expect(model.draftProfile.name == prefix + " Copy 2")
        _ = try await model.performSettingsCommand(.duplicateProfile(first.id))
        #expect(model.draftProfile.name == first.name + " Copy")

        _ = try await model.performSettingsCommand(.importParsedProfile(source))
        #expect(model.draftProfile.name == prefix + " 2")
        _ = try await model.performSettingsCommand(
            .importProfile(format: .autoEQ, name: name, text: "Filter 1: ON PK Fc 100 Hz Gain -1 dB Q 1"))
        #expect(model.draftProfile.name == prefix + " 3")
        #expect(model.profileStore.profiles.first == source)
        #expect(await model.flushStoreBeforeQuit())
        #expect(ProfilePersistence.load(from: url).store.profiles == model.profileStore.profiles)
    }

    @Test
    func settingsImportRejectsAnOverlongSpellingThatMatchesAStoredName() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let count = ProfilePersistence.maxProfileNameUTF8Bytes / 2
        let source = makeProfile(name: String(repeating: "é", count: count))
        let invalid = makeProfile(name: String(repeating: "e\u{301}", count: count))
        #expect(source.name == invalid.name)
        #expect(invalid.name.utf8.count > ProfilePersistence.maxProfileNameUTF8Bytes)
        let store = ProfileStore(profiles: [source], fallbackProfileID: source.id)
        let model = makeModel(store: store, bypassDefaults: InMemoryBypassDefaults(bypassed: false), storeURL: url)

        await #expect(throws: ProfileStoreValidationError.self) {
            _ = try await model.performSettingsCommand(.importParsedProfile(invalid))
        }
        #expect(model.profileStore == store)
    }

    @Test
    func settingsDuplicateUsesExplicitProfileID() async throws {
        let first = makeProfile(name: "First")
        let second = makeProfile(name: "Second")
        let store = ProfileStore(profiles: [first, second], fallbackProfileID: first.id)
        let model = makeModel(store: store)
        model.selectProfile(first.id)

        let response = try await model.performSettingsCommand(.duplicateProfile(second.id))

        #expect(response.snapshot == nil)
        let snapshot = model.settingsSnapshot()
        #expect(snapshot.profiles.count == 3)
        #expect(snapshot.draftProfile.name == "Second Copy")
        #expect(snapshot.draftProfile.id != second.id)
        #expect(snapshot.selectedProfileID == snapshot.draftProfile.id)
    }

    @Test
    func settingsDuplicateStaleIDThrowsWithoutDuplicatingSelectedProfile() async throws {
        let model = makeModel()
        let initialStore = model.profileStore

        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.duplicateProfile(UUID()))
        }

        #expect(model.profileStore == initialStore)
    }

    @Test
    func globalBypassPreservesTheSelectedDraftAndStopsEngine() async {
        let active = makeProfile(name: "Active")
        let draft = makeProfile(name: "Draft")
        let output = makeOutput(uid: "bypass-output", name: "Bypass Output")
        let store = ProfileStore(profiles: [active, draft], fallbackProfileID: active.id)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(store: store, engine: engine, observers: observers, outputDelay: .zero)

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        model.selectProfile(draft.id)

        model.setBypass(true)
        await waitUntil {
            engine.stopCallCount == 1
        }

        #expect(model.activeProfile.id == active.id)
        #expect(model.isGloballyBypassed)
        #expect(!model.activeProfile.isBypassed)
        #expect(model.selectedProfileID == draft.id)
        #expect(model.draftProfile.id == draft.id)
        #expect(!model.draftProfile.isBypassed)
        #expect(model.profileStore == store)
        #expect(model.profileStore.profiles.first { $0.id == draft.id }?.isBypassed == false)
        #expect(engine.updateDSPCalls.isEmpty)
        #expect(engine.stopCallCount == 1)
        #expect(!model.isRunning)
        #expect(model.lifecycleState == .stopped)
    }

    @Test
    func globalBypassPreservesTheActiveProfileAndStopsEngine() async {
        let active = makeProfile(name: "Active")
        let output = makeOutput(uid: "active-bypass-output", name: "Active Bypass Output")
        let store = ProfileStore(profiles: [active], fallbackProfileID: active.id)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(store: store, engine: engine, observers: observers, outputDelay: .zero)

        await startOnOutput(output, model: model, engine: engine, observers: observers)

        model.setBypass(true)
        await waitUntil {
            engine.stopCallCount == 1
        }

        #expect(model.activeProfile.id == active.id)
        #expect(model.isGloballyBypassed)
        #expect(!model.activeProfile.isBypassed)
        #expect(model.draftProfile.id == active.id)
        #expect(!model.draftProfile.isBypassed)
        #expect(model.profileStore == store)
        #expect(engine.updateDSPCalls.isEmpty)
        #expect(engine.stopCallCount == 1)
        #expect(!model.isRunning)
        #expect(model.lifecycleState == .stopped)
    }

    @Test
    func inaccessibleLibrarySurvivesEditsResetAndQuitAfterAccessReturns() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let store = ProfileStore(profiles: [makeProfile(name: "Room"), makeProfile(name: "Headphones")])
        try ProfilePersistence.save(store, to: url)
        let data = try Data(contentsOf: url)
        let directory = url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: directory.path)
        let model = makeModel(loadFromDisk: true, storeURL: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let protection = model.settingsSnapshot().profileStoreProtection
        #expect(protection.isProtected)
        #expect(protection.resetButtonTitle.isEmpty)
        #expect(!protection.canExportLibrary)
        #expect(throws: SettingsCommandFailure.self) { try model.makeLibraryBackup() }
        #expect(throws: SettingsCommandFailure.self) { try model.createProfile(kind: .parametric) }
        await #expect(throws: SettingsCommandFailure.self) { try await model.resetUnsupportedProfileStore() }
        #expect(await model.flushStoreBeforeQuit())
        #expect(try Data(contentsOf: url) == data)
        #expect(makeModel(loadFromDisk: true, storeURL: url).profileStore == store)
    }

    @Test
    func failedMigrationBackupAllowsExportAndKeepsTheOriginalReadOnly() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let profile = makeProfile(name: "Room")
        let older = ProfileStore(schemaVersion: 1, profiles: [profile], fallbackProfileID: profile.id)
        let original = try ProfilePersistence.encoder.encode(older)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        let model = makeModel(loadFromDisk: true, storeURL: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)

        let protection = model.settingsSnapshot().profileStoreProtection
        #expect(protection.isProtected && protection.resetButtonTitle.isEmpty && protection.canExportLibrary)
        let exported = try ProfileLibraryBackupCodec.decode(ProfileLibraryBackupCodec.encode(model.makeLibraryBackup()))
        #expect(
            exported.profileStore.profiles == older.profiles && exported.profileStore.fallbackProfileID == profile.id)
        #expect(throws: SettingsCommandFailure.self) { try model.createProfile(kind: .parametric) }
        await #expect(throws: SettingsCommandFailure.self) { try await model.resetUnsupportedProfileStore() }
        #expect(await model.flushStoreBeforeQuit())
        #expect(try Data(contentsOf: url) == original)
    }

    @Test
    func unsupportedSchemaStoreIsProtectedUntilExplicitReset() async throws {
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let futureProfile = makeProfile(name: "Future Profile")
        let futureStore = ProfileStore(
            schemaVersion: ProfileStore.currentSchemaVersion + 1,
            profiles: [futureProfile],
            fallbackProfileID: futureProfile.id
        )
        let futureData = try ProfilePersistence.encoder.encode(futureStore)
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try futureData.write(to: storeURL)

        let model = makeModel(loadFromDisk: true, storeURL: storeURL)

        let protection = model.settingsSnapshot().profileStoreProtection
        #expect(protection.isProtected && !protection.resetButtonTitle.isEmpty && !protection.canExportLibrary)
        #expect(throws: SettingsCommandFailure.self) { try model.makeLibraryBackup() }
        #expect(model.profileStore.profiles == ProfileStore.defaultProfiles)
        #expect(await model.flushStoreBeforeQuit())
        #expect(try Data(contentsOf: storeURL) == futureData)

        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.createProfile(.parametric))
        }
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.applyProfile(model.activeProfile))
        }
        #expect(try Data(contentsOf: storeURL) == futureData)

        let response = try await model.performSettingsCommand(.resetUnsupportedProfileStore)
        #expect(response.snapshot == nil)
        let snapshot = model.settingsSnapshot()
        #expect(!snapshot.profileStoreProtection.isProtected)
        #expect(try ProfilePersistence.decode(Data(contentsOf: storeURL)).profiles == ProfileStore.defaultProfiles)

        let backups = try FileManager.default.contentsOfDirectory(
            at: storeURL.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        )
        .filter { $0.lastPathComponent.hasPrefix("Profiles.invalid-") }
        #expect(backups.count == 1)
        if let backup = backups.first {
            #expect(try Data(contentsOf: backup) == futureData)
        }

        _ = try await model.performSettingsCommand(.createProfile(.parametric))
        #expect(model.profileStore.profiles.count == ProfileStore.defaultProfiles.count + 1)
    }

    @Test(arguments: [false, true])
    func failedRecoveryBackupPreservesOriginalUntilExplicitReset(partiallyRecoverable: Bool) async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let original: Data
        if partiallyRecoverable {
            let good = makeProfile(name: "Surviving profile")
            let invalid = makeProfile(name: "")
            original = try ProfilePersistence.encoder.encode(
                ProfileStore(profiles: [good, invalid], fallbackProfileID: good.id))
        } else {
            original = Data("invalid JSON".utf8)
        }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let output = makeOutput()
        let model = makeModel(
            loadFromDisk: true, storeURL: url, engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)), observers: observers)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)

        let protection = model.settingsSnapshot().profileStoreProtection
        #expect(protection.isProtected && !protection.resetButtonTitle.isEmpty && !protection.canExportLibrary)
        #expect(throws: SettingsCommandFailure.self) { try model.makeLibraryBackup() }
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.isRunning })
        #expect(model.canControlMenuProcessing)
        #expect(model.menuProcessingEnabled)
        model.menuProcessingEnabled = false
        try #require(await waitUntil { model.isGloballyBypassed && engine.handbackCount > 0 })
        #expect(!model.menuProcessingEnabled)
        #expect(!engine.holdsProcessingMute)
        model.menuProcessingEnabled = true
        observers.observers.last?.emit(.success(output))
        try #require(await waitUntil { model.isRunning })
        #expect(await model.flushStoreBeforeQuit())
        try #require(Data(contentsOf: url) == original)
        #expect(throws: SettingsCommandFailure.self) { try model.createProfile(kind: .parametric) }

        try await model.resetUnsupportedProfileStore()
        #expect(!model.settingsSnapshot().profileStoreProtection.isProtected)
        let backups = try FileManager.default.contentsOfDirectory(
            at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil
        )
        .filter { $0.lastPathComponent.hasPrefix("Profiles.invalid-") }
        #expect(backups.count == 1)
        let backup = try #require(backups.first)
        #expect(try Data(contentsOf: backup) == original)
        #expect(try ProfilePersistence.decode(Data(contentsOf: url)).profiles == ProfileStore.defaultProfiles)
        await model.cleanupForTerminationAndWait()
    }

    @Test
    func oversizedStoreIsProtectedFromImplicitWrites() async throws {
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let oversizedData = Data(
            repeating: 0,
            count: ProfilePersistence.maxStoreBytes + 1
        )
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try oversizedData.write(to: storeURL)

        let model = makeModel(loadFromDisk: true, storeURL: storeURL)

        #expect(model.settingsSnapshot().profileStoreProtection.isProtected)
        #expect(await model.flushStoreBeforeQuit())
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.createProfile(.parametric))
        }
        #expect(try Data(contentsOf: storeURL) == oversizedData)
    }

    @Test(arguments: [false, true])
    func rejectedRunningProfileCommandReportsTheRetainedBankWithoutDelayingQuit(assign: Bool) async throws {
        let running = makeProfile(name: "Current EQ")
        let imported = makeProfile(name: "Imported EQ")
        let output = makeOutput()
        let store = ProfileStore(profiles: [running, imported], fallbackProfileID: running.id)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.rejectProfileUpdates()
        let operation = FakeAudioEngine.Operation.update(profileID: imported.id)
        engine.block(operation)
        defer { engine.unblock(operation) }

        var edited = imported
        edited.preampDB = -7.5
        let command: SettingsCommand =
            assign ? .useProfileForCurrentOutput(edited, outputUID: output.uid) : .applyProfile(edited)
        var replied = false
        let change = Task {
            defer { replied = true }
            return try await model.performSettingsCommand(command)
        }
        try #require(await waitUntil { engine.updateCalls.count == 1 })
        #expect(!replied)
        #expect(model.settingsSnapshot().activeProfileID == running.id)
        #expect(model.activeProfileName == running.name)

        var drained = false
        let drain = Task {
            await model.stopAcceptingSettingsCommandsAndWait()
            drained = true
        }
        try #require(await waitUntil { drained })
        await drain.value
        engine.unblock(operation)
        let failure = await #expect(throws: SettingsCommandFailure.self) { try await change.value }
        #expect(failure?.message.contains(running.name) == true)
        #expect(model.profileStore == store)
        #expect(model.activeProfile == running)
        model.stop()
    }

    @Test(arguments: [false, true])
    func rejectedAssignmentLeavesThePendingRendererFailureVisible(assignDraft: Bool) async throws {
        let running = makeProfile(name: "Current")
        var requested = makeProfile(name: "Edited")
        let output = makeOutput()
        let store = ProfileStore(profiles: [running, requested], fallbackProfileID: running.id)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.rejectProfileUpdates()
        let operation = FakeAudioEngine.Operation.update(profileID: requested.id)
        engine.block(operation)
        defer { engine.unblock(operation) }

        requested.preampDB = -7.5
        let first = Task { try await model.performSettingsCommand(.applyProfile(requested)) }
        try #require(await waitUntil { engine.updateCalls.count == 1 })
        let staleAssignment: SettingsCommand =
            assignDraft
            ? .useProfileForCurrentOutput(running, outputUID: "previous-output")
            : .setOutputAssignment(outputUID: "previous-output", profileID: running.id)
        await #expect(throws: SettingsCommandFailure.self) { try await model.performSettingsCommand(staleAssignment) }
        engine.unblock(operation)

        let failure = await #expect(throws: SettingsCommandFailure.self) { try await first.value }
        #expect(failure?.message.contains(running.name) == true)
        #expect(model.settingsSnapshot().activeProfileID == running.id)
        #expect(model.profileStore == store)
        model.stop()
    }

    @Test(arguments: [false, true])
    func supersededProfileCommandDoesNotReportThePriorRendererFailure(assign: Bool) async throws {
        let running = makeProfile(name: "Current")
        let requested = makeProfile(name: "First choice")
        let newer = makeProfile(name: "Second choice")
        let output = makeOutput()
        let store = ProfileStore(profiles: [running, requested, newer], fallbackProfileID: running.id)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.rejectProfileUpdates()
        let operation = FakeAudioEngine.Operation.update(profileID: requested.id)
        engine.block(operation)
        defer { engine.unblock(operation) }
        var firstReplied = false
        let first = Task {
            defer { firstReplied = true }
            return try await model.performSettingsCommand(.applyProfile(requested))
        }
        try #require(await waitUntil { engine.updateCalls.count == 1 })
        engine.updateError = nil
        let replacement: SettingsCommand =
            assign ? .setOutputAssignment(outputUID: output.uid, profileID: newer.id) : .applyProfile(newer)
        let second = Task { try await model.performSettingsCommand(replacement) }
        try #require(await waitUntil { model.activeProfile == newer })
        #expect(await waitUntil { firstReplied })
        engine.unblock(operation)
        _ = try await first.value
        _ = try await second.value
        #expect(model.settingsSnapshot().activeProfileID == newer.id)
        var expected = store
        if assign {
            expected.outputMappings = [OutputDeviceProfileMapping(outputDeviceUID: output.uid, profileID: newer.id)]
        }
        #expect(model.profileStore == expected)
        model.stop()
    }

    enum SupersededDraftAction: CaseIterable { case keep, edit, revert }

    @Test(arguments: [false, true], SupersededDraftAction.allCases)
    func supersededApplyKeepsDraftUntilTheReplacementSettles(
        succeeds: Bool, action: SupersededDraftAction
    ) async throws {
        let running = makeProfile(name: "Current")
        let selected = makeProfile(name: "Edited")
        let newer = makeProfile(name: "Output assignment")
        let output = makeOutput()
        let store = ProfileStore(profiles: [running, selected, newer], fallbackProfileID: running.id)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        model.selectProfile(selected.id)
        model.inProcessSettingsDidAppear()
        defer {
            model.inProcessSettingsDidDisappear()
            model.stop()
        }
        let editor = try #require(model.fallbackEditor)
        let controller = SettingsController(model: editor)
        controller.draftProfile.preampDB = -7.5
        let edited = controller.draftProfile
        engine.rejectProfileUpdates()
        let operation = FakeAudioEngine.Operation.update(profileID: selected.id)
        engine.block(operation)
        defer { engine.unblock(operation) }
        var firstReplied = false
        let first = Task {
            defer { firstReplied = true }
            return await controller.dispatch(.applyProfile(edited))
        }
        try #require(await waitUntil { engine.updateCalls.count == 1 })
        controller.reconcileWithSnapshot()
        #expect(controller.hasUnsavedDraft)
        if succeeds { engine.updateError = nil }
        let replacement = Task {
            await controller.dispatch(.setOutputAssignment(outputUID: output.uid, profileID: newer.id))
        }
        try #require(await waitUntil { model.activeProfile == newer })
        try #require(await waitUntil { firstReplied })
        #expect(await first.value?.profileActivation == .superseded)
        #expect(editor.commandErrorMessage == nil)
        #expect(controller.hasUnsavedDraft)
        switch action {
        case .keep: break
        case .edit: controller.draftProfile.preampDB = -10
        case .revert: controller.revertDraft()
        }
        engine.unblock(operation)
        let response = await replacement.value
        if succeeds {
            #expect(response?.profileActivation == .applied)
            #expect(model.profileStore.profiles.contains(edited))
        } else {
            #expect(response == nil)
            #expect(model.profileStore == store)
        }
        controller.reconcileWithSnapshot()
        switch action {
        case .keep:
            #expect(controller.draftProfile == edited)
            #expect(controller.hasUnsavedDraft == !succeeds)
        case .edit:
            #expect(controller.draftProfile.preampDB == -10)
            #expect(controller.hasUnsavedDraft)
        case .revert:
            #expect(controller.draftProfile == (succeeds ? edited : selected))
            #expect(!controller.hasUnsavedDraft)
        }
    }

    @Test
    func turningOffEQSettlesApplyBeforeTheObsoleteRendererReturns() async throws {
        let running = makeProfile(name: "Current")
        let requested = makeProfile(name: "Requested")
        let output = makeOutput()
        let store = ProfileStore(profiles: [running, requested], fallbackProfileID: running.id)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.updateDSPResult = false
        let operation = FakeAudioEngine.Operation.update(profileID: requested.id)
        engine.block(operation)
        defer { engine.unblock(operation) }

        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)
        model.settingsCoordinator = coordinator
        let token = try await connectSettingsHelper(coordinator: coordinator, launcher: launcher)
        defer { coordinator.shutdown() }
        try launcher.sendRequest(token: token, id: "apply", kind: .command, command: .applyProfile(requested))
        try #require(await waitUntil { engine.updateCalls.count == 1 })
        try launcher.sendRequest(token: token, id: "off", kind: .command, command: .setEqualizerEnabled(false))
        try #require(await launcher.awaitResponse(id: "off"))
        #expect(model.isGloballyBypassed)
        let reply = SettingsPipeMessage.response(
            sessionToken: token, id: "apply", response: .init(profileActivation: .superseded), error: nil)
        #expect(await waitUntil { launcher.receivedAppMessages.contains(reply) })
        engine.unblock(operation)
        #expect(await waitUntil { engine.handbackCount > 0 })
        #expect(!engine.holdsProcessingMute)
    }

    @Test
    func immediateBankPublicationSupersedesAnEarlierUndeliveredProfileFailure() async throws {
        let running = makeProfile(name: "Current")
        let requested = makeProfile(name: "Rejected")
        let newer = makeProfile(name: "Applied")
        let output = makeOutput()
        let store = ProfileStore(profiles: [running, requested, newer], fallbackProfileID: running.id)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.rejectProfileUpdates()
        try model.apply(profile: requested)
        let first = try #require(model.latestProfileActivation)
        try #require(await waitUntil { model.activeProfile == running && model.statusMessage.contains("not applied") })
        engine.updateDSPResult = true
        _ = try await model.performSettingsCommand(.applyProfile(newer))
        try await model.confirmProfileActivation(first)
        #expect(model.activeProfileID == newer.id)
        model.stop()
    }

    @Test
    func cancellingAProfileCommandEndsTheWaitAndLeavesTheRendererRunning() async throws {
        let running = makeProfile(name: "Current")
        let requested = makeProfile(name: "New")
        let output = makeOutput()
        let store = ProfileStore(profiles: [running, requested], fallbackProfileID: running.id)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.updateDSPResult = false
        let operation = FakeAudioEngine.Operation.update(profileID: requested.id)
        engine.block(operation)
        defer { engine.unblock(operation) }
        var replied = false
        let change = Task {
            defer { replied = true }
            return try await model.performSettingsCommand(.applyProfile(requested))
        }
        try #require(await waitUntil { engine.updateCalls.count == 1 })
        change.cancel()
        try #require(await waitUntil { replied })
        await #expect(throws: CancellationError.self) { try await change.value }
        #expect(model.activeProfileID == running.id)
        engine.unblock(operation)
        #expect(await waitUntil { model.activeProfileID == requested.id })
        #expect(engine.updateCalls == [requested])
        model.stop()
    }

    @Test
    func preservedRunningProfileUpdateFailureRevertsModelToRunningProfile() async throws {
        let running = makeProfile(name: "Running")
        let requested = makeProfile(name: "Requested")
        let output = makeOutput(uid: "preserved-output", name: "Preserved Output")
        let store = ProfileStore(profiles: [running, requested], fallbackProfileID: running.id)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.rejectProfileUpdates()

        try model.apply(profile: requested)

        await waitUntil {
            engine.updateCalls.count == 1 && model.statusMessage.contains("not applied")
        }

        #expect(model.lifecycleState == .running)
        #expect(model.isRunning)
        #expect(model.currentOutputUID == output.uid)
        #expect(model.activeProfile == running)
        #expect(model.selectedProfileID == running.id)
        #expect(model.draftProfile == running)
        #expect(model.profileStore == store)
        #expect(engine.state == .running(output: output))
    }

    @Test
    func failedCurrentOutputProfileChangeRestoresOnlyItsMapping() async throws {
        let running = makeProfile(name: "Mapped Running")
        let requested = makeProfile(name: "Mapped Requested")
        let unrelated = makeProfile(name: "Unrelated")
        let output = makeOutput(uid: "mapping-failure-output", name: "Mapping Failure Output")
        let unrelatedOutputUID = "unrelated-output"
        let store = ProfileStore(
            profiles: [running, requested, unrelated],
            outputMappings: [
                OutputDeviceProfileMapping(outputDeviceUID: output.uid, profileID: running.id),
                OutputDeviceProfileMapping(outputDeviceUID: unrelatedOutputUID, profileID: unrelated.id),
            ],
            fallbackProfileID: running.id
        )
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.rejectProfileUpdates()

        try model.useForCurrentOutput(profile: requested)

        await waitUntil {
            engine.updateCalls.count == 1 && model.statusMessage.contains("not applied")
        }

        #expect(model.activeProfile == running)
        #expect(model.profileStore.outputMappings == store.outputMappings)
        #expect(model.profileStore.profiles.contains(requested))
        #expect(engine.state == .running(output: output))
    }

    @Test
    func confirmedRunningProfileCannotBeDeletedDuringPendingSwitch() async throws {
        let running = makeProfile(name: "Delete Guard Running")
        let requested = makeProfile(name: "Delete Guard Requested")
        let output = makeOutput(uid: "delete-guard-output", name: "Delete Guard Output")
        let store = ProfileStore(
            profiles: [running, requested],
            outputMappings: [
                OutputDeviceProfileMapping(
                    outputDeviceUID: output.uid,
                    profileID: running.id
                )
            ],
            fallbackProfileID: running.id
        )
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.rejectProfileUpdates()
        engine.block(.update(profileID: requested.id))

        try model.useForCurrentOutput(profile: requested)
        await waitUntil { engine.updateCalls.count == 1 }
        #expect(engine.waitUntilBlocked(.update(profileID: requested.id), timeout: .now() + 1))

        #expect(throws: SettingsCommandFailure.self) {
            try model.deleteProfile(id: running.id)
        }
        engine.unblock(.update(profileID: requested.id))
        await waitUntil { model.statusMessage.contains("not applied") }

        #expect(model.activeProfile == running)
        #expect(model.profileStore == store)
        #expect(engine.state == .running(output: output))
    }

    @Test
    func failedProfileChangeDoesNotRestoreADeletedSelection() async throws {
        let running = makeProfile(name: "Selection Running")
        let deleted = makeProfile(name: "Selection Deleted")
        let requested = makeProfile(name: "Selection Requested")
        let output = makeOutput(uid: "selection-delete-output", name: "Selection Delete Output")
        let store = ProfileStore(
            profiles: [running, deleted, requested],
            fallbackProfileID: running.id
        )
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        model.selectProfile(deleted.id)
        engine.rejectProfileUpdates()
        engine.block(.update(profileID: requested.id))

        try model.apply(profile: requested)
        await waitUntil { engine.updateCalls.count == 1 }
        #expect(engine.waitUntilBlocked(.update(profileID: requested.id), timeout: .now() + 1))
        try model.deleteProfile(id: deleted.id)
        engine.unblock(.update(profileID: requested.id))
        await waitUntil { model.statusMessage.contains("not applied") }

        #expect(model.activeProfile == running)
        #expect(model.selectedProfileID == running.id)
        #expect(model.draftProfile == running)
        #expect(!model.profileStore.profiles.contains(where: { $0.id == deleted.id }))
        #expect(engine.state == .running(output: output))
    }

    @Test
    func failedCurrentOutputChangeDoesNotRestoreMappingToDeletedProfile() async throws {
        let mapped = makeProfile(name: "Deleted Mapping")
        let running = makeProfile(name: "Mapping Confirmed")
        let requested = makeProfile(name: "Mapping Requested")
        let output = makeOutput(uid: "deleted-mapping-output", name: "Deleted Mapping Output")
        let store = ProfileStore(
            profiles: [mapped, running, requested],
            outputMappings: [
                OutputDeviceProfileMapping(
                    outputDeviceUID: output.uid,
                    profileID: mapped.id
                )
            ],
            fallbackProfileID: running.id
        )
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        try model.apply(profile: running)
        #expect(model.activeProfile == running)

        engine.rejectProfileUpdates()
        engine.block(.update(profileID: requested.id))
        try model.useForCurrentOutput(profile: requested)
        await waitUntil { engine.updateCalls.count == 1 }
        #expect(engine.waitUntilBlocked(.update(profileID: requested.id), timeout: .now() + 1))

        try model.deleteProfile(id: mapped.id)
        engine.unblock(.update(profileID: requested.id))
        await waitUntil { model.statusMessage.contains("not applied") }

        #expect(model.activeProfile == running)
        #expect(model.profileStore.profiles == [running, requested])
        #expect(model.profileStore.outputMappings.isEmpty)
        #expect(model.profileStore.profile(forOutputUID: output.uid) == running)
        #expect(engine.state == .running(output: output))
    }

    @Test
    func failedProfileChangePreservesLaterSavedEditToTheSameProfile() async throws {
        let running = makeProfile(name: "Initially Running")
        var attempted = running
        attempted.name = "Attempted Apply"
        var laterSaved = running
        laterSaved.preampDB = -7
        let output = makeOutput(uid: "later-edit-output", name: "Later Edit Output")
        let store = ProfileStore(profiles: [running], fallbackProfileID: running.id)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let model = makeModel(
            store: store,
            storeURL: storeURL,
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            saveDelay: .seconds(60),
            outputDelay: .zero
        )

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.rejectProfileUpdates()
        engine.block(.update(profileID: attempted.id))

        try model.apply(profile: attempted)
        await waitUntil { engine.updateCalls.count == 1 }
        #expect(engine.waitUntilBlocked(.update(profileID: attempted.id), timeout: .now() + 1))

        try storeEditedProfile(laterSaved, in: model)
        engine.unblock(.update(profileID: attempted.id))

        await waitUntil { model.statusMessage.contains("not applied") }

        #expect(model.activeProfile == running)
        #expect(!model.settingsSnapshot().activeProfileMatchesLibrary)
        #expect(model.profileStore.profiles == [laterSaved])
        #expect(model.profileStore.fallbackProfileID == laterSaved.id)
        #expect(engine.state == .running(output: output))
        #expect(await model.flushStoreBeforeQuit())
        #expect(try ProfilePersistence.decode(Data(contentsOf: storeURL)) == model.profileStore)
    }

    @Test
    func failedNewProfileChangeDoesNotLeaveDanglingFallback() async throws {
        let running = makeProfile(name: "Fallback Running")
        let requested = makeProfile(name: "Fallback Requested")
        let output = makeOutput(uid: "fallback-failure-output", name: "Fallback Failure Output")
        let store = ProfileStore(profiles: [running], fallbackProfileID: running.id)
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let model = makeModel(
            store: store,
            storeURL: storeURL,
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            saveDelay: .seconds(60),
            outputDelay: .zero
        )

        await startOnOutput(output, model: model, engine: engine, observers: observers)
        engine.rejectProfileUpdates()
        engine.block(.update(profileID: requested.id))

        try model.apply(profile: requested)
        await waitUntil { engine.updateCalls.count == 1 }
        #expect(engine.waitUntilBlocked(.update(profileID: requested.id), timeout: .now() + 1))
        try model.setFallbackProfile(requested.id)
        engine.unblock(.update(profileID: requested.id))
        await waitUntil { model.statusMessage.contains("not applied") }

        #expect(model.activeProfile == running)
        #expect(model.profileStore == store)
        #expect(engine.state == .running(output: output))
        #expect(await model.flushStoreBeforeQuit())
        #expect(try ProfilePersistence.decode(Data(contentsOf: storeURL)) == model.profileStore)
    }

    @Test
    func settingsDeleteStaleAndActiveIDsThrowWithoutMutation() async throws {
        let inactive = makeProfile(name: "Inactive")
        let store = ProfileStore(profiles: [makeProfile(name: "Active"), inactive])
        let model = makeModel(store: store)
        let initialStore = model.profileStore

        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.deleteProfile(UUID()))
        }
        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.deleteProfile(model.activeProfile.id))
        }

        #expect(model.profileStore == initialStore)
    }

    @Test
    func settingsImportAtProfileLimitThrowsWithoutAppending() async throws {
        let store = makeStore(profileCount: ProfilePersistence.profileCountRange.upperBound)
        let model = makeModel(store: store)
        let text = "Filter 1: ON PK Fc 1000 Hz Gain 1 dB Q 1"

        await #expect(
            throws: ProfileStoreValidationError.invalidProfileCount(
                count: ProfilePersistence.profileCountRange.upperBound + 1,
                allowed: ProfilePersistence.profileCountRange
            )
        ) {
            _ = try await model.performSettingsCommand(.importProfile(format: .autoEQ, name: "Imported", text: text))
        }

        #expect(model.profileStore == store)
    }

    @Test
    func settingsImportsImpulseResponseProfileWithoutChangingActiveAudio() async throws {
        let model = makeModel()
        let activeProfile = model.activeProfile
        let initialProfileCount = model.profileStore.profiles.count
        let imported = EQProfile(
            name: "Room IR",
            mode: .convolution,
            filters: [],
            convolution: .impulseResponse(
                ImpulseResponseSource(
                    sampleRate: 48_000,
                    samples: [1, 0.25, -0.125]
                ))
        )

        let response = try await model.performSettingsCommand(
            .importParsedProfile(imported)
        )

        #expect(response.importSucceeded == true)
        #expect(model.activeProfile == activeProfile)
        #expect(model.profileStore.profiles.count == initialProfileCount + 1)
        #expect(model.draftProfile.name == "Room IR")
        guard case .impulseResponse(let source) = model.draftProfile.convolution else {
            Issue.record("Expected imported impulse response")
            return
        }
        #expect(source.samples == [1, 0.25, -0.125])
    }

    @Test
    func globallyBypassedOutputCanAssignAnIncompatibleFallbackUntilEnabled() async throws {
        let fallback = makeImpulseResponseProfile(name: "Bypassed IR", sampleRate: 44_100)
        let mapped = makeProfile(name: "Mapped")
        let output = makeOutput(nominalSampleRate: 48_000)
        let store = makeMappedStore(fallback: fallback, assigning: mapped, to: output)
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.isRunning })
        #expect(!model.isGloballyBypassed)
        model.setBypass(true)
        _ = try await model.performSettingsCommand(.setOutputAssignment(outputUID: output.uid, profileID: nil))
        #expect(model.currentOutputMappedProfileID == nil)
        #expect(model.activeProfile.id == fallback.id)
        #expect(!model.activeProfile.isBypassed)
        model.setBypass(false)
        #expect(model.isGloballyBypassed)
        #expect(await waitUntil { !engine.holdsProcessingMute && !model.isRunning })
        model.stop()
    }

    @Test(arguments: [false, true])
    func enablingDuringAnOutputChangeValidatesTheDestinationProfile(destinationMatches: Bool) async throws {
        let speakers = makeOutput(uid: "speakers", name: "Speakers", nominalSampleRate: 44_100)
        let headphones = makeOutput(uid: "headphones", name: "Headphones", id: 401)
        let room = makeImpulseResponseProfile(name: "Room EQ", sampleRate: 48_000)
        let headphoneEQ = makeImpulseResponseProfile(
            name: "Headphone EQ", sampleRate: destinationMatches ? 48_000 : 44_100)
        let store = makeMappedStore(fallback: headphoneEQ, assigning: room, to: speakers)
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(speakers))
        let observers = FakeDefaultOutputObserverFactory()
        let settlement = OutputSettlementGate()
        let model = makeModel(
            store: store, initiallyBypassed: true, engine: engine, lookup: lookup, observers: observers,
            outputSleep: { await settlement.sleep(for: $0) })
        defer {
            settlement.release()
            model.stop()
        }
        model.start()
        let observer = try #require(observers.observers.first)
        observer.emit(.success(speakers), reason: .initial)
        try #require(await waitUntil { model.settingsSnapshot().currentOutputUID == speakers.uid })
        settlement.hold()
        lookup.result = .success(headphones)
        observer.emit(lookup.result, reason: .defaultOutputDevice)
        try #require(await waitUntil { settlement.waitCount == 1 })
        model.menuProcessingEnabled = true
        #expect(!model.isGloballyBypassed)
        #expect(engine.startCalls.isEmpty)
        settlement.release()
        if destinationMatches {
            try #require(await waitUntil { model.isRunning })
            #expect(engine.startCalls.map(\.output.uid) == [headphones.uid])
            #expect(engine.startCalls.last?.profile == headphoneEQ)
        } else {
            try #require(await waitUntil { model.settingsSnapshot().offersPlaybackHandback })
            #expect(engine.startCalls.isEmpty)
            #expect(engine.holdsProcessingMute)
            #expect(model.statusMessage.contains(headphoneEQ.name))
        }
        #expect(model.settingsSnapshot().currentOutputUID == headphones.uid)
        #expect(model.profileStore == store)
    }

    @Test(arguments: [(48_000.0, 44_100.0), (47_952, 48_000), (48_000, 48_000.5)])
    func incompatibleImpulseResponseCannotBeAppliedComparedOrMapped(sourceRate: Double, outputRate: Double) async throws
    {
        let fallback = makeProfile(name: "Fallback")
        let impulse = makeImpulseResponseProfile(name: "Imported IR", sampleRate: sourceRate)
        let store = ProfileStore(
            profiles: [fallback, impulse],
            fallbackProfileID: fallback.id
        )
        let output = makeOutput(
            uid: "rate-mismatch-output",
            name: "Output",
            nominalSampleRate: outputRate
        )
        let (model, engine, _, observers) = makeRouteModel(output: output, store: store)
        await startOnOutput(output, model: model, engine: engine, observers: observers)

        let applyFailure = #expect(throws: SettingsCommandFailure.self) {
            try model.apply(profile: impulse)
        }
        #expect(throws: SettingsCommandFailure.self) {
            try model.useForCurrentOutput(profile: impulse)
        }

        #expect(throws: SettingsCommandFailure.self) {
            try model.startProgrammeComparison(profile: impulse)
        }
        #expect(model.profileStore == store)
        #expect(model.activeProfile == fallback)
        #expect(engine.updateDSPCalls.isEmpty)
        #expect(engine.programmeComparisonCalls.isEmpty)
        for rate in [sourceRate, outputRate] {
            let number = localizedDecimal(rate / 1_000, minimumFractionDigits: 1, maximumFractionDigits: 4)
            #expect(applyFailure?.message.contains(number) == true)
        }
    }

    @Test(arguments: [false, true])
    func restoredDeviceRateSettlesAndRechecksTheMappedImpulseResponse(switchAgain: Bool) async throws {
        let original = makeOutput(uid: "restored-rate", name: "Restored DAC", nominalSampleRate: 48_000)
        var restored = original
        restored.nominalSampleRate = 44_100
        let other = makeOutput(uid: "other-dac", name: "Other DAC", id: 301)
        let impulse = makeImpulseResponseProfile(name: "48 kHz IR", sampleRate: 48_000)
        let fallback = makeProfile(name: "Fallback")
        let store = makeMappedStore(fallback: fallback, assigning: impulse, to: original)
        let engine = FakeAudioEngine()
        engine.startError = AudioDeviceAvailabilityError.defaultOutputChanged(restored)
        engine.block(.start(outputUID: original.uid))
        defer { engine.unblock(.start(outputUID: original.uid)) }
        let lookup = FakeDefaultOutputLookup(.success(original))
        let observers = FakeDefaultOutputObserverFactory()
        let settlement = OutputSettlementGate()
        defer { settlement.release() }
        let model = makeModel(
            store: store, engine: engine, lookup: lookup, observers: observers,
            outputSleep: { await settlement.sleep(for: $0) })
        model.start()
        observers.observers[0].emit(.success(original))
        try #require(await waitUntil { engine.startCalls.count == 1 })
        settlement.hold()
        lookup.result = .success(restored)
        engine.unblock(.start(outputUID: original.uid))
        try #require(await waitUntil { settlement.waitCount == 1 })
        #expect(engine.holdsProcessingMute)
        #expect(engine.startCalls.map(\.profile) == [impulse])
        engine.startError = nil
        lookup.result = .success(switchAgain ? other : restored)
        settlement.release()
        if switchAgain {
            try #require(await waitUntil { model.isRunning && model.currentOutputUID == other.uid })
            #expect(engine.startCalls.map(\.profile) == [impulse, fallback])
        } else {
            try #require(
                await waitUntil { model.currentOutputSampleRate == 44_100 && model.lifecycleState == .stopped })
            #expect(model.statusMessage.contains(impulse.name))
            #expect(engine.startCalls.count == 1)
            #expect(engine.updateDSPCalls.isEmpty)
            #expect(engine.holdsProcessingMute)
        }
        #expect(model.profileStore == store)
        model.stop()
    }

    @Test
    func incompatibleMappedImpulseResponseRemainsMutedUntilTheRouteMatches() async {
        let fallback = makeProfile(name: "Fallback")
        let impulse = makeImpulseResponseProfile(name: "Mapped IR", sampleRate: 48_000)
        let incompatibleOutput = makeOutput(
            uid: "mapped-ir-output",
            name: "Mapped Output",
            nominalSampleRate: 44_100
        )
        let store = makeMappedStore(fallback: fallback, assigning: impulse, to: incompatibleOutput)
        let (model, engine, lookup, observers) = makeRouteModel(output: incompatibleOutput, store: store)

        model.start()
        let observer = observers.observers[0]
        observer.emit(.success(incompatibleOutput))
        await waitUntil {
            model.currentOutputUID == incompatibleOutput.uid
                && model.currentOutputSampleRate == 44_100
                && model.lifecycleState == .stopped
                && model.statusMessage.contains(impulse.name)
        }

        #expect(model.lifecycleState == .stopped)
        #expect(!model.isRunning)
        #expect(engine.startCalls.isEmpty)
        #expect(model.activeProfile == impulse)
        #expect(model.profileStore.outputMappings == store.outputMappings)
        #expect(model.statusMessage.contains("48"))
        #expect(model.statusMessage.contains("44"))

        model.retryAudioEngine()
        await settleAsyncWork()
        #expect(engine.startCalls.isEmpty)
        #expect(model.lifecycleState == .stopped)

        var compatibleOutput = incompatibleOutput
        compatibleOutput.nominalSampleRate = 48_000
        lookup.result = .success(compatibleOutput)
        observer.emit(.success(compatibleOutput))
        await waitUntil {
            model.lifecycleState == .running
                && engine.startCalls.count == 1
        }

        #expect(engine.startCalls[0].profile == impulse)
        #expect(model.profileStore.outputMappings == store.outputMappings)
    }

    @Test
    func metricsPollingCommandReturnsNoSnapshotAndPublishesImmediateMetrics() async throws {
        let engine = FakeAudioEngine()
        engine.metrics = AudioEngineMetrics(
            capturedFrames: 123,
            playedFrames: 100,
            droppedInputFrames: 2
        )
        let model = makeModel(engine: engine)

        let response = try await model.performSettingsCommand(.startMetricsPolling)

        #expect(response.snapshot == nil)
        #expect(model.engineMetrics.capturedFrames == 123)
        #expect(model.engineMetrics.playedFrames == 100)
        #expect(model.engineMetrics.droppedInputFrames == 2)
        #expect(model.settingsSnapshot().metrics.droppedInputFrames == 2)
        model.stopMetricsPolling()
    }

    @Test
    func openPrivacySettingsReportsFailureWhenSystemSettingsCannotOpen() async throws {
        let opener = FakeWorkspaceOpener(results: [false, false])
        let model = makeModel(workspaceOpener: opener)

        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(.openPrivacySettings)
        }

        #expect(opener.openedURLs.count == 2)
    }

    @Test
    func openPrivacySettingsAllowsFallbackURLSuccess() async throws {
        let opener = FakeWorkspaceOpener(results: [false, true])
        let model = makeModel(workspaceOpener: opener)

        _ = try await model.performSettingsCommand(.openPrivacySettings)

        #expect(opener.openedURLs.count == 2)
    }

    @Test(arguments: [false, true])
    func startingAfterObserverFailureRegistersTheListenerBeforeProcessing(initiallyBypassed: Bool) async throws {
        let speakers = makeOutput(uid: "speakers", name: "Speakers")
        let headphones = makeOutput(uid: "headphones", name: "Headphones", id: 401)
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(speakers))
        let observers = FakeDefaultOutputObserverFactory(startError: TestAudioError.startFailed)
        let model = makeModel(
            initiallyBypassed: initiallyBypassed, engine: engine, lookup: lookup,
            observers: observers, outputDelay: .zero)

        #expect(model.onboardingAudioCaptureState == .idle)
        model.startAudioForOnboarding()
        #expect(model.onboardingAudioCaptureState == .pending)

        try #require(await waitUntil { model.onboardingAudioCaptureState.isFailure })
        guard case .failed(let message) = model.onboardingAudioCaptureState else {
            Issue.record("Expected observer startup failure")
            return
        }
        #expect(message.contains("Default output observer failed"))
        let observer = try #require(observers.observers.first)
        if initiallyBypassed {
            #expect(model.settingsSnapshot().equalizer == .off)
            _ = try await model.performSettingsCommand(.setEqualizerEnabled(true))
        } else {
            #expect(model.needsMenuRecovery)
            _ = try await model.performSettingsCommand(.retryAudioEngine)
        }
        try #require(await waitUntil { observer.startCalls == [true, true] && model.needsMenuRecovery })
        #expect(engine.startCalls.isEmpty)
        #expect(!engine.holdsProcessingMute)

        observer.clearStartError()
        model.startAudioForOnboarding()
        try #require(await waitUntil { observer.startCalls == [true, true, true] })
        #expect(engine.startCalls.isEmpty)
        observer.emit(.success(speakers), reason: .initial)
        try #require(await waitUntil { model.isRunning })
        lookup.result = .success(headphones)
        observer.emit(.success(headphones), reason: .defaultOutputDevice)
        try #require(
            await waitUntil { engine.startCalls.count == 2 && model.settingsSnapshot().aggregateBuffer.isAvailable })
        #expect(model.currentOutputUID == headphones.uid)
        #expect(observers.observers.count == 1)
        #expect(engine.startCalls.map(\.output) == [speakers, headphones])
        model.stop()
    }

    @Test
    func playingWithoutEQRestoresObservationAfterRegistrationFailed() async throws {
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let observers = FakeDefaultOutputObserverFactory(startError: TestAudioError.startFailed)
        let model = makeModel(engine: engine, lookup: lookup, observers: observers, outputDelay: .zero)
        defer { model.stop() }
        model.start()
        try #require(await waitUntil { model.needsMenuRecovery })
        let observer = try #require(observers.observers.first)
        observer.clearStartError()

        _ = try await model.performSettingsCommand(.playWithoutEQ)
        try #require(await waitUntil { model.defaultOutputListenerIsRegistered })
        #expect(observer.startCalls == [true, true])
        observer.emit(.success(output), reason: .initial)
        try #require(await waitUntil { model.settingsSnapshot().currentOutputUID == output.uid })
        #expect(model.settingsSnapshot().equalizer == .off)
        #expect(engine.startCalls.isEmpty)
    }

    @Test
    func onboardingAudioStateReportsDefaultOutputFailure() async {
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            lookup: FakeDefaultOutputLookup(.failure(TestAudioError.defaultOutputUnavailable)),
            observers: observers,
            outputDelay: .zero
        )

        model.startAudioForOnboarding()
        observers.observers[0].emit(.failure(TestAudioError.defaultOutputUnavailable))

        await waitUntil {
            if case .failed = model.onboardingAudioCaptureState {
                return true
            }
            return false
        }

        guard case .failed(let message) = model.onboardingAudioCaptureState else {
            Issue.record("Expected default output failure")
            return
        }
        #expect(message.contains("Default output unavailable"))
        #expect(model.onboardingCompletionMessage == message)
        #expect(model.needsMenuRecovery)
    }

    @Test(arguments: [false, true], RetryFormat.allCases)
    func permissionRetryKeepsTheAppliedProfileOnlyOnTheSameOutput(switchOutput: Bool, format: RetryFormat) async throws
    {
        let speakers = makeOutput(uid: "speakers", name: "Speakers")
        let headset = makeOutput(uid: "headset", name: "Headphones", id: 401)
        let fallback = makeProfile(name: "Fallback")
        let headsetProfile = makeProfile(name: "Headphones")
        var store = makeMappedStore(fallback: fallback, assigning: headsetProfile, to: headset)
        var requested = makeProfile(name: "Room")
        store.profiles.append(requested)
        let (model, engine, lookup, observers) = makeRouteModel(output: speakers, store: store)
        defer { model.stop() }
        engine.startAcquiresMute = false
        engine.startError = CoreAudioError(
            operation: "AudioHardwareCreateProcessTap(processing mute)", status: kAudioDevicePermissionsError)
        model.start()
        let observer = try #require(observers.observers.first)
        observer.emit(.success(speakers))
        try #require(
            await waitUntil { model.onboardingAudioCaptureState.isFailure && model.defaultOutputListenerIsRegistered })
        requested.preampDB = -7.5
        _ = try await model.performSettingsCommand(.applyProfile(requested))
        try #require(
            await waitUntil { engine.startCalls.count == 2 && model.settingsSnapshot().equalizer == .permissionDenied })
        try #require(!engine.holdsProcessingMute && model.activeProfile == requested)

        model.selectProfile(fallback.id)
        var draft = fallback
        draft.preampDB = -4
        model.draftProfile = draft
        let attempts = engine.startCalls.count
        let permissionMessage = model.statusMessage
        var destination = switchOutput ? headset : speakers
        if format != .unchanged {
            destination.nominalSampleRate = 96_000
            destination.outputChannelCount = 1
        }
        let expectedProfile = switchOutput ? headsetProfile : requested
        let expectedDraft = switchOutput ? headsetProfile : draft
        let reason: DefaultOutputDeviceChangeReason = switchOutput ? .defaultOutputDevice : .streamConfiguration
        lookup.result = .success(destination)
        if format == .changeBeforeRetry {
            observer.emit(.success(destination), reason: reason)
            try #require(await waitUntil { model.currentOutputSampleRate == 96_000 })
            let runtime = model.settingsSnapshot().runtime
            #expect(runtime.currentOutputUID == destination.uid)
            #expect(runtime.currentOutputChannelCount == 1)
            #expect(runtime.currentProcessingSampleRate == 96_000)
            #expect(runtime.equalizer == .permissionDenied)
            #expect(model.statusMessage == permissionMessage)
            #expect(model.activeProfile == expectedProfile)
            #expect(model.selectedProfileID == expectedDraft.id)
            #expect(model.draftProfile == expectedDraft)
            #expect(engine.startCalls.count == attempts)
            #expect(!engine.holdsProcessingMute)
        }

        engine.startError = nil
        engine.startAcquiresMute = true
        _ = try await model.performSettingsCommand(.retryAudioEngine)
        if format == .changeDuringRetry {
            observer.emit(.success(destination), reason: reason)
        }
        try #require(await waitUntil { model.isRunning && model.currentOutputUID == destination.uid })
        #expect(observer.startCalls.count(where: { $0 }) == 1)
        #expect(engine.startCalls.count == attempts + 1)
        #expect(engine.startCalls.last?.output == destination)
        #expect(engine.startCalls.last?.profile == expectedProfile)
        #expect(model.activeProfile == expectedProfile)
        #expect(model.selectedProfileID == expectedDraft.id)
        #expect(model.draftProfile == expectedDraft)
    }

    @Test(arguments: [false, true])
    func onboardingAudioStateClearsPermissionFailureWhenRetrying(classified: Bool) async {
        let output = makeOutput(name: "Permission Output")
        let engine = FakeAudioEngine()
        let error = CoreAudioError(operation: "AudioHardwareCreateProcessTap", status: kAudioDevicePermissionsError)
        engine.startError = classified ? classifyCoreAudioError(error) : error
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero
        )

        #expect(model.onboardingCompletionMessage.contains("When you finish setup"))
        #expect(model.onboardingCaptureLicenseMessage == nil)
        model.startAudioForOnboarding()
        #expect(model.onboardingCompletionMessage.contains("waiting to start"))
        observers.observers[0].emit(.success(output))
        await waitUntil {
            if case .permissionDenied = model.onboardingAudioCaptureState {
                return true
            }
            return false
        }

        #expect(model.onboardingAudioCaptureState == .permissionDenied(settingsError: nil))
        #expect(model.onboardingCompletionMessage.contains("System Audio Recording"))
        #expect(model.needsMenuRecovery)
        #expect(model.statusMessage.contains("System Settings"))

        engine.startError = nil
        model.startAudioForOnboarding()
        #expect(model.onboardingAudioCaptureState == .pending)
        observers.observers[0].emit(.success(output), reason: .initial)
        await waitUntil {
            model.onboardingAudioCaptureState == .running(outputName: output.name)
        }

        #expect(model.onboardingAudioCaptureState == .running(outputName: output.name))
        #expect(model.onboardingCompletionMessage.contains(output.name))
        #expect(model.onboardingCompletionMessage.contains(model.activeProfileName))
        model.stop()
        #expect(model.onboardingCompletionMessage.contains("equalizer is off"))
    }

    @Test
    func onboardingRetryFollowsTheOutputWhileTheEqualizerIsOff() async throws {
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let observers = FakeDefaultOutputObserverFactory(startError: TestAudioError.startFailed)
        let model = makeModel(
            initiallyBypassed: true, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero)

        let offMessage = model.onboardingCompletionMessage
        #expect(offMessage.contains("equalizer is off"))
        model.startAudioForOnboarding()
        try #require(await waitUntil { model.onboardingAudioCaptureState.isFailure })
        let observer = try #require(observers.observers.first)
        observer.clearStartError()
        model.startAudioForOnboarding()
        #expect(model.onboardingAudioCaptureState == .pending)
        #expect(model.onboardingCompletionMessage == offMessage)
        try #require(await waitUntil { observer.startCalls == [true, true] })
        observer.emit(.success(output), reason: .initial)
        try #require(await waitUntil { model.onboardingAudioCaptureState == .bypassed })
        #expect(model.onboardingCompletionMessage == offMessage)
        let headphones = makeOutput(uid: "headphones", name: "Headphones", id: 401)
        lookup.result = .success(headphones)
        observer.emit(.success(headphones), reason: .defaultOutputDevice)
        try #require(await waitUntil { model.currentOutputUID == headphones.uid })
        #expect(model.isGloballyBypassed)
        #expect(engine.startCalls.isEmpty)
        model.stop()
    }

    @Test
    func onboardingPrivacySettingsFailureRemainsVisibleUntilOpeningSucceeds() {
        let opener = FakeWorkspaceOpener(results: [false, false, true])
        let model = makeModel(workspaceOpener: opener)

        model.openPrivacySettingsForOnboarding()

        guard case .permissionDenied(let settingsError) = model.onboardingAudioCaptureState else {
            Issue.record("Expected a visible privacy settings failure")
            return
        }
        #expect(settingsError?.contains("Could not open System Settings") == true)

        model.openPrivacySettingsForOnboarding()

        #expect(model.onboardingAudioCaptureState == .permissionDenied(settingsError: nil))
        #expect(opener.openedURLs.count == 3)
    }

    @Test
    func debouncedProfileSavesCoalesceAndFlushPersistsLatestState() async throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlassEQAppTests-\(UUID().uuidString).json")
        let model = makeModel(storeURL: storeURL, saveDelay: .milliseconds(100))

        try model.createProfile(kind: .parametric)
        try model.createProfile(kind: .graphic10)
        try model.createProfile(kind: .convolution)
        try? await Task.sleep(for: .milliseconds(20))

        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(await model.flushStoreBeforeQuit())

        let loaded = ProfilePersistence.load(from: storeURL).store
        #expect(loaded.profiles.count == 4)
        #expect(loaded.profiles.contains { $0.name == "New Parametric" })
        #expect(loaded.profiles.contains { $0.name == "New 10-Band" })
        #expect(loaded.profiles.contains { $0.name == "New Convolution" })
    }

    @Test
    func quitReusesSavedApplyAndRestoresAMissingFile() async throws {
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let model = makeModel(storeURL: storeURL, saveDelay: .zero)
        var profile = model.activeProfile
        profile.preampDB = -7
        _ = try await model.performSettingsCommand(.applyProfile(profile))
        try #require(await waitUntil { FileManager.default.fileExists(atPath: storeURL.path) })
        let original = storeURL.deletingLastPathComponent().appendingPathComponent("before-quit.json")
        try FileManager.default.linkItem(at: storeURL, to: original)

        #expect(await model.flushStoreBeforeQuit())
        let manager = FileManager.default
        let originalAttributes = try manager.attributesOfItem(atPath: original.path)
        let flushedAttributes = try manager.attributesOfItem(atPath: storeURL.path)
        #expect(originalAttributes[.systemFileNumber] as? NSNumber == flushedAttributes[.systemFileNumber] as? NSNumber)
        try manager.removeItem(at: storeURL)
        #expect(await model.flushStoreBeforeQuit())
        #expect(try Data(contentsOf: original) == Data(contentsOf: storeURL))
    }

    @Test
    func quitWaitsForInFlightImportBeforeFlushingProfiles() async throws {
        let storeURL = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: storeURL) }
        let importer = SuspendedResult<Result<EQProfile, any Error>>()
        let importedProfile = makeProfile(name: "Imported Before Quit")
        let model = makeModel(
            storeURL: storeURL,
            profileImportOperation: { _, _, _ in await importer.wait() }
        )

        let importTask = Task {
            try await model.performSettingsCommand(
                .importProfile(
                    format: .autoEQ,
                    name: importedProfile.name,
                    text: "1 0"
                ))
        }
        await waitUntil {
            importer.hasEntered
        }

        let flushTask = Task {
            await model.stopAcceptingSettingsCommandsAndWait()
            return await model.flushStoreBeforeQuit()
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))

        importer.complete(with: .success(importedProfile))
        _ = try await importTask.value
        #expect(await flushTask.value)

        let loaded = ProfilePersistence.load(from: storeURL).store
        #expect(loaded.profiles.contains { $0.name == importedProfile.name })
        model.resumeSettingsCommandsAfterCancelledQuit()
    }

    @Test
    func settingsFilePickerIsRejectedAfterShutdownBegins() async {
        let model = makeModel()
        await model.stopAcceptingSettingsCommandsAndWait()
        var pickerCallCount = 0

        await #expect(throws: SettingsCommandFailure.self) {
            _ = try await model.performSettingsCommand(
                .chooseImportFiles(mode: .single),
                picker: { _ in
                    pickerCallCount += 1
                    return nil
                }
            )
        }

        #expect(pickerCallCount == 0)
        model.resumeSettingsCommandsAfterCancelledQuit()
    }

    @Test
    func shutdownWaitsForInFlightSettingsFilePicker() async throws {
        let model = makeModel()
        let picker = SuspendedResult<SettingsFileImportSelectionDTO?>()

        let pickerTask = Task { @MainActor in
            try await model.performSettingsCommand(
                .chooseImportFiles(mode: .single),
                picker: { _ in await picker.wait() }
            )
        }
        await waitUntil {
            picker.hasEntered
        }

        var shutdownFinished = false
        let shutdownTask = Task { @MainActor in
            await model.stopAcceptingSettingsCommandsAndWait()
            shutdownFinished = true
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!shutdownFinished)

        picker.complete(with: nil)
        _ = try await pickerTask.value
        await shutdownTask.value
        #expect(shutdownFinished)
        model.resumeSettingsCommandsAfterCancelledQuit()
    }

    @Test
    func settingsHelperCanCancelAnInFlightFilePicker() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        let picker = CancellableSettingsFileImportPicker()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher, picker: picker.choose(mode:))

        let token = try await connectSettingsHelper(coordinator: coordinator, launcher: launcher)
        try await picker.open(.single, id: "file-picker", token: token, launcher: launcher)

        try launcher.writeHelperMessage(
            .request(
                sessionToken: token,
                id: "file-picker",
                kind: .cancel,
                command: nil
            ))

        await waitUntil {
            picker.wasCancelled
        }
        await settleAsyncWork()
        #expect(picker.wasCancelled)
        #expect(
            !launcher.receivedAppMessages.contains { message in
                if case .response(_, "file-picker", _, _) = message {
                    return true
                }
                return false
            })
        await model.stopAcceptingSettingsCommandsAndWait()
        model.resumeSettingsCommandsAfterCancelledQuit()
        coordinator.shutdown()
    }

    @Test
    func quittingCancelsAnInFlightHelperFilePickerBeforeDrainingCommands() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        let picker = CancellableSettingsFileImportPicker()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher, picker: picker.choose(mode:))
        model.settingsCoordinator = coordinator

        let token = try await connectSettingsHelper(coordinator: coordinator, launcher: launcher)
        try await picker.open(.single, id: "quit-file-picker", token: token, launcher: launcher)

        await model.stopAcceptingSettingsCommandsAndWait()

        #expect(picker.wasCancelled)
        await waitUntil {
            launcher.receivedAppMessages.contains { message in
                if case let .response(_, "quit-file-picker", _, error) = message {
                    return error == "GlassEQ is shutting down."
                }
                return false
            }
        }
        let pickerResponses = launcher.receivedAppMessages.filter { message in
            if case .response(_, "quit-file-picker", _, _) = message {
                return true
            }
            return false
        }
        #expect(pickerResponses.count == 1)
        #expect(
            pickerResponses.contains { message in
                if case let .response(_, "quit-file-picker", _, error) = message {
                    return error == "GlassEQ is shutting down."
                }
                return false
            })
        model.resumeSettingsCommandsAfterCancelledQuit()
        coordinator.shutdown()
    }

    @Test
    func quittingCancelsAnInFlightInProcessFilePickerBeforeDrainingCommands() async {
        let model = makeModel()
        let picker = CancellableSettingsFileImportPicker()
        let client = CancellableInProcessSettingsClient(
            model: model,
            picker: picker
        )
        let settingsModel = GlassEQSettingsViewModel(client: client)
        model.fallbackEditor = settingsModel
        let pickerTask = Task { @MainActor in
            await settingsModel.perform(.chooseImportFiles(mode: .single))
        }
        await waitUntil {
            picker.hasEntered
        }

        await model.stopAcceptingSettingsCommandsAndWait()

        #expect(picker.wasCancelled)
        #expect(await pickerTask.value == nil)
        #expect(settingsModel.commandErrorMessage == nil)
        model.resumeSettingsCommandsAfterCancelledQuit()
    }

    @Test
    func closingFallbackCancelsItsPickerAndLetsTheNextWindowOpen() async {
        let model = makeModel()
        let picker = CancellableSettingsFileImportPicker()
        let previous = GlassEQSettingsViewModel(
            client: CancellableInProcessSettingsClient(model: model, picker: picker))
        model.fallbackEditor = previous
        let selection = Task { await previous.chooseImportFiles(mode: .stereoPair) }
        #expect(await waitUntil { picker.hasEntered })

        model.inProcessSettingsDidDisappear()
        model.inProcessSettingsDidAppear()

        #expect(await selection.value == nil)
        #expect(picker.wasCancelled)
        #expect(model.fallbackEditor !== previous)
        #expect(model.fallbackEditor?.isConnected == true)
        model.inProcessSettingsDidDisappear()
    }

    @Test
    func settingsHelperDisconnectCancelsItsInFlightFilePicker() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        let picker = CancellableSettingsFileImportPicker()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher, picker: picker.choose(mode:))

        let token = try await connectSettingsHelper(coordinator: coordinator, launcher: launcher)
        try await picker.open(.stereoPair, id: "file-picker", token: token, launcher: launcher)

        try launcher.writeHelperMessage(
            .request(
                sessionToken: token,
                id: "disconnect",
                kind: .disconnect,
                command: nil
            ))

        await waitUntil {
            picker.wasCancelled
        }
        #expect(picker.wasCancelled)
        #expect(!coordinator.hasActiveSessionResourcesForTesting)
        await model.stopAcceptingSettingsCommandsAndWait()
        model.resumeSettingsCommandsAfterCancelledQuit()
    }

    @Test
    func settingsPipeClosureEndsAuditionAndRestoresTheSavedProfile() async throws {
        let engine = FakeAudioEngine()
        let output = makeOutput(uid: "comparison", name: "Output")
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine, lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers, outputDelay: .zero
        )
        model.start()
        observers.observers[0].emit(.success(output))
        #expect(await waitUntil { model.lifecycleState == .running })
        let active = model.activeProfile
        var draft = active
        draft.preampDB = -7
        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)
        model.settingsCoordinator = coordinator
        let token = try await connectSettingsHelper(coordinator: coordinator, launcher: launcher)
        try launcher.writeHelperMessage(
            .request(sessionToken: token, id: "compare", kind: .command, command: .startProgrammeComparison(draft)))
        #expect(await waitUntil { model.programmeComparison.isActive })
        try launcher.writeHelperMessage(
            .request(sessionToken: token, id: "off", kind: .command, command: .selectProgrammeComparison(.reference)))
        #expect(
            await waitUntil {
                launcher.receivedAppMessages.contains {
                    guard case let .response(_, "off", response, nil) = $0 else { return false }
                    return response != nil && response?.snapshot == nil
                }
            })
        #expect(model.programmeComparison.selection == .reference)
        try launcher.closeHelperOutput()
        #expect(await waitUntil { !model.programmeComparison.isActive })
        #expect(engine.updateDSPCalls.last == active)
        #expect(model.activeProfile == active)
        model.stop()
    }

    @Test
    func closingFallbackRejectsQueuedCompareAfterReopen() async throws {
        let model = makeModel()
        model.inProcessSettingsDidAppear()
        let closed = try #require(model.fallbackEditor)
        model.inProcessSettingsDidDisappear()
        #expect(model.fallbackEditor == nil)
        #expect(!closed.isConnected)
        model.inProcessSettingsDidAppear()
        let reopened = try #require(model.fallbackEditor)
        #expect(reopened !== closed)
        await #expect(throws: CancellationError.self) {
            _ = try await model.performSettingsCommand(.startProgrammeComparison(model.activeProfile), from: closed)
        }
        #expect(!model.programmeComparison.isActive)
    }

    @Test
    func settingsLaunchValidationFailureTerminatesPartiallyStartedHelper() async throws {
        let output = makeOutput(name: "Validation Output")
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine, lookup: FakeDefaultOutputLookup(.success(output)), observers: observers, outputDelay: .zero
        )
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        defer { model.stop() }
        try model.startProgrammeComparison(profile: makeProfile(name: "Audition"))
        let launcher = SleepingSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(
            model: model, launcher: launcher,
            validator: SettingsHelperLaunchValidator(
                validatedExecutableURL: { _ in URL(fileURLWithPath: "/bin/sleep") },
                validateRunningProcess: { _, _ in
                    throw SettingsCommandFailure(message: "Intentional post-launch validation failure")
                }
            ))

        let disposition = coordinator.openSettings()

        let process = try #require(launcher.launchedProcesses.first)
        defer {
            if process.isRunning {
                process.terminate()
            }
        }
        #expect(!coordinator.hasActiveSessionResourcesForTesting)
        #expect(model.programmeComparison.isActive)
        if case .inProcessFallback(let reason) = disposition {
            #expect(reason.contains("Intentional post-launch validation failure"))
        } else {
            Issue.record("Expected in-process Settings fallback")
        }
        for _ in 0..<250 {
            if !process.isRunning {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(!process.isRunning)
    }

    @Test
    func settingsLaunchPermissionFailurePreservesActiveComparisonAndRequestsFallback() async throws {
        let output = makeOutput(name: "Comparison Output")
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine, lookup: FakeDefaultOutputLookup(.success(output)), observers: observers, outputDelay: .zero
        )
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        defer { model.stop() }
        try model.startProgrammeComparison(profile: makeProfile(name: "Audition"))
        let coordinator = makeSettingsCoordinator(model: model, launcher: PermissionDeniedSettingsHelperLauncher())

        let disposition = coordinator.openSettings()

        #expect(!coordinator.hasActiveSessionResourcesForTesting)
        #expect(model.programmeComparison.isActive)
        if case .inProcessFallback(let reason) = disposition {
            #expect(reason.contains("Operation not permitted"))
        } else {
            Issue.record("Expected in-process Settings fallback after EPERM")
        }
    }

    @Test
    func settingsHelperExitBeforeConnectingRequestsInProcessFallback() async throws {
        let model = makeModel()
        let coordinator = makeSettingsCoordinator(model: model, launcher: ProcessSettingsHelperLauncher())

        #expect(coordinator.openSettings() == .helper)

        #expect(await waitUntil { model.inProcessSettingsPresentationGeneration == 1 })
        // A fast exit may close the bootstrap writer before the termination notification arrives.
        #expect(model.statusMessage.contains("before connecting"))
        #expect(model.statusMessage.hasSuffix("Opened Settings in GlassEQ instead."))
        #expect(!coordinator.hasActiveSessionResourcesForTesting)
    }

    @Test
    func settingsHelperExitAfterConnectBeforeReadyRequestsInProcessFallback() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)

        #expect(coordinator.openSettings() == .helper)
        let token = try await launcher.bootstrapToken()
        try launcher.sendRequest(token: token, id: "connect", kind: .connect)
        try launcher.closeHelperOutput()

        #expect(await waitUntil { model.inProcessSettingsPresentationGeneration == 1 })
        #expect(model.statusMessage.contains("exited before connecting"))
        #expect(!coordinator.hasActiveSessionResourcesForTesting)
    }

    @Test
    func malformedSettingsIPCBeforeConnectingRequestsInProcessFallback() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)

        #expect(coordinator.openSettings() == .helper)
        try launcher.writeHelperOutput(Data("not-json\n".utf8))

        #expect(await waitUntil { model.inProcessSettingsPresentationGeneration == 1 })
        #expect(model.statusMessage.contains("IPC failed before connecting"))
        #expect(!coordinator.hasActiveSessionResourcesForTesting)
    }

    @Test
    func settingsModelNotificationPublishesMetricsOnlyChanges() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)
        let token = try await connectSettingsHelper(coordinator: coordinator, launcher: launcher)
        let baselineMessageCount = launcher.receivedAppMessages.count

        model.engineMetrics = AudioEngineMetrics(capturedFrames: 42)
        let expectedMetrics = model.settingsMetricsSnapshot()
        coordinator.modelDidChange()

        let expectedMessage = SettingsPipeMessage.event(
            sessionToken: token,
            event: .metricsChanged(expectedMetrics)
        )
        #expect(
            await waitUntil {
                launcher.receivedAppMessages.dropFirst(baselineMessageCount).contains(expectedMessage)
            })
        coordinator.shutdown()
    }

    @Test
    func settingsReadyPublishesChangesThatOccurredAfterConnect() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)

        #expect(coordinator.openSettings() == .helper)
        let token = try await launcher.bootstrapToken()
        try launcher.sendRequest(token: token, id: "connect", kind: .connect)
        #expect(await launcher.awaitResponse(id: "connect"))

        model.statusMessage = "Changed before ready"
        model.engineMetrics = AudioEngineMetrics(capturedFrames: 42)
        coordinator.modelDidChange()
        coordinator.metricsDidChange()
        try launcher.writeHelperOutput(
            SettingsPipeCodec.encodeLine(.request(sessionToken: token, id: "ready", kind: .ready, command: nil))
                + SettingsPipeCodec.encodeLine(
                    .request(sessionToken: token, id: "reset", kind: .command, command: .resetDiagnostics)))
        #expect(await launcher.awaitResponse(id: "reset"))
        let messages = launcher.receivedAppMessages
        let ready = try #require(
            messages.firstIndex { if case .response(_, "ready", _, _) = $0 { true } else { false } })
        let patch = try #require(
            messages.firstIndex { message in
                guard case .event(_, .runtimeStateChanged(let runtime, _)) = message else { return false }
                return runtime.statusMessage == "Changed before ready"
            })
        let captured = try #require(
            messages.firstIndex { message in
                guard case .event(_, .metricsChanged(let metrics)) = message else { return false }
                return metrics.capturedFrames == 42
            })
        let reset = try #require(
            messages.firstIndex { if case .response(_, "reset", _, _) = $0 { true } else { false } })
        #expect(ready < patch)
        #expect(patch < captured)
        #expect(captured < reset)
        #expect(!messages.contains { if case .event(_, .snapshotChanged) = $0 { true } else { false } })
        #expect(coordinator.isHelperReadyForTesting)
        coordinator.shutdown()
    }

    @Test
    func overlappingSettingsCommandsPublishLibraryChangesBeforeAcknowledging() async throws {
        let importer = SuspendedResult<Result<EQProfile, any Error>>()
        let model = makeModel(profileImportOperation: { _, _, _ in await importer.wait() })
        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)
        model.settingsCoordinator = coordinator
        let token = try await connectSettingsHelper(coordinator: coordinator, launcher: launcher)
        let imported = makeProfile(name: "Slow import")
        try launcher.sendRequest(
            token: token, id: "import", kind: .command,
            command: .importProfile(format: .autoEQ, name: imported.name, text: "1 0")
        )
        #expect(await waitUntil { importer.hasEntered })
        model.statusMessage = "Changed during import"
        model.notifyModelDidChange()
        try launcher.sendRequest(token: token, id: "create", kind: .command, command: .createProfile(.parametric))
        #expect(await launcher.awaitResponse(id: "create"))
        importer.complete(with: .success(imported))
        #expect(await launcher.awaitResponse(id: "import"))
        var order: [String] = []
        for message in launcher.receivedAppMessages {
            switch message {
            case .event(_, .runtimeStateChanged(let runtime, _)) where runtime.statusMessage == "Changed during import":
                order.append("intervening patch")
            case .event(_, .snapshotChanged(let snapshot)):
                order.append("library \(snapshot.profiles.count)")
            case .response(_, let id, let response?, nil) where id == "create" || id == "import":
                #expect(response.snapshot == nil)
                order.append(id)
            default:
                break
            }
        }
        #expect(order == ["intervening patch", "library 2", "create", "library 3", "import"])
        #expect(model.selectedProfileID == model.profileStore.profiles.last?.id)
        coordinator.shutdown()
    }

    @Test
    func switchingSavedOutputsUpdatesDraftWithoutResendingProfileLibrary() async throws {
        let outputA = makeOutput(uid: "output-a", name: "DAC A", id: 1)
        let outputB = makeOutput(uid: "output-b", name: "DAC B", id: 2)
        let profileA = makeProfile(name: "Profile A")
        let profileB = makeProfile(name: "Profile B")
        let store = ProfileStore(
            profiles: [profileA, profileB],
            outputMappings: [
                OutputDeviceProfileMapping(outputDeviceUID: outputA.uid, profileID: profileA.id),
                OutputDeviceProfileMapping(outputDeviceUID: outputB.uid, profileID: profileB.id),
            ],
            fallbackProfileID: profileA.id
        )
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(outputA))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            store: store, engine: engine, lookup: lookup, observers: observers,
            outputDelay: .zero)
        await startOnOutput(outputA, model: model, engine: engine, observers: observers)
        defer { model.stop() }
        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)
        model.settingsCoordinator = coordinator
        _ = try await connectSettingsHelper(coordinator: coordinator, launcher: launcher)
        let countAfterConnect = launcher.receivedAppMessages.count

        lookup.result = .success(outputB)
        observers.observers.last?.emit(.success(outputB))
        #expect(await waitUntil { model.activeProfile.id == profileB.id })
        #expect(
            await waitUntil {
                launcher.receivedAppMessages.dropFirst(countAfterConnect).contains {
                    if case .event(_, .runtimeStateChanged(_, let draft)) = $0 {
                        return draft?.id == profileB.id
                    }
                    return false
                }
            })
        let postSwitchMessages = launcher.receivedAppMessages.dropFirst(countAfterConnect)
        #expect(!postSwitchMessages.contains { if case .event(_, .snapshotChanged) = $0 { true } else { false } })
        coordinator.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func quitStopsAudioAndFinishesWithinBoundWhenSettingsHelperStopsReading() async throws {
        let output = makeOutput(name: "Quit Output")
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let largeProfile = EQProfile(
            name: "Large IR",
            mode: .convolution,
            filters: [],
            convolution: .impulseResponse(
                ImpulseResponseSource(sampleRate: 48_000, samples: Array(repeating: 0.25, count: 16_384)))
        )
        let store = ProfileStore(
            profiles: [EQProfile.flatGraphic31, largeProfile], fallbackProfileID: EQProfile.flatGraphic31.id)
        let model = makeModel(
            store: store, engine: engine, lookup: FakeDefaultOutputLookup(.success(output)), observers: observers,
            outputDelay: .zero)
        await startOnOutput(output, model: model, engine: engine, observers: observers)
        let launcher = StallingSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(
            model: model, launcher: launcher,
            validator: SettingsHelperLaunchValidator(
                validatedExecutableURL: { _ in URL(fileURLWithPath: "/usr/bin/python3") },
                validateRunningProcess: { _, _ in }
            ))
        model.settingsCoordinator = coordinator
        #expect(coordinator.openSettings() == .helper)
        let helper = try #require(launcher.helper)
        let process = helper.process
        defer { if process.isRunning { process.terminate() } }
        let marker = try await withTaskCancellationHandler {
            var lines = helper.stallSignal.bytes.lines.makeAsyncIterator()
            return try await lines.next()
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try #require(marker == "stalled" && coordinator.isHelperReadyForTesting)
        // Enqueue an additional library snapshot so the unread stdin pipe buffer is guaranteed full.
        try model.createProfile(kind: .parametric)

        let start = ContinuousClock.now
        await model.cleanupForTerminationAndWait()
        let elapsed = start.duration(to: .now)

        #expect(engine.stopCallCount >= 1)
        #expect(!process.isRunning)
        #expect(elapsed < .seconds(5))
    }

    @Test
    func settingsReadyAcknowledgmentFailureRequestsInProcessFallback() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)

        #expect(coordinator.openSettings() == .helper)
        let token = try await launcher.bootstrapToken()
        try launcher.sendRequest(token: token, id: "connect", kind: .connect)
        #expect(await launcher.awaitResponse(id: "connect"))

        try launcher.closeHelperInput()
        try launcher.sendRequest(token: token, id: "ready", kind: .ready)

        #expect(await waitUntil { model.inProcessSettingsPresentationGeneration == 1 })
        #expect(model.statusMessage.contains("IPC failed before connecting"))
        #expect(!coordinator.isHelperReadyForTesting)
        #expect(!coordinator.hasActiveSessionResourcesForTesting)
    }

    @Test
    func settingsBootstrapWriteFailureRequestsInProcessFallback() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        try launcher.closeHelperInput()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)

        #expect(coordinator.openSettings() == .helper)

        #expect(await waitUntil { model.inProcessSettingsPresentationGeneration == 1 })
        #expect(model.statusMessage.contains("IPC failed before connecting"))
        #expect(!coordinator.hasActiveSessionResourcesForTesting)
    }

    @Test
    func activeInProcessSettingsFallbackIsReusedWithoutLaunchingHelper() {
        let model = makeModel()

        model.inProcessSettingsDidAppear()
        #expect(model.openSettings() == .activeInProcessFallback)

        model.inProcessSettingsDidDisappear()
    }

    @Test
    func pendingInProcessSettingsFallbackIsReusedWithoutLaunchingHelper() {
        let model = makeModel()

        model.requestInProcessSettingsPresentation()
        let firstGeneration = model.inProcessSettingsPresentationGeneration

        #expect(model.openSettings() == .activeInProcessFallback)
        #expect(model.inProcessSettingsPresentationGeneration == firstGeneration + 1)
    }

    @Test
    func aggregateBufferNotificationOpensOutputInTheHelper() async throws {
        let model = makeModel()
        let launcher = ControllableSettingsHelperLauncher()
        let coordinator = makeSettingsCoordinator(model: model, launcher: launcher)
        model.settingsCoordinator = coordinator
        model.openSettings(section: .output)
        #expect(coordinator.hasActiveSessionResourcesForTesting)
        #expect(!model.inProcessSettingsPresentationIsPending)
        let token = try await connectSettingsHelper(coordinator: coordinator, launcher: launcher, open: false)
        let expected = SettingsPipeMessage.event(sessionToken: token, event: .sectionRequested(.output))
        #expect(await waitUntil { launcher.receivedAppMessages.contains(expected) })
        coordinator.shutdown()
    }

    @Test
    func inProcessSettingsFallbackPerformsCommandsAndTracksModelChanges() async throws {
        let model = makeModel()
        model.inProcessSettingsDidAppear()
        let settingsModel = try #require(model.fallbackEditor)
        let profileSnapshotRevision = settingsModel.profileSnapshotRevision

        #expect(settingsModel.isConnected)
        #expect(settingsModel.snapshot == model.settingsSnapshot())
        model.inProcessSettingsDidAppear()
        #expect(model.fallbackEditor === settingsModel)
        #expect(settingsModel.profileSnapshotRevision == profileSnapshotRevision)

        let response = await settingsModel.perform(.createProfile(.parametric))
        #expect(response != nil && response?.snapshot == nil)
        #expect(settingsModel.snapshot.profiles.count == 2)
        #expect(settingsModel.snapshot == model.settingsSnapshot())
    }

    @Test
    func settingsHelperValidationChecksContainmentBundleIDAndSigningPolicy() throws {
        let (root, hostURL, helperURL) = try makeHostAndHelperBundles()
        defer { try? FileManager.default.removeItem(at: root) }

        let validator = FakeCodeSigningValidator(signatures: [
            hostURL.standardizedFileURL.path: hostSignature,
            helperURL.standardizedFileURL.path: helperSignature,
        ])

        let executableURL = try SettingsHelperVerifier.validatedExecutableURL(
            for: helperURL,
            hostBundleURL: hostURL,
            codeSigningValidator: validator
        )

        #expect(executableURL.lastPathComponent == "GlassEQSettings")

        let wrongBundleURL =
            hostURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent("WrongSettings.app", isDirectory: true)
        try makeFakeAppBundle(
            at: wrongBundleURL, bundleIdentifier: "com.example.wrong", executableName: "GlassEQSettings")
        #expect(throws: SettingsCommandFailure.self) {
            _ = try SettingsHelperVerifier.validatedExecutableURL(
                for: wrongBundleURL,
                hostBundleURL: hostURL,
                codeSigningValidator: validator
            )
        }

        let outsideURL =
            root
            .appendingPathComponent("Outside", isDirectory: true)
            .appendingPathComponent("GlassEQSettings.app", isDirectory: true)
        try makeFakeAppBundle(
            at: outsideURL,
            bundleIdentifier: SettingsHelperVerifier.helperBundleIdentifier,
            executableName: "GlassEQSettings"
        )
        #expect(throws: SettingsCommandFailure.self) {
            _ = try SettingsHelperVerifier.validatedExecutableURL(
                for: outsideURL,
                hostBundleURL: hostURL,
                codeSigningValidator: validator
            )
        }

        let mismatchedTeam = FakeCodeSigningValidator(signatures: [
            hostURL.standardizedFileURL.path: hostSignature,
            helperURL.standardizedFileURL.path: SettingsCodeSignatureInfo(
                signingIdentifier: SettingsHelperVerifier.helperBundleIdentifier, teamIdentifier: "OTHERTEAM"),
        ])
        #expect(throws: SettingsCommandFailure.self) {
            _ = try SettingsHelperVerifier.validatedExecutableURL(
                for: helperURL,
                hostBundleURL: hostURL,
                codeSigningValidator: mismatchedTeam
            )
        }

        let missingIdentifier = FakeCodeSigningValidator(signatures: [
            hostURL.standardizedFileURL.path: hostSignature,
            helperURL.standardizedFileURL.path: SettingsCodeSignatureInfo(
                signingIdentifier: nil, teamIdentifier: "TEAMID"),
        ])
        #expect(throws: SettingsCommandFailure.self) {
            _ = try SettingsHelperVerifier.validatedExecutableURL(
                for: helperURL,
                hostBundleURL: hostURL,
                codeSigningValidator: missingIdentifier
            )
        }

        let adHoc = FakeCodeSigningValidator(signatures: [
            hostURL.standardizedFileURL.path: SettingsCodeSignatureInfo(
                signingIdentifier: SettingsHelperVerifier.hostBundleIdentifier, teamIdentifier: nil),
            helperURL.standardizedFileURL.path: SettingsCodeSignatureInfo(
                signingIdentifier: SettingsHelperVerifier.helperBundleIdentifier, teamIdentifier: nil),
        ])
        _ = try SettingsHelperVerifier.validatedExecutableURL(
            for: helperURL,
            hostBundleURL: hostURL,
            codeSigningValidator: adHoc
        )
    }

    @Test
    func settingsHelperRunningValidationFallsBackWhenLaunchServicesHasNoBundleURL() throws {
        let (root, hostURL, helperURL) = try makeHostAndHelperBundles()
        defer { try? FileManager.default.removeItem(at: root) }

        try validateRunningHelper(
            host: hostURL, helper: helperURL, reportedBundle: nil, executable: helperExecutableURL(for: helperURL))
    }

    @Test
    func settingsHelperRunningValidationRejectsMissingProcessSignature() throws {
        let (root, hostURL, helperURL) = try makeHostAndHelperBundles()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: SettingsCommandFailure.self) {
            try validateRunningHelper(
                host: hostURL, helper: helperURL, reportedBundle: nil, executable: helperExecutableURL(for: helperURL),
                processSignature: nil)
        }
    }

    @Test(arguments: ["/Applications/GlassEQ.app/Contents/MacOS/GlassEQ", "/tmp/Ääni 🎧/GlassEQ"])
    func settingsHelperExecutablePathPreservesValidUTF8(_ path: String) {
        #expect(SettingsHelperVerifier.executableURL(pathBytes: path.utf8.map { CChar(bitPattern: $0) })?.path == path)
    }

    @Test(
        arguments: ["/Applications/GlassEQ.app/Contents/MacOS/GlassEQ", "/tmp/Ääni 🎧/GlassEQ"],
        [[CChar(0)], [0, 0, 0], [0, -1, 65]]
    )
    func settingsHelperExecutablePathStopsAtFirstNUL(_ path: String, suffix: [CChar]) {
        let bytes = path.utf8.map { CChar(bitPattern: $0) }
        #expect(SettingsHelperVerifier.executableURL(pathBytes: bytes + suffix)?.path == path)
    }

    @Test(arguments: [[UInt8(0xFF)], [0xC3], [0xC0, 0xAF]])
    func settingsHelperExecutablePathRejectsInvalidUTF8(_ suffix: [UInt8]) {
        let bytes = Array("/Applications/".utf8) + suffix + Array("/GlassEQ".utf8) + [0]
        #expect(SettingsHelperVerifier.executableURL(pathBytes: bytes.map { CChar(bitPattern: $0) }) == nil)
    }

    @Test(arguments: [false, true])
    func settingsHelperRunningValidationAcceptsSymlinkAliases(hasRunningBundleURL: Bool) throws {
        let (root, hostURL, helperURL) = try makeHostAndHelperBundles()
        defer { try? FileManager.default.removeItem(at: root) }

        let aliasHostURL = root.appendingPathComponent("Alias.app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: aliasHostURL, withDestinationURL: hostURL)
        let aliasHelperURL = aliasHostURL.appendingPathComponent(
            "Contents/Helpers/GlassEQSettings.app", isDirectory: true)
        let validator = FakeCodeSigningValidator(signatures: [
            aliasHostURL.standardizedFileURL.path: hostSignature,
            helperURL.standardizedFileURL.path: helperSignature,
            aliasHelperURL.standardizedFileURL.path: helperSignature,
            "pid:123": helperSignature,
        ])

        _ = try SettingsHelperVerifier.validatedExecutableURL(
            for: aliasHelperURL,
            hostBundleURL: aliasHostURL,
            codeSigningValidator: validator
        )
        try SettingsHelperVerifier.validateRunningProcess(
            processIdentifier: 123,
            expectedHelperURL: aliasHelperURL,
            hostBundleURL: aliasHostURL,
            runningBundleURL: { _ in hasRunningBundleURL ? helperURL : nil },
            processExecutableURL: { _ in helperExecutableURL(for: helperURL) },
            codeSigningValidator: validator
        )
    }

    @Test(arguments: [false, true])
    func settingsHelperRunningValidationRejectsDifferentOrMissingExecutable(actualExecutableExists: Bool) throws {
        let (root, hostURL, helperURL) = try makeHostAndHelperBundles()
        defer { try? FileManager.default.removeItem(at: root) }

        let otherExecutableURL = root.appendingPathComponent("OtherSettings", isDirectory: false)
        if actualExecutableExists {
            try FileManager.default.copyItem(at: helperExecutableURL(for: helperURL), to: otherExecutableURL)
        }
        #expect(throws: SettingsCommandFailure.self) {
            try validateRunningHelper(
                host: hostURL, helper: helperURL, reportedBundle: helperURL, executable: otherExecutableURL)
        }
    }

    @Test
    func settingsHelperRunningValidationRejectsMissingResolvedBundleIdentity() throws {
        let (root, hostURL, helperURL) = try makeHostAndHelperBundles()
        defer { try? FileManager.default.removeItem(at: root) }

        let missingBundleURL = root.appendingPathComponent("Missing.app", isDirectory: true)
        #expect(throws: SettingsCommandFailure.self) {
            try validateRunningHelper(
                host: hostURL, helper: helperURL, reportedBundle: missingBundleURL,
                executable: helperExecutableURL(for: helperURL))
        }
    }

    @Test
    func settingsHelperRunningValidationRejectsUnexpectedResolvedBundleURL() throws {
        let (root, hostURL, helperURL) = try makeHostAndHelperBundles()
        defer { try? FileManager.default.removeItem(at: root) }
        let otherURL = root.appendingPathComponent("OtherSettings.app", isDirectory: true)
        try makeFakeAppBundle(
            at: otherURL,
            bundleIdentifier: SettingsHelperVerifier.helperBundleIdentifier,
            executableName: "GlassEQSettings"
        )
        #expect(throws: SettingsCommandFailure.self) {
            try validateRunningHelper(
                host: hostURL, helper: helperURL, reportedBundle: otherURL,
                executable: helperExecutableURL(for: otherURL))
        }
    }
}

@MainActor
private func storeEditedProfile(_ profile: EQProfile, in model: GlassEQAppModel) throws {
    var store = model.profileStore
    let index = try #require(store.profiles.firstIndex { $0.id == profile.id })
    store.profiles[index] = profile
    try model.commitProfileStore(store)
}

@MainActor
@discardableResult
private func startOnOutput(
    _ output: AudioOutputDevice,
    model: GlassEQAppModel,
    engine: FakeAudioEngine,
    observers: FakeDefaultOutputObserverFactory
) async -> FakeDefaultOutputObserver {
    model.start()
    let observer = observers.observers[0]
    observer.emit(.success(output))
    await waitUntil { model.lifecycleState == .running && engine.startCalls.count == 1 }
    return observer
}

@MainActor
private func makeRouteModel(
    output: AudioOutputDevice,
    store: ProfileStore? = nil,
    outputDelay: Duration = .zero,
    wakeDelay: Duration? = nil
) -> (GlassEQAppModel, FakeAudioEngine, FakeDefaultOutputLookup, FakeDefaultOutputObserverFactory) {
    let engine = FakeAudioEngine()
    let lookup = FakeDefaultOutputLookup(.success(output))
    let observers = FakeDefaultOutputObserverFactory()
    let model = makeModel(
        store: store, engine: engine, lookup: lookup, observers: observers,
        outputDelay: outputDelay, wakeDelay: wakeDelay
    )
    return (model, engine, lookup, observers)
}

private final class InMemoryBypassDefaults: UserDefaults {
    private let values: Mutex<[String: Bool]>

    init(bypassed: Bool) {
        self.values = Mutex(["equalizer.isBypassed": bypassed])
        super.init(suiteName: nil)!
    }

    override func bool(forKey defaultName: String) -> Bool {
        values.withLock { $0[defaultName] ?? false }
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        values.withLock { $0[defaultName] = value }
    }
}

@MainActor
private func makeModel(
    store: ProfileStore? = nil,
    loadFromDisk: Bool = false,
    bypassDefaults: UserDefaults? = nil,
    initiallyBypassed: Bool = false,
    storeURL: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("GlassEQAppTests-\(UUID().uuidString).json"),
    engine: FakeAudioEngine = FakeAudioEngine(),
    lookup: FakeDefaultOutputLookup = FakeDefaultOutputLookup(.success(makeOutput())),
    observers: FakeDefaultOutputObserverFactory = FakeDefaultOutputObserverFactory(),
    workspaceOpener: FakeWorkspaceOpener = FakeWorkspaceOpener(results: []),
    profileImportOperation: (@Sendable (ImportFormat, String, String) async -> Result<EQProfile, any Error>)? = nil,
    saveDelay: Duration = .zero,
    outputDelay: Duration? = nil,
    outputSleep: @escaping @MainActor @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    },
    wakeDelay: Duration? = nil,
    aggregateStabilityDelay: Duration = .zero,
    aggregateCleanSessionDuration: Duration = .seconds(5 * 60),
    renderWatchdogStallThreshold: Duration = AudioRenderWatchdog.defaultStallThreshold,
    renderWatchdogRepeatedFailureWindow: Duration = AudioRenderWatchdog.defaultRepeatedFailureWindow,
    renderWatchdogPollInterval: Duration = .milliseconds(500),
    aggregateBufferNotifier: (any AggregateBufferChangeNotifying)? = nil,
    licensing: LicensingSource = .disabled,
    licenseStopTransitionTimeout: Duration = .milliseconds(500),
    licenseOperationCancellationGrace: Duration = .seconds(3),
    autoStart: Bool = false
) -> GlassEQAppModel {
    let providedStore = loadFromDisk ? nil : (store ?? ProfileStore(profiles: [makeProfile(name: "Fallback")]))
    return GlassEQAppModel(
        profileStore: providedStore,
        storeURL: storeURL,
        engine: engine,
        defaultOutputLookup: lookup,
        makeObserver: { observers.makeObserver(onChange: $0) },
        bypassDefaults: bypassDefaults ?? (initiallyBypassed ? InMemoryBypassDefaults(bypassed: true) : nil),
        autoStart: autoStart,
        installLifecycleObservers: false,
        registerAppDelegate: false,
        openURL: { workspaceOpener.open($0) },
        profileImportOperation: profileImportOperation,
        timing: GlassEQAppModel.TimingPolicy(
            saveDebounceDelay: saveDelay,
            outputChangeSettlingDelayOverride: outputDelay,
            outputChangeSleep: outputSleep,
            wakeReconnectDelayOverride: wakeDelay,
            aggregateStabilitySettlingDelay: aggregateStabilityDelay,
            aggregateCleanSessionDuration: aggregateCleanSessionDuration,
            renderWatchdogStallThreshold: renderWatchdogStallThreshold,
            renderWatchdogRepeatedFailureWindow: renderWatchdogRepeatedFailureWindow,
            renderWatchdogPollInterval: renderWatchdogPollInterval,
            licenseStopTransitionTimeout: licenseStopTransitionTimeout,
            licenseOperationCancellationGrace: licenseOperationCancellationGrace
        ),
        aggregateBufferPolicyURL: storeURL.deletingPathExtension()
            .appendingPathExtension("aggregate-buffer-policy.json"),
        aggregateBufferNotifier: aggregateBufferNotifier,
        licensing: licensing
    )
}

@MainActor
private final class OutputSettlementGate {
    private var isHeld = false
    private var waiters: [AsyncStream<Void>.Continuation] = []
    private(set) var waitCount = 0

    func hold() {
        isHeld = true
    }

    func sleep(for _: Duration) async {
        guard isHeld else { return }
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        waiters.append(continuation)
        waitCount += 1
        for await _ in stream {}
    }

    func release() {
        isHeld = false
        for waiter in waiters { waiter.finish() }
        waiters.removeAll()
    }
}

@MainActor
private final class SuspendedResult<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?
    var hasEntered: Bool { continuation != nil }

    func wait() async -> Value {
        await withCheckedContinuation { continuation = $0 }
    }

    func complete(with value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

@MainActor
private final class CancellableSettingsFileImportPicker {
    private(set) var hasEntered = false
    private(set) var wasCancelled = false

    func open(
        _ mode: SettingsFileImportMode, id: String, token: String, launcher: ControllableSettingsHelperLauncher
    ) async throws {
        try launcher.writeHelperMessage(
            .request(sessionToken: token, id: id, kind: .command, command: .chooseImportFiles(mode: mode)))
        await waitUntil { hasEntered }
    }

    func choose(
        mode: SettingsFileImportMode
    ) async throws -> SettingsFileImportSelectionDTO? {
        hasEntered = true
        do {
            try await Task.sleep(for: .seconds(30))
            return nil
        } catch is CancellationError {
            wasCancelled = true
            throw CancellationError()
        }
    }
}

@MainActor
private final class CancellableInProcessSettingsClient: SettingsCommanding {
    private weak var model: GlassEQAppModel?
    private let picker: CancellableSettingsFileImportPicker

    init(model: GlassEQAppModel, picker: CancellableSettingsFileImportPicker) {
        self.model = model
        self.picker = picker
    }

    func perform(_ command: SettingsCommand) async throws -> SettingsCommandResponse {
        guard let model else {
            throw SettingsCommandFailure(message: "GlassEQ is shutting down.")
        }
        return try await model.performSettingsCommand(command, picker: picker.choose(mode:))
    }
}

private func makeProfile(name: String) -> EQProfile {
    EQProfile(name: name, mode: .parametric, filters: [])
}

private func makeImpulseResponseProfile(
    name: String,
    sampleRate: Double
) -> EQProfile {
    EQProfile(
        name: name,
        mode: .convolution,
        filters: [],
        convolution: .impulseResponse(
            ImpulseResponseSource(
                sampleRate: sampleRate,
                samples: [1, 0.25, -0.125]
            ))
    )
}

private func makeMappedStore(fallback: EQProfile, assigning profile: EQProfile, to output: AudioOutputDevice)
    -> ProfileStore
{
    ProfileStore(
        profiles: [fallback, profile],
        outputMappings: [.init(outputDeviceUID: output.uid, profileID: profile.id)],
        fallbackProfileID: fallback.id)
}

private func makeStore(profileCount: Int) -> ProfileStore {
    let profiles = (0..<profileCount).map { index in
        makeProfile(name: "Profile \(index)")
    }
    return ProfileStore(profiles: profiles, fallbackProfileID: profiles[0].id)
}

private func makeOutput(
    uid: String = "output",
    name: String = "Output",
    id: AudioObjectID = 100,
    nominalSampleRate: Double = 48_000,
    bufferFrameSize: UInt32 = 256,
    transportType: UInt32? = nil
) -> AudioOutputDevice {
    AudioOutputDevice(
        id: id,
        uid: uid,
        name: name,
        nominalSampleRate: nominalSampleRate,
        outputChannelCount: 2,
        bufferFrameSize: bufferFrameSize,
        transportType: transportType
    )
}

private func temporaryAppStoreURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("GlassEQAppTests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("Profiles.json")
}

private func removeTemporaryStoreDirectory(for url: URL) {
    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
}

private func makeHostAndHelperBundles() throws -> (root: URL, host: URL, helper: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let host = root.appendingPathComponent("GlassEQ.app", isDirectory: true)
    let helper = host.appendingPathComponent("Contents/Helpers/GlassEQSettings.app", isDirectory: true)
    try makeFakeAppBundle(
        at: helper, bundleIdentifier: SettingsHelperVerifier.helperBundleIdentifier, executableName: "GlassEQSettings")
    return (root, host, helper)
}

private func makeFakeAppBundle(
    at appURL: URL,
    bundleIdentifier: String,
    executableName: String
) throws {
    let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
    let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)
    let info: NSDictionary = [
        "CFBundleIdentifier": bundleIdentifier,
        "CFBundleExecutable": executableName,
        "CFBundlePackageType": "APPL",
    ]
    let plistURL = contentsURL.appendingPathComponent("Info.plist")
    guard info.write(to: plistURL, atomically: true) else {
        Issue.record("Failed to write fake app Info.plist")
        return
    }
    let executableURL = macOSURL.appendingPathComponent(executableName, isDirectory: false)
    FileManager.default.createFile(atPath: executableURL.path, contents: Data("#!/bin/sh\n".utf8))
}

private func helperExecutableURL(for helperURL: URL) -> URL {
    helperURL
        .appendingPathComponent("Contents", isDirectory: true)
        .appendingPathComponent("MacOS", isDirectory: true)
        .appendingPathComponent("GlassEQSettings", isDirectory: false)
        .standardizedFileURL
}

private func settleAsyncWork() async {
    try? await Task.sleep(for: .milliseconds(20))
}

@MainActor
private func makeSettingsCoordinator(
    model: GlassEQAppModel,
    launcher: any SettingsHelperLaunching,
    validator: SettingsHelperLaunchValidator = SettingsHelperLaunchValidator(
        validatedExecutableURL: { _ in URL(fileURLWithPath: "/usr/bin/true") },
        validateRunningProcess: { _, _ in }
    ),
    picker: @escaping @MainActor (SettingsFileImportMode) async throws -> SettingsFileImportSelectionDTO? =
        SettingsFileImportPicker.choose(mode:)
) -> SettingsCoordinator {
    SettingsCoordinator(
        model: model, helperLauncher: launcher, helperValidator: validator,
        settingsHelperURLProvider: { URL(fileURLWithPath: "/tmp/GlassEQSettings.app") },
        fileImportPicker: picker
    )
}

@MainActor
private func connectSettingsHelper(
    coordinator: SettingsCoordinator,
    launcher: ControllableSettingsHelperLauncher,
    open: Bool = true
) async throws -> String {
    if open {
        #expect(coordinator.openSettings() == .helper)
    }
    let token = try await launcher.bootstrapToken()
    try launcher.writeHelperMessage(
        .request(
            sessionToken: token,
            id: "connect",
            kind: .connect,
            command: nil
        ))
    try launcher.writeHelperMessage(
        .request(
            sessionToken: token,
            id: "ready",
            kind: .ready,
            command: nil
        ))
    await waitUntil {
        coordinator.isHelperReadyForTesting
    }
    #expect(coordinator.isHelperReadyForTesting)
    return token
}

@MainActor
@discardableResult
private func waitUntil(
    maxAttempts: Int = 100,
    _ predicate: @MainActor () -> Bool
) async -> Bool {
    for _ in 0..<maxAttempts {
        if predicate() {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return predicate()
}

private enum TestAudioError: Error, Equatable {
    case startFailed
    case updateFailed
    case defaultOutputUnavailable
}

@MainActor
private final class FakeWorkspaceOpener {
    private var results: [Bool]
    private(set) var openedURLs: [URL] = []

    init(results: [Bool]) {
        self.results = results
    }

    func open(_ url: URL) -> Bool {
        openedURLs.append(url)
        guard !results.isEmpty else {
            return true
        }
        return results.removeFirst()
    }
}

private let hostSignature = SettingsCodeSignatureInfo(
    signingIdentifier: SettingsHelperVerifier.hostBundleIdentifier, teamIdentifier: "TEAMID")
private let helperSignature = SettingsCodeSignatureInfo(
    signingIdentifier: SettingsHelperVerifier.helperBundleIdentifier, teamIdentifier: "TEAMID")

private func validateRunningHelper(
    host: URL, helper: URL, reportedBundle: URL?, executable: URL,
    processSignature: SettingsCodeSignatureInfo? = helperSignature
) throws {
    var signatures = [host.standardizedFileURL.path: hostSignature, helper.standardizedFileURL.path: helperSignature]
    if let reportedBundle { signatures[reportedBundle.standardizedFileURL.path] = helperSignature }
    signatures["pid:123"] = processSignature
    try SettingsHelperVerifier.validateRunningProcess(
        processIdentifier: 123, expectedHelperURL: helper, hostBundleURL: host,
        runningBundleURL: { _ in reportedBundle }, processExecutableURL: { _ in executable },
        codeSigningValidator: FakeCodeSigningValidator(signatures: signatures))
}

private struct FakeCodeSigningValidator: SettingsCodeSigningValidating {
    var signatures: [String: SettingsCodeSignatureInfo]

    func signatureInfo(for url: URL) throws -> SettingsCodeSignatureInfo {
        let normalized = url.resolvingSymlinksInPath().standardizedFileURL.path
        if let signature = signatures[url.standardizedFileURL.path] ?? signatures[normalized]
            ?? signatures.first(where: {
                URL(fileURLWithPath: $0.key).resolvingSymlinksInPath().standardizedFileURL.path == normalized
            })?.value
        {
            return signature
        }
        throw SettingsCommandFailure(message: "Missing fake signature")
    }

    func signatureInfo(forProcessIdentifier processIdentifier: pid_t) throws -> SettingsCodeSignatureInfo {
        guard let signature = signatures["pid:\(processIdentifier)"] else {
            throw SettingsCommandFailure(message: "Missing fake process signature")
        }
        return signature
    }
}

private struct PermissionDeniedSettingsHelperLauncher: SettingsHelperLaunching {
    func launch(
        executableURL: URL,
        arguments: [String],
        terminationHandler: @escaping @Sendable (Process) -> Void
    ) throws -> SettingsHelperLaunch {
        throw POSIXError(.EPERM)
    }
}

private final class ControllableSettingsHelperLauncher: SettingsHelperLaunching, @unchecked Sendable {
    private let input = Pipe()
    private let output = Pipe()
    private let error = Pipe()
    private let messages = Mutex<[SettingsPipeMessage]>([])
    private var appReadPump: SettingsPipeReadPump?
    private var inputClosed = false

    var receivedAppMessages: [SettingsPipeMessage] {
        messages.withLock { $0 }
    }

    func launch(
        executableURL: URL,
        arguments: [String],
        terminationHandler: @escaping @Sendable (Process) -> Void
    ) throws -> SettingsHelperLaunch {
        if !inputClosed {
            let pump = SettingsPipeReadPump(
                label: "com.glasseq.tests.settings-helper-input",
                onMessages: { [weak self] result in
                    guard let self, case .success(let messages) = result else { return }
                    self.messages.withLock { $0.append(contentsOf: messages) }
                },
                onEndOfFile: {}
            )
            appReadPump = pump
            pump.install(on: input.fileHandleForReading)
        }
        return SettingsHelperLaunch(process: Process(), input: input, output: output, error: error)
    }

    @MainActor
    func bootstrapToken(sourceLocation: SourceLocation = #_sourceLocation) async throws -> String {
        try #require(await waitUntil { !receivedAppMessages.isEmpty }, sourceLocation: sourceLocation)
        guard case .bootstrap(let token) = receivedAppMessages.first else {
            throw SettingsCommandFailure(message: "Expected the first helper message to be the session bootstrap.")
        }
        return token
    }

    func writeHelperOutput(_ data: Data) throws {
        try output.fileHandleForWriting.write(contentsOf: data)
    }

    func writeHelperMessage(_ message: SettingsPipeMessage) throws {
        try writeHelperOutput(SettingsPipeCodec.encodeLine(message))
    }

    func sendRequest(
        token: String, id: String, kind: SettingsPipeRequestKind, command: SettingsCommand? = nil
    ) throws {
        try writeHelperMessage(.request(sessionToken: token, id: id, kind: kind, command: command))
    }

    @MainActor
    func awaitResponse(id: String) async -> Bool {
        await waitUntil {
            self.receivedAppMessages.contains {
                if case .response(_, id, _, _) = $0 { true } else { false }
            }
        }
    }

    func closeHelperOutput() throws {
        try output.fileHandleForWriting.close()
    }

    func closeHelperInput() throws {
        inputClosed = true
        appReadPump?.invalidate(handle: input.fileHandleForReading)
        appReadPump = nil
        try input.fileHandleForReading.close()
    }
}

private final class SleepingSettingsHelperLauncher: SettingsHelperLaunching {
    private(set) var launchedProcesses: [Process] = []

    func launch(
        executableURL: URL,
        arguments: [String],
        terminationHandler: @escaping @Sendable (Process) -> Void
    ) throws -> SettingsHelperLaunch {
        let launch = try ProcessSettingsHelperLauncher().launch(
            executableURL: executableURL, arguments: ["60"], terminationHandler: terminationHandler)
        launchedProcesses.append(launch.process)
        return launch
    }
}

private final class StallingSettingsHelperLauncher: SettingsHelperLaunching {
    private(set) var helper: (process: Process, stallSignal: FileHandle)?
    private let hostError = Pipe()

    func launch(
        executableURL: URL,
        arguments: [String],
        terminationHandler: @escaping @Sendable (Process) -> Void
    ) throws -> SettingsHelperLaunch {
        let script = """
            import json, sys, time
            token = json.loads(sys.stdin.readline())["bootstrap"]["sessionToken"]
            for kind in ("connect", "ready"):
                sys.stdout.write(json.dumps({"request": {"id": kind, "kind": kind, "sessionToken": token}}) + "\\n")
                sys.stdout.flush()
                sys.stdin.readline()
            for line in sys.stdin:
                if "focusRequested" in json.loads(line).get("event", {}).get("event", {}):
                    print("stalled", file=sys.stderr, flush=True)
                    time.sleep(60)
                    break
            """
        var launch = try ProcessSettingsHelperLauncher().launch(
            executableURL: executableURL, arguments: ["-u", "-c", script], terminationHandler: terminationHandler)
        helper = (launch.process, launch.error.fileHandleForReading)
        // The child's stderr signals that it has read the host's post-ready focus event.
        launch.error = hostError
        return launch
    }
}

private final class FakeDefaultOutputLookup: DefaultOutputLookingUp {
    private struct Storage {
        var defaultOutputCalls = 0
        var nextLookupGate: OutputSettlementGate?
        var result: Result<AudioOutputDevice, Error>
    }

    private let storage: Mutex<Storage>

    var defaultOutputCalls: Int { storage.withLock { $0.defaultOutputCalls } }
    var result: Result<AudioOutputDevice, Error> {
        get { storage.withLock { $0.result } }
        set { storage.withLock { $0.result = newValue } }
    }

    init(_ result: Result<AudioOutputDevice, Error>) {
        self.storage = Mutex(Storage(result: result))
    }

    func blockNextLookup(_ gate: OutputSettlementGate) {
        storage.withLock { $0.nextLookupGate = gate }
    }

    @concurrent
    func readDefaultOutput() async -> AudioOutputDevice? {
        let gate = storage.withLock {
            defer { $0.nextLookupGate = nil }
            return $0.nextLookupGate
        }
        if let gate { await gate.sleep(for: .zero) }
        return try? defaultOutputDevice()
    }

    func defaultOutputDevice() throws -> AudioOutputDevice {
        let result = storage.withLock {
            $0.defaultOutputCalls += 1
            return $0.result
        }
        return try result.get()
    }
}

private actor ObserverStartGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private final class FakeDefaultOutputObserverFactory {
    private let startError: Error?
    private let startGate: ObserverStartGate?
    private(set) var observers: [FakeDefaultOutputObserver] = []

    init(startError: Error? = nil, startGate: ObserverStartGate? = nil) {
        self.startGate = startGate
        self.startError = startError
    }

    func makeObserver(onChange: @escaping DefaultOutputObserverHandler) -> any DefaultOutputObserving {
        let observer = FakeDefaultOutputObserver(
            onChange: onChange,
            startError: startError, startGate: startGate
        )
        observers.append(observer)
        return observer
    }
}

private final class FakeDefaultOutputObserver: DefaultOutputObserving {
    private struct Storage {
        var startCalls: [Bool] = []
        var stopCallCount = 0
        var startError: Error?
    }

    private let onChange: DefaultOutputObserverHandler
    private let storage: Mutex<Storage>
    private let startGate: ObserverStartGate?

    var startCalls: [Bool] { storage.withLock { $0.startCalls } }
    var stopCallCount: Int { storage.withLock { $0.stopCallCount } }

    init(
        onChange: @escaping DefaultOutputObserverHandler,
        startError: Error?, startGate: ObserverStartGate?
    ) {
        self.startGate = startGate
        self.onChange = onChange
        self.storage = Mutex(Storage(startError: startError))
    }

    func clearStartError() {
        storage.withLock { $0.startError = nil }
    }

    func startAsync(sendInitialValue: Bool) async throws {
        let startError = storage.withLock {
            $0.startCalls.append(sendInitialValue)
            return $0.startError
        }
        if let startGate { await startGate.wait() }
        if let startError { throw startError }
    }

    func stopAsync() async {
        storage.withLock { $0.stopCallCount += 1 }
    }

    func emit(
        _ result: Result<AudioOutputDevice, Error>,
        reason: DefaultOutputDeviceChangeReason = .settled
    ) {
        onChange(result, reason)
    }
}

@dynamicMemberLookup
private final class FakeAudioEngine: AudioEngineControlling {
    struct StartCall: Equatable {
        var output: AudioOutputDevice
        var profile: EQProfile
        var aggregateBufferFrameSize: UInt32
    }

    struct Storage {
        var state: AudioEngineState = .stopped
        var startError: Error?
        var startAcquiresMute = true
        var suspensionError: Error?
        var suspensionBlocker: FakeStartBlocker?
        var startErrorProfileID: UUID?
        var startErrorPreservesRunningState = false
        var updateError: Error?
        var updateErrorPreservesRunningState = false
        var updateDSPResult = true
        var startDelaySeconds: TimeInterval = 0
        var blockers: [Operation: FakeStartBlocker] = [:]
        var startCalls: [StartCall] = []
        var updateCalls: [EQProfile] = []
        var updateDSPCalls: [EQProfile] = []
        var programmeComparisonCalls: [EQProfile] = []
        var programmeComparisonSelections: [EQProgrammeComparisonSelection] = []
        var programmeComparisonSnapshot = EQProgrammeComparisonSnapshot()
        var snapshotProgrammeComparisonCallCount = 0
        var dspTransitionProgress = DSPTransitionProgress()
        var pendingDSPTransitionIDs: [UInt64] = []
        var deferDSPTransitionCompletion = false
        var metrics = AudioEngineMetrics()
        var playingOnStartNumber: Int?
        var snapshotMetricsCallCount = 0
        var events: [String] = []
        var preferredAggregateBufferFrameSize: UInt32 = 16
        var fingerprintCalls = 0
        var nativeOutputStreamIndex = 0
        var reflectPreferredAggregateBufferFrameSize = false
        var forcedAppliedAggregateBufferFrameSize: UInt32?
        var latencyMetadata: AudioEngineLatencyMetadata?
        var holdsProcessingMute = false
        var handbackCount = 0
        var handbackGate: FakeStartBlocker?
    }

    private let storage = Mutex(Storage())

    subscript<Value: Sendable>(dynamicMember key: WritableKeyPath<Storage, Value>) -> Value {
        get { storage.withLock { $0[keyPath: key] } }
        set { storage.withLock { $0[keyPath: key] = newValue } }
    }

    var state: AudioEngineState {
        get { self[dynamicMember: \.state] }
        set { self[dynamicMember: \.state] = newValue }
    }
    var holdsProcessingMute: Bool { storage.withLock { $0.holdsProcessingMute } }

    var stopCallCount: Int { self.events.count { $0 == "stop" } }
    var muteOutputCallCount: Int { self.events.count { $0 == "mute" } }
    var resumeOutputCallCount: Int { self.events.count { $0 == "resume" } }

    func rejectStartKeepingRunningProfile(_ requestedProfile: EQProfile) {
        storage.withLock {
            $0.startError = TestAudioError.startFailed
            $0.startErrorProfileID = requestedProfile.id
            $0.startErrorPreservesRunningState = true
        }
    }

    func rejectProfileUpdates() {
        storage.withLock {
            $0.updateDSPResult = false
            $0.updateError = TestAudioError.updateFailed
            $0.updateErrorPreservesRunningState = true
        }
    }

    enum Operation: Hashable {
        case start(outputUID: String)
        case update(profileID: UUID)
        case setBufferSize(UInt32)
    }

    func block(_ operation: Operation) {
        storage.withLock { stored in stored.blockers[operation] = FakeStartBlocker() }
    }

    func waitUntilBlocked(_ operation: Operation, timeout: DispatchTime) -> Bool {
        let blocker = storage.withLock { stored in stored.blockers[operation] }
        return blocker?.waitUntilEntered(timeout: timeout) ?? false
    }

    func unblock(_ operation: Operation) {
        let blocker = storage.withLock { stored in stored.blockers.removeValue(forKey: operation) }
        blocker?.unblock()
    }

    func suspendRenderer() throws {
        let blocker = storage.withLock { $0.suspensionBlocker }
        blocker?.waitUntilUnblocked()
        if let error = storage.withLock({ $0.suspensionError }) { throw error }
        tearDownRenderer(keepingMute: true)
    }

    func start(output: AudioOutputDevice, profile: EQProfile) throws {
        let startControl = storage.withLock { stored in
            if stored.startAcquiresMute { stored.holdsProcessingMute = true }
            stored.events.append("start:\(output.uid)")
            stored.startCalls.append(
                StartCall(
                    output: output,
                    profile: profile,
                    aggregateBufferFrameSize: stored.preferredAggregateBufferFrameSize
                ))
            return (
                delay: stored.startDelaySeconds,
                blocker: stored.blockers[.start(outputUID: output.uid)],
                error: stored.startErrorProfileID == nil || stored.startErrorProfileID == profile.id
                    ? stored.startError
                    : nil,
                preservesRunningState: stored.startErrorPreservesRunningState
            )
        }
        startControl.blocker?.waitUntilUnblocked()
        if startControl.delay > 0 {
            Thread.sleep(forTimeInterval: startControl.delay)
        }
        if let startError = startControl.error {
            if !startControl.preservesRunningState {
                storage.withLock { stored in
                    stored.state = .failed("Start failed")
                }
            }
            throw startError
        }
        storage.withLock { stored in
            var activeOutput = output
            if let forcedAppliedAggregateBufferFrameSize = stored.forcedAppliedAggregateBufferFrameSize {
                activeOutput.bufferFrameSize = forcedAppliedAggregateBufferFrameSize
            } else if stored.reflectPreferredAggregateBufferFrameSize {
                activeOutput.bufferFrameSize = stored.preferredAggregateBufferFrameSize
            }
            stored.state = .running(output: activeOutput)
        }
    }

    func aggregateRouteFingerprint(
        for output: AudioOutputDevice
    ) throws -> AggregateAudioRouteFingerprint? {
        let streamIndex = storage.withLock {
            $0.fingerprintCalls += 1
            return $0.nativeOutputStreamIndex
        }
        return AggregateAudioRouteFingerprint(
            outputDeviceUID: output.uid, nativeOutputStreamIndex: streamIndex,
            nominalSampleRate: output.nominalSampleRate)
    }

    func setPreferredAggregateBufferFrameSize(_ frameSize: UInt32) {
        let blocker = storage.withLock { stored in
            stored.blockers[.setBufferSize(frameSize)]
        }
        blocker?.waitUntilUnblocked()
        storage.withLock { stored in
            stored.preferredAggregateBufferFrameSize = frameSize
        }
    }

    func update(profile: EQProfile) throws {
        let update = storage.withLock { stored in
            stored.events.append("update:\(profile.id)")
            stored.updateCalls.append(profile)
            return (
                blocker: stored.blockers[.update(profileID: profile.id)],
                error: stored.updateError,
                preservesRunningState: stored.updateErrorPreservesRunningState
            )
        }
        update.blocker?.waitUntilUnblocked()
        if let updateError = update.error {
            if !update.preservesRunningState {
                storage.withLock { stored in
                    stored.state = .failed("Update failed")
                }
            }
            throw updateError
        }
    }

    func updateDSP(
        profile: EQProfile
    ) -> DSPTransitionProgress.Target? {
        storage.withLock { stored in
            stored.events.append("updateDSP:\(profile.id)")
            stored.updateDSPCalls.append(profile)
            if stored.updateDSPResult {
                stored.dspTransitionProgress.published += 1
                stored.pendingDSPTransitionIDs.append(stored.dspTransitionProgress.published)
                if !stored.deferDSPTransitionCompletion {
                    stored.dspTransitionProgress.completed = stored.pendingDSPTransitionIDs.removeFirst()
                }
            }
            return stored.updateDSPResult ? stored.dspTransitionProgress.latestPublishedTarget : nil
        }
    }

    func dspTransitionProgress() -> DSPTransitionProgress {
        storage.withLock { stored in stored.dspTransitionProgress }
    }

    /// Lets a deferred bank transition finish, as the render thread would after the blend.
    func completeDSPTransition() {
        storage.withLock { stored in
            stored.events.append("transitionCompleted")
            if !stored.pendingDSPTransitionIDs.isEmpty {
                stored.dspTransitionProgress.completed = stored.pendingDSPTransitionIDs.removeFirst()
            }
        }
    }

    func beginProgrammeComparison(profile: EQProfile) -> Bool {
        storage.withLock { stored in
            stored.programmeComparisonCalls.append(profile)
            stored.programmeComparisonSnapshot = EQProgrammeComparisonSnapshot(
                isActive: true,
                selection: .equalized
            )
            return true
        }
    }

    func setProgrammeComparisonSelection(
        _ selection: EQProgrammeComparisonSelection
    ) {
        storage.withLock { stored in
            stored.programmeComparisonSelections.append(selection)
            stored.programmeComparisonSnapshot.selection = selection
        }
    }

    func snapshotProgrammeComparison() -> EQProgrammeComparisonSnapshot {
        storage.withLock { stored in
            stored.snapshotProgrammeComparisonCallCount += 1
            return stored.programmeComparisonSnapshot
        }
    }

    func muteOutputForTransition() {
        storage.withLock { stored in
            stored.events.append("mute")
        }
    }

    func resumeOutputAfterCancelledTransition() {
        storage.withLock { stored in
            stored.events.append("resume")
        }
    }

    func stop() {
        self.handbackGate?.waitUntilUnblocked()
        tearDownRenderer(keepingMute: false)
    }

    private func tearDownRenderer(keepingMute: Bool) {
        storage.withLock { stored in
            stored.holdsProcessingMute = keepingMute
            if !keepingMute { stored.handbackCount += 1 }
            stored.events.append("stop")
            stored.state = .stopped
        }
    }

    func snapshotMetrics() -> AudioEngineMetrics {
        storage.withLock { stored in
            stored.snapshotMetricsCallCount += 1
            if stored.playingOnStartNumber == stored.startCalls.count {
                stored.metrics.playedFrames += 1
            }
            return stored.metrics
        }
    }

    func snapshotLatencyMetadata() -> AudioEngineLatencyMetadata? {
        storage.withLock { stored in stored.latencyMetadata }
    }

    func resetDiagnostics() {
        storage.withLock { stored in
            stored.metrics = AudioEngineMetrics()
        }
    }
}

@MainActor
private final class FakeAggregateBufferNotifier: AggregateBufferChangeNotifying {
    struct Call: Equatable {
        enum Kind: Equatable {
            case automatic
            case fixedRebuild
            case fixedTemporaryIncrease
        }

        var outputName: String
        var previousFrameSize: UInt32
        var newFrameSize: UInt32
        var kind: Kind = .automatic
    }

    private(set) var calls: [Call] = []
    private(set) var bluetoothNoticeCount = 0

    func notifyBluetoothBufferDefault() {
        bluetoothNoticeCount += 1
    }

    func notifyBufferIncrease(
        outputName: String,
        previousFrameSize: UInt32,
        newFrameSize: UInt32
    ) {
        calls.append(
            Call(
                outputName: outputName,
                previousFrameSize: previousFrameSize,
                newFrameSize: newFrameSize
            ))
    }

    func notifyFixedBufferRebuild(
        outputName: String,
        frameSize: UInt32
    ) {
        calls.append(
            Call(
                outputName: outputName,
                previousFrameSize: frameSize,
                newFrameSize: frameSize,
                kind: .fixedRebuild
            ))
    }

    func notifyTemporaryBufferIncrease(
        outputName: String,
        preferredFrameSize: UInt32,
        runtimeFrameSize: UInt32
    ) {
        calls.append(
            Call(
                outputName: outputName,
                previousFrameSize: preferredFrameSize,
                newFrameSize: runtimeFrameSize,
                kind: .fixedTemporaryIncrease
            ))
    }
}

private final class FakeStartBlocker: Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)

    func waitUntilUnblocked() {
        entered.signal()
        _ = release.wait(timeout: .now() + 5)
    }

    func waitUntilEntered(timeout: DispatchTime) -> Bool {
        entered.wait(timeout: timeout) == .success
    }

    func unblock() {
        release.signal()
    }
}

// MARK: - License enforcement

private let nonPermittingLicenseStates: [LicenseState] = [
    .unlicensed, .monthlyExpired, .invalidEntitlement, .storageUnavailable,
]
private let permittingLicenseStates: [LicenseState] = [
    .perpetual, .monthlyActive, .monthlyRecovery, .monthlyGrace, .verificationNeeded,
]

@MainActor
@Suite
struct LicenseEnforcementTests {

    private struct RunningModel {
        let output: AudioOutputDevice
        let engine: FakeAudioEngine
        let observers: FakeDefaultOutputObserverFactory
        let source: FakeLicenseSnapshotSource
        let model: GlassEQAppModel
    }

    private func makeRunningModel(
        initialState: LicenseState = .monthlyActive,
        outputDelay: Duration = .zero,
        licenseStopTransitionTimeout: Duration = .milliseconds(500),
        configureEngine: (FakeAudioEngine) -> Void = { _ in },
        outputSleep: @escaping @MainActor @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> RunningModel {
        let output = makeOutput(uid: "licensed-output", name: "Licensed Output")
        let engine = FakeAudioEngine()
        configureEngine(engine)
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: initialState))
        let model = makeModel(
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: outputDelay,
            outputSleep: outputSleep,
            wakeDelay: .zero,
            licensing: .provider(source),
            licenseStopTransitionTimeout: licenseStopTransitionTimeout
        )
        await waitUntil { model.licenseSnapshot != nil }
        model.start()
        await waitUntil { observers.observers.count == 1 }
        observers.observers[0].emit(.success(output))
        await waitUntil { model.lifecycleState == .running && engine.startCalls.count == 1 }
        return RunningModel(output: output, engine: engine, observers: observers, source: source, model: model)
    }

    private func expiredText() -> String {
        localized("Subscription ended. GlassEQ has returned to unprocessed playback.")
    }

    @Test
    func applyDuringLicenseExpiryDoesNotWaitForAnEarlierProfile() async throws {
        let running = await makeRunningModel { $0.updateDSPResult = false }
        let first = makeProfile(name: "Rendering")
        let next = makeProfile(name: "Saved while expired")
        let operation = FakeAudioEngine.Operation.update(profileID: first.id)
        running.engine.block(operation)
        defer { running.engine.unblock(operation) }
        try running.model.apply(profile: first)
        let pending = try #require(running.model.latestProfileActivation)
        try #require(await waitUntil { running.engine.updateCalls == [first] })

        // Resume at expiry so the edit can run before the queued handback starts.
        await withCheckedContinuation { changed in
            withObservationTracking {
                _ = running.model.licenseSnapshot
            } onChange: {
                changed.resume()
            }
            running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        }
        try #require(running.model.licenseSnapshot?.content.state == .monthlyExpired)
        try running.model.apply(profile: next)
        try #require(running.model.latestProfileActivation == nil)
        try await running.model.confirmProfileActivation(pending)
        #expect(running.model.profileStore.profiles.contains(next))
        #expect(running.engine.updateCalls == [first])
        running.engine.unblock(operation)
        #expect(await waitUntil { running.engine.handbackCount > 0 })
    }

    @Test
    func licensingDisabledStartsAsBefore() async {
        let output = makeOutput()
        let (model, engine, _, observers) = makeRouteModel(output: output)

        model.start()
        observers.observers[0].emit(.success(output))
        await waitUntil { model.lifecycleState == .running }

        #expect(engine.startCalls.count == 1)
        #expect(model.licenseSnapshot == nil)
        #expect(model.licenseStatusMessage == nil)
    }

    @Test(arguments: nonPermittingLicenseStates)
    func initialNonPermittingSnapshotNeverStartsTheTap(state: LicenseState) async {
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: state))
        let model = makeModel(engine: engine, observers: observers, outputDelay: .zero, licensing: .provider(source))
        await waitUntil { model.licenseSnapshot != nil }

        model.start()
        await settleAsyncWork()

        #expect(!model.needsMenuRecovery)
        #expect(engine.startCalls.isEmpty)
        #expect(observers.observers.isEmpty)
        #expect(model.lifecycleState == .stopped)
        #expect(!model.isRunning)
        #expect(model.statusMessage != localized("Stopped"))
        #expect(model.onboardingAudioCaptureState == .failed(message: model.statusMessage))
        #expect(model.licenseStatusMessage == nil)
    }

    @Test(arguments: permittingLicenseStates)
    func permittingSnapshotsStartNormally(state: LicenseState) async {
        let running = await makeRunningModel(initialState: state)

        #expect(running.model.isRunning)
        #expect(running.engine.startCalls.count == 1)
        let expectsSecondaryLine = [.monthlyRecovery, .monthlyGrace, .verificationNeeded].contains(state)
        #expect((running.model.licenseStatusMessage != nil) == expectsSecondaryLine)
    }

    @Test
    func recoveryMessagingClaimsAPaymentProblemOnlyWhenTheServerSaidSo() async {
        let recovering = await makeRunningModel(initialState: .monthlyRecovery)
        let unverified = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .monthlyRecovery))

        recovering.source.emit(makeLicenseSnapshot(state: .monthlyRecovery, sequence: 2, billingState: .recovering))
        await waitUntil { recovering.model.licenseSnapshot?.sequence == 2 }

        #expect(recovering.model.licenseStatusMessage?.contains("payment details") == true)
        let model = makeModel(licensing: .provider(unverified))
        await waitUntil { model.licenseSnapshot != nil }
        #expect(model.licenseStatusMessage?.contains("payment") == false)
        #expect(model.licenseStatusMessage?.contains("verified") == true)
    }

    @Test
    func startWaitsForTheInitialSnapshot() async {
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .monthlyActive), gated: true)
        let model = makeModel(
            engine: engine, lookup: FakeDefaultOutputLookup(.success(output)), observers: observers, outputDelay: .zero,
            licensing: .provider(source))

        model.start()
        await settleAsyncWork()
        #expect(observers.observers.isEmpty)
        #expect(model.statusMessage == localized("Checking license..."))
        #expect(model.onboardingCaptureLicenseMessage == model.statusMessage)
        #expect(model.onboardingAudioCaptureState == .pending)

        source.release()
        await waitUntil { observers.observers.count == 1 }
        observers.observers[0].emit(.success(output))
        await waitUntil { model.lifecycleState == .running }
        #expect(engine.startCalls.count == 1)

        let blockedEngine = FakeAudioEngine()
        let blockedObservers = FakeDefaultOutputObserverFactory()
        let blockedSource = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .unlicensed), gated: true)
        let blocked = makeModel(
            engine: blockedEngine, observers: blockedObservers, outputDelay: .zero, licensing: .provider(blockedSource))
        blocked.start()
        blockedSource.release()
        await waitUntil { blocked.licenseSnapshot != nil }
        await settleAsyncWork()
        #expect(blockedObservers.observers.isEmpty)
        #expect(blockedEngine.startCalls.isEmpty)
        #expect(blocked.statusMessage == localized("Activate a license to start processing"))
    }

    @Test
    func expiryWhileRunningFadesToIdentityBeforeStopping() async {
        let running = await makeRunningModel()

        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.engine.stopCallCount >= 1 }

        let identity = running.engine.updateDSPCalls.last
        #expect(identity?.id == running.model.activeProfile.id)
        #expect(identity?.isBypassed == true)
        #expect(identity?.filters == running.model.activeProfile.filters)
        let events = running.engine.events
        let fadeIndex = events.firstIndex(of: "updateDSP:\(running.model.activeProfile.id)")
        let stopIndex = events.firstIndex(of: "stop")
        #expect(fadeIndex != nil && stopIndex != nil && fadeIndex! < stopIndex!)
        #expect(running.engine.muteOutputCallCount == 0)
        #expect(running.engine.resumeOutputCallCount == 0)
        await waitUntil { running.model.statusMessage == expiredText() }
        #expect(running.model.lifecycleState == .stopped)
        #expect(!running.model.isRunning)
        #expect(running.model.statusMessage == expiredText())
    }

    @Test
    func expiryWaitsForTheTransitionToCompleteBeforeStopping() async {
        let running = await makeRunningModel { $0.deferDSPTransitionCompletion = true }

        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.engine.updateDSPCalls.count == 1 }

        let stoppedEarly = await waitUntil(maxAttempts: 10) { running.engine.stopCallCount > 0 }
        #expect(!stoppedEarly)
        running.engine.completeDSPTransition()
        await waitUntil { running.engine.stopCallCount == 1 }
        #expect(running.engine.events.suffix(2) == ["transitionCompleted", "stop"])
    }

    @Test
    func anEarlierTransitionCannotCompleteTheIdentityFade() async {
        let running = await makeRunningModel { $0.deferDSPTransitionCompletion = true }
        var earlierProfile = running.model.activeProfile
        earlierProfile.preampDB -= 1
        _ = running.engine.updateDSP(profile: earlierProfile)

        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.engine.updateDSPCalls.count == 2 }

        running.engine.completeDSPTransition()
        let stoppedAfterEarlierTransition = await waitUntil(maxAttempts: 10) {
            running.engine.stopCallCount > 0
        }
        #expect(!stoppedAfterEarlierTransition)

        running.engine.completeDSPTransition()
        await waitUntil { running.engine.stopCallCount == 1 }
    }

    @Test
    func expiryStopsAnywayWhenTheTransitionNeverCompletes() async {
        let running = await makeRunningModel(licenseStopTransitionTimeout: .milliseconds(50)) {
            $0.deferDSPTransitionCompletion = true
        }

        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.engine.stopCallCount == 1 }

        #expect(running.engine.updateDSPCalls.count == 1)
        await waitUntil { running.model.statusMessage == expiredText() }
        #expect(running.model.statusMessage == expiredText())
    }

    @Test
    func expiryFallsBackToAPlainStopWhenTheHotSwapIsRefused() async {
        let running = await makeRunningModel { $0.updateDSPResult = false }

        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil(maxAttempts: 20) { running.engine.stopCallCount == 1 }

        #expect(running.engine.stopCallCount == 1)
        #expect(running.engine.events.suffix(2) == ["updateDSP:\(running.model.activeProfile.id)", "stop"])
    }

    @Test
    func expiryDuringABlockedStartDoesNotLeaveTheEngineRunning() async {
        let output = makeOutput(uid: "blocked-output", name: "Blocked Output")
        let engine = FakeAudioEngine()
        engine.block(.start(outputUID: output.uid))
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .monthlyActive))
        let model = makeModel(
            engine: engine, lookup: FakeDefaultOutputLookup(.success(output)), observers: observers, outputDelay: .zero,
            licensing: .provider(source))
        await waitUntil { model.licenseSnapshot != nil }
        model.start()
        await waitUntil { observers.observers.count == 1 }
        observers.observers[0].emit(.success(output))
        await waitUntil { engine.startCalls.count == 1 }
        #expect(engine.waitUntilBlocked(.start(outputUID: output.uid), timeout: .now() + 1))

        source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await settleAsyncWork()
        engine.unblock(.start(outputUID: output.uid))
        await waitUntil { engine.stopCallCount >= 1 }
        await settleAsyncWork()

        #expect(engine.state == .stopped)
        #expect(engine.startCalls.count == 1)
        #expect(engine.events.last == "stop")
        let events = engine.events
        if let fadeIndex = events.firstIndex(of: "updateDSP:\(model.activeProfile.id)") {
            #expect(fadeIndex < events.firstIndex(of: "stop")!)
        }
        #expect(model.lifecycleState == .stopped)
    }

    @Test(arguments: [false, true])
    func renewalAfterAProtectedStartupFailureLeavesDirectPlaybackUntilRetry(sleepBeforeExpiry: Bool) async throws {
        let output = makeOutput(uid: "failed-start", name: "Failed startup")
        let engine = FakeAudioEngine()
        engine.startError = TestAudioError.startFailed
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .monthlyActive))
        let model = makeModel(
            engine: engine, lookup: FakeDefaultOutputLookup(.success(output)), observers: observers,
            outputDelay: .zero, licensing: .provider(source))
        try #require(await waitUntil { model.licenseSnapshot != nil })
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.retryPlayback == .muted })
        #expect(model.settingsSnapshot().offersPlaybackHandback)
        #expect(model.supportPlaybackDescription == "Output muted by GlassEQ")
        let failure = model.statusMessage
        if sleepBeforeExpiry { model.handleWillSleep() }
        source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        try #require(await waitUntil { engine.handbackCount == 1 })
        engine.startError = nil
        source.emit(makeLicenseSnapshot(state: .monthlyActive, sequence: 3))
        try #require(await waitUntil { model.licenseSnapshot?.sequence == 3 })
        if sleepBeforeExpiry { model.handleDidWake() }
        try #require(await waitUntil { model.retryPlayback == .handedBack })
        #expect(model.supportPlaybackDescription == "Playback with macOS")
        let observer = try #require(observers.observers.last)
        observer.emit(.success(output), reason: .initial)
        await settleAsyncWork()
        #expect(model.statusMessage == failure)
        #expect(engine.startCalls.count == 1)
        #expect(!engine.holdsProcessingMute)
        model.retryAudioEngine()
        observer.emit(.success(output), reason: .initial)
        try #require(await waitUntil { model.isRunning && engine.holdsProcessingMute })
        #expect(engine.startCalls.count == 2)
        model.stop()
    }

    enum TerminalExpiry: CaseIterable { case stopPending, asleep, guardAlreadyGone }

    @Test(arguments: TerminalExpiry.allCases)
    func renewalPreservesTerminalHandbackUntilRetryOrDisable(_ expiry: TerminalExpiry) async throws {
        let output = makeOutput(uid: "licensed-stall", name: "Licensed stall")
        let destination = makeOutput(uid: "returned-output", name: "Returned output")
        let edited = makeProfile(name: "Returned output EQ")
        let fallback = makeProfile(name: "Fallback")
        let store = makeMappedStore(fallback: fallback, assigning: edited, to: destination)
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(output))
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .monthlyActive))
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            store: store, engine: engine, lookup: lookup, observers: observers, outputDelay: .zero,
            renderWatchdogStallThreshold: .milliseconds(20), renderWatchdogPollInterval: .milliseconds(5),
            licensing: .provider(source))
        try #require(await waitUntil { model.licenseSnapshot != nil })
        model.start()
        observers.observers[0].emit(.success(output))
        try #require(await waitUntil { model.retryPlayback == .muted && engine.state == .stopped })
        #expect(model.settingsMetricsSnapshot().diagnostics.status.health == .needsAttention)
        #expect(model.menuStatusDetail == model.statusMessage)
        let terminalReason = model.statusMessage
        let gate = FakeStartBlocker()
        defer { gate.unblock() }
        switch expiry {
        case .stopPending:
            engine.handbackGate = gate
        case .asleep:
            model.handleWillSleep()
            #expect(engine.holdsProcessingMute)
        case .guardAlreadyGone:
            engine.stop()
        }
        source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        if expiry == .stopPending {
            try #require(await waitUntil { gate.waitUntilEntered(timeout: .now()) })
        } else {
            try #require(
                await waitUntil {
                    model.licenseSnapshot?.sequence == 2 && !engine.holdsProcessingMute
                })
        }
        source.emit(makeLicenseSnapshot(state: .monthlyActive, sequence: 3))
        try #require(await waitUntil { model.licenseSnapshot?.sequence == 3 })
        if expiry == .stopPending {
            engine.handbackGate = nil
            gate.unblock()
        } else if expiry == .asleep {
            model.handleDidWake()
        }
        try #require(await waitUntil { model.retryPlayback == .handedBack && !model.engineIsHoldingMute })
        #expect(model.statusMessage == terminalReason)
        let suspensionsAfterHandback = engine.stopCallCount - engine.handbackCount
        model.handleWillSleep()
        lookup.result = .success(destination)
        model.handleDidWake()
        model.handleDidWake()
        let observer = try #require(observers.observers.last)
        observer.emit(.success(destination))
        source.emit(makeLicenseSnapshot(state: .monthlyActive, sequence: 4))
        try #require(
            await waitUntil { model.currentOutputUID == destination.uid && model.licenseSnapshot?.sequence == 4 })
        #expect(model.retryPlayback == .handedBack)
        #expect(!engine.holdsProcessingMute)
        #expect(engine.stopCallCount - engine.handbackCount == suspensionsAfterHandback)
        #expect(engine.startCalls.count == 2)
        #expect(engine.updateDSPCalls.isEmpty)
        if expiry == .stopPending {
            model.retryAudioEngine()
            observer.emit(.success(destination), reason: .initial)
            try #require(await waitUntil { model.isRunning && engine.holdsProcessingMute })
            #expect(engine.startCalls.last?.profile == edited)
            #expect(engine.startCalls.last?.output == destination)
            model.stop()
        } else {
            model.menuProcessingEnabled.toggle()
            #expect(model.isGloballyBypassed)
            #expect(model.retryPlayback == nil)
            #expect(!engine.holdsProcessingMute)
        }
    }

    @Test
    func routeStartAndEditsAcrossLicenseFadeResumeTheSavedDestinationProfile() async throws {
        let url = temporaryAppStoreURL()
        defer { removeTemporaryStoreDirectory(for: url) }
        let first = makeOutput(uid: "licensed-first", name: "First")
        let second = makeOutput(uid: "licensed-second", name: "Second", id: 301)
        let fallback = makeProfile(name: "Fallback")
        var destination = makeProfile(name: "Destination")
        let store = makeMappedStore(fallback: fallback, assigning: destination, to: second)
        let engine = FakeAudioEngine()
        let lookup = FakeDefaultOutputLookup(.success(first))
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .monthlyActive))
        let model = makeModel(
            store: store, storeURL: url, engine: engine, lookup: lookup,
            observers: observers, outputDelay: .zero, licensing: .provider(source),
            licenseStopTransitionTimeout: .seconds(5))
        try #require(await waitUntil { model.licenseSnapshot != nil })
        model.start()
        let observer = observers.observers[0]
        observer.emit(.success(first))
        try #require(await waitUntil { model.isRunning })
        engine.block(.start(outputUID: second.uid))
        defer { engine.unblock(.start(outputUID: second.uid)) }
        lookup.result = .success(second)
        observer.emit(.success(second))
        try #require(await waitUntil { engine.startCalls.count == 2 })
        source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        try #require(await waitUntil { observer.stopCallCount == 1 })
        destination.name = "Edited during expiry"
        try model.apply(profile: destination)
        engine.deferDSPTransitionCompletion = true
        engine.unblock(.start(outputUID: second.uid))
        try #require(await waitUntil { engine.updateDSPCalls.last?.isBypassed == true })
        source.emit(makeLicenseSnapshot(state: .monthlyActive, sequence: 3))
        try #require(await waitUntil { model.licenseSnapshot?.sequence == 3 })
        destination.name = "Edited during renewal"
        try model.apply(profile: destination)
        #expect(engine.updateDSPCalls.map(\.isBypassed) == [true])
        #expect(engine.handbackCount == 0)
        engine.completeDSPTransition()
        try #require(await waitUntil { observers.observers.count == 2 })
        observers.observers[1].emit(.success(second))
        try #require(await waitUntil { model.isRunning && engine.startCalls.last?.profile == destination })
        #expect(engine.handbackCount == 1)
        #expect(await model.flushStoreBeforeQuit())
        #expect(ProfilePersistence.load(from: url).store.profile(forOutputUID: second.uid) == destination)
        model.stop()
    }

    @Test
    func expiryDuringAMutedOutputChangeDoesNotResumeOrRestart() async {
        let running = await makeRunningModel(outputDelay: .milliseconds(400))
        let other = makeOutput(uid: "other-output", name: "Other Output", id: 300)

        running.observers.observers[0].emit(.success(other))
        await waitUntil { running.engine.muteOutputCallCount == 1 }
        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.engine.stopCallCount >= 1 }
        await settleAsyncWork()

        #expect(running.engine.resumeOutputCallCount == 0)
        #expect(running.engine.startCalls.count == 1)
        #expect(running.model.lifecycleState == .stopped)
    }

    @Test
    func expiryDuringAStoppedOutputChangeDoesNotRestartAfterSettling() async throws {
        let settlement = OutputSettlementGate()
        defer { settlement.release() }
        var formatWaitEnded = false
        let running = await makeRunningModel(outputSleep: { delay in
            await settlement.sleep(for: delay)
            formatWaitEnded = settlement.waitCount > 0
        })
        let changed = makeOutput(
            uid: running.output.uid, name: running.output.name, nominalSampleRate: 44_100, bufferFrameSize: 512)

        settlement.hold()
        running.observers.observers[0].emit(.success(changed))
        try #require(await waitUntil { settlement.waitCount == 1 && running.engine.stopCallCount == 1 })
        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        try #require(await waitUntil { running.model.licenseSnapshot?.sequence == 2 })
        settlement.release()
        try #require(await waitUntil { formatWaitEnded && running.engine.handbackCount == 1 })

        #expect(running.engine.startCalls.count == 1)
        #expect(running.model.lifecycleState == .stopped)
        #expect(running.model.statusMessage == expiredText())
    }

    @Test
    func expiryWhileSleepingKeepsTheEngineStoppedThroughWake() async {
        let running = await makeRunningModel()

        running.model.handleWillSleep()
        await waitUntil { running.engine.stopCallCount == 1 }
        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.model.licenseSnapshot?.sequence == 2 }
        #expect(running.model.lifecycleState == .sleeping)
        running.model.handleDidWake()
        await settleAsyncWork()

        #expect(running.engine.startCalls.count == 1)
        #expect(running.observers.observers.count == 1)
        #expect(running.model.lifecycleState == .stopped)
        #expect(running.model.statusMessage == expiredText())
    }

    @Test
    func renewalDuringSleepAfterAnExpiryFadeResumesOnWake() async throws {
        let running = await makeRunningModel { $0.deferDSPTransitionCompletion = true }

        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.engine.updateDSPCalls.count == 1 }
        running.model.handleWillSleep()
        await waitUntil { running.engine.stopCallCount == 1 }

        running.source.emit(makeLicenseSnapshot(state: .monthlyActive, sequence: 3))
        await waitUntil { running.model.licenseSnapshot?.sequence == 3 }
        #expect(running.model.lifecycleState == .sleeping)

        running.model.handleDidWake()
        try #require(running.model.lifecycleState == .waking)
        running.engine.completeDSPTransition()
        await settleAsyncWork()
        await waitUntil { running.observers.observers.count == 2 }
        try #require(running.observers.observers.count == 2)
        running.observers.observers[1].emit(.success(running.output))
        await waitUntil {
            running.model.lifecycleState == .running && running.engine.startCalls.count == 2
        }
    }

    @Test
    func expiryDuringTerminationLeavesTerminationToStopTheEngine() async {
        let running = await makeRunningModel()
        let stopCountAtShutdown = Mutex<Int?>(nil)
        running.source.onShutdown = { [engine = running.engine] in
            stopCountAtShutdown.withLock { $0 = engine.stopCallCount }
        }

        let termination = Task { await running.model.cleanupForTerminationAndWait() }
        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await termination.value
        await settleAsyncWork()

        #expect(running.model.lifecycleState == .terminating)
        #expect(running.engine.state == .stopped)
        #expect(running.engine.startCalls.count == 1)
        #expect(running.source.checkpointCount == 1)
        #expect(stopCountAtShutdown.withLock { $0 } == 1)
    }

    @Test
    func restartRequestsWhileUnlicensedNeverStartTheTap() async {
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .unlicensed))
        let model = makeModel(
            engine: engine, observers: observers, outputDelay: .zero, wakeDelay: .zero, licensing: .provider(source))
        await waitUntil { model.licenseSnapshot != nil }

        model.start()
        model.retryAudioEngine()
        model.setBypass(true)
        model.setBypass(false)
        model.startAudioForOnboarding()
        model.handleDidWake()
        await settleAsyncWork()

        #expect(engine.startCalls.isEmpty)
        #expect(observers.observers.isEmpty)
        #expect(model.lifecycleState == .stopped)
        #expect(model.statusMessage == localized("Activate a license to start processing"))
    }

    @Test
    func renewalAfterExpiryResumesThroughTheNormalStartPath() async {
        let running = await makeRunningModel()

        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.engine.stopCallCount == 1 && running.model.statusMessage == expiredText() }
        running.source.emit(makeLicenseSnapshot(state: .monthlyActive, sequence: 3))
        await waitUntil { running.observers.observers.count == 2 }
        running.observers.observers[1].emit(.success(running.output))
        await waitUntil { running.model.lifecycleState == .running && running.engine.startCalls.count == 2 }

        #expect(running.model.isRunning)
        #expect(running.model.licenseStatusMessage == nil)
        #expect(running.engine.events.suffix(2) == ["stop", "start:\(running.output.uid)"])
    }

    @Test
    func renewalDoesNotRestartAudioAfterTheUserStoppedIt() async {
        let running = await makeRunningModel()

        running.model.stop()
        await waitUntil { running.engine.stopCallCount == 1 }
        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.model.licenseSnapshot?.sequence == 2 }
        running.source.emit(makeLicenseSnapshot(state: .monthlyActive, sequence: 3))
        await settleAsyncWork()

        #expect(running.engine.startCalls.count == 1)
        #expect(running.observers.observers.count == 1)
        #expect(running.model.lifecycleState == .stopped)
    }

    @Test
    func renewalArrivingDuringTheFadeStartsOnlyAfterTheStop() async {
        let running = await makeRunningModel { $0.deferDSPTransitionCompletion = true }

        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 2))
        await waitUntil { running.engine.updateDSPCalls.count == 1 }
        running.source.emit(makeLicenseSnapshot(state: .monthlyActive, sequence: 3))
        await settleAsyncWork()
        #expect(running.engine.stopCallCount == 0)
        running.engine.completeDSPTransition()
        await waitUntil { running.observers.observers.count == 2 }
        running.observers.observers[1].emit(.success(running.output))
        await waitUntil { running.engine.startCalls.count == 2 }

        let events = running.engine.events
        let fade = events.firstIndex(of: "updateDSP:\(running.model.activeProfile.id)")!
        let stop = events.firstIndex(of: "stop")!
        let restart = events.lastIndex(of: "start:\(running.output.uid)")!
        #expect(fade < stop && stop < restart)
    }

    @Test
    func staleSnapshotSequencesAreIgnored() async {
        let running = await makeRunningModel()

        running.source.emit(makeLicenseSnapshot(state: .monthlyExpired, sequence: 3))
        await waitUntil { running.engine.stopCallCount == 1 && running.model.statusMessage == expiredText() }
        running.source.emit(makeLicenseSnapshot(state: .monthlyActive, sequence: 2))
        await settleAsyncWork()

        #expect(running.model.lifecycleState == .stopped)
        #expect(running.observers.observers.count == 1)
        #expect(running.model.licenseSnapshot?.sequence == 3)
    }

    @Test
    func graceAndRecoverySnapshotsKeepProcessing() async {
        let running = await makeRunningModel()

        running.source.emit(makeLicenseSnapshot(state: .monthlyGrace, sequence: 2, expiresAt: 1_800_000_000))
        await waitUntil { running.model.licenseSnapshot?.sequence == 2 }
        running.source.emit(makeLicenseSnapshot(state: .monthlyRecovery, sequence: 3))
        await waitUntil { running.model.licenseSnapshot?.sequence == 3 }
        await settleAsyncWork()

        #expect(running.model.isRunning)
        #expect(running.engine.updateDSPCalls.isEmpty)
        #expect(running.engine.stopCallCount == 0)
        #expect(running.model.licenseStatusMessage != nil)
    }

    @Test(arguments: [false, true])
    func aRevocationPublishedBeforeTheInitialSnapshotIsNotRewound(autoStart: Bool) async {
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(
            initial: makeLicenseSnapshot(state: .monthlyActive, sequence: 1),
            emittingBeforeReturning: makeLicenseSnapshot(state: .monthlyExpired, sequence: 2)
        )
        let model = makeModel(
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero,
            licensing: .provider(source),
            autoStart: autoStart
        )
        if !autoStart {
            model.start()
        }
        await waitUntil { model.licenseSnapshot != nil }
        await settleAsyncWork()

        #expect(model.licenseSnapshot?.sequence == 2)
        #expect(model.licenseSnapshot?.content.state == .monthlyExpired)
        #expect(engine.startCalls.isEmpty)
        #expect(observers.observers.isEmpty)
        #expect(model.lifecycleState == .stopped)
        #expect(model.statusMessage == expiredText())
    }

    @Test
    func bypassTogglesWhileUnlicensedKeepTheLicensingReason() async {
        let engine = FakeAudioEngine()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .unlicensed))
        let model = makeModel(engine: engine, outputDelay: .zero, licensing: .provider(source))
        await waitUntil { model.licenseSnapshot != nil }
        model.start()

        model.setBypass(true)
        await settleAsyncWork()
        #expect(model.statusMessage == localized("Activate a license to start processing"))
        model.setBypass(false)
        await settleAsyncWork()

        #expect(model.statusMessage == localized("Activate a license to start processing"))
        #expect(engine.startCalls.isEmpty)
    }

    @Test
    func aLicenseStopBeforeSleepKeepsItsReasonAfterWake() async {
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .unlicensed))
        let model = makeModel(outputDelay: .zero, wakeDelay: .zero, licensing: .provider(source))
        await waitUntil { model.licenseSnapshot != nil }
        model.start()

        model.handleWillSleep()
        #expect(model.statusMessage == localized("Paused for system sleep"))
        model.handleDidWake()
        await settleAsyncWork()

        #expect(model.lifecycleState == .stopped)
        #expect(model.statusMessage == localized("Activate a license to start processing"))
    }

    @Test
    func invalidConfigurationNeverStartsAndNamesTheProblem() async {
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let model = makeModel(
            engine: engine, observers: observers, outputDelay: .zero, licensing: .invalidConfiguration)

        model.start()
        await settleAsyncWork()

        #expect(engine.startCalls.isEmpty)
        #expect(observers.observers.isEmpty)
        #expect(model.statusMessage == localized("This build's license configuration is invalid"))
        #expect(model.onboardingAudioCaptureState == .failed(message: model.statusMessage))
    }
}

private func makeLicenseSnapshot(
    state: LicenseState,
    sequence: UInt64 = 1,
    billingState: MonthlyBillingState? = nil,
    expiresAt: Int64? = nil,
    activation: ActivationAvailability? = nil
) -> LicenseSnapshot {
    let terms: MonthlyTerms? =
        switch state {
        case .perpetual: nil
        case .monthlyActive, .monthlyRecovery, .monthlyGrace, .monthlyExpired, .verificationNeeded:
            MonthlyTerms(
                billingState: billingState ?? .active,
                billingPeriodEnd: 0,
                recoveryUntil: 0,
                refreshAfter: 0,
                expiresAt: expiresAt ?? 0
            )
        case .unlicensed, .invalidEntitlement, .storageUnavailable: nil
        }
    return LicenseSnapshot(
        sequence: sequence,
        content: LicenseSnapshotContent(
            state: state,
            terms: terms,
            activation: activation ?? defaultAvailability(for: state)
        )
    )
}

private func defaultAvailability(for state: LicenseState) -> ActivationAvailability {
    switch state {
    case .unlicensed, .invalidEntitlement: .available
    case .storageUnavailable: .storageUnavailable
    case .perpetual, .monthlyActive, .monthlyRecovery, .monthlyGrace, .monthlyExpired, .verificationNeeded: .activated
    }
}

@dynamicMemberLookup
private final class FakeLicenseSnapshotSource: LicensingProviding {
    struct Storage {
        var handler: (@Sendable (LicenseSnapshot) -> Void)?
        var gateIsOpen: Bool
        var gateWaiters: [CheckedContinuation<Void, Never>] = []
        var operationGateIsOpen = true
        var operationWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
        var activationResult: Result<LicenseSnapshot, LicensingError> = .failure(.service(.transport(.other)))
        var deactivationResult: Result<LicenseSnapshot, LicensingError> = .failure(.service(.transport(.other)))
        var activatedKeys: [String] = []
        var deactivationCount = 0
        var checkpointCount = 0
        var onShutdown: (@Sendable () -> Void)?
    }

    private let storage: Mutex<Storage>
    private let initial: LicenseSnapshot
    /// Delivered through the handler before `subscribe` returns, as a refresh that completes
    /// while the subscriber is still resuming would be.
    private let emittedBeforeReturning: LicenseSnapshot?

    init(initial: LicenseSnapshot, gated: Bool = false, emittingBeforeReturning: LicenseSnapshot? = nil) {
        self.initial = initial
        self.storage = Mutex(Storage(gateIsOpen: !gated))
        self.emittedBeforeReturning = emittingBeforeReturning
    }

    subscript<Value: Sendable>(dynamicMember key: WritableKeyPath<Storage, Value>) -> Value {
        get { storage.withLock { $0[keyPath: key] } }
        set { storage.withLock { $0[keyPath: key] = newValue } }
    }

    func subscribe(_ handler: @escaping @Sendable (LicenseSnapshot) -> Void) async -> LicenseSnapshot {
        await withCheckedContinuation { continuation in
            let resumeNow = storage.withLock {
                if $0.gateIsOpen { return true }
                $0.gateWaiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
        storage.withLock { $0.handler = handler }
        if let emittedBeforeReturning { handler(emittedBeforeReturning) }
        return initial
    }

    func release() {
        let waiters = storage.withLock {
            $0.gateIsOpen = true
            defer { $0.gateWaiters.removeAll() }
            return $0.gateWaiters
        }
        waiters.forEach { $0.resume() }
    }

    func emit(_ snapshot: LicenseSnapshot) {
        storage.withLock { $0.handler }?(snapshot)
    }

    /// Holds every operation until `releaseOperations()`. A held operation still honours task
    /// cancellation, like the controller's network call does.
    func holdOperations() { storage.withLock { $0.operationGateIsOpen = false } }

    func releaseOperations() {
        let waiters = storage.withLock {
            $0.operationGateIsOpen = true
            defer { $0.operationWaiters.removeAll() }
            return Array($0.operationWaiters.values)
        }
        waiters.forEach { $0.resume() }
    }

    func activate(licenseKey: String) async throws(LicensingError) -> LicenseSnapshot {
        storage.withLock { $0.activatedKeys.append(licenseKey) }
        try await waitForOperationGate()
        return try complete(self.activationResult)
    }

    func deactivateCurrent() async throws(LicensingError) -> LicenseSnapshot {
        storage.withLock { $0.deactivationCount += 1 }
        try await waitForOperationGate()
        return try complete(self.deactivationResult)
    }

    private func waitForOperationGate() async throws(LicensingError) {
        let id = UUID()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let resumeNow = storage.withLock {
                        if $0.operationGateIsOpen { return true }
                        $0.operationWaiters[id] = continuation
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: {
                storage.withLock { $0.operationWaiters.removeValue(forKey: id) }?
                    .resume(throwing: LicensingError.service(.cancelled))
            }
        } catch {
            // The only error the gate resumes with is the cancellation above.
            throw LicensingError.service(.cancelled)
        }
    }

    private func complete(_ result: Result<LicenseSnapshot, LicensingError>) throws(LicensingError) -> LicenseSnapshot {
        let snapshot = try result.get()
        // The controller publishes the new snapshot before returning it to the caller.
        emit(snapshot)
        return snapshot
    }

    func checkpoint() async { storage.withLock { $0.checkpointCount += 1 } }
    func shutdown() async { self.onShutdown?() }
}

@MainActor
@Suite
struct LicenseActivationOnboardingTests {
    private func limitMessage() -> String {
        LicenseOperationFailureMessage.text(
            for: LicensingError.service(.service(code: .activationLimit, retryAfterSeconds: nil))
        )
    }

    @Test
    func sourceBuildsHaveNoActivationStep() {
        let model = makeModel()

        #expect(model.onboardingLicenseState == nil)
    }

    @Test
    func anInvalidPackagedConfigurationShowsAnUnavailableStep() {
        let model = makeModel(licensing: .invalidConfiguration)

        guard case let .unavailable(message, nil)? = model.onboardingLicenseState else {
            Issue.record("expected an unavailable step, got \(String(describing: model.onboardingLicenseState))")
            return
        }
        #expect(message.contains("configuration is invalid"))

        model.activateLicense(key: "GEQ1-KEY")
        #expect(model.onboardingLicenseState?.isSettled == false)
    }

    @Test
    func theStepChecksUntilTheFirstSnapshotThenAsksForAKey() async {
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .unlicensed), gated: true)
        let model = makeModel(licensing: .provider(source))

        #expect(model.onboardingLicenseState == .checking)

        source.release()
        await waitUntil { model.licenseSnapshot != nil }

        #expect(model.onboardingLicenseState == .awaitingKey(notice: nil, failure: nil))
    }

    @Test
    func aMalformedStoredRecordCarriesANoticeButStillTakesAKey() async {
        let source = FakeLicenseSnapshotSource(
            initial: makeLicenseSnapshot(state: .invalidEntitlement, activation: .available))
        let model = makeModel(licensing: .provider(source))
        await waitUntil { model.licenseSnapshot != nil }

        #expect(
            model.onboardingLicenseState
                == .awaitingKey(
                    notice: localized("The stored license is invalid. Activate again to continue."),
                    failure: nil
                ))
    }

    private func makeLicensedModel(
        state: LicenseState = .unlicensed,
        activation: ActivationAvailability? = nil,
        grace: Duration = .seconds(3),
        configure: (FakeLicenseSnapshotSource) -> Void = { _ in }
    ) async -> (GlassEQAppModel, FakeLicenseSnapshotSource) {
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: state, activation: activation))
        configure(source)
        let model = makeModel(licensing: .provider(source), licenseOperationCancellationGrace: grace)
        await waitUntil { model.licenseSnapshot != nil }
        return (model, source)
    }

    @Test
    func anUnusableRecordOffersRemovalInsteadOfAKeyForm() async {
        let (model, source) = await makeLicensedModel(state: .invalidEntitlement, activation: .needsRemoval) {
            $0.deactivationResult = .success(makeLicenseSnapshot(state: .unlicensed, sequence: 2))
        }

        guard case .replaceable(_, nil)? = model.onboardingLicenseState else {
            Issue.record("expected the removal offer, got \(String(describing: model.onboardingLicenseState))")
            return
        }

        model.removeStoredLicense()
        await waitUntil { model.onboardingLicenseState == .awaitingKey(notice: nil, failure: nil) }

        #expect(source.deactivationCount == 1)
        #expect(source.activatedKeys.isEmpty)
    }

    @Test
    func recordsThatNeedANewerAppAreNotOfferedForRemoval() async {
        let (model, _) = await makeLicensedModel(state: .invalidEntitlement, activation: .needsAppUpdate)

        guard case let .unavailable(message, nil)? = model.onboardingLicenseState else {
            Issue.record("expected no action, got \(String(describing: model.onboardingLicenseState))")
            return
        }
        #expect(message.contains("newer version"))
    }

    @Test
    func expiryOffersRenewalUnlessTheSlotWasReleasedElsewhere() async {
        let (expiredModel, expired) = await makeLicensedModel(state: .monthlyExpired)
        let (revokedModel, revoked) = await makeLicensedModel(state: .monthlyExpired, activation: .revoked) {
            $0.deactivationResult = .success(makeLicenseSnapshot(state: .unlicensed, sequence: 2))
        }

        guard case let .expired(detail, nil)? = expiredModel.onboardingLicenseState else {
            Issue.record("expected the renewal state, got \(String(describing: expiredModel.onboardingLicenseState))")
            return
        }
        #expect(detail.contains("Renew"))
        #expect(expiredModel.onboardingLicenseState?.isSettled == true)
        #expect(expiredModel.onboardingCaptureLicenseMessage == LicenseRecovery.renew.statusMessage)

        guard case let .replaceable(notice, nil)? = revokedModel.onboardingLicenseState else {
            Issue.record("expected the removal offer, got \(String(describing: revokedModel.onboardingLicenseState))")
            return
        }
        #expect(notice.contains("released"))
        #expect(!notice.contains("Renew"))

        revokedModel.removeStoredLicense()
        await waitUntil { revokedModel.onboardingLicenseState == .awaitingKey(notice: nil, failure: nil) }
        #expect(revoked.deactivationCount == 1)

        // An ordinary expired record can also make way for a different key.
        expired.deactivationResult = .success(makeLicenseSnapshot(state: .unlicensed, sequence: 2))
        expiredModel.removeStoredLicense()
        await waitUntil { expiredModel.onboardingLicenseState == .awaitingKey(notice: nil, failure: nil) }
    }

    @Test
    func aPendingReleaseAndAnUnreadableKeychainShowNoForm() async {
        let (releasingModel, _) = await makeLicensedModel(activation: .releasingPreviousActivation)
        let (unreadableModel, _) = await makeLicensedModel(state: .storageUnavailable)

        guard case let .unavailable(releasingMessage, nil)? = releasingModel.onboardingLicenseState,
            case let .unavailable(unreadableMessage, nil)? = unreadableModel.onboardingLicenseState
        else {
            Issue.record("expected both to hide the key form")
            return
        }
        #expect(releasingMessage.contains("released"))
        #expect(unreadableMessage.contains("Keychain"))
    }

    @Test
    func theMenuBarStatusNamesTheSameRecoveryAsTheStep() async {
        let cases: [(ActivationAvailability, LicenseState)] = [
            (.available, .unlicensed),
            (.available, .invalidEntitlement),
            (.needsRemoval, .invalidEntitlement),
            (.needsAppUpdate, .invalidEntitlement),
            (.releasingPreviousActivation, .unlicensed),
            (.storageUnavailable, .storageUnavailable),
            (.revoked, .monthlyExpired),
        ]
        for (availability, state) in cases {
            let (model, _) = await makeLicensedModel(state: state, activation: availability)
            model.start()
            await settleAsyncWork()

            let expected: String
            switch model.onboardingLicenseState {
            case let .awaitingKey(notice, _)?:
                expected = notice ?? localized("Activate a license to start processing")
            case let .replaceable(notice, _)?:
                expected = notice
            case let .unavailable(message, _)?:
                expected = message
            default:
                Issue.record("unexpected step state for \(availability)")
                continue
            }
            #expect(model.statusMessage == expected, "availability \(availability)")
            #expect(model.onboardingCaptureLicenseMessage == expected, "availability \(availability)")
            #expect(!model.statusMessage.contains("Activate again") || availability == .available)
        }
    }

    @Test
    func successfulActivationSettlesTheStepWithTheTrimmedKey() async {
        let (model, source) = await makeLicensedModel {
            $0.activationResult = .success(makeLicenseSnapshot(state: .perpetual, sequence: 2))
        }

        model.activateLicense(key: "  GEQ1-TEST-KEY \n")
        await waitUntil { model.onboardingLicenseState?.isSettled == true }

        #expect(source.activatedKeys == ["GEQ1-TEST-KEY"])
        #expect(model.licenseSnapshot?.content.state == .perpetual)
        #expect(
            model.onboardingLicenseState
                == .activated(detail: localized("Perpetual license. Every v1 update is included.")))
    }

    @Test
    func activationShowsProgressAndIgnoresASecondRequestWhileInFlight() async {
        let (model, source) = await makeLicensedModel {
            $0.activationResult = .success(makeLicenseSnapshot(state: .monthlyActive, sequence: 2))
            $0.holdOperations()
        }

        model.activateLicense(key: "GEQ1-FIRST")
        #expect(model.onboardingLicenseState == .working(localized("Activating…")))
        model.activateLicense(key: "GEQ1-SECOND")
        model.removeStoredLicense()
        await waitUntil { source.activatedKeys.count == 1 }
        #expect(source.activatedKeys == ["GEQ1-FIRST"])
        #expect(source.deactivationCount == 0)

        source.releaseOperations()
        await waitUntil { model.onboardingLicenseState?.isSettled == true }

        #expect(model.onboardingLicenseState == .activated(detail: localized("Monthly subscription, active.")))
    }

    @Test
    func activationFailureKeepsTheFormAndExplainsIt() async {
        let (model, source) = await makeLicensedModel {
            $0.activationResult = .failure(.service(.service(code: .activationLimit, retryAfterSeconds: nil)))
        }

        model.activateLicense(key: "GEQ1-FULL")
        await waitUntil { model.onboardingLicenseState == .awaitingKey(notice: nil, failure: limitMessage()) }

        #expect(model.licenseSnapshot?.content.state == .unlicensed)

        // The next attempt clears the old explanation while it runs.
        source.holdOperations()
        model.activateLicense(key: "GEQ1-RETRY")
        #expect(model.onboardingLicenseState == .working(localized("Activating…")))
        source.releaseOperations()
        await waitUntil { model.onboardingLicenseState == .awaitingKey(notice: nil, failure: limitMessage()) }
    }

    @Test
    func aBlankKeyIsRejectedWithoutContactingTheService() async {
        let (model, source) = await makeLicensedModel()

        model.activateLicense(key: "   ")

        #expect(source.activatedKeys.isEmpty)
        #expect(
            model.onboardingLicenseState
                == .awaitingKey(
                    notice: nil,
                    failure: LicenseOperationFailureMessage.text(for: LicensingError.service(.invalidLicenseKey))
                ))
    }

    @Test
    func aFreshLaunchKeepsTheCaptureStepIdleUntilAudioIsRequested() async {
        let output = makeOutput()
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .unlicensed))
        source.activationResult = .success(makeLicenseSnapshot(state: .perpetual, sequence: 2))
        let model = makeModel(
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero,
            licensing: .provider(source)
        )
        await waitUntil { model.licenseSnapshot != nil }

        // Nothing was requested yet, so the capture step must not claim a failure.
        #expect(model.onboardingAudioCaptureState == .idle)
        #expect(model.statusMessage == localized("Activate a license to start processing"))
        #expect(model.onboardingCompletionMessage == model.statusMessage)

        model.activateLicense(key: "GEQ1-FRESH")
        await waitUntil { model.onboardingLicenseState?.isSettled == true }
        #expect(model.onboardingAudioCaptureState == .idle)
        #expect(model.onboardingCaptureLicenseMessage == nil)
        #expect(observers.observers.isEmpty)

        model.startAudioForOnboarding()
        #expect(model.onboardingAudioCaptureState == .pending)
        observers.observers[0].emit(.success(output), reason: .initial)
        await waitUntil { observers.observers.count == 1 }
    }

    @Test
    func activatingAfterABlockedStartStartsProcessing() async {
        let output = makeOutput()
        let engine = FakeAudioEngine()
        let observers = FakeDefaultOutputObserverFactory()
        let source = FakeLicenseSnapshotSource(initial: makeLicenseSnapshot(state: .unlicensed))
        source.activationResult = .success(makeLicenseSnapshot(state: .perpetual, sequence: 2))
        let model = makeModel(
            engine: engine,
            lookup: FakeDefaultOutputLookup(.success(output)),
            observers: observers,
            outputDelay: .zero,
            licensing: .provider(source)
        )
        await waitUntil { model.licenseSnapshot != nil }

        // The user skipped activation and pressed Allow on the audio step first.
        model.startAudioForOnboarding()
        await settleAsyncWork()
        #expect(observers.observers.isEmpty)
        #expect(model.statusMessage == localized("Activate a license to start processing"))

        model.activateLicense(key: "GEQ1-LATE")
        await waitUntil { observers.observers.count == 1 }
        observers.observers[0].emit(.success(output))
        await waitUntil { model.lifecycleState == .running }

        #expect(engine.startCalls.count == 1)
        #expect(model.onboardingLicenseState?.isSettled == true)
    }

    @Test
    func quitWaitsForAnInFlightActivationToFinish() async {
        let (model, source) = await makeLicensedModel {
            $0.activationResult = .success(makeLicenseSnapshot(state: .perpetual, sequence: 2))
            $0.holdOperations()
        }
        model.activateLicense(key: "GEQ1-QUIT")
        await waitUntil { source.activatedKeys.count == 1 }

        var finished = false
        let cleanup = Task { @MainActor in
            await model.cleanupForTerminationAndWait()
            finished = true
        }
        await settleAsyncWork()
        #expect(!finished)
        #expect(source.checkpointCount == 0)

        source.releaseOperations()
        await cleanup.value

        #expect(model.licenseSnapshot?.content.state == .perpetual)
        #expect(source.checkpointCount == 1)
    }

    @Test
    func quitCancelsAnActivationThatOutlivesItsGracePeriod() async {
        let (model, source) = await makeLicensedModel(grace: .milliseconds(50)) { $0.holdOperations() }
        model.activateLicense(key: "GEQ1-SLOW")
        await waitUntil { source.activatedKeys.count == 1 }

        await model.cleanupForTerminationAndWait()

        #expect(source.checkpointCount == 1)
        #expect(
            model.onboardingLicenseState
                == .awaitingKey(
                    notice: nil,
                    failure: LicenseOperationFailureMessage.text(for: LicensingError.service(.cancelled))
                ))
    }

    @Test
    func nothingStartsOnceTerminationHasBegun() async {
        let (model, source) = await makeLicensedModel {
            $0.activationResult = .success(makeLicenseSnapshot(state: .perpetual, sequence: 2))
        }

        await model.cleanupForTerminationAndWait()
        model.activateLicense(key: "GEQ1-LATE")
        model.removeStoredLicense()
        await settleAsyncWork()

        #expect(source.activatedKeys.isEmpty)
        #expect(source.deactivationCount == 0)
        #expect(model.onboardingLicenseState == .awaitingKey(notice: nil, failure: nil))
    }
}
