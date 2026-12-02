import GlassEQCore
import GlassEQProfileImport
import SwiftUI

struct ImportedImpulseResponseSummary: View {
    let imported: ImportedImpulseResponse
    let swapChannels: () -> Void

    var body: some View {
        ImportedSourceCard(
            title: localized("Impulse response"), symbol: "waveform",
            note: localized(
                "GlassEQ will convolve audio with these samples directly; it will not reconstruct or normalize the file."
            ),
            swapChannels: imported.channels.count == 2 ? swapChannels : nil
        ) {
            if imported.channels.count == 2 {
                LabeledContent(localized("Left"), value: description(at: 0))
                LabeledContent(localized("Right"), value: description(at: 1))
            } else {
                LabeledContent(localized("Length"), value: localized("\(imported.channels[0].frameCount) taps"))
                LabeledContent(localized("Channels"), value: localized("Mono"))
            }
            LabeledContent(
                localized("Sample rate"),
                value: ImpulseResponseSource.sampleRateLabel(imported.sampleRate)
            )
        }
    }

    private func description(at index: Int) -> String {
        let channel = imported.channels[index]
        if let sourceChannel = imported.stereoFileChannelNumber(at: index) {
            return localized("File channel \(sourceChannel) · \(channel.frameCount) taps")
        }
        return localized("\(channel.filename) · \(channel.frameCount) taps")
    }
}

struct ImportedStereoTextPairSummary: View {
    let imported: ImportedStereoTextPair
    let swapChannels: () -> Void

    var body: some View {
        ImportedSourceCard(
            title: localized("Separate left and right settings"), symbol: "slider.horizontal.3",
            note: localized(
                "GlassEQ parsed each file independently and will keep its filters and preamp on the assigned channel."
            ),
            swapChannels: swapChannels
        ) {
            LabeledContent(localized("Left"), value: imported.leftFilename)
            LabeledContent(localized("Right"), value: imported.rightFilename)
            LabeledContent(localized("Profile type"), value: imported.profile.mode.importPairTitle)
        }
    }
}

private struct ImportedSourceCard<Content: View>: View {
    let title: String
    let symbol: String
    let note: String
    let swapChannels: (() -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(title, systemImage: symbol).font(.headline)
                Spacer()
                if let swapChannels { Button(localized("Swap L/R"), action: swapChannels) }
            }
            content
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 230, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.7), in: .rect(cornerRadius: 10))
    }
}

private extension EQMode {
    var importPairTitle: String {
        switch self {
        case .parametric:
            localized("Parametric")
        case .graphic10:
            localized("10-band")
        case .graphic31:
            localized("31-band")
        case .convolution:
            localized("Convolution")
        }
    }
}
