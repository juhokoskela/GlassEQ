import GlassEQProfileImport
import SwiftUI

struct AutoEQImportPane: View {
    var controller: SettingsController
    var model: ProfileImportModel
    let client: AutoEQRepositoryClient

    struct Draft {
        var entries: [AutoEQCatalogueEntry] = []
        var filteredEntries: [AutoEQCatalogueEntry] = []
        var searchText = ""
        var selection: AutoEQCatalogueEntry?
        var profileKind = AutoEQProfileKind.responseCurve
        var isLoading = true
    }

    @Binding var draft: Draft
    @Environment(\.dismiss) private var dismiss
    @State private var reloadToken = 0

    var body: some View {
        ProfileImportPane(
            title: localized("Find your headphones"),
            subtitle: localized("Search AutoEq's recommended results and add one directly to GlassEQ."),
            note: localized("Profiles are downloaded from the official AutoEq repository."),
            canImport: draft.selection != nil && !controller.isProfileStoreProtected,
            model: model,
            onImport: importSelection
        ) {
            TextField(localized("Headphone model"), text: searchBinding)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .accessibilityHint(Text(localized("Searches the AutoEq headphone catalogue")))

            if draft.isLoading || draft.entries.isEmpty || query.isEmpty || draft.filteredEntries.isEmpty {
                Group {
                    if draft.isLoading {
                        VStack(spacing: 10) {
                            ProgressView()
                            Text(localized("Loading AutoEq catalogue…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if draft.entries.isEmpty {
                        ContentUnavailableView {
                            Label(localized("AutoEq is unavailable"), systemImage: "wifi.exclamationmark")
                        } actions: {
                            Button(localized("Try Again")) { reloadToken += 1 }
                        }
                    } else if query.isEmpty {
                        ContentUnavailableView {
                            Label(localized("Search AutoEq"), systemImage: "magnifyingglass")
                        } description: {
                            Text(
                                localized(
                                    "Type a manufacturer or model name to search \(draft.entries.count) recommended profiles."
                                ))
                        }
                    } else {
                        ContentUnavailableView.search(text: draft.searchText)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 170)
            } else {
                AutoEQResultsList(entries: draft.filteredEntries, selection: model.selectionBinding($draft.selection))
            }

            if let selection = draft.selection {
                AutoEQImportOptions(entry: selection, profileKind: model.selectionBinding($draft.profileKind))
            }
        }
        .task(id: reloadToken) {
            if draft.entries.isEmpty { await loadCatalogue() }
        }
    }

    private var searchBinding: Binding<String> {
        let input = Binding(get: { draft.searchText }) { newText in
            draft.searchText = newText
            draft.selection = nil
            updateFilteredEntries()
        }
        return model.selectionBinding(input)
    }

    private var query: String {
        draft.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func updateFilteredEntries() {
        draft.filteredEntries = AutoEQCatalogueEntry.matching(query, in: draft.entries)
    }

    private func loadCatalogue() async {
        draft.isLoading = true
        model.errorMessage = nil
        do {
            let entries = try await client.catalogue()
            try Task.checkCancellation()
            draft.entries = entries
        } catch  where Task.isCancelled {
            return
        } catch {
            draft.entries = []
            model.errorMessage = error.localizedDescription
        }
        draft.isLoading = false
        updateFilteredEntries()
    }

    private func importSelection() {
        guard let selection = draft.selection else {
            return
        }
        let kind = draft.profileKind
        model.commit(
            preparing: { try await client.profileText(for: selection, kind: kind) },
            { text in await controller.importProfile(format: .autoEQ, name: selection.name, text: text) },
            onSuccess: { dismiss() }
        )
    }
}

private struct AutoEQResultsList: View {
    var entries: [AutoEQCatalogueEntry]
    @Binding var selection: AutoEQCatalogueEntry?
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        List(entries, selection: $selection) { entry in
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .lineLimit(1)
                Text(entry.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.vertical, 3)
            .tag(entry)
            .selectionDisabled(!isEnabled)
        }
        .listStyle(.inset)
        .frame(minHeight: 170)
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

private struct AutoEQImportOptions: View {
    var entry: AutoEQCatalogueEntry
    @Binding var profileKind: AutoEQProfileKind

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localized("How should GlassEQ import this result?"))
                .font(.headline)

            Picker(localized("Profile type"), selection: $profileKind) {
                VStack(alignment: .leading) {
                    Text(localized("Convolution"))
                    Text(localized("Full minimum-phase correction"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .tag(AutoEQProfileKind.responseCurve)

                VStack(alignment: .leading) {
                    Text(localized("Parametric filters"))
                    Text(localized("Ten editable filters"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .tag(AutoEQProfileKind.parametric)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            Text(localized("Selected: \(entry.name) · \(entry.detail)"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(14)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(0.7),
            in: .rect(cornerRadius: 12)
        )
    }
}
