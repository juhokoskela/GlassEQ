import GlassEQCore
import GlassEQSettingsIPC
import SwiftUI

/// Shows what a chosen library contains and what adding it or replacing the current library
/// would do, then lets the user pick one or back out.
struct LibraryImportSheet: View {
    let preview: SettingsLibraryImportPreviewDTO
    let output: SettingsRuntimeStateDTO
    let hasUnsavedDraft: Bool
    let onMerge: () -> Void
    let onReplace: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ScrollView { details }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 400)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(localized("Cancel"), role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(localized("Replace"), role: .destructive, action: onReplace)
                    .disabled(preview.replaceFailure != nil)
                Button(localized("Add"), action: onMerge)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(preview.merge == nil)
            }
            .controlSize(.large)
        }
        .padding(24)
        .frame(width: 520)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(localized("Import Library"))
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(preview.filename)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(savedLine)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let commonAssignments { assignmentLabels(commonAssignments) }
                if routeNeedsRefresh {
                    Text(
                        localized("Reopen this backup to preview \(output.currentOutputName) at its current settings.")
                    )
                    .font(.callout)
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                choice(
                    title: localized("Add to your library"),
                    detail: mergeDetail,
                    profiles: preview.mergeAssignments,
                    warning: preview.mergeFailure
                )
                choice(
                    title: localized("Replace your library"),
                    detail: localized(
                        "Saves a backup, then replaces all current profiles and output assignments with those in this file."
                    ),
                    profiles: preview.replaceAssignments,
                    warning: preview.replaceFailure
                        ?? (hasUnsavedDraft ? localized("Replace also discards your unapplied profile edits.") : nil)
                )
            }
        }
    }

    private var savedLine: String {
        let date = preview.createdAt.formatted(date: .abbreviated, time: .shortened)
        var line = localized("Saved \(date)")
        if let appVersion = preview.appVersion {
            line += localized(" by GlassEQ \(appVersion)")
        }
        line += localized(". \(preview.profileCount) profiles, \(preview.outputMappingCount) output assignments")
        if preview.hasBufferPreferences {
            line += localized(", buffer preferences")
        }
        return line + "."
    }

    private var mergeDetail: String {
        guard let merge = preview.merge else { return localized("Your current library will be kept.") }
        return [
            localized("New profiles: \(merge.addedProfiles)."),
            localized("Conflicting profiles added as copies: \(merge.copiedProfiles)."),
            localized("Existing profiles kept: \(merge.unchangedProfiles)."),
            localized("New output assignments: \(merge.addedMappings)."),
            localized("New fixed buffer choices: \(merge.addedBufferPreferences)."),
        ].joined(separator: " ")
    }

    private var commonAssignments: SettingsLibraryImportAssignmentsDTO? {
        guard let assignments = preview.mergeAssignments, assignments == preview.replaceAssignments else { return nil }
        return assignments
    }

    private var routeNeedsRefresh: Bool {
        guard preview.mergeAssignments != nil || preview.replaceAssignments != nil,
            SettingsLibraryImportPreviewDTO.outputIdentifier(output.currentOutputUID) != nil
        else { return false }
        if output.currentOutputUID != preview.outputUID { return true }
        return output.isRunning && output.equalizer != .off
            && (output.currentProcessingSampleRate != preview.processingSampleRate
                || output.currentOutputChannelCount != preview.outputChannelCount)
    }

    @ViewBuilder
    private func assignmentLabels(_ assignments: SettingsLibraryImportAssignmentsDTO) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(localized("Uses \(assignments.fallbackName) as the fallback."))
            if !output.currentOutputUID.isEmpty, output.currentOutputUID == preview.outputUID {
                if let profile = assignments.assignedProfileName {
                    Text(localized("Assigns \(profile) to \(output.currentOutputName)."))
                } else {
                    Text(localized("\(output.currentOutputName) uses the fallback."))
                }
                if output.isRunning, output.equalizer != .off, !routeNeedsRefresh,
                    let rate = assignments.incompatibleImpulseRate
                {
                    Text(
                        localized(
                            "At \(ImpulseResponseSource.sampleRateLabel(output.currentProcessingSampleRate)), GlassEQ keeps this output muted with a \(ImpulseResponseSource.sampleRateLabel(rate)) impulse response."
                        )
                    )
                    .foregroundStyle(Color.macOSSystemOrange)
                }
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func choice(
        title: String, detail: String, profiles: SettingsLibraryImportAssignmentsDTO?, warning: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.headline)
            Text(detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if commonAssignments == nil, let profiles { assignmentLabels(profiles) }
            if let warning {
                Text(warning)
                    .foregroundStyle(Color.macOSSystemOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.macOSControlBackground, in: .rect(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}
