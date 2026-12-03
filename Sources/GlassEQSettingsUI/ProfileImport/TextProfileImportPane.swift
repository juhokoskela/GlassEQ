import GlassEQCore
import GlassEQProfileImport
import GlassEQSettingsIPC
import SwiftUI

struct TextProfileImportPane: View {
    var controller: SettingsController
    var model: ProfileImportModel

    struct Draft {
        var profileName = localized("Imported Profile")
        var text = ""
        var filename: String?
        var impulseResponse: ImportedImpulseResponse?
        var stereoTextPair: ImportedStereoTextPair?
    }

    @Binding var draft: Draft
    @Environment(\.dismiss) private var dismiss
    @State private var fileSelectionTask: Task<Void, Never>?

    var body: some View {
        ProfileImportPane(
            title: localized("Import a profile"),
            subtitle: localized(
                "Select EqualizerAPO, AutoEq, or REW settings, or a WAV impulse response. You can also paste text settings below."
            ),
            note: footerText,
            canImport: canImport,
            model: model,
            onImport: importSelectedProfile
        ) {
            HStack {
                Button {
                    chooseFiles(.single)
                } label: {
                    Label(localized("Select a File…"), systemImage: "doc.badge.plus")
                }
                .controlSize(.large)
                .disabled(fileSelectionTask != nil || model.isBusy)
                .help(localized("Opens EQ settings or a WAV impulse response"))

                Button {
                    chooseFiles(.stereoPair)
                } label: {
                    Label(localized("Select L/R Files…"), systemImage: "rectangle.split.2x1")
                }
                .controlSize(.large)
                .disabled(fileSelectionTask != nil || model.isBusy)
                .help(localized("Imports separate text or mono WAV files for the left and right channels"))

                if let filename = draft.filename {
                    Text(filename)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                ReportCopyButton(localized("Copy Current Profile"), copied: localized("Copied")) {
                    exportCurrentProfileForCopy()
                }
                .help(localized("Copies the selected profile as EqualizerAPO text"))
            }

            Text(localized("Profile name"))
                .font(.headline)
            TextField(localized("Imported Profile"), text: $draft.profileName)
                .textFieldStyle(.roundedBorder)
            if let nameError = profileNameValidation.errorMessage {
                Text(nameError)
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(Text(localized("Profile name error: \(nameError)")))
            }

            if let importedImpulseResponse = draft.impulseResponse {
                ImportedImpulseResponseSummary(imported: importedImpulseResponse) {
                    draft.impulseResponse?.swapStereoChannels()
                }
            } else if let importedStereoTextPair = draft.stereoTextPair {
                ImportedStereoTextPairSummary(imported: importedStereoTextPair) {
                    draft.stereoTextPair?.swapChannels()
                }
            } else {
                HStack {
                    Text(localized("Settings"))
                        .font(.headline)
                    Spacer()
                    if !draft.text.isEmpty {
                        Text(detectedFormatLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                TextEditor(text: editableText)
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(9)
                    .frame(minHeight: 230)
                    .background(
                        Color(nsColor: .textBackgroundColor).opacity(0.72),
                        in: .rect(cornerRadius: 10)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
            }
        }
        .onDisappear {
            fileSelectionTask?.cancel()
            fileSelectionTask = nil
        }
    }

    private var profileNameValidation: ProfileImportNameValidation {
        ProfileImportNameValidation(draft.profileName)
    }

    private var editableText: Binding<String> {
        Binding {
            draft.text
        } set: { edited in
            guard draft.text != edited else { return }
            draft.filename = nil
            draft.text = edited
        }
    }

    private var hasImportSource: Bool {
        draft.impulseResponse != nil
            || draft.stereoTextPair != nil
            || !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canImport: Bool {
        !controller.isProfileStoreProtected
            && profileNameValidation.errorMessage == nil
            && hasImportSource
            && fileSelectionTask == nil
    }

    private var footerText: String {
        if draft.stereoTextPair != nil
            || draft.impulseResponse?.sourceFileCount == 2
        {
            return localized("GlassEQ will combine the files as one stereo profile. Existing profiles are not changed.")
        }
        if draft.impulseResponse != nil {
            return localized(
                "The imported impulse response keeps its original phase. Existing profiles are not changed.")
        }
        return localized("Disabled filters are ignored. Existing profiles are not changed.")
    }

    private var detectedFormat: SettingsImportFormat {
        switch ImportedEQTextDetector.format(for: draft.text) {
        case .autoEQ: .autoEQ
        case .rew: .rew
        }
    }

    private var detectedFormatLabel: String {
        switch detectedFormat {
        case .autoEQ:
            localized("Detected: AutoEq / EqualizerAPO")
        case .rew:
            localized("Detected: REW")
        }
    }

    private func exportCurrentProfileForCopy() -> String? {
        do {
            let exported = try EQProfileTextExporter.exportEqualizerAPO(controller.draftProfile)
            model.errorMessage = nil
            return exported
        } catch {
            model.errorMessage = error.localizedDescription
            return nil
        }
    }

    private func chooseFiles(_ mode: SettingsFileImportMode) {
        guard fileSelectionTask == nil, !model.isBusy else {
            return
        }
        model.errorMessage = nil
        fileSelectionTask = Task {
            let choice = await controller.chooseImportFiles(mode)
            guard !Task.isCancelled else {
                return
            }
            fileSelectionTask = nil
            if let selection = choice.selection {
                apply(selection)
            } else if choice.shouldClearExistingSelection(hasFilePreview: draft.filename != nil) {
                clearFileSelection()
            }
            model.errorMessage = choice.errorMessage
        }
    }

    private func apply(_ selection: SettingsFileImportSelectionDTO) {
        clearFileSelection()

        switch selection {
        case let .text(suggestedName, filename, importedText):
            draft.profileName = suggestedName
            draft.filename = filename
            draft.text = importedText

        case let .impulseResponse(profile, channels, sourceFileCount):
            guard
                let imported = ImportedImpulseResponse(
                    profile: profile,
                    channels: channels,
                    sourceFileCount: sourceFileCount
                )
            else {
                model.errorMessage =
                    ImpulseResponseWAVImportError
                    .unsupportedChannelCount(channels.count)
                    .localizedDescription
                return
            }
            draft.profileName = profile.name
            draft.filename =
                sourceFileCount == 2
                ? localized("2 files selected")
                : imported.channels[0].filename
            draft.impulseResponse = imported

        case let .stereoText(profile, leftFilename, rightFilename):
            draft.profileName = profile.name
            draft.filename = localized("2 files selected")
            draft.stereoTextPair = ImportedStereoTextPair(
                profile: profile,
                leftFilename: leftFilename,
                rightFilename: rightFilename
            )
        }
    }

    private func clearFileSelection() {
        draft.filename = nil
        draft.impulseResponse = nil
        draft.stereoTextPair = nil
        draft.text = ""
    }

    private func importSelectedProfile() {
        guard case let .valid(name) = profileNameValidation else {
            return
        }
        if var profile = draft.impulseResponse?.profile ?? draft.stereoTextPair?.profile {
            profile.name = name
            model.commit(
                preparing: { profile },
                { profile in await controller.importParsedProfile(profile) },
                onSuccess: { dismiss() }
            )
        } else {
            let importedText = draft.text
            let format = detectedFormat
            model.commit(
                preparing: { importedText },
                { text in await controller.importProfile(format: format, name: name, text: text) },
                onSuccess: { dismiss() }
            )
        }
    }

}

private extension ProfileImportNameValidation {
    var errorMessage: String? {
        switch self {
        case .valid:
            nil
        case .empty:
            localized("Enter a profile name.")
        case let .tooLong(byteCount, maximum):
            localized("Profile name is \(byteCount) UTF-8 bytes; the maximum is \(maximum).")
        }
    }
}
