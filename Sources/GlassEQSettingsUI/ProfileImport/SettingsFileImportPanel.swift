import AppKit
import GlassEQProfileImport
import GlassEQSettingsIPC
import UniformTypeIdentifiers

package enum SettingsFileImportPicker {
    /// Brings this app forward for a panel and hands focus back to whichever app had it, which is
    /// the Settings helper when it asked for the panel.
    @MainActor
    package static func presentingPanel<T>(_ body: () async throws -> T) async rethrows -> T {
        let previousApplication = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        defer {
            if let previousApplication,
                previousApplication.processIdentifier != NSRunningApplication.current.processIdentifier
            {
                previousApplication.activate(from: .current, options: [.activateAllWindows])
            }
        }
        return try await body()
    }

    @MainActor
    package static func choose(
        mode: SettingsFileImportMode
    ) async throws -> SettingsFileImportSelectionDTO? {
        try await presentingPanel {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.plainText, .wav]
            panel.canChooseDirectories = false

            switch mode {
            case .single:
                panel.title = localized("Import EQ Settings")
                panel.message = localized("Choose EQ settings or a mono or stereo WAV impulse response.")
                panel.prompt = localized("Open")
                panel.allowsMultipleSelection = false
            case .stereoPair:
                panel.title = localized("Import Separate Left and Right Files")
                panel.message = localized(
                    "Choose two text files or two mono WAV files. GlassEQ will show their left and right assignment before importing them."
                )
                panel.prompt = localized("Choose")
                panel.allowsMultipleSelection = true
            }

            let response = try await waitForPanelResponse(
                begin: { panel.begin(completionHandler: $0) }, cancel: { panel.cancel(nil) }
            )
            guard response == .OK else { return nil }
            return try await load(panel.urls, mode: mode)
        }
    }

    @concurrent
    private static func load(_ urls: [URL], mode: SettingsFileImportMode) async throws -> SettingsFileImportSelectionDTO
    {
        try Task.checkCancellation()
        let selection: SettingsFileImportSelectionDTO
        switch mode {
        case .single:
            guard urls.count == 1, let url = urls.first else {
                throw SettingsCommandFailure(message: localized("Select one file to import."))
            }
            selection = try SettingsFileImportLoader.load(from: url)
        case .stereoPair:
            guard urls.count == 2 else {
                throw SettingsCommandFailure(
                    message: localized("Select exactly two files: one for the left channel and one for the right."))
            }
            selection = try SettingsFileImportLoader.loadStereoPair(leftURL: urls[0], rightURL: urls[1])
        }
        try Task.checkCancellation()
        return selection
    }

    @MainActor
    package static func waitForPanelResponse(
        begin: (@escaping (NSApplication.ModalResponse) -> Void) -> Void,
        cancel: @escaping @MainActor () -> Void
    ) async throws -> NSApplication.ModalResponse {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            let response = await withCheckedContinuation { continuation in
                begin { response in
                    continuation.resume(returning: response)
                }
            }
            try Task.checkCancellation()
            return response
        } onCancel: {
            Task { @MainActor in
                cancel()
            }
        }
    }
}
