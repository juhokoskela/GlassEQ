import Foundation
import GlassEQCore
import GlassEQSettingsIPC
import Observation

@MainActor
public protocol SettingsCommanding: AnyObject {
    func perform(_ command: SettingsCommand) async throws -> SettingsCommandResponse
}

extension EQProfile {
    func matchesEditorDraft(_ other: Self?) -> Bool {
        guard var other else { return false }
        if channelMode == .linked, other.channelMode == .linked {
            // Returning from stereo can leave inactive channel copies in a linked draft.
            other[channel: .left] = self[channel: .left]
            other[channel: .right] = self[channel: .right]
        }
        return self == other
    }

    // Applying a profile clears its legacy per-profile bypass in the host.
    var afterActivation: Self {
        var activated = self
        activated.isBypassed = false
        return activated
    }
}

@MainActor
@Observable
public final class GlassEQSettingsViewModel {
    public private(set) var snapshot: SettingsSnapshotDTO
    public private(set) var profileSnapshotRevision = 0
    public private(set) var isConnected = false
    public var commandErrorMessage: String?

    private var client: (any SettingsCommanding)?
    private enum PublishedDraft {
        case provisional(EQProfile)
        case confirmed(EQProfile)
    }

    // Another save can be awaiting validation while the host still renders an earlier edit.
    private(set) var draftSaveRevision = 0
    @ObservationIgnored private var submittedDraft: EQProfile? { didSet { draftSaveRevision &+= 1 } }
    @ObservationIgnored private var publishedDraft: PublishedDraft? { didSet { draftSaveRevision &+= 1 } }
    private var provisionalDraft: EQProfile? {
        guard case .provisional(let draft) = publishedDraft else { return nil }
        return draft
    }

    func hasUnconfirmedDraft(where matches: (EQProfile) -> Bool) -> Bool {
        submittedDraft.map(matches) == true || provisionalDraft.map(matches) == true
    }

    private var fileImportTask: Task<SettingsCommandResponse, Error>?

    public init(snapshot: SettingsSnapshotDTO = .disconnected, client: (any SettingsCommanding)? = nil) {
        self.snapshot = snapshot
        self.client = client
    }

    public func attach(client: any SettingsCommanding, snapshot: SettingsSnapshotDTO) {
        self.client = client
        trackDraftSave(nil)
        isConnected = true
        accept(snapshot: snapshot)
        commandErrorMessage = nil
    }

    public func disconnect() {
        client = nil
        trackDraftSave(nil)
        isConnected = false
        fileImportTask?.cancel()
    }

    public func accept(snapshot: SettingsSnapshotDTO) {
        self.snapshot = snapshot
        confirmDraftIfSaved()
        profileSnapshotRevision += 1
    }

    public func accept(runtimeState: SettingsRuntimeStateDTO, draftProfile: EQProfile? = nil) {
        snapshot.runtime = runtimeState
        if confirmDraftIfSaved() { profileSnapshotRevision += 1 }
        if let draftProfile {
            snapshot.draftProfile = draftProfile
        }
    }

    func trackDraftSave(_ draft: EQProfile?) {
        submittedDraft = draft
        if draft == nil { publishedDraft = nil }
        confirmDraftIfSaved()
    }

    func finishDraftSave(activation: SettingsProfileActivationOutcome?) {
        if activation == .superseded {
            if let submittedDraft {
                publishedDraft = .provisional(submittedDraft)
                self.submittedDraft = nil
            }
            confirmDraftIfSaved()
        } else {
            submittedDraft = nil
            if case .provisional = publishedDraft { publishedDraft = nil }
        }
    }

    func takeConfirmedDraft() -> EQProfile? {
        guard case .confirmed(let draft) = publishedDraft else { return nil }
        publishedDraft = nil
        return draft
    }

    @discardableResult
    private func confirmDraftIfSaved() -> Bool {
        guard let tracked = submittedDraft ?? provisionalDraft else { return false }
        let stored = snapshot.profiles.first { $0.id == tracked.id }
        let activating = snapshot.activatingProfileID
        let target = activating ?? (snapshot.activeProfileMatchesLibrary ? snapshot.activeProfileID : nil)
        let draft: EQProfile
        if let submittedDraft, target == submittedDraft.id, submittedDraft.afterActivation.matchesEditorDraft(stored) {
            self.submittedDraft = nil
            draft = submittedDraft
        } else if activating == nil, let provisionalDraft, provisionalDraft.afterActivation.matchesEditorDraft(stored) {
            draft = provisionalDraft
        } else {
            return false
        }
        if activating != nil {
            // A timed-out request may never receive a supersession reply. The library stays
            // provisional until the current renderer or its replacement finishes.
            publishedDraft = .provisional(draft)
            return false
        }
        // The helper may receive another library change before the view handles this confirmation.
        publishedDraft = .confirmed(draft)
        return true
    }

    public func accept(metrics: SettingsAudioMetricsDTO) {
        snapshot.metrics = metrics
    }

    public func cancelPendingFileImportPickers() async {
        guard let fileImportTask else {
            return
        }
        fileImportTask.cancel()
        _ = try? await fileImportTask.value
    }

    @discardableResult
    public func perform(_ command: SettingsCommand) async -> SettingsCommandResponse? {
        guard let client else {
            switch command {
            case .startMetricsPolling, .stopMetricsPolling:
                break
            default:
                commandErrorMessage = "Settings is not connected to GlassEQ."
            }
            return nil
        }
        guard command.presentsFilePanel else {
            return await complete(command) { try await client.perform(command) }
        }
        // A panel stays open in the main app until dismissal. Track its task so shutdown can cancel it.
        guard fileImportTask == nil else {
            return nil
        }
        let task = Task { @MainActor in
            try await client.perform(command)
        }
        fileImportTask = task
        defer {
            fileImportTask = nil
        }
        return await complete(command) {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        }
    }

    public func chooseImportFiles(mode: SettingsFileImportMode) async -> SettingsCommandResponse? {
        await perform(.chooseImportFiles(mode: mode))
    }

    private func complete(
        _ command: SettingsCommand,
        _ operation: () async throws -> SettingsCommandResponse
    ) async -> SettingsCommandResponse? {
        // A retry clears an earlier error. Another command may report a new failure while this one is running.
        switch command {
        case .startMetricsPolling, .stopMetricsPolling, .cancelLibraryImport:
            break
        default:
            commandErrorMessage = nil
        }
        do {
            return try await operation()
        } catch is CancellationError {
            return nil
        } catch {
            commandErrorMessage = error.localizedDescription
            return nil
        }
    }
}
