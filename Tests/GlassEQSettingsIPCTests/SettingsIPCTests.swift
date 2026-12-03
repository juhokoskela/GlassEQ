import AppKit
import Foundation
import GlassEQCore
import GlassEQSettingsIPC
import SwiftUI
import Synchronization
import Testing
@testable import GlassEQSettings
@testable import GlassEQSettingsUI

func profileSnapshot(_ profiles: [EQProfile], selected: EQProfile) -> SettingsSnapshotDTO {
    var snapshot = SettingsSnapshotDTO.disconnected
    snapshot.profiles = profiles
    snapshot.selectedProfileID = selected.id
    snapshot.draftProfile = selected
    return snapshot
}

private let bufferRoute = AggregateAudioRouteFingerprint(
    outputDeviceUID: "headphones", nativeOutputStreamIndex: 1, nominalSampleRate: 48_000)

private func roundTrip(_ message: SettingsPipeMessage) throws -> SettingsPipeMessage {
    let line = try SettingsPipeCodec.encodeLine(message)
    return try SettingsPipeCodec.decodeLine(Data(line.dropLast()))
}

@Suite
struct SettingsIPCTests {
    @Test
    func olderLibraryPreviewDecodesWithoutAssignmentDetails() throws {
        let line = Data(
            """
            {"response":{"sessionToken":"token","id":"request","response":{"libraryImportPreview":{"filename":"Archive.json","createdAt":0,"profileCount":3,"outputMappingCount":1,"hasBufferPreferences":false,"mergeFailure":"Library full"}}}}
            """.utf8)
        guard case let .response(_, _, reply?, _) = try SettingsPipeCodec.decodeLine(line) else {
            Issue.record("Expected a library preview response")
            return
        }
        let preview = try #require(reply.libraryImportPreview)
        #expect(preview.profileCount == 3 && preview.mergeFailure == "Library full" && preview.replaceFailure == nil)
        #expect(preview.outputUID == nil && preview.mergeAssignments == nil && preview.replaceAssignments == nil)
    }

    @Test
    func graphReadoutFollowsTheDrawnLogFrequencySegment() {
        let points = [
            FrequencyResponsePoint(frequency: 100, magnitudeDB: -6),
            FrequencyResponsePoint(frequency: 400, magnitudeDB: 2),
        ]
        #expect(EQAnalysisSnapshot.plottedGain(at: 100, in: points) == -6)
        #expect(EQAnalysisSnapshot.plottedGain(at: 200, in: points) == -2)
        #expect(EQAnalysisSnapshot.plottedGain(at: 400, in: points) == 2)
        #expect(EQAnalysisSnapshot.plottedGain(at: 500, in: points) == nil)
    }

    @Test
    func dashedResponseBoundsOffscreenSegmentsAndPreservesCrossings() {
        let scale = PlotScale(bounds: CGRect(x: 0, y: 0, width: 500, height: 160), maximumFrequency: 20_000)
        let path = scale.curvePath(for: [
            .init(frequency: 100, magnitudeDB: 0), .init(frequency: 1_000, magnitudeDB: -6_466),
            .init(frequency: 2_000, magnitudeDB: -6_466), .init(frequency: 4_000, magnitudeDB: 0),
        ])
        let bounds = path.boundingRect
        #expect(abs(bounds.minY - scale.y(for: 0)) < 0.001)
        #expect(abs(bounds.maxY - (scale.rect.maxY + 3)) < 0.001)
        #expect(!path.isEmpty)
        #expect(
            scale.curvePath(for: [
                .init(frequency: 20, magnitudeDB: -90), .init(frequency: 100, magnitudeDB: -120),
            ]).isEmpty)
    }

    @Test
    func fileImportChoiceClearsExistingSelectionOnlyAfterFailure() {
        let failure = SettingsFileImportChoice(
            selection: nil,
            errorMessage: "Invalid file"
        )
        let cancellation = SettingsFileImportChoice(
            selection: nil,
            errorMessage: nil
        )

        #expect(failure.shouldClearExistingSelection(hasFilePreview: true))
        #expect(!failure.shouldClearExistingSelection(hasFilePreview: false))
        #expect(!cancellation.shouldClearExistingSelection(hasFilePreview: true))
    }

    @Test(arguments: [
        ("* Filter Settings file", ImportedEQTextFormat.rew),
        ("Filter Settings file", .rew),
        ("Room EQ Wizard V5.40", .rew),
        ("Filter 1: ON Modal Fc 44 Hz Gain -5 dB Q 3", .rew),
        ("GraphicEQ: 20 0; 20000 -1", .autoEQ),
        ("Filter 1: ON PK Fc 1000 Hz Gain -2 dB Q 1", .autoEQ),
    ])
    func importedEQTextDetectorRecognizesREWHeaders(text: String, expected: ImportedEQTextFormat) {
        #expect(ImportedEQTextDetector.format(for: text) == expected)
    }

    @Test(arguments: [0.707, 0.12345678901234567, 20_000.125])
    func editableNumberTextRoundTripsTypedPrecision(_ value: Double) {
        let locale = Locale(identifier: "en_US_POSIX")

        let text = editableNumberText(value, locale: locale)

        #expect(parseEditableNumber(text, locale: locale) == value)
    }

    @Test
    func editableNumberParsingSupportsLocaleDecimalSeparator() {
        #expect(parseEditableNumber("0,707", locale: Locale(identifier: "fi_FI")) == 0.707)
    }

    @Test
    func editableNumberParsingSupportsLocalizedDecimalDigits() {
        let locale = Locale(identifier: "ar_EG")
        let text = editableNumberText(-6.5, locale: locale)

        #expect(parseEditableNumber(text, locale: locale) == -6.5)
        #expect(parseEditableNumber("١٢٫٥", locale: locale) == 12.5)
    }

    @Test
    func profileDeletionIsDisabledDuringComparison() {
        let candidate = EQProfile(name: "Candidate", mode: .parametric, filters: [])
        let active = EQProfile(name: "Active", mode: .parametric, filters: [])
        var snapshot = profileSnapshot([candidate, active], selected: candidate)
        snapshot.activeProfileID = active.id

        #expect(settingsCanDeleteProfile(snapshot, id: candidate.id))

        snapshot.programmeComparison.isActive = true
        #expect(!settingsCanDeleteProfile(snapshot, id: candidate.id))
    }

    @Test
    func editableNumberParsingRejectsLocaleGroupingSeparators() {
        #expect(parseEditableNumber("1.234", locale: Locale(identifier: "de_DE")) == nil)
        #expect(parseEditableNumber("1,234", locale: Locale(identifier: "de_DE")) == 1.234)
    }

    @Test
    func editableNumberUpdatesClampValidDraftText() {
        let range = -24.0...24.0

        #expect(clampedEditableNumber("-12.345", range: range, locale: Locale(identifier: "en_US_POSIX")) == -12.345)
        #expect(clampedEditableNumber("30", range: range, locale: Locale(identifier: "en_US_POSIX")) == 24)
        #expect(clampedEditableNumber("-", range: range, locale: Locale(identifier: "en_US_POSIX")) == nil)
    }

    @Test
    func editableNumberPreservesPersistableValuesOutsideSliderRanges() {
        let locale = Locale(identifier: "en_US_POSIX")

        #expect(clampedEditableNumber("24000", range: ProfilePersistence.frequencyRange, locale: locale) == 24_000)
        #expect(clampedEditableNumber("120", range: ProfilePersistence.gainRange, locale: locale) == 120)
        #expect(clampedEditableNumber("-30", range: ProfilePersistence.preampRange, locale: locale) == -30)
        #expect(clampedEditableNumber("20", range: ProfilePersistence.qRange, locale: locale) == 20)
    }

    @Test
    func editableValueCancellationRestoresTheValueFromTheStartOfEditing() {
        let context = EditableValueContext()
        var session = EditableValueEditSession()
        session.begin(value: -3, context: context)
        #expect(session.update(text: "-6", in: ProfilePersistence.gainRange, context: context) == -6)

        let textChangeWasExternal = session.valueChanged(-6)
        let restoredValue = session.cancel()

        #expect(!textChangeWasExternal)
        #expect(restoredValue == -3)
    }

    @Test
    func editableValuePublishesTheCurrentTextForApplyBeforeTheFieldLosesFocus() {
        let context = EditableValueContext()
        var session = EditableValueEditSession()
        session.begin(value: 1_000, context: context)

        for (text, expected) in [("4410", 4_410.0), ("44100", 24_000), ("44100x", 1_000), ("20", 20)] {
            #expect(session.update(text: text, in: ProfilePersistence.frequencyRange, context: context) == expected)
            let externalChange = session.valueChanged(expected)
            #expect(!externalChange)
        }
        #expect(session.isEditing)
    }

    @Test
    func editableValueExternalChangesResetTheActiveSession() {
        let context = EditableValueContext()
        var session = EditableValueEditSession()
        session.begin(value: -3, context: context)
        #expect(session.update(text: "-6", in: ProfilePersistence.preampRange, context: context) == -6)

        let textChangeWasExternal = session.valueChanged(-6)
        let headroomChangeWasExternal = session.valueChanged(-12)
        let restoredValue = session.cancel()

        #expect(!textChangeWasExternal)
        #expect(headroomChangeWasExternal)
        #expect(restoredValue == nil)
    }

    @Test
    func reusedValueControlRejectsEditsFromAnotherProfileChannelFilterOrRevert() {
        let editor = EditorContextID(profileID: UUID(), channel: .linked, generation: 0)
        let original = EditableValueContext(editor: editor, valueID: UUID())
        var session = EditableValueEditSession()
        session.begin(value: -3, context: original)
        #expect(session.isActive(in: original))
        for changed in [
            EditableValueContext(
                editor: EditorContextID(profileID: UUID(), channel: .linked, generation: 0), valueID: original.valueID),
            EditableValueContext(
                editor: EditorContextID(profileID: editor.profileID, channel: .right, generation: 0),
                valueID: original.valueID),
            EditableValueContext(
                editor: EditorContextID(profileID: editor.profileID, channel: .linked, generation: 1),
                valueID: original.valueID),
            EditableValueContext(editor: editor, valueID: UUID()),
        ] {
            #expect(!session.isActive(in: changed))
            #expect(session.update(text: "6", in: ProfilePersistence.gainRange, context: changed) == nil)
        }
        session.finish()
        #expect(!session.isActive(in: original))
        #expect(session.cancel() == nil)
    }

    @Test(arguments: [false, true])
    func decimalFormatStylePreservesNumericLabels(signed: Bool) {
        for digits in 0...2 {
            let reference = NumberFormatter()
            reference.locale = .autoupdatingCurrent
            reference.numberStyle = .decimal
            reference.minimumFractionDigits = digits
            reference.maximumFractionDigits = digits
            if signed { reference.positivePrefix = reference.plusSign }
            for value in [-120.0, -6.125, -0.0, 0, 0.707, 1.25, 1_000, 20_000] {
                #expect(
                    localizedDecimal(
                        value, minimumFractionDigits: digits, maximumFractionDigits: digits, signed: signed)
                        == reference.string(from: NSNumber(value: value)))
            }
        }
    }

    @Test(arguments: [false, true])
    @MainActor
    func profileTitleBindingHonorsTheCurrentEditingLock(protectedStore: Bool) {
        let profile = EQProfile(name: "Original", mode: .parametric, filters: [])
        var snapshot = profileSnapshot([profile], selected: profile)
        let model = GlassEQSettingsViewModel(snapshot: snapshot)
        @Bindable var controller = SettingsController(model: model)
        let title = $controller.draftName

        title.wrappedValue = "Renamed"
        #expect(controller.draftProfile.name == "Renamed")

        snapshot.profileStoreProtection.isProtected = protectedStore
        snapshot.programmeComparison.isActive = !protectedStore
        model.accept(snapshot: snapshot)
        #expect(controller.isEditingLocked)
        title.wrappedValue = "Blocked"
        #expect(controller.draftProfile.name == "Renamed")
        #expect(title.wrappedValue == "Renamed")

        snapshot.profileStoreProtection.isProtected = false
        snapshot.programmeComparison.isActive = false
        model.accept(snapshot: snapshot)
        title.wrappedValue = "Unlocked"
        #expect(controller.draftProfile.name == "Unlocked")
    }

    @Test
    @MainActor
    func profileSelectionStaysLockedUntilComparisonEnds() {
        let first = EQProfile(name: "First", mode: .parametric, filters: [])
        let second = EQProfile(name: "Second", mode: .parametric, filters: [])
        var snapshot = profileSnapshot([first, second], selected: first)
        let model = GlassEQSettingsViewModel(snapshot: snapshot)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4.5
        let draft = controller.draftProfile

        snapshot.programmeComparison.isActive = true
        model.accept(snapshot: snapshot)
        controller.selectProfile(second.id)

        #expect(controller.selectedProfileID == first.id)
        #expect(controller.draftProfile == draft)
        #expect(controller.hasUnsavedDraft)

        snapshot.programmeComparison.isActive = false
        snapshot.profileStoreProtection.isProtected = true
        model.accept(snapshot: snapshot)
        controller.selectProfile(second.id)

        #expect(controller.selectedProfileID == second.id)
        #expect(controller.draftProfile == second)
        #expect(!controller.hasUnsavedDraft)
    }

    @Test
    @MainActor
    func delayedSnapshotPreservesNewerLocalDraftAndSelection() {
        let first = EQProfile(name: "First", mode: .parametric, filters: [])
        let second = EQProfile(name: "Second", mode: .parametric, filters: [])
        var editedSecond = second
        editedSecond.preampDB = -3.25
        let initial = profileSnapshot([first, second], selected: second)
        let model = GlassEQSettingsViewModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile = editedSecond
        var latest = initial
        latest.selectedProfileID = first.id
        latest.draftProfile = first
        latest.statusMessage = "Command completed"

        model.accept(snapshot: latest)
        controller.reconcileWithSnapshot()

        #expect(controller.selectedProfileID == second.id)
        #expect(controller.draftProfile == editedSecond)
        #expect(controller.hasUnsavedDraft)
        #expect(controller.snapshot.statusMessage == "Command completed")
    }

    @Test
    @MainActor
    func delayedSnapshotRefreshesAnUneditedDraftFromTheStore() {
        let profile = EQProfile(name: "Profile", mode: .parametric, filters: [])
        var renamed = profile
        renamed.name = "Renamed"
        let initial = profileSnapshot([profile], selected: profile)
        let model = GlassEQSettingsViewModel(snapshot: initial)
        let controller = SettingsController(model: model)
        var latest = initial
        latest.profiles = [renamed]

        model.accept(snapshot: latest)
        controller.reconcileWithSnapshot()

        #expect(controller.draftProfile == renamed)
        #expect(!controller.hasUnsavedDraft)
    }

    @Test
    @MainActor
    func cleanImportedProfileCanBeAppliedDuringAudition() async {
        let active = EQProfile(name: "Active", mode: .parametric, filters: [])
        let imported = EQProfile(name: "Imported", mode: .parametric, filters: [])
        var snapshot = profileSnapshot([active, imported], selected: imported)
        snapshot.activeProfileID = active.id
        snapshot.programmeComparison.isActive = true
        let model = GlassEQSettingsViewModel(snapshot: snapshot)
        let controller = SettingsController(model: model)
        #expect(!controller.hasUnsavedDraft)
        #expect(controller.canApplyDraft)
        snapshot.activeProfileID = imported.id
        model.accept(snapshot: snapshot)
        #expect(!controller.canApplyDraft)
        var runtime = model.snapshot.runtime
        runtime.activeProfileMatchesLibrary = false
        model.accept(runtimeState: runtime)
        #expect(controller.canApplyDraft)
        runtime.profileStoreProtection.isProtected = true
        model.accept(runtimeState: runtime)
        #expect(!controller.canApplyDraft)
    }

    @Test(arguments: [false, true])
    @MainActor
    func editorSendsProfileContentsOnlyWhenSavingAnEditedAssignment(edited: Bool) async {
        let saved = EQProfile(name: "Speakers", mode: .parametric, filters: [])
        var snapshot = profileSnapshot([saved], selected: saved)
        snapshot.currentOutputUID = "speakers"
        let client = ScriptedSettingsCommandClient()
        let controller = SettingsController(model: client.makeModel(snapshot: snapshot))
        if edited { controller.draftProfile.preampDB = -3 }
        let expected: SettingsCommand =
            edited
            ? .useProfileForCurrentOutput(controller.draftProfile, outputUID: "speakers")
            : .setOutputAssignment(outputUID: "speakers", profileID: saved.id)
        await withCheckedContinuation { sent in
            client.onPerform = { sent.resume() }
            controller.useDraftForCurrentOutput()
        }
        #expect(client.commands == [expected])
    }

    @Test
    @MainActor
    func editorOffersAssignmentOnlyWhenTheMappingWouldChange() {
        let profile = EQProfile.flatParametric
        var snapshot = profileSnapshot([profile], selected: profile)
        snapshot.currentOutputUID = "speakers"
        snapshot.activeProfileID = profile.id
        snapshot.currentOutputMappedProfileID = profile.id
        let model = GlassEQSettingsViewModel(snapshot: snapshot)
        let controller = SettingsController(model: model)
        #expect(!controller.canAssignDraftToOutput)
        controller.draftProfile.preampDB = -3
        #expect(!controller.canAssignDraftToOutput)
        controller.revertDraft()
        snapshot.activeProfileID = UUID()
        model.accept(snapshot: snapshot)
        #expect(!controller.canAssignDraftToOutput)
        snapshot.currentOutputMappedProfileID = nil
        model.accept(snapshot: snapshot)
        #expect(controller.canAssignDraftToOutput)
        snapshot.currentOutputUID = ""
        model.accept(snapshot: snapshot)
        #expect(!controller.canAssignDraftToOutput)
    }

    @Test(arguments: [false, true])
    @MainActor
    func compareLocksTheCurrentDraftBeforeDispatching(comparisonStarted: Bool) async {
        let first = EQProfile(name: "First", mode: .parametric, filters: [])
        let second = EQProfile(name: "Second", mode: .parametric, filters: [])
        let snapshot = profileSnapshot([first, second], selected: first)
        var reply = snapshot
        reply.programmeComparison = EQProgrammeComparisonSnapshot(isActive: comparisonStarted)
        let client = ScriptedSettingsCommandClient(publishing: reply)
        let model = client.makeModel(snapshot: snapshot)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4.5
        let draft = controller.draftProfile

        let replyContinuation: CheckedContinuation<Void, Never> = await withCheckedContinuation { started in
            client.onPerform = {
                await withCheckedContinuation { started.resume(returning: $0) }
            }
            controller.startProgrammeComparison()
            #expect(controller.isEditingLocked)
            #expect(controller.isStartingProgrammeComparison)
            controller.selectProfile(second.id)
            controller.draftName = "Changed during startup"
            controller.draftChannelMode = .stereo
            controller.revertDraft()
            controller.applyDraft()
            controller.startProgrammeComparison()
            #expect(controller.selectedProfileID == first.id)
            #expect(controller.draftProfile == draft)
        }

        #expect(!controller.snapshot.programmeComparison.isActive)
        #expect(controller.isEditingLocked)
        #expect(!controller.canDeleteProfile(second.id))
        controller.selectProfile(second.id)
        controller.draftName = "Changed while awaiting reply"
        #expect(controller.selectedProfileID == first.id)
        #expect(controller.draftProfile == draft)
        let startTask = controller.comparisonStartTask
        replyContinuation.resume()
        await startTask?.value

        #expect(client.commands == [.startProgrammeComparison(draft)])
        #expect(controller.selectedProfileID == first.id)
        #expect(controller.draftProfile == draft)
        #expect(!controller.isStartingProgrammeComparison)
        #expect(controller.isEditingLocked == comparisonStarted)
    }

    @Test(arguments: [false, true])
    @MainActor
    func failedComparisonStartUnlocksEditingAndAllowsRetry(cancelled: Bool) async {
        let snapshot = SettingsSnapshotDTO.disconnected
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: snapshot)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4.5
        let draft = controller.draftProfile
        client.onPerform = {
            if cancelled { throw CancellationError() }
            throw SettingsCommandFailure(message: "Command failed")
        }

        controller.startProgrammeComparison()
        #expect(controller.isEditingLocked)
        await controller.comparisonStartTask?.value

        #expect(!controller.isStartingProgrammeComparison)
        #expect(!controller.isEditingLocked)
        #expect(controller.draftProfile == draft)
        controller.draftName = "Retry"
        let retriedDraft = controller.draftProfile
        var reply = snapshot
        reply.programmeComparison.isActive = true
        client.nextSnapshot = reply
        client.onPerform = {}

        controller.startProgrammeComparison()
        await controller.comparisonStartTask?.value

        #expect(client.commands == [.startProgrammeComparison(draft), .startProgrammeComparison(retriedDraft)])
        #expect(!controller.isStartingProgrammeComparison)
        #expect(controller.isEditingLocked)
        #expect(controller.draftProfile == retriedDraft)
    }

    @Test(arguments: [false, true])
    @MainActor
    func comparisonRepliesPreserveTheSelectedDraftUntilApply(stopBeforeApply: Bool) async {
        let first = EQProfile(name: "First", mode: .parametric, filters: [])
        let second = EQProfile(name: "Second", mode: .parametric, filters: [])
        var snapshot = profileSnapshot([first, second], selected: first)
        let client = ScriptedSettingsCommandClient(publishing: snapshot)
        let model = client.makeModel(snapshot: snapshot)
        let controller = SettingsController(model: model)
        controller.selectProfile(second.id)
        controller.draftProfile.preampDB = -4.5
        controller.draftProfile.filters = [EQFilter(kind: .peak, frequency: 1_000, gainDB: 3, q: 1)]
        let draft = controller.draftProfile
        var commands: [SettingsCommand] = [
            .startProgrammeComparison(draft),
            .selectProgrammeComparison(.reference),
            .selectProgrammeComparison(.equalized),
        ]
        var comparisonStates = [
            EQProgrammeComparisonSnapshot(isActive: true),
            EQProgrammeComparisonSnapshot(isActive: true, isReady: true, selection: .reference),
            EQProgrammeComparisonSnapshot(isActive: true, isReady: true),
        ]
        if stopBeforeApply {
            commands.append(.stopProgrammeComparison)
            comparisonStates.append(EQProgrammeComparisonSnapshot())
        }

        for (command, comparison) in zip(commands, comparisonStates) {
            snapshot.programmeComparison = comparison
            client.nextSnapshot = snapshot

            await controller.dispatch(command)
            controller.reconcileWithSnapshot()

            #expect(controller.snapshot.programmeComparison == comparison)
            #expect(controller.selectedProfileID == second.id)
            #expect(controller.draftProfile == draft)
            #expect(controller.hasUnsavedDraft)
        }

        snapshot.profiles = [first, draft]
        snapshot.selectedProfileID = draft.id
        snapshot.draftProfile = draft
        snapshot.programmeComparison = EQProgrammeComparisonSnapshot()
        client.nextSnapshot = snapshot

        await controller.dispatch(.applyProfile(controller.draftProfile))

        #expect(client.commands == commands + [.applyProfile(draft)])
        #expect(controller.draftProfile == draft)
        #expect(!controller.hasUnsavedDraft)
        #expect(!controller.snapshot.programmeComparison.isActive)
    }

    @Test(arguments: [
        SettingsCommand.resetDiagnostics,
        .setAggregateBufferMode(.automatic, route: bufferRoute),
        .retryAutomaticAggregateBuffer(route: bufferRoute),
        .retryAudioEngine,
        .openPrivacySettings,
    ])
    @MainActor
    func transientCommandSnapshotPreservesUnsavedDraft(command: SettingsCommand) async {
        let snapshot = SettingsSnapshotDTO.disconnected
        let client = ScriptedSettingsCommandClient(publishing: snapshot)
        let model = client.makeModel(snapshot: snapshot)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4.5

        await controller.dispatch(command)

        #expect(controller.draftProfile.preampDB == -4.5)
        #expect(controller.hasUnsavedDraft)
    }

    @Test(arguments: [false, true])
    @MainActor
    func duplicatingASavedProfileKeepsUnappliedEditsUntilTheUserSwitches(selectDuringCommand: Bool) async {
        let original = EQProfile.flatParametric
        let copy = EQProfile(name: "Saved Copy", mode: .parametric, filters: [])
        var initial = SettingsSnapshotDTO.disconnected
        let other = EQProfile(name: "Other", mode: .parametric, filters: [])
        initial.profiles = [original, other]
        initial.selectedProfileID = original.id
        initial.draftProfile = original
        var reply = initial
        reply.profiles.append(copy)
        reply.selectedProfileID = copy.id
        reply.draftProfile = copy
        let client = ScriptedSettingsCommandClient(publishing: reply)
        let controller = SettingsController(model: client.makeModel(snapshot: initial))
        controller.draftProfile.preampDB = -4

        if selectDuringCommand { client.onPerform = { controller.requestSelection(other.id) } }
        await controller.dispatch(.duplicateProfile(original.id))

        #expect(controller.pendingSelection == (selectDuringCommand ? other.id : copy.id))
        controller.isImportSheetPresented = true
        #expect(!controller.isDiscardSelectionPresented)
        controller.isImportSheetPresented = false
        #expect(controller.isDiscardSelectionPresented)
        #expect(controller.draftProfile.id == original.id)
        #expect(controller.draftProfile.preampDB == -4)
        controller.pendingSelection = nil
        #expect(controller.hasUnsavedDraft)
    }

    @Test
    @MainActor
    func stoppingPlaybackPreservesLocalFilterEdits() {
        let profile = EQProfile.flatParametric
        var initial = profileSnapshot([profile], selected: profile)
        let model = GlassEQSettingsViewModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4
        initial.isRunning = false
        initial.statusMessage = "Equalizer is off"
        model.accept(snapshot: initial)
        controller.reconcileWithSnapshot()

        #expect(!controller.snapshot.isRunning)
        #expect(controller.draftProfile.preampDB == -4)
        #expect(controller.hasUnsavedDraft)
    }

    @Test
    @MainActor
    func commandSnapshotAdoptsIntentionalSelectionChangeWhenLocalDraftIsUnchanged() async {
        let original = EQProfile(name: "Original", mode: .parametric, filters: [])
        let duplicate = EQProfile(name: "Duplicate", mode: .parametric, filters: [])
        let dispatched = profileSnapshot([original], selected: original)
        var latest = dispatched
        latest.profiles = [original, duplicate]
        latest.selectedProfileID = duplicate.id
        latest.draftProfile = duplicate
        let client = ScriptedSettingsCommandClient(publishing: latest)
        let model = client.makeModel(snapshot: dispatched)
        let controller = SettingsController(model: model)

        await controller.dispatch(.duplicateProfile(original.id))

        #expect(controller.selectedProfileID == duplicate.id)
        #expect(controller.draftProfile == duplicate)
        #expect(!controller.hasUnsavedDraft)
    }

    @Test(arguments: [false, true])
    @MainActor
    func applyingPreservesSelectionChangedAfterTheClick(beforeDispatch: Bool) async {
        let first = EQProfile(name: "First", mode: .parametric, filters: [])
        let second = EQProfile(name: "Second", mode: .parametric, filters: [])
        let dispatched = profileSnapshot([first, second], selected: first)
        var latest = dispatched
        latest.statusMessage = "Command completed"
        let client = ScriptedSettingsCommandClient(publishing: latest)
        let model = client.makeModel(snapshot: dispatched)
        let controller = SettingsController(model: model)
        if beforeDispatch {
            controller.selectProfile(second.id)
        } else {
            client.onPerform = { controller.selectProfile(second.id) }
        }

        await controller.dispatch(.applyProfile(first))

        #expect(controller.selectedProfileID == second.id)
        #expect(controller.draftProfile == second)
        #expect(controller.snapshot.statusMessage == "Command completed")
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor
    func revertingWhileSavingPreservesTheNewerDraft(assignToOutput: Bool, reconcileBeforeReply: Bool) async {
        let original = EQProfile.flatParametric
        let initial = profileSnapshot([original], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4
        let submitted = controller.draftProfile
        let committed = profileSnapshot([submitted], selected: submitted)
        client.onPerform = {
            controller.revertDraft()
            model.accept(snapshot: committed)
            if reconcileBeforeReply { controller.reconcileWithSnapshot() }
        }

        await controller.dispatch(
            assignToOutput ? .useProfileForCurrentOutput(submitted, outputUID: "speakers") : .applyProfile(submitted))
        controller.reconcileWithSnapshot()

        #expect(controller.draftProfile == original)
        #expect(controller.hasUnsavedDraft)
        controller.revertDraft()
        #expect(controller.draftProfile == submitted)
        #expect(!controller.hasUnsavedDraft)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor
    func reselectingAPendingSaveFollowsTheLibraryUntilEdited(editAfterReselect: Bool, reconcileBeforeReply: Bool) async
    {
        let original = EQProfile.flatParametric
        let other = EQProfile.flatGraphic10
        let initial = profileSnapshot([original, other], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4
        let submitted = controller.draftProfile
        client.onPerform = {
            controller.requestSelection(other.id)
            #expect(controller.pendingSelection == other.id)
            controller.selectProfile(other.id)
            controller.isDiscardSelectionPresented = false
            controller.requestSelection(original.id)
            if editAfterReselect {
                controller.draftProfile.preampDB = -7
                controller.draftProfile.preampDB = original.preampDB
            }
            model.accept(snapshot: profileSnapshot([original, other, .flatGraphic31], selected: original))
            controller.reconcileWithSnapshot()
            var renamed = original
            renamed.name = "Renamed in the library"
            model.accept(snapshot: profileSnapshot([renamed, other, .flatGraphic31], selected: renamed))
            controller.reconcileWithSnapshot()
            model.accept(snapshot: profileSnapshot([submitted, other, .flatGraphic31], selected: submitted))
            if reconcileBeforeReply { controller.reconcileWithSnapshot() }
        }

        await controller.dispatch(.applyProfile(submitted))
        controller.reconcileWithSnapshot()

        #expect(controller.draftProfile == (editAfterReselect ? original : submitted))
        #expect(controller.hasUnsavedDraft == editAfterReselect)
    }

    @Test
    @MainActor
    func supersededAssignmentLeavesAnIdenticalPendingSaveTracked() async {
        let original = EQProfile.flatParametric
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: profileSnapshot([original], selected: original))
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4
        let submitted = controller.draftProfile
        let command = SettingsCommand.useProfileForCurrentOutput(submitted, outputUID: "speakers")
        let first = Task { await controller.dispatch(command) }
        let firstReply = await client.waitForNextCommand()
        let second = Task { await controller.dispatch(command) }
        let secondReply = await client.waitForNextCommand()

        controller.revertDraft()
        firstReply.resume(throwing: SettingsCommandFailure(message: "Superseded"))
        #expect(await first.value == nil)
        #expect(!controller.hasUnsavedDraft)
        model.accept(snapshot: profileSnapshot([submitted], selected: submitted))
        controller.reconcileWithSnapshot()
        secondReply.resume()
        #expect(await second.value != nil)

        #expect(controller.draftProfile == original)
        #expect(controller.hasUnsavedDraft)
    }

    enum OverlappingAssignmentEdit: CaseIterable { case same, keepNewer, returnToFirst }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], OverlappingAssignmentEdit.allCases)
    @MainActor
    func aRejectedAssignmentDoesNotHideTheOutcomeOfASupersededApply(
        succeeds: Bool, edit: OverlappingAssignmentEdit
    ) async throws {
        let original = EQProfile.flatParametric
        let newer = EQProfile.flatGraphic31
        let initial = profileSnapshot([original, newer], selected: original)
        let harness = try await PipeClientHarness(label: "com.glasseq.tests.rejected-assignment")
        defer { harness.tearDown() }
        let model = harness.model
        model.attach(client: harness.client, snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        let apply = Task { await controller.dispatch(.applyProfile(submitted)) }
        guard case let .request(token, applyID, .command, _) = try await harness.nextMessage() else {
            Issue.record("Expected Apply")
            return
        }
        var provisional = profileSnapshot([submitted, newer], selected: submitted)
        provisional.activatingProfileID = submitted.id
        model.accept(snapshot: provisional)
        controller.reconcileWithSnapshot()

        if edit != .same { controller.draftProfile.preampDB = -10 }
        let proposed = controller.draftProfile
        let assignment = Task { await controller.dispatch(.useProfileForCurrentOutput(proposed, outputUID: "old")) }
        guard case let .request(_, assignID, .command, _) = try await harness.nextMessage() else {
            Issue.record("Expected Save and Assign")
            return
        }
        harness.client.handlePipeMessages([
            .response(
                sessionToken: token, id: assignID, response: nil,
                error: "The output changed.")
        ])
        #expect(await assignment.value == nil)
        if edit == .returnToFirst { controller.draftProfile.preampDB = submitted.preampDB }
        harness.client.handlePipeMessages([
            .response(
                sessionToken: token, id: applyID,
                response: .init(profileActivation: .superseded), error: nil)
        ])
        #expect(await apply.value?.profileActivation == .superseded)
        #expect(controller.hasUnsavedDraft)

        var settled = succeeds ? provisional : initial
        settled.activatingProfileID = nil
        settled.activeProfileID = newer.id
        model.accept(snapshot: settled)
        #expect(controller.hasUnsavedDraft == (!succeeds || edit == .keepNewer))
        controller.reconcileWithSnapshot()
        #expect(controller.draftProfile == (edit == .keepNewer ? proposed : submitted))
        #expect(controller.hasUnsavedDraft == (!succeeds || edit == .keepNewer))
    }

    @Test
    @MainActor
    func coalescedRepliesPreserveAnEditBackToAnEarlierSubmittedValue() async {
        let original = EQProfile.flatParametric
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: profileSnapshot([original], selected: original))
        let controller = SettingsController(model: model)

        controller.draftProfile.preampDB = -4
        let first = controller.draftProfile
        let firstSave = Task { await controller.dispatch(.applyProfile(first)) }
        let firstReply = await client.waitForNextCommand()
        controller.draftProfile.preampDB = -7
        let second = controller.draftProfile
        let secondSave = Task { await controller.dispatch(.applyProfile(second)) }
        let secondReply = await client.waitForNextCommand()
        controller.draftProfile.preampDB = -4

        model.accept(snapshot: profileSnapshot([first], selected: first))
        firstReply.resume()
        model.accept(snapshot: profileSnapshot([second], selected: second))
        secondReply.resume()
        controller.reconcileWithSnapshot()
        #expect(await firstSave.value != nil)
        #expect(await secondSave.value != nil)

        #expect(controller.draftProfile == first)
        #expect(controller.hasUnsavedDraft)
    }

    @Test
    @MainActor
    func snapshotlessCommandPreservesUnsavedDraft() async {
        let profile = EQProfile(name: "Profile", mode: .parametric, filters: [])
        let initial = profileSnapshot([profile], selected: profile)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4.5

        let response = await controller.dispatch(.showSetupGuide)

        #expect(response?.snapshot == nil)
        #expect(controller.draftProfile.preampDB == -4.5)
        #expect(controller.hasUnsavedDraft)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor
    func rendererRejectionPreservesTheDraftForRetry(editAgain: Bool, reconcileBeforeReply: Bool) async {
        let original = EQProfile.flatParametric
        let initial = profileSnapshot([original], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        client.onPerform = {
            model.accept(snapshot: profileSnapshot([submitted], selected: submitted))
            controller.reconcileWithSnapshot()
            #expect(!controller.canApplyDraft)
            if editAgain { controller.draftProfile.preampDB = -10 }
            model.accept(snapshot: initial)
            if reconcileBeforeReply { controller.reconcileWithSnapshot() }
            throw SettingsCommandFailure(message: "The renderer kept the previous profile.")
        }
        #expect(await controller.dispatch(.applyProfile(submitted)) == nil)
        #expect(model.commandErrorMessage != nil)
        #expect(controller.draftProfile.preampDB == (editAgain ? -10 : -7.5))
        #expect(controller.hasUnsavedDraft)
        #expect(controller.canApplyDraft)
        controller.revertDraft()
        #expect(controller.draftProfile == original)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aSaveReplyOnlyAcceptsTheSubmittedProfile(saved: Bool) async {
        var original = EQProfile.flatParametric
        original.isBypassed = true
        let initial = profileSnapshot([original], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        var activated = submitted
        activated.isBypassed = false
        client.onPerform = {
            model.accept(snapshot: profileSnapshot([activated], selected: activated))
            controller.reconcileWithSnapshot()
            if !saved { model.accept(snapshot: initial) }
        }
        #expect(await controller.dispatch(.applyProfile(submitted)) != nil)
        #expect(controller.draftProfile == (saved ? activated : submitted))
        #expect(controller.hasUnsavedDraft == !saved)
    }

    @Test(arguments: [false, true])
    @MainActor
    func timedOutLegacySaveAdoptsTheActivatedProfileUnlessEdited(editAgain: Bool) async {
        var original = EQProfile.flatParametric
        original.isBypassed = true
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: profileSnapshot([original], selected: original))
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        var saved = submitted
        saved.isBypassed = false
        client.onPerform = {
            model.accept(snapshot: profileSnapshot([saved], selected: saved))
            controller.reconcileWithSnapshot()
            throw SettingsCommandFailure(message: "Settings IPC request timed out.")
        }
        #expect(await controller.dispatch(.applyProfile(submitted)) == nil)
        if editAgain { controller.draftProfile.preampDB = -10 }
        var runtime = model.snapshot.runtime
        runtime.activeProfileID = saved.id
        runtime.activeProfileMatchesLibrary = true
        let revision = model.profileSnapshotRevision
        model.accept(runtimeState: runtime)
        #expect(model.profileSnapshotRevision > revision)
        controller.reconcileWithSnapshot()
        #expect(controller.draftProfile.preampDB == (editAgain ? -10 : saved.preampDB))
        #expect(controller.hasUnsavedDraft == editAgain)
        if !editAgain { #expect(controller.draftProfile == saved) }
    }

    @Test(arguments: [false, true])
    @MainActor
    func optimisticSaveKeepsTheDiscardPromptUntilConfirmation(discard: Bool) async {
        let original = EQProfile.flatParametric
        let other = EQProfile.flatGraphic31
        let initial = profileSnapshot([original, other], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let edited = controller.draftProfile
        let save = Task { await controller.dispatch(.applyProfile(edited)) }
        let reply = await client.waitForNextCommand()
        model.accept(snapshot: profileSnapshot([edited, other], selected: edited))
        controller.reconcileWithSnapshot()
        #expect(controller.hasUnsavedDraft)
        #expect(!controller.canApplyDraft)
        controller.requestSelection(other.id)
        #expect(controller.isDiscardSelectionPresented)
        #expect(controller.selectedProfileID == original.id)
        if discard { controller.selectProfile(other.id) }
        controller.isDiscardSelectionPresented = false
        reply.resume(throwing: SettingsCommandFailure(message: "Settings IPC request timed out."))
        #expect(await save.value == nil)
        #expect(controller.hasUnsavedDraft == !discard)
        model.accept(snapshot: initial)
        controller.reconcileWithSnapshot()
        #expect(controller.draftProfile == (discard ? other : edited))
        #expect(controller.hasUnsavedDraft == !discard)
    }

    enum RollbackDelivery: CaseIterable { case beforeReply, beforeReplyAndReconcile, afterReply }

    @Test(arguments: [false, true], [false, true])
    @MainActor
    func linkedDraftStaysProtectedAcrossChannelInspectionUntilItsSaveSettles(
        timedOut: Bool, applied: Bool
    ) async {
        let original = EQProfile.flatParametric
        let initial = profileSnapshot([original], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        let save = Task { await controller.dispatch(.applyProfile(submitted)) }
        let reply = await client.waitForNextCommand()
        var provisional = profileSnapshot([submitted], selected: submitted)
        provisional.activatingProfileID = submitted.id
        model.accept(snapshot: provisional)
        controller.reconcileWithSnapshot()
        if timedOut {
            reply.resume(throwing: SettingsCommandFailure(message: "Settings IPC request timed out."))
            #expect(await save.value == nil)
        }
        controller.draftChannelMode = .stereo
        controller.draftChannelMode = .linked
        #expect(controller.draftProfile.leftPreampDB != submitted.leftPreampDB)
        #expect(controller.hasUnsavedDraft)

        if applied {
            var runtime = provisional.runtime
            runtime.activatingProfileID = nil
            runtime.activeProfileID = submitted.id
            runtime.activeProfileMatchesLibrary = true
            model.accept(runtimeState: runtime)
        } else {
            model.accept(snapshot: initial)
        }
        controller.reconcileWithSnapshot()
        if !timedOut {
            if applied {
                reply.resume()
            } else {
                reply.resume(throwing: SettingsCommandFailure(message: "The renderer kept the previous profile."))
            }
            _ = await save.value
        }
        #expect(controller.draftProfile.preampDB == submitted.preampDB)
        #expect(controller.hasUnsavedDraft == !applied)
    }

    enum AfterProvisionalRevert: CaseIterable { case keep, edit, editAndRevert, inspectChannels }

    @Test(arguments: RollbackDelivery.allCases, AfterProvisionalRevert.allCases)
    @MainActor
    func revertingAnUnconfirmedSaveFollowsRollbackAndKeepsLaterEdits(
        delivery: RollbackDelivery, action: AfterProvisionalRevert
    ) async {
        let original = EQProfile.flatParametric
        let initial = profileSnapshot([original], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        let save = Task { await controller.dispatch(.applyProfile(submitted)) }
        let reply = await client.waitForNextCommand()
        var provisional = profileSnapshot([submitted], selected: submitted)
        provisional.activatingProfileID = submitted.id
        model.accept(snapshot: provisional)
        controller.reconcileWithSnapshot()
        #expect(controller.hasUnsavedDraft)

        if action == .editAndRevert || action == .inspectChannels { controller.draftProfile.preampDB = -12 }
        controller.revertDraft()
        #expect(!controller.hasUnsavedDraft)
        switch action {
        case .keep: break
        case .edit: controller.draftProfile.preampDB = -10
        case .editAndRevert:
            controller.draftProfile.preampDB = -10
            controller.revertDraft()
        case .inspectChannels:
            controller.draftChannelMode = .stereo
            controller.draftChannelMode = .linked
        }
        if delivery != .afterReply { model.accept(snapshot: initial) }
        if delivery == .beforeReplyAndReconcile { controller.reconcileWithSnapshot() }
        reply.resume(throwing: SettingsCommandFailure(message: "The renderer kept the previous profile."))
        #expect(await save.value == nil)
        if delivery == .afterReply {
            model.accept(snapshot: initial)
            controller.reconcileWithSnapshot()
        }
        #expect(controller.draftProfile.preampDB == (action == .edit ? -10 : original.preampDB))
        #expect(controller.hasUnsavedDraft == (action == .edit))
    }

    @Test
    @MainActor
    func unchangedEditorWritesDuringApplyKeepTheOriginalRequest() async {
        var original = EQProfile.flatParametric
        original.isBypassed = true
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: profileSnapshot([original], selected: original))
        let controller = SettingsController(model: model)
        controller.draftName = "Studio"
        let submission = controller.draftProfile
        let save = Task { await controller.dispatch(.applyProfile(submission)) }
        let reply = await client.waitForNextCommand()
        let bindings = Bindable(controller)
        bindings.draftName.wrappedValue = bindings.draftName.wrappedValue
        #expect(!controller.canApplyDraft)
        let channel = bindings.draftProfile[channel: .linked]
        channel.wrappedValue = channel.wrappedValue
        #expect(!controller.canApplyDraft)
        controller.draftProfile = submission
        #expect(!controller.canApplyDraft)
        var saved = submission
        saved.isBypassed = false
        model.accept(snapshot: profileSnapshot([saved], selected: saved))
        reply.resume()
        #expect(await save.value != nil)
        #expect(controller.draftProfile == saved)
        #expect(!controller.hasUnsavedDraft)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor
    func timedOutSaveFollowsTheRendererOutcome(applied: Bool, editAfterTimeout: Bool) async {
        let original = EQProfile.flatParametric
        let initial = profileSnapshot([original, .flatGraphic31], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        client.onPerform = {
            model.accept(snapshot: profileSnapshot([submitted, .flatGraphic31], selected: submitted))
            controller.reconcileWithSnapshot()
            controller.draftProfile.preampDB = -10
            if !editAfterTimeout { controller.draftProfile.preampDB = submitted.preampDB }
            throw SettingsCommandFailure(message: "Settings IPC request timed out.")
        }
        #expect(await controller.dispatch(.applyProfile(submitted)) == nil)
        if editAfterTimeout { controller.draftProfile.preampDB = submitted.preampDB }

        if applied {
            var runtime = model.snapshot.runtime
            runtime.activeProfileID = submitted.id
            runtime.activeProfileMatchesLibrary = true
            model.accept(runtimeState: runtime)
            var remote = submitted
            remote.preampDB = -2
            model.accept(snapshot: profileSnapshot([remote, .flatGraphic31], selected: remote))
            controller.reconcileWithSnapshot()
            #expect(controller.draftProfile == remote)
            #expect(!controller.hasUnsavedDraft)
        } else {
            model.accept(snapshot: initial)
            controller.reconcileWithSnapshot()
            #expect(controller.draftProfile == submitted)
            #expect(controller.hasUnsavedDraft)
            controller.revertDraft()
            #expect(controller.draftProfile == original)
        }
    }

    @Test(arguments: [false, true])
    @MainActor
    func discardingAnEditDoesNotReclaimAnEarlierTimedOutSave(reselect: Bool) async {
        let original = EQProfile.flatParametric
        let other = EQProfile.flatGraphic31
        let initial = profileSnapshot([original, other], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        client.onPerform = {
            model.accept(snapshot: profileSnapshot([submitted, other], selected: submitted))
            controller.reconcileWithSnapshot()
            controller.draftProfile.preampDB = -10
            if reselect {
                controller.selectProfile(other.id)
                controller.selectProfile(original.id)
            } else {
                controller.revertDraft()
            }
            throw SettingsCommandFailure(message: "Settings IPC request timed out.")
        }
        #expect(await controller.dispatch(.applyProfile(submitted)) == nil)
        model.accept(snapshot: initial)
        controller.reconcileWithSnapshot()
        #expect(controller.draftProfile == original)
        #expect(!controller.hasUnsavedDraft)
    }

    @Test
    @MainActor
    func timingOutACleanReactivationDoesNotReclaimAnEarlierEdit() async {
        let original = EQProfile.flatParametric
        let other = EQProfile.flatGraphic31
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: profileSnapshot([original, other], selected: original))
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        client.onPerform = {
            model.accept(snapshot: profileSnapshot([submitted, other], selected: submitted))
            controller.reconcileWithSnapshot()
        }
        #expect(await controller.dispatch(.applyProfile(submitted)) != nil)

        var runtime = model.snapshot.runtime
        runtime.activeProfileID = other.id
        model.accept(runtimeState: runtime)
        client.onPerform = { throw SettingsCommandFailure(message: "Settings IPC request timed out.") }
        #expect(await controller.dispatch(.applyProfile(submitted)) == nil)
        #expect(!controller.hasUnsavedDraft)
        var renamed = submitted
        renamed.name = "Renamed in the library"
        model.accept(snapshot: profileSnapshot([renamed, other], selected: other))
        controller.reconcileWithSnapshot()
        #expect(controller.draftProfile == renamed)
        #expect(!controller.hasUnsavedDraft)
    }

    @Test
    @MainActor
    func anOlderFailedCommandCannotReclaimAnAlreadyConfirmedNewerSave() async {
        let original = EQProfile.flatParametric
        let other = EQProfile.flatGraphic31
        let initial = profileSnapshot([original, other], selected: original)
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: initial)
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -7.5
        let submitted = controller.draftProfile
        let first = Task { await controller.dispatch(.applyProfile(submitted)) }
        let firstReply = await client.waitForNextCommand()
        controller.draftProfile.preampDB = -10
        controller.draftProfile.preampDB = submitted.preampDB
        let second = Task { await controller.dispatch(.applyProfile(submitted)) }
        let secondReply = await client.waitForNextCommand()
        var saved = profileSnapshot([submitted, other], selected: submitted)
        saved.activeProfileID = submitted.id
        saved.activeProfileMatchesLibrary = true
        model.accept(snapshot: saved)
        controller.reconcileWithSnapshot()
        secondReply.resume()
        #expect(await second.value != nil)
        var runtime = saved.runtime
        runtime.activeProfileID = other.id
        model.accept(runtimeState: runtime)
        firstReply.resume(throwing: SettingsCommandFailure(message: "No reply"))
        #expect(await first.value == nil)

        var updated = submitted
        updated.preampDB = -2
        model.accept(snapshot: profileSnapshot([updated, other], selected: updated))
        controller.reconcileWithSnapshot()
        #expect(controller.draftProfile == updated)
        #expect(!controller.hasUnsavedDraft)
    }

    @Test
    @MainActor
    func failedCommandPreservesUnsavedDraft() async {
        let profile = EQProfile(name: "Profile", mode: .parametric, filters: [])
        let initial = profileSnapshot([profile], selected: profile)
        let model = GlassEQSettingsViewModel(
            snapshot: initial,
            client: FailingSettingsCommandClient()
        )
        let controller = SettingsController(model: model)
        controller.draftProfile.preampDB = -4.5

        let response = await controller.dispatch(.applyProfile(controller.draftProfile))

        #expect(response == nil)
        #expect(controller.draftProfile.preampDB == -4.5)
        #expect(controller.hasUnsavedDraft)
        #expect(model.commandErrorMessage == "Command failed")
    }

    @Test
    @MainActor
    func importSheetOwnsItsCommandErrors() async {
        let model = GlassEQSettingsViewModel(client: FailingSettingsCommandClient())
        let controller = SettingsController(model: model)
        #expect(await controller.importParsedProfile(controller.draftProfile) == "Command failed")
        #expect(model.commandErrorMessage == nil)
        #expect(await controller.chooseImportFiles(.single).errorMessage == "Command failed")
        #expect(model.commandErrorMessage == nil)
    }

    @Test
    @MainActor
    func metricsDoNotAdvanceProfileSnapshotRevision() {
        let model = GlassEQSettingsViewModel()
        let initialRevision = model.profileSnapshotRevision
        var metrics = SettingsAudioMetricsDTO()
        metrics.capturedFrames = 42

        model.accept(metrics: metrics)
        var runtime = model.snapshot.runtime
        runtime.isRunning = true
        model.accept(runtimeState: runtime)

        #expect(model.snapshot.metrics.capturedFrames == 42)
        #expect(model.profileSnapshotRevision == initialRevision)

        model.accept(snapshot: model.snapshot)

        #expect(model.profileSnapshotRevision == initialRevision + 1)
    }

    @Test
    @MainActor
    func overlappingFilePickerIsIgnoredWithoutMaskingCancellation() async {
        let client = ReentrantCancellingSettingsCommandClient()
        let model = GlassEQSettingsViewModel(client: client)
        client.model = model

        let response = await model.chooseImportFiles(mode: .single)

        #expect(response == nil)
        #expect(client.callCount == 1)
        #expect(client.reentrantResponse == nil)
        #expect(model.commandErrorMessage == nil)
    }

    @Test
    @MainActor
    func newProfileSheetPresentsTheRequestedImportRouteAfterDismissing() {
        for route in ProfileImportRoute.allCases {
            let controller = SettingsController(model: GlassEQSettingsViewModel())

            controller.requestImportFromNewProfileSheet(route)

            #expect(!controller.isImportSheetPresented)

            controller.newProfileSheetDidDismiss()

            #expect(controller.isImportSheetPresented)
            #expect(controller.importRoute == route)
        }
    }

    @Test
    func sliderQuantizationDoesNotIntroduceDisplayNoise() {
        let locale = Locale(identifier: "en_US_POSIX")

        for tenth in -240...240 {
            let expected = Double(tenth) / 10
            let value = quantized(expected, step: 0.1)
            #expect(editableNumberText(value, locale: locale) == editableNumberText(expected, locale: locale))
        }
    }

    @Test(arguments: ["nan", "inf", "-inf", "infinity", "-infinity"])
    func editableNumberParsingRejectsNonFiniteValues(_ text: String) {
        #expect(parseEditableNumber(text, locale: Locale(identifier: "en_US_POSIX")) == nil)
    }

    @Test(arguments: [
        (SettingsPipeRequestKind.connect, "request-1"), (.ready, "request-2"), (.cancel, "command-request"),
    ])
    func controlRequestsRoundTrip(kind: SettingsPipeRequestKind, id: String) throws {
        let message = SettingsPipeMessage.request(sessionToken: "token", id: id, kind: kind, command: nil)
        let decoded = try roundTrip(message)
        #expect(decoded == message)
        try decoded.validateSessionToken("token")
    }

    @Test @MainActor
    func cancellingFileImportPanelAwaitClosesThePanel() async {
        var didBegin = false
        var cancelCallCount = 0
        var completion: ((NSApplication.ModalResponse) -> Void)?
        let task = Task { @MainActor in
            try await SettingsFileImportPicker.waitForPanelResponse(
                begin: {
                    didBegin = true
                    completion = $0
                },
                cancel: {
                    cancelCallCount += 1
                    let finish = completion
                    completion = nil
                    finish?(.cancel)
                }
            )
        }
        for _ in 0..<100 where !didBegin {
            await Task.yield()
        }

        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(cancelCallCount == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
    func coalescedCommandReplyCannotUndoALaterComparisonPatch(picker: Bool) async throws {
        let harness = try await PipeClientHarness(label: "com.glasseq.tests.reply-order")
        let initial = SettingsSnapshotDTO.disconnected
        harness.model.attach(client: harness.client, snapshot: initial)
        let command = picker ? SettingsCommand.chooseImportFiles(mode: .single) : .applyProfile(initial.draftProfile)
        let pending = Task { await harness.model.perform(command) }
        defer {
            pending.cancel()
            harness.tearDown()
        }
        let message = try await harness.nextMessage()
        guard case let .request(_, id, .command, _) = message else {
            Issue.record("Expected a Settings command")
            return
        }
        let selection: SettingsFileImportSelectionDTO? =
            picker ? .text(suggestedName: "EQ", filename: "EQ.txt", text: "") : nil
        let comparison = EQProgrammeComparisonSnapshot(isActive: true, selection: .reference)
        var saved = initial
        saved.profiles[0].preampDB = -9
        var updatedRuntime = saved.runtime
        updatedRuntime.programmeComparison = comparison
        // A command continuation has no authority to replace a newer event, even if its reply includes a snapshot.
        harness.client.handlePipeMessages([
            .event(sessionToken: "token", event: .snapshotChanged(saved)),
            .response(
                sessionToken: "token", id: id,
                response: SettingsCommandResponse(snapshot: picker ? nil : initial, fileImportSelection: selection),
                error: nil),
            .event(sessionToken: "token", event: .runtimeStateChanged(updatedRuntime)),
        ])
        let response = try #require(await pending.value)
        #expect(response.fileImportSelection == selection)
        #expect(harness.model.snapshot.profiles == saved.profiles)
        #expect(harness.model.snapshot.programmeComparison == comparison)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    @MainActor
    func aTimedOutApplyFollowsTheReplacementRenderer(succeeds: Bool, receivesStartEvent: Bool) async throws {
        let harness = try await PipeClientHarness(
            label: "com.glasseq.tests.timeout-replacement", requestTimeout: .milliseconds(500))
        defer { harness.tearDown() }
        let original = EQProfile.flatParametric
        let replacement = EQProfile.flatGraphic31
        var initial = profileSnapshot([original, replacement], selected: original)
        // The user can also choose the profile that was already playing before Apply.
        initial.activeProfileID = replacement.id
        harness.model.attach(client: harness.client, snapshot: initial)
        let controller = SettingsController(model: harness.model)
        controller.draftProfile.preampDB = -7.5
        let edited = controller.draftProfile
        let pending = Task { await controller.dispatch(.applyProfile(edited)) }
        guard case let .request(token, id, .command, _) = try await harness.nextMessage() else {
            Issue.record("Expected Apply")
            return
        }

        var provisional = initial
        provisional.profiles = [edited, replacement]
        provisional.draftProfile = edited
        provisional.activatingProfileID = edited.id
        harness.client.handlePipeMessages([.event(sessionToken: token, event: .snapshotChanged(provisional))])
        controller.reconcileWithSnapshot()
        #expect(await pending.value == nil)
        #expect(
            try await harness.nextMessage()
                == .request(sessionToken: token, id: id, kind: .cancel, command: nil))
        #expect(controller.hasUnsavedDraft)

        if receivesStartEvent {
            var starting = provisional.runtime
            starting.activatingProfileID = replacement.id
            harness.client.handlePipeMessages([.event(sessionToken: token, event: .runtimeStateChanged(starting))])
            controller.reconcileWithSnapshot()
            #expect(controller.hasUnsavedDraft)
        }
        var settled = succeeds ? provisional : initial
        settled.activatingProfileID = nil
        harness.client.handlePipeMessages([.event(sessionToken: token, event: .snapshotChanged(settled))])
        controller.reconcileWithSnapshot()
        #expect(controller.draftProfile == edited)
        #expect(controller.hasUnsavedDraft == !succeeds)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func settingsPipeClientCancellationSendsCancelForOriginalRequest() async throws {
        let harness = try await PipeClientHarness(label: "com.glasseq.tests.settings-cancellation")
        let requestTask = Task { @MainActor in
            try await harness.client.perform(.chooseImportFiles(mode: .single))
        }
        defer {
            requestTask.cancel()
            harness.tearDown()
        }
        let commandMessage = try await harness.nextMessage()
        guard case let .request(_, requestID, .command, _) = commandMessage else {
            Issue.record("Expected the file-picker command request")
            return
        }

        requestTask.cancel()

        await #expect(throws: CancellationError.self) {
            try await requestTask.value
        }
        let cancelMessage = try await harness.nextMessage()
        #expect(cancelMessage == .request(sessionToken: "token", id: requestID, kind: .cancel, command: nil))
    }

    @Test
    func pipeResponsesAndEventsRoundTrip() throws {
        var metrics = SettingsAudioMetricsDTO()
        metrics.capturedFrames = 42
        let messages: [SettingsPipeMessage] = [
            .response(sessionToken: "token", id: "request-2", response: .init(snapshot: .disconnected), error: nil),
            .event(sessionToken: "token", event: .metricsChanged(metrics)),
            .event(sessionToken: "token", event: .sectionRequested(.output)),
            .bootstrap(sessionToken: "bootstrap-token"),
        ]
        for message in messages {
            let decoded = try roundTrip(message)
            #expect(decoded == message)
            if case .bootstrap = message { try decoded.validateSessionToken("bootstrap-token") }
        }
    }

    @Test
    func settingsSectionCodableOnlyAcceptsOutput() throws {
        let decoder = JSONDecoder()

        #expect(try decoder.decode(SettingsSection.self, from: Data(#""output""#.utf8)) == .output)
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(SettingsSection.self, from: Data(#""editor""#.utf8))
        }
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(SettingsSection.self, from: Data(#""importer""#.utf8))
        }
    }

    @Test
    func settingsCommandsRoundTrip() throws {
        let commands: [(String, SettingsCommand)] = [
            ("buffer-mode", .setAggregateBufferMode(.frames128, route: bufferRoute)),
            ("buffer-retry", .retryAutomaticAggregateBuffer(route: bufferRoute)),
            ("comparison-0", .startProgrammeComparison(EQProfile(name: "Draft", mode: .parametric, filters: []))),
            ("comparison-1", .selectProgrammeComparison(.reference)),
            ("comparison-2", .stopProgrammeComparison),
            ("impulse-response", .importParsedProfile(impulseResponseProfile("Room IR", samples: [1, 0.25, -0.125]))),
            ("file-command-0", .chooseImportFiles(mode: .single)),
            ("file-command-1", .chooseImportFiles(mode: .stereoPair)),
        ]
        for (id, command) in commands {
            let message = SettingsPipeMessage.request(sessionToken: "token", id: id, kind: .command, command: command)
            #expect(try roundTrip(message) == message)
        }
    }

    @Test
    func fileImportSelectionResponsesRoundTrip() throws {
        let profile = impulseResponseProfile("Imported", samples: [1, 0.25])
        let selections: [SettingsFileImportSelectionDTO] = [
            .text(suggestedName: "Headphones", filename: "Headphones.txt", text: "Preamp: -6 dB"),
            .impulseResponse(
                profile: profile, channels: [.init(filename: "room.wav", frameCount: 2, sampleRate: 48_000)],
                sourceFileCount: 1),
            .stereoText(profile: profile, leftFilename: "left.txt", rightFilename: "right.txt"),
        ]
        for (index, selection) in selections.enumerated() {
            let message = SettingsPipeMessage.response(
                sessionToken: "token", id: "file-response-\(index)", response: .init(fileImportSelection: selection),
                error: nil)
            #expect(try roundTrip(message) == message)
        }
    }

    @Test
    func bluetoothBufferSnapshotRoundTripsWithItsDefaultAndFixedChoice() throws {
        let snapshot = SettingsAggregateBufferDTO(
            mode: .frames128,
            automaticFrameSize: 128,
            defaultFrameSize: 64,
            route: bufferRoute
        )
        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(SettingsAggregateBufferDTO.self, from: data) == snapshot)
    }

    @Test
    func bluetoothRouteMetadataRoundTrips() throws {
        let route = SettingsAudioRouteDTO(transport: "Bluetooth LE", isBluetoothTransport: true)
        let encoded = try JSONEncoder().encode(route)
        #expect(try JSONDecoder().decode(SettingsAudioRouteDTO.self, from: encoded) == route)
        #expect(
            !shouldShowMacOS27BluetoothBufferNotice(route: SettingsAudioRouteDTO(), operatingSystemMajorVersion: 27))
    }

    @Test(arguments: [26, 27, 28], [true, false])
    func bluetoothBufferNoticeUsesOSAndTransportMetadata(majorVersion: Int, isBluetooth: Bool) {
        let route = SettingsAudioRouteDTO(transport: "Localized transport name", isBluetoothTransport: isBluetooth)
        #expect(
            shouldShowMacOS27BluetoothBufferNotice(
                route: route,
                operatingSystemMajorVersion: majorVersion
            ) == (majorVersion == 27 && isBluetooth))
    }

    @Test
    func clampedFixedBufferExplanationDoesNotInventAnInstabilityEvent() {
        #expect(
            outputBufferExplanation(
                aggregateBuffer: SettingsAggregateBufferDTO(mode: .frames32, route: bufferRoute),
                currentFrameSize: 256
            ) == "The active buffer is 256 frames. Your 32-frame preference is saved.")
    }

    @Test(arguments: [
        (SettingsAggregateBufferMode.frames16, 16, true, 16, "16 frames"),
        (.frames16, 16, true, 32, "16 selected, 32 frames active"),
        (.automatic, 64, true, 64, "Automatic, 64 frames active"),
        (.automatic, 64, true, 256, "Automatic, 64 requested, 256 frames active"),
        (.automatic, 32, true, 16, "Automatic, 32 requested, 16 frames active"),
        (.automatic, 16, false, 480, "480 frames last reported"),
        (.automatic, 16, false, 0, "Unavailable"),
        (.frames32, 16, true, 0, "Unavailable"),
    ])
    func outputBufferSummaryInterpolatesFixedAndAutomaticFrameSizes(
        mode: SettingsAggregateBufferMode, automaticFrames: UInt32, available: Bool, activeFrames: UInt32,
        expected: String
    ) {
        let buffer = SettingsAggregateBufferDTO(
            mode: mode, automaticFrameSize: automaticFrames, route: available ? bufferRoute : nil)
        #expect(outputBufferSummary(aggregateBuffer: buffer, currentFrameSize: activeFrames) == expected)
    }

    @Test
    func audioMetricsRoundTripTapToOutputLatency() throws {
        let metrics = SettingsAudioMetricsDTO(
            AudioEngineMetrics(
                playbackUnderrunEvents: 3,
                pairedTimestampDiscontinuities: 4,
                qualifyingPairedTimestampDiscontinuities: 2,
                lastInputTimestampJumpFrames: 16,
                lastOutputTimestampJumpFrames: -8,
                lastInputHostIntervalErrorNanoseconds: 125_000,
                lastOutputHostIntervalErrorNanoseconds: -250_000,
                timestampJumpInterval: AudioDurationSummary(
                    observations: 2, minimumNanoseconds: 1_000_000, maximumNanoseconds: 3_000_000,
                    averageNanoseconds: 2_000_000),
                captureCallbackSizeObservations: [AudioCallbackSizeObservation(frameCount: 16, observations: 20)],
                playbackCallbackSizeObservations: [AudioCallbackSizeObservation(frameCount: nil, observations: 1)],
                renderDeadlineMisses: 7,
                callbackStartStarvations: 5,
                renderOverruns: 2,
                tapToOutputLatency: AudioDurationSummary(
                    observations: 500, minimumNanoseconds: 1_250_000, maximumNanoseconds: 2_750_000,
                    averageNanoseconds: 1_500_000),
                inputAge: AudioDurationSummary(
                    observations: 500, minimumNanoseconds: 250_000, maximumNanoseconds: 750_000,
                    averageNanoseconds: 500_000),
                outputLead: AudioDurationSummary(
                    observations: 500, minimumNanoseconds: 1_000_000, maximumNanoseconds: 2_000_000,
                    averageNanoseconds: 1_500_000),
                renderTiming: AudioRenderTimingMetrics(
                    callbackStartLateness: AudioDurationPercentiles(
                        observations: 10_000, p50Nanoseconds: 25_000, p99Nanoseconds: 80_000,
                        p999Nanoseconds: 100_000, p9999Nanoseconds: 125_000, maximumNanoseconds: 330_000),
                    directHead: AudioDurationPercentiles(
                        observations: 10_000, p50Nanoseconds: 1_000, p99Nanoseconds: 2_000,
                        p999Nanoseconds: 3_000, p9999Nanoseconds: 4_000, maximumNanoseconds: 12_000),
                    tailWork: AudioDurationPercentiles(
                        observations: 10_000, p50Nanoseconds: 750, p99Nanoseconds: 1_500,
                        p999Nanoseconds: 2_250, p9999Nanoseconds: 3_000, maximumNanoseconds: 9_000),
                    totalRender: AudioDurationPercentiles(
                        observations: 10_000, p50Nanoseconds: 5_000, p99Nanoseconds: 10_000,
                        p999Nanoseconds: 12_000, p9999Nanoseconds: 15_000, maximumNanoseconds: 42_000),
                    completionLateness: AudioDurationPercentiles(
                        observations: 10_000, maximumNanoseconds: 8_000),
                    tailCompletionObservations: 625,
                    minimumTailCompletionSlackFrames: 16,
                    tailDeadlineMisses: 0
                )
            ),
            diagnostics: SettingsAudioDiagnosticsDTO(
                status: SettingsAudioStatusDTO(health: .stable, isUsingSaferBuffer: true),
                route: SettingsAudioRouteDTO(
                    transport: "USB",
                    observedDeviceSampleRate: 48_000,
                    activeDeviceSampleRate: 48_000,
                    processingSampleRate: 48_000,
                    nativeOutputStreamIndex: 1,
                    physicalDeviceBufferFrameSize: 32,
                    aggregateBufferFrameSize: 32,
                    physicalOutputStreamChannelCounts: [2],
                    aggregateInputStreamChannelCounts: [2],
                    aggregateOutputStreamChannelCounts: [2],
                    physicalOutputSafetyOffsetFrames: 71,
                    aggregateOutputSafetyOffsetFrames: 64
                ),
                observation: SettingsAudioObservationDTO(
                    resetAt: Date(timeIntervalSince1970: 1_000),
                    observationDurationSeconds: 30,
                    runtimeStartedAt: Date(timeIntervalSince1970: 1_010),
                    runtimeDurationSeconds: 20
                ),
                recovery: SettingsAudioRecoveryDTO(
                    runtimeRebuilds: 2,
                    automaticRecoveries: 1,
                    bufferEscalations: 1,
                    lastReason: .deadlineMisses,
                    lastRecoveryAt: Date(timeIntervalSince1970: 1_020)
                )
            )
        )

        let data = try JSONEncoder().encode(metrics)
        let decoded = try JSONDecoder().decode(SettingsAudioMetricsDTO.self, from: data)

        #expect(decoded == metrics)
    }

    @Test
    func settingsAnalysisUsesCurrentOutputSampleRateWithFallback() async throws {
        let profile = EQProfile(
            name: "Analysis",
            mode: .parametric,
            filters: [
                EQFilter(kind: .peak, frequency: 20_000, gainDB: 8, q: 8)
            ]
        )

        let routeAnalysis = try await EQAnalysisSnapshot.analyze(
            profile: profile,
            sampleRate: 44_100
        )
        let fallbackAnalysis = try await EQAnalysisSnapshot.analyze(
            profile: profile,
            sampleRate: 0
        )

        #expect(routeAnalysis.signature.sampleRate == 44_100)
        #expect(fallbackAnalysis.signature.sampleRate == EQAnalysisSignature.defaultSampleRate)
        #expect(routeAnalysis.signature != fallbackAnalysis.signature)
        #expect(routeAnalysis.maximumUsableFrequency == 19_845)
        #expect(routeAnalysis.inactiveEnabledFilterCount == 1)
        #expect(fallbackAnalysis.maximumUsableFrequency == 20_000)
        #expect(fallbackAnalysis.inactiveEnabledFilterCount == 0)
        #expect(
            routeAnalysis.linkedPoints
                == FrequencyResponse.points(
                    for: profile.filters,
                    preampDB: profile.preampDB,
                    sampleRate: 44_100
                ))
        #expect(
            routeAnalysis.recommendedPreampDB
                == (try EQProfileAnalysis.recommendedPreampDB(
                    profile: profile,
                    sampleRate: 44_100,
                    cancellationCheck: {}
                )))
    }

    @Test
    func settingsAnalysisTracksResponseCurveChanges() async throws {
        var profile = EQProfile.flatConvolution
        let flat = try await EQAnalysisSnapshot.analyze(profile: profile, sampleRate: 48_000)
        profile.convolution = .magnitudeCurve(
            MagnitudeCurveSource(points: [
                EQMagnitudePoint(frequency: 20, gainDB: 6),
                EQMagnitudePoint(frequency: 20_000, gainDB: -2),
            ]))
        let shaped = try await EQAnalysisSnapshot.analyze(profile: profile, sampleRate: 48_000)

        #expect(flat.signature != shaped.signature)
        #expect(abs((shaped.linkedPoints.first?.magnitudeDB ?? 0) - 6) < 0.000_001)
        let recommendedPreampDB = try #require(shaped.recommendedPreampDB)
        #expect(recommendedPreampDB < -6.6)
        #expect(recommendedPreampDB > -6.8)
    }

    @Test
    func localizedIntegerHandlesFullWidthBinaryIntegersWithoutTrapping() {
        #expect(!localizedInteger(0).isEmpty)
        #expect(!localizedInteger(-42).isEmpty)
        #expect(!localizedInteger(Int64.min).isEmpty)
        #expect(!localizedInteger(UInt64.max).isEmpty)
        #expect(!localizedInteger(Int128.min).isEmpty)
        #expect(!localizedInteger(UInt128.max).isEmpty)
        #expect(localizedFrameCount(1).hasSuffix("frame"))
        #expect(localizedFrameCount(UInt128.max).hasSuffix("frames"))
    }

    @Test
    func pipeMessageRejectsMismatchedSessionToken() throws {
        let message = SettingsPipeMessage.event(sessionToken: "actual", event: .shutdown)

        #expect(throws: SettingsPipeError.sessionTokenMismatch) {
            try message.validateSessionToken("expected")
        }
    }

    @Test
    func pipeMessageValidatesUTF8TokenBytes() throws {
        let message = SettingsPipeMessage.event(sessionToken: "å-token", event: .shutdown)

        try message.validateSessionToken("å-token")
        #expect(throws: SettingsPipeError.sessionTokenMismatch) {
            try message.validateSessionToken("å-tokem")
        }
        #expect(throws: SettingsPipeError.sessionTokenMismatch) {
            try message.validateSessionToken("å-token-extra")
        }
    }

    @Test
    func pipeCodecRejectsOversizedEncodedLine() throws {
        let message = SettingsPipeMessage.event(sessionToken: "token", event: .shutdown)

        #expect(throws: SettingsPipeError.self) {
            _ = try SettingsPipeCodec.encodeLine(message, maximumLineBytes: 1)
        }
    }

    @Test
    func pipeLineBufferDecodesChunkedAndMultipleLines() throws {
        let first = SettingsPipeMessage.event(sessionToken: "token", event: .focusRequested)
        let second = SettingsPipeMessage.event(sessionToken: "token", event: .shutdown)
        let firstLine = try SettingsPipeCodec.encodeLine(first)
        let secondLine = try SettingsPipeCodec.encodeLine(second)
        let splitIndex = firstLine.index(firstLine.startIndex, offsetBy: firstLine.count / 2)
        var buffer = SettingsPipeLineBuffer()

        let noLines = try buffer.append(firstLine[..<splitIndex])
        let completedLines = try buffer.append(firstLine[splitIndex...] + secondLine)

        #expect(noLines.isEmpty)
        #expect(completedLines.count == 2)
        #expect(try completedLines.map(SettingsPipeCodec.decodeLine) == [first, second])
        #expect(buffer.bufferedByteCount == 0)
    }

    @Test(arguments: [1, 32, 1_024, 2_048])
    func pipeLineBufferKeepsOnlyTheUnterminatedTail(chunkSize: Int) throws {
        let fullLine = String(repeating: "a", count: 1_023)
        let bytes = Data("\n\(fullLine)\n\nx\npart".utf8)
        var buffer = SettingsPipeLineBuffer(maximumLineBytes: 1_024)
        var lines: [Data] = []
        for start in stride(from: bytes.startIndex, to: bytes.endIndex, by: chunkSize) {
            lines += try buffer.append(bytes[start..<min(start + chunkSize, bytes.endIndex)])
        }

        #expect(lines == [Data(fullLine.utf8), Data("x".utf8)])
        #expect(try buffer.append(Data()).isEmpty)
        #expect(buffer.bufferedByteCount == 4)
        #expect(try buffer.append(Data("ial\n".utf8)) == [Data("partial".utf8)])
        #expect(buffer.bufferedByteCount == 0)
    }

    @Test
    func pipeLineLimitIncludesADelimiterInTheNextChunk() throws {
        var buffer = SettingsPipeLineBuffer(maximumLineBytes: 4)
        #expect(try buffer.append(Data("a\n1234".utf8)) == [Data("a".utf8)])
        #expect(throws: SettingsPipeError.frameTooLarge(byteCount: 5, maximum: 4)) {
            _ = try buffer.append(Data("\nx\n".utf8))
        }
    }

    @Test(arguments: ["3456", "345\n"])
    func oversizedSegmentLeavesTheBufferedPrefixIntact(_ chunk: String) throws {
        var buffer = SettingsPipeLineBuffer(maximumLineBytes: 4)
        #expect(try buffer.append(Data("12".utf8)).isEmpty)
        #expect(throws: SettingsPipeError.frameTooLarge(byteCount: 6, maximum: 4)) {
            _ = try buffer.append(Data(chunk.utf8))
        }
        #expect(buffer.bufferedByteCount == 2)
    }

    @Test
    func pipeReadPumpPreservesChunkOrder() throws {
        let first = SettingsPipeMessage.bootstrap(sessionToken: "token")
        let second = SettingsPipeMessage.request(sessionToken: "token", id: "request-1", kind: .connect, command: nil)
        let third = SettingsPipeMessage.event(sessionToken: "token", event: .shutdown)
        let firstLine = try SettingsPipeCodec.encodeLine(first)
        let secondLine = try SettingsPipeCodec.encodeLine(second)
        let thirdLine = try SettingsPipeCodec.encodeLine(third)
        let splitIndex = firstLine.index(firstLine.startIndex, offsetBy: firstLine.count / 2)
        let recorder = RecordedEvents<Result<SettingsPipeMessage, any Error>>()
        let pipe = Pipe()
        let pump = SettingsPipeReadPump(
            label: "com.glasseq.tests.settings-pipe-read-pump",
            onMessages: recorder.recordMessages,
            onEndOfFile: {}
        )

        pump.install(on: pipe.fileHandleForReading)
        defer {
            pump.invalidate(handle: pipe.fileHandleForReading)
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }

        try pipe.fileHandleForWriting.write(contentsOf: Data(firstLine[..<splitIndex]))
        try pipe.fileHandleForWriting.write(contentsOf: Data(firstLine[splitIndex...]) + secondLine + thirdLine)

        #expect(recorder.wait(for: 3, timeout: .now() + 2))
        #expect(try recorder.events.map { try $0.get() } == [first, second, third])
    }

    @Test
    func pipeWritePumpEnqueueDoesNotBlockOnSlowSink() {
        let sink = BlockingSettingsPipeWriteSink()
        let completion = DispatchSemaphore(value: 0)
        let pump = SettingsPipeWritePump(
            label: "com.glasseq.tests.settings-pipe-write-pump.blocking",
            sink: SettingsPipeWriteSink { data in
                sink.write(data)
            }
        )
        let message = SettingsPipeMessage.event(sessionToken: "token", event: .shutdown)

        let start = Date()
        pump.enqueue(message) { _ in
            completion.signal()
        }
        let elapsed = Date().timeIntervalSince(start)

        #expect(elapsed < 0.05)
        #expect(sink.waitUntilWriteStarted(timeout: .now() + 1))
        sink.unblock()
        #expect(completion.wait(timeout: .now() + 1) == .success)
    }

    @Test
    func pipeWritePumpPreservesFIFOOrder() {
        let writes = RecordedEvents<SettingsPipeMessage>()
        let completions = RecordedEvents<Result<Void, any Error>>()
        let pump = SettingsPipeWritePump(
            label: "com.glasseq.tests.settings-pipe-write-pump.order",
            sink: SettingsPipeWriteSink { data in
                writes.record(try SettingsPipeCodec.decodeLine(Data(data.dropLast())))
            }
        )
        let messages: [SettingsPipeMessage] = [
            .bootstrap(sessionToken: "token"),
            .request(sessionToken: "token", id: "request-1", kind: .connect, command: nil),
            .event(sessionToken: "token", event: .shutdown),
        ]

        for message in messages {
            pump.enqueue(message, completion: completions.record)
        }

        #expect(completions.wait(for: 3, timeout: .now() + 2))
        #expect(writes.events == messages)
        #expect(completions.events.map(\.isSuccess) == [true, true, true])
    }

    @Test
    func pipeWritePumpReportsWriteFailure() throws {
        let completions = RecordedEvents<Result<Void, any Error>>()
        let pump = SettingsPipeWritePump(
            label: "com.glasseq.tests.settings-pipe-write-pump.failure",
            sink: SettingsPipeWriteSink { _ in
                throw SettingsPipeWriteTestError.failed
            }
        )

        let start = Date()
        pump.enqueue(.event(sessionToken: "token", event: .shutdown), completion: completions.record)
        let elapsed = Date().timeIntervalSince(start)

        #expect(elapsed < 0.05)
        #expect(completions.wait(timeout: .now() + 1))
        let results = completions.events
        #expect(results.count == 1)
        let result = try #require(results.first)
        #expect(throws: SettingsPipeWriteTestError.failed) { try result.get() }
    }

    @Test
    func pipeWritePumpReportsBrokenPipeWithoutSIGPIPETermination() throws {
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        defer {
            try? pipe.fileHandleForWriting.close()
        }
        let completion = RecordedEvents<Result<Void, any Error>>()
        let pump = SettingsPipeWritePump(
            label: "com.glasseq.tests.settings-pipe-write-pump.closed-pipe",
            fileHandle: pipe.fileHandleForWriting
        )

        pump.enqueue(.event(sessionToken: "token", event: .shutdown), completion: completion.record)

        #expect(completion.wait(timeout: .now() + 2))
        guard case .failure = completion.events.first else {
            Issue.record("Expected broken pipe write to fail")
            return
        }
    }

    @Test
    func pipeWritePumpDrainClosesAfterQueuedWritesFinish() {
        let sink = BlockingSettingsPipeWriteSink()
        let writeCompletion = RecordedEvents<Result<Void, any Error>>()
        let drainCompletion = RecordedEvents<Result<Void, any Error>>()
        let pump = SettingsPipeWritePump(
            label: "com.glasseq.tests.settings-pipe-write-pump.drain",
            sink: SettingsPipeWriteSink(
                { data in
                    sink.write(data)
                },
                close: {
                    sink.close()
                }
            )
        )

        pump.enqueue(.event(sessionToken: "token", event: .shutdown), completion: writeCompletion.record)
        #expect(sink.waitUntilWriteStarted(timeout: .now() + 1))

        pump.drainAndClose(completion: drainCompletion.record)

        #expect(!sink.waitUntilClosed(timeout: .now() + 0.05))
        sink.unblock()

        #expect(writeCompletion.wait(timeout: .now() + 1))
        #expect(drainCompletion.wait(timeout: .now() + 1))
        #expect(sink.closeCount == 1)
        #expect(writeCompletion.events.first?.isSuccess == true)
        #expect(drainCompletion.events.first?.isSuccess == true)
    }

    @Test
    func pipeWritePumpRejectsEnqueueAfterDrain() {
        let sink = BlockingSettingsPipeWriteSink()
        let drainCompletion = RecordedEvents<Result<Void, any Error>>()
        let enqueueCompletion = RecordedEvents<Result<Void, any Error>>()
        let pump = SettingsPipeWritePump(
            label: "com.glasseq.tests.settings-pipe-write-pump.closed",
            sink: SettingsPipeWriteSink(
                { _ in },
                close: {
                    sink.close()
                }
            )
        )

        pump.drainAndClose(completion: drainCompletion.record)
        #expect(drainCompletion.wait(timeout: .now() + 1))

        pump.enqueue(.event(sessionToken: "token", event: .shutdown), completion: enqueueCompletion.record)

        #expect(enqueueCompletion.wait(timeout: .now() + 1))
        #expect(sink.closeCount == 1)
        #expect(enqueueCompletion.events.first?.isClosedPipePumpFailure == true)
    }

    @Test @MainActor
    func orderedMainActorDeliveryPreservesCallbackOrder() async {
        let delivery = SettingsPipeOrderedMainActorDelivery()
        let events = ["messages-1", "failure", "messages-2", "eof"]
        var received: [String] = []
        for event in events {
            delivery.enqueue { received.append(event) }
        }
        await withCheckedContinuation { drained in
            DispatchQueue.main.async { drained.resume() }
        }
        withExtendedLifetime(delivery) {
            #expect(received == events)
        }
    }

    @Test @MainActor
    func invalidatedDeliveryImmediatelyReleasesNewCallbacks() {
        let delivery = SettingsPipeOrderedMainActorDelivery()
        delivery.invalidate()
        weak var retained: RecordedEvents<String>?
        do {
            let recorder = RecordedEvents<String>()
            retained = recorder
            delivery.enqueue { recorder.record("unexpected") }
        }
        #expect(retained == nil)
    }

    @Test
    func pipeLineBufferRejectsOversizedUnterminatedFrame() throws {
        var buffer = SettingsPipeLineBuffer(maximumLineBytes: 4)

        #expect(throws: SettingsPipeError.frameTooLarge(byteCount: 5, maximum: 4)) {
            _ = try buffer.append(Data(repeating: 0x61, count: 5))
        }
    }

    @Test
    func runtimeStateRoundTripsOptionalMapping() throws {
        let profileID = UUID()
        var runtime = SettingsSnapshotDTO.disconnected.runtime
        runtime.statusMessage = "Running"
        runtime.isRunning = true
        runtime.programmeComparison = EQProgrammeComparisonSnapshot(
            isActive: true,
            isReady: true,
            selection: .reference
        )
        runtime.activeProfileID = profileID
        runtime.activeProfileName = "Flat"
        runtime.currentOutputName = "DAC"
        runtime.currentOutputUID = "dac"
        runtime.currentOutputSampleRate = 48_000
        runtime.currentOutputChannelCount = 2
        runtime.currentOutputBufferFrameSize = 256
        runtime.currentOutputMappedProfileID = profileID
        runtime.profileStoreProtection = SettingsProfileStoreProtectionDTO(
            isProtected: true,
            message: "Newer store",
            resetButtonTitle: "Reset profiles for this version"
        )
        let message = SettingsPipeMessage.event(sessionToken: "token", event: .runtimeStateChanged(runtime))

        let decoded = try roundTrip(message)

        #expect(decoded == message)
    }

    @Test
    @MainActor
    func runtimeStateUpdateUpdatesRunningState() throws {
        let model = GlassEQSettingsViewModel()
        var runtime = model.snapshot.runtime

        runtime.isRunning = true
        model.accept(runtimeState: runtime)
        #expect(model.snapshot.isRunning)

        runtime.isRunning = false
        model.accept(runtimeState: runtime)
        #expect(!model.snapshot.isRunning)

        let revisionBeforeDraft = model.profileSnapshotRevision
        let nextDraft = EQProfile(name: "Mapped Route", mode: .parametric, filters: [])
        model.accept(runtimeState: runtime, draftProfile: nextDraft)
        #expect(model.snapshot.draftProfile == nextDraft)
        #expect(model.profileSnapshotRevision == revisionBeforeDraft)
        let encoded = try roundTrip(
            SettingsPipeMessage.event(
                sessionToken: "token",
                event: .runtimeStateChanged(runtime, draftProfile: nextDraft)
            ))
        #expect(
            encoded
                == .event(sessionToken: "token", event: .runtimeStateChanged(runtime, draftProfile: nextDraft)))
    }

    @Test
    @MainActor
    func cancelledCommandDoesNotBecomeAVisibleSettingsError() async {
        let model = GlassEQSettingsViewModel(
            client: FailingSettingsCommandClient(CancellationError())
        )
        model.commandErrorMessage = "Earlier command failed."

        let response = await model.perform(.chooseImportFiles(mode: .single))

        #expect(response == nil)
        #expect(model.commandErrorMessage == nil)
    }

    @Test(arguments: [false, true])
    @MainActor
    func overlappingCommandCompletionPreservesAssignmentError(cancelled: Bool) async {
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: .disconnected)
        let profile = model.snapshot.draftProfile
        let assign = Task { await model.perform(.useProfileForCurrentOutput(profile, outputUID: "speakers")) }
        let assignmentReply = await client.waitForNextCommand()
        let apply = Task { await model.perform(.applyProfile(profile)) }
        let applyReply = await client.waitForNextCommand()

        let failure = SettingsCommandFailure(message: "The output changed.")
        assignmentReply.resume(throwing: failure)
        #expect(await assign.value == nil)
        if cancelled {
            applyReply.resume(throwing: CancellationError())
        } else {
            applyReply.resume()
        }
        #expect((await apply.value == nil) == cancelled)
        #expect(model.commandErrorMessage == failure.message)

        client.onPerform = {}
        #expect(await model.perform(.applyProfile(profile)) != nil)
        #expect(model.commandErrorMessage == nil)
    }

    @Test(arguments: [SettingsCommand.startMetricsPolling, .stopMetricsPolling, .cancelLibraryImport])
    @MainActor
    func backgroundCommandPreservesDisplayedError(_ command: SettingsCommand) async {
        let client = ScriptedSettingsCommandClient()
        let model = client.makeModel(snapshot: .disconnected)
        model.commandErrorMessage = "The output changed."

        #expect(await model.perform(command) != nil)
        #expect(model.commandErrorMessage == "The output changed.")
    }

    @Test
    func settingsHostValidationChecksProcessParentAndBundleID() throws {
        let launch = try #require(SettingsLaunchInfo(commandLineArguments: launchArguments()))
        let host = SettingsHostProcessSnapshot(
            exists: true, bundleIdentifier: "com.glasseq.app", parentProcessIdentifier: 123)
        _ = try ValidatedSettingsHost(launchInfo: launch) { _ in host }
        let invalidHosts: [SettingsHostProcessSnapshot] = [
            .init(exists: false, bundleIdentifier: nil, parentProcessIdentifier: nil),
            .init(exists: true, bundleIdentifier: "com.glasseq.app", parentProcessIdentifier: 456),
            .init(exists: true, bundleIdentifier: "com.example.other", parentProcessIdentifier: 123),
        ]
        for host in invalidHosts {
            #expect(throws: SettingsCommandFailure.self, "Host \(host)") {
                _ = try ValidatedSettingsHost(launchInfo: launch) { _ in host }
            }
        }
    }

    @Test
    @MainActor
    func helperOpensTheEditorOnlyAfterReceivingItsLibrary() {
        _ = NSApplication.shared
        let model = GlassEQSettingsViewModel()
        let host = NSHostingView(rootView: SettingsSessionView(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        func containsProfileSearch(_ view: NSView) -> Bool {
            view is NSSearchField || view.subviews.contains { containsProfileSearch($0) }
        }

        host.layoutSubtreeIfNeeded()
        #expect(!containsProfileSearch(host))
        model.commandErrorMessage = "Connection failed"
        host.layoutSubtreeIfNeeded()
        #expect(!containsProfileSearch(host))

        let selected = EQProfile.flatParametric
        model.attach(
            client: ScriptedSettingsCommandClient(),
            snapshot: profileSnapshot([.flatGraphic31, selected], selected: selected))
        host.layoutSubtreeIfNeeded()
        #expect(containsProfileSearch(host))
    }

    @Test
    @MainActor
    func settingsLaunchConnectsAfterArgumentsAreParsed() async {
        var launchInfos: [SettingsLaunchInfo] = []
        let model = GlassEQSettingsViewModel()
        let coordinator = SettingsLaunchCoordinator(model: model) { launchInfo, _ in
            launchInfos.append(launchInfo)
            return FakeSettingsPipeClient()
        }

        #expect(model.commandErrorMessage == nil)
        coordinator.finishLaunching(arguments: launchArguments())
        await coordinator.waitForConnectionTask()

        #expect(model.isConnected)
        #expect(model.commandErrorMessage == nil)
        #expect(launchInfos.map(\.mainProcessIdentifier) == [123])
    }

    @Test
    @MainActor
    func settingsLaunchWithoutGlassEQArgumentsShowsDirectLaunchWarning() {
        var launchCount = 0
        let model = GlassEQSettingsViewModel()
        let coordinator = SettingsLaunchCoordinator(model: model) { _, _ in
            launchCount += 1
            return FakeSettingsPipeClient()
        }

        coordinator.finishLaunching(arguments: ["GlassEQSettings"])

        #expect(!model.isConnected)
        #expect(model.commandErrorMessage == "Settings was not launched by GlassEQ.")
        #expect(launchCount == 0)
    }

    @Test
    @MainActor
    func settingsLaunchValidationFailureSurfacesConnectionError() async {
        let model = GlassEQSettingsViewModel()
        let coordinator = SettingsLaunchCoordinator(model: model) { _, _ in
            throw SettingsCommandFailure(message: "Settings was launched by an unexpected host application.")
        }

        coordinator.finishLaunching(arguments: launchArguments())
        await coordinator.waitForConnectionTask()

        #expect(!model.isConnected)
        #expect(model.commandErrorMessage == "Settings was launched by an unexpected host application.")
    }
}

@MainActor
private final class PipeClientHarness {
    let pipe = Pipe()
    let input = Pipe()
    private let requests = AsyncThrowingStream<SettingsPipeMessage, any Error>.makeStream()
    let readPump: SettingsPipeReadPump
    let model = GlassEQSettingsViewModel()
    let client: SettingsPipeClient

    init(label: String, requestTimeout: Duration = .seconds(30)) async throws {
        let incoming = requests.continuation
        readPump = SettingsPipeReadPump(
            label: label,
            onMessages: { result in
                switch result {
                case .success(let messages):
                    for message in messages { incoming.yield(message) }
                case .failure(let error):
                    incoming.finish(throwing: error)
                }
            },
            onEndOfFile: { incoming.finish() }
        )
        let launch = try #require(SettingsLaunchInfo(commandLineArguments: launchArguments()))
        let host = try ValidatedSettingsHost(launchInfo: launch) { pid in
            SettingsHostProcessSnapshot(
                exists: true, bundleIdentifier: SettingsBundleIdentity.host, parentProcessIdentifier: pid)
        }
        client = SettingsPipeClient(
            host: host, model: model, input: input.fileHandleForReading, output: pipe.fileHandleForWriting,
            requestTimeout: requestTimeout)
        readPump.install(on: pipe.fileHandleForReading)
        async let snapshot = { @MainActor in
            do {
                try Task.checkCancellation()
                return try await self.client.connect()
            } catch {
                incoming.finish(throwing: error)
                throw error
            }
        }()
        do {
            try input.fileHandleForWriting.write(
                contentsOf: SettingsPipeCodec.encodeLine(.bootstrap(sessionToken: "token")))
            guard case let .request(token, id, .connect, nil) = try await nextMessage() else {
                throw SettingsCommandFailure(message: "Expected the Settings connection request.")
            }
            let reply = SettingsPipeMessage.response(
                sessionToken: token, id: id, response: .init(snapshot: .disconnected), error: nil)
            try input.fileHandleForWriting.write(contentsOf: SettingsPipeCodec.encodeLine(reply))
            _ = try await snapshot
        } catch {
            tearDown()
            throw error
        }
    }

    func nextMessage() async throws -> SettingsPipeMessage {
        var iterator = requests.stream.makeAsyncIterator()
        let message = try await iterator.next()
        try Task.checkCancellation()
        return try #require(message, "The Settings request pipe closed before the next request.")
    }

    func tearDown() {
        requests.continuation.finish()
        client.disconnect()
        readPump.invalidate(handle: pipe.fileHandleForReading)
    }
}

@MainActor
private final class FailingSettingsCommandClient: SettingsCommanding {
    private let error: any Error

    init(_ error: any Error = SettingsCommandFailure(message: "Command failed")) {
        self.error = error
    }

    func perform(_ command: SettingsCommand) async throws -> SettingsCommandResponse {
        throw error
    }
}

@MainActor
private final class ReentrantCancellingSettingsCommandClient: SettingsCommanding {
    weak var model: GlassEQSettingsViewModel?
    private(set) var callCount = 0
    private(set) var reentrantResponse: SettingsCommandResponse?

    func perform(_ command: SettingsCommand) async throws -> SettingsCommandResponse {
        callCount += 1
        if callCount == 1 {
            reentrantResponse = await model?.chooseImportFiles(mode: .stereoPair)
        }
        throw CancellationError()
    }
}

@MainActor
private final class ScriptedSettingsCommandClient: SettingsCommanding {
    var nextSnapshot: SettingsSnapshotDTO?
    var onPerform: () async throws -> Void = {}
    private(set) var commands: [SettingsCommand] = []
    private weak var model: GlassEQSettingsViewModel?

    init(publishing snapshot: SettingsSnapshotDTO? = nil) {
        nextSnapshot = snapshot
    }

    func makeModel(snapshot: SettingsSnapshotDTO) -> GlassEQSettingsViewModel {
        let model = GlassEQSettingsViewModel(snapshot: snapshot, client: self)
        self.model = model
        return model
    }

    func waitForNextCommand() async -> CheckedContinuation<Void, any Error> {
        await withCheckedContinuation { entered in
            onPerform = {
                try await withCheckedThrowingContinuation { reply in entered.resume(returning: reply) }
            }
        }
    }

    func perform(_ command: SettingsCommand) async throws -> SettingsCommandResponse {
        commands.append(command)
        try await onPerform()
        if let nextSnapshot {
            model?.accept(snapshot: nextSnapshot)
        }
        return SettingsCommandResponse()
    }
}

@MainActor
private final class FakeSettingsPipeClient: SettingsPipeClientConnection {
    func connect() async throws -> SettingsSnapshotDTO { .disconnected }

    func perform(_ command: SettingsCommand) async throws -> SettingsCommandResponse {
        SettingsCommandResponse()
    }

    func acknowledgeReady() async throws {}

    func disconnect() {}
}

private func launchArguments() -> [String] {
    [
        "GlassEQSettings",
        "--glasseq-main-pid", "123",
    ]
}

private final class RecordedEvents<Event: Sendable>: Sendable {
    private let storage = Mutex<[Event]>([])
    private let changed = DispatchSemaphore(value: 0)

    var events: [Event] { storage.withLock { $0 } }

    func record(_ event: Event) {
        storage.withLock { $0.append(event) }
        changed.signal()
    }

    /// The test has one waiter. A batch or a stale signal can wake it before the threshold.
    func wait(for count: Int = 1, timeout: DispatchTime) -> Bool {
        while storage.withLock({ $0.count < count }) {
            if changed.wait(timeout: timeout) == .timedOut { return false }
        }
        return true
    }
}

private extension RecordedEvents where Event == Result<SettingsPipeMessage, any Error> {
    func recordMessages(_ result: Result<[SettingsPipeMessage], any Error>) {
        switch result {
        case .success(let messages):
            for message in messages { record(.success(message)) }
        case .failure(let error):
            record(.failure(error))
        }
    }
}

private enum SettingsPipeWriteTestError: Error {
    case failed
}

private extension Result where Success == Void, Failure == any Error {
    var isSuccess: Bool {
        if case .success = self {
            return true
        }
        return false
    }

    var isClosedPipePumpFailure: Bool {
        if case .failure(let error as SettingsPipeWritePumpError) = self,
            error == .closed
        {
            return true
        }
        return false
    }
}

private final class BlockingSettingsPipeWriteSink: Sendable {
    private let started = DispatchSemaphore(value: 0)
    private let unblocker = DispatchSemaphore(value: 0)
    private let closed = DispatchSemaphore(value: 0)
    private let closes = Mutex(0)

    var closeCount: Int { closes.withLock { $0 } }

    func write(_ data: Data) {
        started.signal()
        _ = unblocker.wait(timeout: .now() + 2)
    }

    func waitUntilWriteStarted(timeout: DispatchTime) -> Bool {
        started.wait(timeout: timeout) == .success
    }

    func unblock() {
        unblocker.signal()
    }

    func close() {
        closes.withLock { $0 += 1 }
        closed.signal()
    }

    func waitUntilClosed(timeout: DispatchTime) -> Bool {
        closed.wait(timeout: timeout) == .success
    }
}
