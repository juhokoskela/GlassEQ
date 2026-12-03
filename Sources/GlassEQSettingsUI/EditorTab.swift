import GlassEQCore
import SwiftUI

enum EQEditChannel {
    case left, right
}

extension EQChannelSettings {
    var magnitudePoints: [EQMagnitudePoint] {
        get {
            guard case .magnitudeCurve(let curve) = convolution else {
                return []
            }
            return curve.points
        }
        set {
            let version: UInt16
            if case .magnitudeCurve(let curve) = convolution {
                version = curve.synthesisVersion
            } else {
                version = MinimumPhaseFIRCompiler.synthesisVersion
            }
            convolution = .magnitudeCurve(MagnitudeCurveSource(synthesisVersion: version, points: newValue))
        }
    }
}

extension EQProfile {
    // The attenuation needed to reach the recommended preamp, or nil when applying it would push
    // a channel past the persistable preamp range.
    func headroomAttenuation(toReach recommendedPreampDB: Double) -> Double? {
        let attenuation = max(activePreampDB - recommendedPreampDB, 0)
        guard
            activeChannels.allSatisfy({
                ProfilePersistence.preampRange.contains(self[channel: $0].preampDB - attenuation)
            })
        else {
            return nil
        }
        return attenuation
    }

    // True when the active profile settings would leave audio unchanged.
    var isNeutral: Bool {
        activeChannels.allSatisfy(channelIsNeutral)
    }

    private func channelIsNeutral(_ channel: EQProfileChannel) -> Bool {
        let settings = self[channel: channel]
        guard settings.preampDB == 0 else {
            return false
        }
        switch mode {
        case .parametric, .graphic10, .graphic31:
            return settings.filters.allSatisfy { filter in
                !filter.isEnabled || (filter.kind.usesGain && filter.gainDB == 0)
            }
        case .convolution:
            switch settings.convolution {
            case nil:
                return true
            case .magnitudeCurve(let curve):
                return curve.points.allSatisfy { $0.gainDB == 0 }
            case .impulseResponse:
                return false
            }
        }
    }

    // Whole-profile conversion used by the editor's channel switch.
    func convertedToChannelMode(
        _ mode: EQChannelMode,
        editedChannel: EQEditChannel
    ) -> EQProfile {
        var converted = self
        switch mode {
        case .linked:
            converted[channel: .linked] = self[channel: editedChannel == .right ? .right : .left]
        case .stereo:
            converted[channel: .left] = self[channel: .linked]
            converted[channel: .right] = self[channel: .linked]
        }
        converted.channelMode = mode
        return converted
    }
}

func profileApplyingRecommendedHeadroom(
    _ profile: EQProfile,
    recommendedPreampDB: Double
) -> EQProfile? {
    guard let attenuation = profile.headroomAttenuation(toReach: recommendedPreampDB) else {
        return nil
    }
    var adjusted = profile
    for channel in profile.activeChannels {
        adjusted[channel: channel].preampDB -= attenuation
    }
    return adjusted
}

private extension EQChannelMode {
    var accessibilityTitle: String {
        switch self {
        case .linked:
            localized("Linked")
        case .stereo:
            localized("Separate left and right")
        }
    }
}

struct EditorTab: View {
    @Bindable var controller: SettingsController
    @State private var confirmsLink = false
    @State private var selectedFilterID: UUID?

    var body: some View {
        let draftProfile = controller.draftProfile
        let channel = controller.editedChannel
        let context = controller.editorContextID
        let channelSettings = editorBinding($controller.draftProfile[channel: channel], in: context)
        let filters = draftProfile[channel: channel].filters
        let selectedFilter = filters.first { $0.id == selectedFilterID } ?? filters.first
        Form {
            // Everything except the A/B controls locks while a comparison is running, so the
            // comparison can still be stopped.
            Group {
                if controller.snapshot.profiles.allSatisfy(\.isNeutral) {
                    Section {
                        StartingPointHint(
                            onImport: { controller.presentImport(.autoEQ) },
                            onCreate: { controller.isNewProfileSheetPresented = true }
                        )
                    }
                }

                Section {
                    HStack {
                        Text(localized("Channels"))
                        Spacer()
                        channelPickers
                    }
                    .accessibilityElement(children: .contain)

                    SliderRow(
                        title: draftProfile.channelMode == .linked
                            ? localized("Preamp")
                            : (controller.editChannel == .left ? localized("Left Preamp") : localized("Right Preamp")),
                        value: channelSettings.preampDB,
                        range: -24...12,
                        validationRange: ProfilePersistence.preampRange,
                        step: 0.1,
                        suffix: "dB"
                    )

                    EditorHeadroomRow(controller: controller)
                }

                EditorResponseSection(
                    profile: draftProfile,
                    sampleRate: controller.analysisSampleRate,
                    cache: controller.analysisCache,
                    selectedFrequency: draftProfile.mode == .parametric ? selectedFilter?.frequency : nil
                )

                switch draftProfile.mode {
                case .parametric:
                    ParametricFilterEditor(
                        filters: channelSettings.filters,
                        selectedFilterID: editorBinding($selectedFilterID, in: context)
                    )
                case .graphic10, .graphic31:
                    GraphicFilterEditor(filters: channelSettings.filters)
                        .id(draftProfile.mode)
                case .convolution:
                    if case .impulseResponse(let source) = draftProfile[channel: channel].convolution {
                        ImportedImpulseResponseEditor(source: source)
                    } else {
                        MagnitudeCurveEditor(points: channelSettings.magnitudePoints)
                            .id(draftProfile.id)
                    }
                }
            }
            .disabled(controller.isEditingLocked)
        }
        .formStyle(.grouped)
        .environment(\.editorContext, controller.editorContextID)
        .alert(localized("Link left and right channels?"), isPresented: $confirmsLink) {
            Button(localized("Cancel"), role: .cancel) {}
            Button(localized("Link Channels"), role: .destructive) { controller.draftChannelMode = .linked }
        } message: {
            Text(
                controller.editChannel == .left
                    ? localized("Both channels will use the left channel’s settings.")
                    : localized("Both channels will use the right channel’s settings."))
        }
    }

    // AppKit can still read or commit a field after its editor context changes.
    func editorBinding<Value>(_ binding: Binding<Value>, in context: EditorContextID) -> Binding<Value> {
        let displayed = binding.wrappedValue
        return Binding(
            get: { controller.editorContextID == context ? binding.wrappedValue : displayed },
            set: { value in
                guard controller.editorContextID == context else { return }
                binding.wrappedValue = value
            }
        )
    }

    @ViewBuilder
    private var channelPickers: some View {
        Picker(
            localized("Channels"),
            selection: Binding(
                get: { controller.draftChannelMode },
                set: { mode in
                    if mode == .linked
                        && controller.draftProfile[channel: .left] != controller.draftProfile[channel: .right]
                    {
                        confirmsLink = true
                    } else {
                        controller.draftChannelMode = mode
                    }
                }
            )
        ) {
            Text(localized("Linked")).tag(EQChannelMode.linked)
            Text(localized("Separate L/R")).tag(EQChannelMode.stereo)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
        .accessibilityValue(Text(controller.draftChannelMode.accessibilityTitle))
        if controller.draftChannelMode == .stereo {
            Text(localized("Edit"))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Picker(localized("Edit"), selection: $controller.editChannel) {
                Text(localized("Left")).tag(EQEditChannel.left)
                Text(localized("Right")).tag(EQEditChannel.right)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityHint(Text(localized("Chooses which stereo channel is being edited")))
        }
    }
}

private struct EditorResponseSection: View {
    var profile: EQProfile
    var sampleRate: Double
    var cache: EQAnalysisCache
    var selectedFrequency: Double?

    var body: some View {
        let analysis = cache.analysis(for: profile, sampleRate: sampleRate)
        Section {
            // The most recent analysis stays on screen while a newer one computes. Swapping
            // in a placeholder on every slider tick would flicker and break the curve animation.
            if let analysis {
                let readout = selectedFrequency.flatMap { analysis.readout(at: $0) }
                FrequencyResponseGraph(analysis: analysis, selectedFrequency: selectedFrequency)
                    .frame(height: readout == nil ? 140 : 126)
                    .accessibilityLabel(Text(localized("Frequency response graph")))
                    .accessibilityValue(
                        Text([readout, analysis.accessibilitySummary].compactMap { $0 }.joined(separator: ". "))
                    )
                    .accessibilityHint(
                        Text(
                            localized(
                                "Shows the estimated gain curve from 20 Hz to \(localizedFrequency(analysis.maximumUsableFrequency))"
                            )))
                if let readout {
                    Text(readout)
                        .font(.caption.monospacedDigit())
                        .accessibilityHidden(true)
                }
                if analysis.hasOffScaleResponse {
                    Text(localized("Part of the response is outside the displayed dB range."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let inactiveFilterSummary = analysis.inactiveFilterSummary {
                    Label(inactiveFilterSummary, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } else {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(localized("Analyzing frequency response…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 140)
                .accessibilityElement(children: .combine)
            }
        } header: {
            HStack {
                Text(localized("Frequency Response (dB)"))
                Spacer()
                if profile.channelMode == .stereo {
                    GraphLegendItem(color: .blue, title: localized("Left"))
                    GraphLegendItem(color: .orange, title: localized("Right"), dashed: true)
                }
            }
        }
    }
}

private struct EditorHeadroomRow: View {
    let controller: SettingsController

    var body: some View {
        let profile = controller.draftProfile
        if let preamp = controller.analysisCache.analysis(
            for: profile, sampleRate: controller.analysisSampleRate
        )?.recommendedPreampDB {
            recommendation(for: profile, recommendedPreampDB: preamp)
        } else {
            LabeledContent(localized("Headroom")) {
                ProgressView()
                    .controlSize(.small)
                Text(localized("Analyzing…"))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func recommendation(for profile: EQProfile, recommendedPreampDB: Double) -> some View {
        let needsHeadroom = recommendedPreampDB < profile.activePreampDB - 0.1
        let attenuation = profile.headroomAttenuation(toReach: recommendedPreampDB)
        let status =
            if !needsHeadroom {
                localized("No clipping expected")
            } else if attenuation == nil {
                localized("Required headroom exceeds the profile limit")
            } else if profile.channelMode == .stereo, let attenuation {
                localized(
                    "Reduce both channels by \(localizedDecimal(attenuation, fractionDigits: 1)) dB"
                )
            } else {
                localized("Recommend \(localizedDecibels(recommendedPreampDB))")
            }
        return LabeledContent(localized("Headroom")) {
            Text(status)
                .monospacedDigit()
                .foregroundStyle(needsHeadroom ? Color.orange : Color.secondary)

            if needsHeadroom, attenuation != nil {
                Button(localized("Use Recommended")) {
                    if let adjusted = profileApplyingRecommendedHeadroom(
                        controller.draftProfile, recommendedPreampDB: recommendedPreampDB)
                    {
                        controller.draftProfile = adjusted
                    }
                }
                .accessibilityHint(Text(localized("Applies the recommended preamp to avoid clipping")))
            }
        }
    }
}
