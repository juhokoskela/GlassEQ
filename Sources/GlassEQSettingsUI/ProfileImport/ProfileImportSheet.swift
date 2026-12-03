import GlassEQProfileImport
import GlassEQSettingsIPC
import SwiftUI

enum ProfileImportRoute: CaseIterable {
    case autoEQ
    case text

    @MainActor
    var label: Label<Text, Image> {
        switch self {
        case .autoEQ: Label(localized("Search AutoEq"), systemImage: "headphones")
        case .text: Label(localized("Import a File"), systemImage: "doc.text")
        }
    }
}

struct SettingsFileImportChoice {
    var selection: SettingsFileImportSelectionDTO?
    var errorMessage: String?

    func shouldClearExistingSelection(hasFilePreview: Bool) -> Bool {
        hasFilePreview && errorMessage != nil
    }
}

struct ProfileImportSheet: View {
    @Bindable var controller: SettingsController
    var catalogueClient = AutoEQRepositoryClient()
    @State private var fileImport = ProfileImportModel()
    @State private var catalogueImport = ProfileImportModel()
    // SwiftLint misses the projected bindings passed to each import pane.
    // swiftlint:disable unused_declaration
    @State private var fileDraft = TextProfileImportPane.Draft()
    @State private var catalogueDraft = AutoEQImportPane.Draft()
    // swiftlint:enable unused_declaration

    var body: some View {
        let isCommitting = fileImport.isCommitInFlight || catalogueImport.isCommitInFlight
        SidebarSheet(title: localized("Import Profile")) {
            List(ProfileImportRoute.allCases, id: \.self, selection: $controller.importRoute) { route in
                route.label.selectionDisabled(isCommitting)
            }
            .disabled(isCommitting)
        } detail: {
            switch controller.importRoute {
            case .autoEQ:
                AutoEQImportPane(
                    controller: controller, model: catalogueImport, client: catalogueClient, draft: $catalogueDraft)
            case .text:
                TextProfileImportPane(controller: controller, model: fileImport, draft: $fileDraft)
            }
        }
        .interactiveDismissDisabled(isCommitting)
    }
}

struct ProfileImportPane<Content: View>: View {
    let title: String
    let subtitle: String
    var note: String
    var canImport: Bool
    var model: ProfileImportModel
    var onImport: () -> Void
    @ViewBuilder let content: Content

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.title2.weight(.semibold))
                    Text(subtitle).foregroundStyle(.secondary)
                }
                content
                    .disabled(model.isCommitInFlight)
                if let message = model.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            footer
        }
        .onDisappear { model.cancel() }
    }

    private var footer: some View {
        HStack {
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button(localized("Cancel")) {
                model.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(model.isCommitInFlight)
            Button(action: onImport) {
                if model.isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(localized("Add Profile"))
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!canImport || model.isBusy)
        }
        .padding(16)
    }
}
