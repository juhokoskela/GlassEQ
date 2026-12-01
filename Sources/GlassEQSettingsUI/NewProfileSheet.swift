import GlassEQCore
import GlassEQSettingsIPC
import SwiftUI

struct NewProfileSheet: View {
    let onCreate: (SettingsProfileKind) -> Void
    let onImport: (ProfileImportRoute) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var choosingProfileType = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(choosingProfileType ? localized("Build Your Own") : localized("New Profile"))
                    .font(.title2.weight(.semibold))
                Text(
                    choosingProfileType
                        ? localized("Choose a profile type. You can rename it afterwards.")
                        : localized("Choose how you want to get started.")
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            if choosingProfileType {
                profileTypes
            } else {
                startingPoints
            }
            Spacer(minLength: 0)
            HStack {
                if choosingProfileType {
                    Button(localized("Back")) { choosingProfileType = false }
                }
                Spacer()
                Button(localized("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .controlSize(.large)
        }
        .padding(24)
        .frame(width: 560)
        .frame(minHeight: 400)
    }

    private var startingPoints: some View {
        VStack(spacing: 12) {
            NewProfileChoiceCard(
                title: localized("Build Your Own"),
                summary: localized("Start with a blank Parametric, Graphic, or Convolution profile."),
                symbol: "slider.horizontal.3",
                accessibilityHint: localized("Shows the available profile types")
            ) { choosingProfileType = true }
            NewProfileChoiceCard(
                title: localized("Import a File"),
                summary: localized("Open an EqualizerAPO or REW file, or a WAV impulse response."),
                symbol: "square.and.arrow.down",
                accessibilityHint: localized("Opens the file importer")
            ) { openImporter(at: .text) }
            NewProfileChoiceCard(
                title: localized("Search AutoEq"),
                summary: localized("Find a headphone profile in the AutoEq catalogue."),
                symbol: "magnifyingglass",
                accessibilityHint: localized("Opens the AutoEq catalogue search")
            ) { openImporter(at: .autoEQ) }
        }
    }

    private var profileTypes: some View {
        let kinds: [SettingsProfileKind] = [.parametric, .convolution, .graphic10, .graphic31]
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 2)
        return LazyVGrid(columns: columns, spacing: 12) {
            ForEach(kinds, id: \.self) { kind in
                NewProfileChoiceCard(
                    title: kind.title, summary: kind.summary, symbol: kind.symbol,
                    accessibilityHint: localized("Creates this profile type")
                ) {
                    dismiss()
                    onCreate(kind)
                }
            }
        }
    }

    private func openImporter(at route: ProfileImportRoute) {
        dismiss()
        onImport(route)
    }
}

private struct NewProfileChoiceCard: View {
    let title: String
    let summary: String
    let symbol: String
    let accessibilityHint: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: symbol)
                    .font(.title3.weight(.medium))
                    .frame(width: 40, height: 40)
                    .foregroundStyle(Color.accentColor)
                    .background(Color.accentColor.opacity(0.12), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body.weight(.semibold))
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
            .contentShape(.rect(cornerRadius: 12))
            .background(
                Color.primary.opacity(isHovering ? 0.06 : 0.035),
                in: .rect(cornerRadius: 12)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(0.08))
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(summary))
        .accessibilityHint(Text(accessibilityHint))
    }
}

extension EQMode {
    var summary: String {
        switch self {
        case .parametric:
            localized("Place peaks, shelves, and cuts at any frequency.")
        case .graphic10:
            localized("Ten fixed bands, one octave apart.")
        case .graphic31:
            localized("Thirty-one fixed bands, a third of an octave apart.")
        case .convolution:
            localized("Use a target response curve or impulse response.")
        }
    }

    var title: String {
        switch self {
        case .parametric:
            localized("Parametric")
        case .graphic10:
            localized("10-Band")
        case .graphic31:
            localized("31-Band")
        case .convolution:
            localized("Convolution")
        }
    }

    var symbol: String {
        switch self {
        case .parametric:
            "slider.horizontal.3"
        case .graphic10:
            "10.circle"
        case .graphic31:
            "31.circle"
        case .convolution:
            "waveform.path"
        }
    }
}
