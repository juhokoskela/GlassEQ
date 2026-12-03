import Foundation
import GlassEQCore
import GlassEQSettingsIPC
import Observation

typealias SettingsSnapshot = SettingsSnapshotDTO

enum EditorSection: String, CaseIterable, Identifiable {
    case editor
    case output

    var id: String { rawValue }

    var title: String {
        switch self {
        case .editor:
            localized("Editor")
        case .output:
            localized("Output")
        }
    }
}

struct EditorContextID: Hashable {
    var profileID: UUID
    var channel: EQProfileChannel
    var generation: Int
}

// Owns the editable draft on the Settings side. Everything else the views show is read from the
// model's snapshot; the controller only reconciles the local selection and draft when a new
// snapshot arrives.
@MainActor
@Observable
final class SettingsController {
    let model: GlassEQSettingsViewModel
    var draftProfile: EQProfile {
        didSet {
            if draftProfile.matchesEditorDraft(pendingDraftSaves[editorRevision]) { return }
            cachedConfirmation = nil
            editorRevision &+= 1
            lastLocalEdit = editorRevision
            updateDirtyState()
            refreshAnalyses()
        }
    }
    var selectedProfileID: UUID
    var pendingSelection: UUID?
    var tab = EditorSection.editor
    var editChannel = EQEditChannel.left
    var isImportSheetPresented = false
    var importRoute = ProfileImportRoute.text
    var isNewProfileSheetPresented = false
    var profilePendingDeletion: EQProfile?
    private(set) var draftEditGeneration = 0
    private(set) var comparisonStartTask: Task<Void, Never>?

    // The stored copy of the selected profile as of the last reconciled snapshot. Comparing the
    // draft against it separates local edits from stored changes that arrived from the app.
    private var storedProfile: EQProfile { didSet { updateDirtyState() } }
    private enum DraftState {
        case clean, edited, awaitingConfirmation
    }
    private var draftState = DraftState.clean
    @ObservationIgnored private var cachedConfirmation: (revision: Int, pending: Bool)?
    var hasUnsavedDraft: Bool {
        switch draftState {
        case .clean: false
        case .edited: true
        case .awaitingConfirmation: isAwaitingDraftConfirmation
        }
    }
    @ObservationIgnored private var editorRevision = 0
    @ObservationIgnored private var lastLocalEdit: Int?
    @ObservationIgnored private var latestDraftSaveRevision = 0
    private var pendingDraftSaves: [Int: EQProfile] = [:]
    private var pendingNewProfileImportRoute: ProfileImportRoute?

    let analysisCache = EQAnalysisCache()
    @ObservationIgnored private var isAnalysisActive = false

    init(model: GlassEQSettingsViewModel) {
        self.model = model
        let snapshot = model.snapshot
        draftProfile = snapshot.draftProfile
        selectedProfileID = snapshot.selectedProfileID
        storedProfile =
            snapshot.profiles.first(where: { $0.id == snapshot.selectedProfileID })
            ?? snapshot.draftProfile
        updateDirtyState()
    }

    var snapshot: SettingsSnapshot {
        model.snapshot
    }

    // Equal WAV drafts decoded from separate messages can require a full sample comparison.
    private var isAwaitingDraftConfirmation: Bool {
        let revision = model.draftSaveRevision
        if let cachedConfirmation, cachedConfirmation.revision == revision { return cachedConfirmation.pending }
        let pending = model.hasUnconfirmedDraft { draftProfile.matchesEditorDraft($0) }
        cachedConfirmation = (revision, pending)
        return pending
    }

    private func updateDirtyState() {
        let state: DraftState
        if !draftProfile.matchesEditorDraft(storedProfile) {
            state = .edited
        } else if isAwaitingDraftConfirmation {
            state = .awaitingConfirmation
        } else {
            state = .clean
        }
        if draftState != state { draftState = state }
    }

    var canAssignDraftToOutput: Bool {
        hasCurrentOutput && draftProfile.id != snapshot.currentOutputMappedProfileID
    }

    var canApplyDraft: Bool {
        !isProfileStoreProtected && !isStartingProgrammeComparison && pendingDraftSaves[editorRevision] == nil
            && (hasUnsavedDraft || draftProfile.id != snapshot.activeProfileID || !snapshot.activeProfileMatchesLibrary)
            && draftImpulseRateMismatch == nil
    }

    var draftImpulseRateMismatch: (channel: EQProfileChannel, sourceRate: Double)? {
        let rate = snapshot.currentProcessingSampleRate
        guard snapshot.isRunning || snapshot.equalizer.needsRecoveryAction,
            snapshot.equalizer != .off, rate.isFinite, rate > 0
        else { return nil }
        return draftProfile.incompatibleImpulseResponse(
            at: rate, outputChannelCount: snapshot.currentOutputChannelCount)
    }

    var isProfileStoreProtected: Bool {
        snapshot.profileStoreProtection.isProtected
    }

    var isEditingLocked: Bool {
        isProfileStoreProtected || isComparisonInProgress
    }

    var isStartingProgrammeComparison: Bool {
        comparisonStartTask != nil
    }

    var isComparisonInProgress: Bool {
        isStartingProgrammeComparison || snapshot.programmeComparison.isActive
    }

    var draftName: String {
        get { draftProfile.name }
        set {
            guard !isEditingLocked else { return }
            draftProfile.name = newValue
        }
    }

    var hasCurrentOutput: Bool {
        !snapshot.currentOutputUID.isEmpty
    }

    var analysisSampleRate: Double {
        snapshot.currentProcessingSampleRate > 0
            ? snapshot.currentProcessingSampleRate
            : snapshot.currentOutputSampleRate
    }

    var editedChannel: EQProfileChannel {
        draftProfile.channelMode == .stereo ? (editChannel == .left ? .left : .right) : .linked
    }

    var editorContextID: EditorContextID {
        EditorContextID(
            profileID: draftProfile.id,
            channel: editedChannel,
            generation: draftEditGeneration
        )
    }

    var draftChannelMode: EQChannelMode {
        get {
            draftProfile.channelMode
        }
        set {
            guard !isEditingLocked, newValue != draftProfile.channelMode else {
                return
            }
            draftProfile = draftProfile.convertedToChannelMode(newValue, editedChannel: editChannel)
            if newValue == .stereo {
                editChannel = .left
            }
        }
    }

    var isDiscardSelectionPresented: Bool {
        get { pendingSelection != nil && !isImportSheetPresented && !isNewProfileSheetPresented }
        set { if !newValue { pendingSelection = nil } }
    }

    var isDeletionConfirmationPresented: Bool {
        get {
            profilePendingDeletion != nil
        }
        set {
            if !newValue {
                profilePendingDeletion = nil
            }
        }
    }

    var programmeComparisonSelection: EQProgrammeComparisonSelection {
        get {
            snapshot.programmeComparison.selection
        }
        set {
            perform(.selectProgrammeComparison(newValue))
        }
    }

    func canDeleteProfile(_ id: UUID) -> Bool {
        !isStartingProgrammeComparison && settingsCanDeleteProfile(snapshot, id: id)
    }

    func requestSelection(_ id: UUID) {
        guard !isComparisonInProgress else { return }
        tab = .editor
        guard selectedProfileID != id else { return }
        if hasUnsavedDraft {
            pendingSelection = id
        } else {
            selectProfile(id)
        }
    }

    func selectProfile(_ id: UUID) {
        guard !isComparisonInProgress,
            let profile = snapshot.profiles.first(where: { $0.id == id })
        else {
            return
        }
        selectedProfileID = id
        loadDraft(profile)
        storedProfile = profile
    }

    func show(_ section: SettingsSection) {
        if case .output = section { tab = .output }
    }

    func applyDraft() {
        guard canApplyDraft else { return }
        perform(.applyProfile(draftProfile))
    }

    func revertDraft() {
        guard !isComparisonInProgress else { return }
        let revertingToUnconfirmedSave = model.hasUnconfirmedDraft {
            storedProfile.matchesEditorDraft($0.afterActivation)
        }
        model.trackDraftSave(nil)
        draftProfile = storedProfile
        if revertingToUnconfirmedSave {
            // Revert to a provisional save follows the host if that save rolls back.
            pendingDraftSaves = pendingDraftSaves.filter { $0.value.id != selectedProfileID }
            lastLocalEdit = nil
        }
        draftEditGeneration &+= 1
    }

    func useDraftForCurrentOutput() {
        guard draftImpulseRateMismatch == nil else { return }
        if hasUnsavedDraft {
            perform(.useProfileForCurrentOutput(draftProfile, outputUID: snapshot.currentOutputUID))
        } else {
            assignProfile(draftProfile.id, to: snapshot.currentOutputUID)
        }
    }

    func setFallbackProfile(_ id: UUID) {
        guard id != snapshot.fallbackProfileID, !isEditingLocked else { return }
        perform(.setFallbackProfile(id))
    }

    func startProgrammeComparison() {
        guard !isEditingLocked, draftImpulseRateMismatch == nil else { return }
        let draft = draftProfile
        comparisonStartTask = Task { @MainActor in
            defer { comparisonStartTask = nil }
            await dispatch(.startProgrammeComparison(draft))
        }
    }

    func requestProfileDeletion(_ id: UUID) {
        profilePendingDeletion = snapshot.profiles.first(where: { $0.id == id })
    }

    func assignProfile(_ id: UUID?, to outputUID: String) {
        perform(.setOutputAssignment(outputUID: outputUID, profileID: id))
    }

    func presentImport(_ route: ProfileImportRoute) {
        importRoute = route
        isImportSheetPresented = true
    }

    func requestImportFromNewProfileSheet(_ route: ProfileImportRoute) {
        pendingNewProfileImportRoute = route
    }

    func newProfileSheetDidDismiss() {
        guard let route = pendingNewProfileImportRoute else {
            return
        }
        pendingNewProfileImportRoute = nil
        presentImport(route)
    }

    private func takeCommandError() -> String? {
        defer { model.commandErrorMessage = nil }
        return model.commandErrorMessage
    }

    func importProfile(format: SettingsImportFormat, name: String, text: String) async -> String? {
        await importResult(for: .importProfile(format: format, name: name, text: text))
    }

    func importParsedProfile(_ profile: EQProfile) async -> String? {
        await importResult(for: .importParsedProfile(profile))
    }

    private func importResult(for command: SettingsCommand) async -> String? {
        let response = await dispatch(command)
        guard response?.importSucceeded == true else {
            return takeCommandError() ?? localized("GlassEQ could not import this profile.")
        }
        return nil
    }

    // MARK: Library backup

    var libraryImportPreview: SettingsLibraryImportPreviewDTO?
    var libraryMessage: String?
    private(set) var isLibraryTransferInProgress = false

    func exportLibrary() {
        runLibraryTransfer { [self] in
            let response = await model.perform(.exportLibrary)
            libraryMessage = response?.libraryMessage
        }
    }

    func chooseLibraryBackup() {
        runLibraryTransfer { [self] in
            libraryMessage = nil
            let response = await model.perform(.chooseLibraryBackup)
            libraryImportPreview = response?.libraryImportPreview
        }
    }

    func applyLibraryImport(_ mode: SettingsLibraryImportMode) {
        libraryImportPreview = nil
        runLibraryTransfer { [self] in
            let response = await dispatch(.applyLibraryImport(mode))
            libraryMessage = response?.libraryMessage
        }
    }

    func cancelLibraryImport() {
        guard libraryImportPreview != nil else {
            return
        }
        libraryImportPreview = nil
        perform(.cancelLibraryImport)
    }

    private func runLibraryTransfer(_ operation: @escaping @MainActor () async -> Void) {
        guard !isLibraryTransferInProgress else {
            return
        }
        isLibraryTransferInProgress = true
        Task { @MainActor in
            defer {
                isLibraryTransferInProgress = false
            }
            await operation()
        }
    }

    func chooseImportFiles(_ mode: SettingsFileImportMode) async -> SettingsFileImportChoice {
        let response = await model.chooseImportFiles(mode: mode)
        return SettingsFileImportChoice(
            selection: response?.fileImportSelection,
            errorMessage: response == nil ? takeCommandError() : nil
        )
    }

    func updateMetricsPolling() {
        perform(tab == .output ? .startMetricsPolling : .stopMetricsPolling)
    }

    func startAnalyses() {
        isAnalysisActive = true
        refreshAnalyses()
    }

    func stopAnalyses() {
        isAnalysisActive = false
        analysisCache.stop()
    }

    func refreshAnalyses() {
        guard isAnalysisActive else { return }
        analysisCache.update(profiles: snapshot.profiles, selected: draftProfile, sampleRate: analysisSampleRate)
    }

    // Preserve local selection and edits when a delayed snapshot arrives.
    func reconcileWithSnapshot(accepting submitted: EQProfile? = nil) {
        let latest = snapshot
        guard let latestStored = latest.profiles.first(where: { $0.id == selectedProfileID }) else {
            adoptSnapshotSelection()
            return
        }
        let confirmed = model.takeConfirmedDraft()
        let draftWasSaved =
            draftProfile.matchesEditorDraft(confirmed)
            || (draftProfile.matchesEditorDraft(submitted)
                && latestStored.matchesEditorDraft(submitted?.afterActivation))
        if draftWasSaved { lastLocalEdit = nil }
        // The app may publish a library edit and then roll it back before the renderer replies.
        // Keep the submitted draft and any newer edit until the save finishes.
        if !draftProfile.matchesEditorDraft(latestStored),
            draftWasSaved || (!hasUnsavedDraft && !shouldPreserveDraftDuringSave)
        {
            loadDraft(latestStored)
        } else {
            refreshAnalyses()
        }
        storedProfile = latestStored
    }

    private var shouldPreserveDraftDuringSave: Bool {
        if pendingDraftSaves[editorRevision] != nil { return true }
        guard let lastLocalEdit else { return false }
        return pendingDraftSaves.contains { revision, submitted in
            revision < lastLocalEdit && submitted.id == selectedProfileID
        }
    }

    private func loadDraft(_ profile: EQProfile) {
        model.trackDraftSave(nil)
        draftProfile = profile
        lastLocalEdit = nil
    }

    private func adoptSnapshotSelection() {
        let latest = snapshot
        selectedProfileID = latest.selectedProfileID
        loadDraft(latest.draftProfile)
        storedProfile =
            latest.profiles.first(where: { $0.id == latest.selectedProfileID })
            ?? latest.draftProfile
    }

    func perform(_ command: SettingsCommand) {
        let saveRevision = registerDraftSave(for: command)
        Task { @MainActor in
            await dispatch(command, saveRevision: saveRevision)
        }
    }

    @discardableResult
    func dispatch(_ command: SettingsCommand) async -> SettingsCommandResponse? {
        await dispatch(command, saveRevision: registerDraftSave(for: command))
    }

    private func registerDraftSave(for command: SettingsCommand) -> Int? {
        switch command {
        case .applyProfile(let profile), .useProfileForCurrentOutput(let profile, _):
            editorRevision &+= 1
            latestDraftSaveRevision = editorRevision
            pendingDraftSaves[editorRevision] = profile
            if profile.id == selectedProfileID { model.trackDraftSave(hasUnsavedDraft ? profile : nil) }
            return editorRevision
        default:
            return nil
        }
    }

    private func dispatch(_ command: SettingsCommand, saveRevision: Int?) async -> SettingsCommandResponse? {
        let dispatchedSelection = selectedProfileID
        let dispatchedDraft = draftProfile
        let response = await model.perform(command)
        if let saveRevision {
            let accepted = response != nil && response?.profileActivation != .superseded
            let submitted = accepted && saveRevision == editorRevision ? pendingDraftSaves[saveRevision] : nil
            if let response, saveRevision == latestDraftSaveRevision {
                model.finishDraftSave(activation: response.profileActivation)
            }
            reconcileWithSnapshot(accepting: submitted)
            pendingDraftSaves[saveRevision] = nil
            return response
        }
        guard let response else {
            return nil
        }
        guard selectedProfileID == dispatchedSelection, draftProfile == dispatchedDraft else {
            reconcileWithSnapshot()
            return response
        }
        switch command {
        case .createProfile, .duplicateProfile, .importProfile, .importParsedProfile:
            reconcileWithSnapshot()
            if pendingSelection == nil { requestSelection(snapshot.selectedProfileID) }
        case .deleteProfile(let id) where id != dispatchedSelection:
            reconcileWithSnapshot()
        case .deleteProfile, .resetUnsupportedProfileStore, .applyLibraryImport(.replace):
            adoptSnapshotSelection()
        default:
            break
        }
        return response
    }
}

func settingsCanDeleteProfile(_ snapshot: SettingsSnapshot, id: UUID) -> Bool {
    !snapshot.profileStoreProtection.isProtected
        && snapshot.profiles.count > 1
        && !snapshot.programmeComparison.isActive
        && id != snapshot.activeProfileID
}
