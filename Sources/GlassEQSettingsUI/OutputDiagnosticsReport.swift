import AppKit
import GlassEQCore
import GlassEQSettingsIPC
import SwiftUI

func outputAddedLatencyLabel(_ snapshot: SettingsSnapshot) -> String {
    guard snapshot.metrics.tapToOutputLatency.observations > 0 else {
        return snapshot.isRunning ? localized("Measuring...") : localized("Unavailable")
    }
    return localizedLatency(
        milliseconds: snapshot.metrics.tapToOutputLatency.averageNanoseconds / 1_000_000
    )
}

package struct OutputDiagnosticsReport {
    enum SectionID: Hashable {
        case observation
        case timing
        case reliability
        case recovery
        case callbackSizes
        case timestamps
        case route
    }

    struct Row: Identifiable {
        let id: String
        let title: String
        let value: String

        init(_ id: String, _ title: String.LocalizationValue, _ value: String) {
            self.id = id
            self.title = localized(title)
            self.value = value
        }

        init(_ id: String, _ title: String.LocalizationValue, value: String.LocalizationValue) {
            self.init(id, title, localized(value))
        }

        init(_ id: String, _ title: String.LocalizationValue, count: UInt64) {
            self.init(id, title, localizedInteger(count))
        }
    }

    struct Section: Identifiable {
        let id: SectionID
        var title: String
        var symbol: String
        var note: String?
        var rows: [Row]
    }

    let snapshot: SettingsSnapshot
    private(set) var sections: [Section] = []

    /// The row that names the output by its Core Audio UID. A support report leaves it out because
    /// USB device UIDs can embed serial numbers.
    private static let outputUIDRowID = "outputUID"

    package init(snapshot: SettingsSnapshotDTO) {
        self.snapshot = snapshot
        sections = makeSections()
    }

    var text: String {
        [
            localized("GlassEQ audio diagnostics"),
            localized("Output: \(snapshot.currentOutputName)"),
            localized("Active profile: \(snapshot.activeProfileName)"),
            localized("Status: \(snapshot.statusMessage)"),
            "",
            sectionText(excludingRows: []),
        ].joined(separator: "\n")
    }

    package var supportText: String {
        sectionText(excludingRows: [Self.outputUIDRowID])
    }

    private func sectionText(excludingRows: Set<String>) -> String {
        sections.map { section in
            var lines = ["## \(section.title)"]
            for row in section.rows where !excludingRows.contains(row.id) {
                lines.append("\(row.title): \(row.value)")
            }
            if let note = section.note { lines.append(note) }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private func makeSections() -> [Section] {
        let metrics = snapshot.metrics
        let route = diagnostics.route
        let recovery = diagnostics.recovery
        let observation = diagnostics.observation
        return [
            Section(
                id: .observation,
                title: localized("Observation"),
                symbol: "clock",
                rows: [
                    Row(
                        "reset", "Reset",
                        observation.resetAt?.formatted(date: .abbreviated, time: .standard) ?? localized("Unknown")),
                    Row("observed", "Observed", diagnosticDurationLabel(observation.observationDurationSeconds)),
                    Row("currentRuntime", "Current Runtime", runtimeDurationLabel),
                ]
            ),
            Section(
                id: .timing,
                title: localized("Timing"),
                symbol: "timer",
                note: localized(
                    "Values are p50 / p99 / p99.9 / p99.99 / max. Percentiles use bounded realtime histograms and publish every 1,024 callbacks."
                ),
                rows: timingRows
            ),
            Section(
                id: .reliability,
                title: localized("Reliability"),
                symbol: "checkmark.shield",
                note: localized("Failure categories can overlap."),
                rows: reliabilityRows
            ),
            Section(
                id: .recovery,
                title: localized("Recovery"),
                symbol: "arrow.counterclockwise",
                rows: [
                    Row("runtimeRebuilds", "Runtime Rebuilds", count: recovery.runtimeRebuilds),
                    Row("automaticRecoveries", "Automatic Recoveries", count: recovery.automaticRecoveries),
                    Row("bufferEscalations", "Buffer Escalations", count: recovery.bufferEscalations),
                    Row("lastRecovery", "Last Recovery", lastRecoveryLabel),
                ]
            ),
            Section(
                id: .callbackSizes,
                title: localized("Callback Sizes"),
                symbol: "square.stack.3d.up",
                rows: [
                    Row("capture", "Capture", callbackSizeHistogramLabel(metrics.captureCallbackSizeObservations)),
                    Row("output", "Output", callbackSizeHistogramLabel(metrics.playbackCallbackSizeObservations)),
                    Row(
                        "peaks", "Capture / Output Peak",
                        value:
                            "\(localizedInteger(metrics.maximumCaptureCallbackFrames)) / \(localizedInteger(metrics.maximumPlaybackCallbackFrames)) frames"
                    ),
                ]
            ),
            Section(
                id: .timestamps,
                title: localized("Timestamps"),
                symbol: "waveform.path.ecg",
                rows: timestampRows
            ),
            Section(
                id: .route,
                title: localized("Route"),
                symbol: "point.3.connected.trianglepath.dotted",
                rows: [
                    Row(
                        Self.outputUIDRowID, "Output UID",
                        snapshot.currentOutputUID.isEmpty ? localized("Unavailable") : snapshot.currentOutputUID),
                    Row("transport", "Transport", route.transport),
                    Row(
                        "sampleRates", "Observed / Active Rate", observedAndActiveRateLabel
                    ),
                    Row("processingRate", "Processing Rate", frequencyOrUnknown(route.processingSampleRate)),
                    Row(
                        "nativeOutputStream", "Native Output Stream",
                        route.nativeOutputStreamIndex.map { localized("Stream \($0 + 1)") } ?? localized("Unavailable")),
                    Row(
                        "physicalOutputStreams", "Physical Output Streams",
                        streamChannelCountsLabel(route.physicalOutputStreamChannelCounts)),
                    Row("aggregateStreams", "Aggregate Input / Output Streams", aggregateStreamCountsLabel),
                    Row(
                        "bufferSizes", "Physical / Aggregate Buffer",
                        frameCountPair(
                            route.physicalDeviceBufferFrameSize, route.aggregateBufferFrameSize)
                    ),
                    Row(
                        "physicalSafetyOffsets", "Physical Safety Offsets in / out",
                        frameCountPair(
                            route.physicalInputSafetyOffsetFrames,
                            route.physicalOutputSafetyOffsetFrames)),
                    Row(
                        "aggregateSafetyOffsets", "Aggregate Safety Offsets in / out",
                        frameCountPair(
                            route.aggregateInputSafetyOffsetFrames,
                            route.aggregateOutputSafetyOffsetFrames)),
                ]
            ),
        ]
    }

    private var diagnostics: SettingsAudioDiagnosticsDTO {
        snapshot.metrics.diagnostics
    }

    private var timingRows: [Row] {
        let timing = snapshot.metrics.renderTiming
        var rows = [percentileRow("callbackStartLateness", "Callback Start Lateness", timing.callbackStartLateness)]
        if timing.directHead.observations > 0 {
            rows += [
                percentileRow("firHead", "FIR Head", timing.directHead),
                percentileRow("firTail", "FIR Tail", timing.tailWork),
                Row("tailSlack", "Tail Slack Minimum / Misses", tailCompletionSlackLabel),
                Row("firPartitionMisses", "FIR Partition Misses", count: timing.tailDeadlineMisses),
            ]
        }
        rows += [
            percentileRow("totalRender", "Total Render", timing.totalRender),
            percentileRow("completionLateness", "Completion Lateness", timing.completionLateness),
        ]
        return rows
    }

    private var reliabilityRows: [Row] {
        let metrics = snapshot.metrics
        return [
            Row("capturedFrames", "Captured Frames", count: metrics.capturedFrames),
            Row("playedFrames", "Played Frames", count: metrics.playedFrames),
            Row(
                "underruns", "Underrun Events / Frames",
                value:
                    "\(localizedInteger(metrics.playbackUnderrunEvents)) / \(localizedInteger(metrics.playbackUnderrunFrames))"
            ),
            Row("droppedInputFrames", "Capture Frames Dropped", count: metrics.droppedInputFrames),
            Row("saturatedSamples", "Saturated Samples", count: metrics.saturatedSamples),
            Row(
                "deadlineMisses", "Deadline Misses",
                value:
                    "\(localizedInteger(metrics.renderDeadlineMisses)) total, \(localizedInteger(metrics.callbackStartStarvations)) start, \(localizedInteger(metrics.renderOverruns)) render"
            ),
            Row(
                "discontinuities", "Discontinuities",
                value:
                    "\(localizedInteger(metrics.inputTimestampDiscontinuities)) input, \(localizedInteger(metrics.outputTimestampDiscontinuities)) output, \(localizedInteger(metrics.pairedTimestampDiscontinuities)) paired, \(localizedInteger(metrics.qualifyingPairedTimestampDiscontinuities)) qualifying"
            ),
        ]
    }

    private func percentileRow(
        _ id: String, _ title: String.LocalizationValue, _ percentiles: AudioDurationPercentiles
    ) -> Row {
        guard percentiles.observations > 0 else { return Row(id, title, localized("No samples")) }
        let samples: [(duration: UInt64, required: UInt64)] = [
            (percentiles.p50Nanoseconds, 2),
            (percentiles.p99Nanoseconds, 100),
            (percentiles.p999Nanoseconds, 1_000),
            (percentiles.p9999Nanoseconds, 10_000),
            (percentiles.maximumNanoseconds, 1),
        ]
        let values = samples.map { duration, required in
            percentiles.observations >= required ? localizedDecimal(Double(duration) / 1_000, fractionDigits: 2) : "–"
        }
        return Row(id, title, localized("\(values.joined(separator: " / ")) µs"))
    }

    private var tailCompletionSlackLabel: String {
        let timing = snapshot.metrics.renderTiming
        guard timing.tailCompletionObservations > 0 else {
            return localized("No completed blocks")
        }
        return localized(
            "\(localizedInteger(timing.minimumTailCompletionSlackFrames)) frames, \(localizedInteger(timing.tailDeadlineMisses)) misses"
        )
    }

    private var runtimeDurationLabel: String {
        guard let startedAt = diagnostics.observation.runtimeStartedAt else {
            return localized("Not running")
        }
        let duration = diagnosticDurationLabel(diagnostics.observation.runtimeDurationSeconds)
        return localized(
            "\(duration), since \(startedAt.formatted(date: .omitted, time: .standard))"
        )
    }

    private func diagnosticDurationLabel(_ seconds: Double) -> String {
        let total = max(Int(seconds.rounded(.down)), 0)
        if total < 60 {
            return localized("\(total) seconds")
        }
        if total < 3_600 {
            return localized("\(total / 60) min \(total % 60) sec")
        }
        return localized(
            "\(total / 3_600) hr \((total % 3_600) / 60) min \(total % 60) sec"
        )
    }

    private var lastRecoveryLabel: String {
        guard let reason = diagnostics.recovery.lastReason,
            let date = diagnostics.recovery.lastRecoveryAt
        else {
            return localized("None")
        }
        let label =
            switch reason {
            case .renderStall: localized("render stall")
            case .deadlineMisses: localized("deadline misses")
            case .timestampDiscontinuity: localized("timestamp discontinuity")
            }
        return localized("\(label), \(date.formatted(date: .omitted, time: .standard))")
    }

    private func callbackSizeHistogramLabel(
        _ observations: [SettingsAudioCallbackSizeObservationDTO]
    ) -> String {
        let values = observations.lazy.filter { $0.observations > 0 }.map { observation in
            let frameSize =
                observation.frameCount.map(localizedInteger)
                ?? localized("Other")
            return "\(frameSize): \(localizedInteger(observation.observations))"
        }
        return values.isEmpty ? localized("No samples") : values.joined(separator: ", ")
    }

    private var timestampRows: [Row] {
        let metrics = snapshot.metrics
        let hasJumps = metrics.inputTimestampDiscontinuities > 0 || metrics.outputTimestampDiscontinuities > 0
        func jump(_ frames: Double) -> String {
            localizedDecimal(frames, fractionDigits: 1, signed: true)
        }
        func error(_ nanoseconds: Int64) -> String {
            localizedDecimal(Double(nanoseconds) / 1_000, fractionDigits: 2, signed: true)
        }
        return [
            Row(
                "sampleTimeJumps", "Last Sample-Time Jumps",
                hasJumps
                    ? localized(
                        "\(jump(metrics.lastInputTimestampJumpFrames)) input / \(jump(metrics.lastOutputTimestampJumpFrames)) output frames"
                    )
                    : localized("No samples")),
            Row(
                "hostTimeErrors", "Last Host-Time Errors",
                hasJumps
                    ? localized(
                        "\(error(metrics.lastInputHostIntervalErrorNanoseconds)) input / \(error(metrics.lastOutputHostIntervalErrorNanoseconds)) output µs"
                    )
                    : localized("No samples")),
            Row(
                "jumpInterval", "Jump Interval min / avg / max",
                minAverageMaxMilliseconds(metrics.timestampJumpInterval)),
            Row(
                "inputAge", "Input Age min / avg / max",
                minAverageMaxMilliseconds(metrics.inputAge)),
            Row(
                "outputLead", "Output Lead min / avg / max",
                minAverageMaxMilliseconds(metrics.outputLead)),
        ]
    }

    private func minAverageMaxMilliseconds(_ summary: AudioDurationSummary) -> String {
        guard summary.observations > 0 else { return localized("No samples") }
        let values = [
            Double(summary.minimumNanoseconds), summary.averageNanoseconds, Double(summary.maximumNanoseconds),
        ]
        .map { localizedDecimal($0 / 1_000_000, fractionDigits: 2) }
        return localized("\(values.joined(separator: " / ")) ms")
    }

    private var observedAndActiveRateLabel: String {
        let observed = frequencyOrUnknown(diagnostics.route.observedDeviceSampleRate)
        let active = frequencyOrUnknown(diagnostics.route.activeDeviceSampleRate)
        return localized("\(observed) / \(active)")
    }

    private func frequencyOrUnknown(_ sampleRate: Double) -> String {
        sampleRate > 0 ? localizedFrequency(sampleRate) : localized("Unknown")
    }

    private func streamChannelCountsLabel(_ counts: [Int]) -> String {
        guard !counts.isEmpty else {
            return localized("Unavailable")
        }
        return counts.map(localizedInteger).joined(separator: " + ")
    }

    private var aggregateStreamCountsLabel: String {
        let input = streamChannelCountsLabel(
            diagnostics.route.aggregateInputStreamChannelCounts
        )
        let output = streamChannelCountsLabel(
            diagnostics.route.aggregateOutputStreamChannelCounts
        )
        return localized("\(input) / \(output)")
    }

    private func frameCountPair(_ first: UInt32?, _ second: UInt32?) -> String {
        let first = first.map(localizedFrameCount) ?? localized("Unavailable")
        let second = second.map(localizedFrameCount) ?? localized("Unavailable")
        return localized("\(first) / \(second)")
    }

}

struct SidebarSheet<Sidebar: View, Detail: View>: View {
    let title: String
    @ViewBuilder let sidebar: Sidebar
    @ViewBuilder let detail: Detail

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.headline)
                    .padding(.horizontal, 14)
                    .padding(.top, 16)

                sidebar
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
            }
            .frame(width: 190)
            .background(.regularMaterial)

            Divider()

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 760, idealWidth: 820, minHeight: 520, idealHeight: 580)
    }
}

struct OutputDiagnosticsSheet: View {
    var report: OutputDiagnosticsReport
    var onReset: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedSectionID = OutputDiagnosticsReport.SectionID.observation

    var body: some View {
        SidebarSheet(title: localized("Stats for Nerds")) {
            List(report.sections, selection: $selectedSectionID) { section in
                Label(section.title, systemImage: section.symbol)
            }
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                if let section = selectedSection {
                    OutputDiagnosticsSectionView(section: section)
                        .id(section.id)
                }

                Divider()

                HStack(spacing: 10) {
                    ReportCopyButton(localized("Copy as Text"), copied: localized("Copied")) { report.text }
                        .accessibilityHint(Text(localized("Copies every section to the clipboard")))

                    Button(localized("Reset Metrics")) {
                        onReset()
                    }

                    Spacer()

                    Button(localized("Done")) {
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
                .padding(16)
            }
        }
    }

    private var selectedSection: OutputDiagnosticsReport.Section? {
        report.sections.first { $0.id == selectedSectionID }
    }
}

package struct ReportCopyButton: View {
    private let title: String
    private let copied: String
    private let text: () -> String?
    @State private var didCopy = false

    package init(_ title: String, copied: String, text: @escaping () -> String?) {
        self.title = title
        self.copied = copied
        self.text = text
    }

    package var body: some View {
        Button {
            guard let copiedText = text() else {
                didCopy = false
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(copiedText, forType: .string)
            didCopy = true
        } label: {
            Label(didCopy ? copied : title, systemImage: didCopy ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .task(id: didCopy) {
            guard didCopy else { return }
            try? await Task.sleep(for: .seconds(2))
            didCopy = false
        }
    }
}

private struct OutputDiagnosticsSectionView: View {
    let section: OutputDiagnosticsReport.Section

    var body: some View {
        Form {
            Section {
                ForEach(section.rows) { row in
                    LabeledContent(row.title) {
                        Text(row.value)
                            .monospacedDigit()
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text(section.title)
            } footer: {
                if let note = section.note {
                    Text(note)
                }
            }
        }
        .formStyle(.grouped)
    }
}
