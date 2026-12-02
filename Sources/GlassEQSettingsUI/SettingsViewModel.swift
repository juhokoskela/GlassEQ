import Foundation
import GlassEQCore
import GlassEQSettingsIPC
import Observation

@MainActor
public protocol SettingsCommanding: AnyObject {
    func perform(_ command: SettingsCommand) async throws -> SettingsCommandResponse
}

@MainActor
@Observable
public final class GlassEQSettingsViewModel {
    public private(set) var snapshot: SettingsSnapshotDTO
    public private(set) var profileSnapshotRevision = 0
    public private(set) var isConnected = false
    public var commandErrorMessage: String?

    private var client: (any SettingsCommanding)?
    private var fileImportTask: Task<SettingsCommandResponse, Error>?

    public init(snapshot: SettingsSnapshotDTO = .disconnected, client: (any SettingsCommanding)? = nil) {
        self.snapshot = snapshot
        self.client = client
    }

    public func attach(client: any SettingsCommanding, snapshot: SettingsSnapshotDTO) {
        self.client = client
        isConnected = true
        accept(snapshot: snapshot)
        commandErrorMessage = nil
    }

    public func disconnect() {
        client = nil
        isConnected = false
        fileImportTask?.cancel()
    }

    public func accept(snapshot: SettingsSnapshotDTO) {
        self.snapshot = snapshot
        profileSnapshotRevision += 1
    }

    public func accept(runtimeState: SettingsRuntimeStateDTO, draftProfile: EQProfile? = nil) {
        snapshot.runtime = runtimeState
        if let draftProfile {
            snapshot.draftProfile = draftProfile
        }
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
